#!/bin/bash
# install.sh - install / refresh the multi-account CNB relay on the relay VPS.
#
# Idempotent: safe to re-run after a `git pull`. It installs files, renders the
# nginx vhost for your domain, seeds the account registry, and restarts the
# services. It never touches other vhosts on the box.
#
#   sudo ./install.sh --domain ai.example.com [--email you@example.com] [--yes]
#
# Options:
#   --domain DOMAIN      your fixed domain (A/AAAA record must already point here)
#   --email  EMAIL       obtain a missing certificate with certbot
#   --port   PORT        workspace proxy port (default 9002)
#   --skip-tls           do not touch certificates (use an existing pair)
#   --yes                non-interactive; also implied when stdin is not a terminal
#
# After a successful run:
#   1. create one account per CNB account you want to serve (see the summary)
#   2. check /etc/cnb-ai-watchdog.env and schedule the watchdog if desired
#   3. add each account's REG_TOKEN to its CNB secrets repo and set REGISTER_URL
# ---------------------------------------------------------------------------
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
DOMAIN=""
EMAIL=""
PORT="9002"
SKIP_TLS=0
ASSUME_YES=0

while [ $# -gt 0 ]; do
  case "$1" in
    --domain)
      if [ $# -lt 2 ]; then echo "--domain requires a value" >&2; exit 2; fi
      DOMAIN="$2"; shift 2 ;;
    --email)
      if [ $# -lt 2 ]; then echo "--email requires a value" >&2; exit 2; fi
      EMAIL="$2"; shift 2 ;;
    --port)
      if [ $# -lt 2 ]; then echo "--port requires a value" >&2; exit 2; fi
      PORT="$2"; shift 2 ;;
    --skip-tls) SKIP_TLS=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    -h|--help) sed -n '2,/^# ---/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# A non-interactive run (cron, `ssh host '...'`, CI) must never block on a prompt
# and must never abort the install because `read` hit EOF under `set -e`.
if [ ! -t 0 ]; then
  ASSUME_YES=1
fi

if [ -z "$DOMAIN" ]; then
  echo "--domain is required, e.g. --domain ai.example.com" >&2
  exit 2
fi
# The domain is interpolated into nginx, filesystem and certificate paths. Reject
# path separators, whitespace and nginx/sed metacharacters before any file write.
if [ "${#DOMAIN}" -gt 253 ] || [[ ! "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]; then
  echo "--domain must be a DNS hostname (letters, digits, dots and inner hyphens)" >&2
  exit 2
fi
# This port is rendered into the put-account summary and the workspace URI shown
# to the operator. Validate it once so an invalid value cannot reach either place.
if [[ ! "$PORT" =~ ^[0-9]+$ ]] || [ "${#PORT}" -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
  echo "--port must be an integer in 1..65535" >&2
  exit 2
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "must run as root (it installs systemd units and rewrites nginx config)" >&2
  exit 1
fi

say() { printf '\n== %s\n' "$*"; }
REG_DIR=/etc/cnb-ai/config
ACCOUNTS="$REG_DIR/accounts.json"
CERT=/etc/letsencrypt/live/"$DOMAIN"/fullchain.pem
CERT_KEY=/etc/letsencrypt/live/"$DOMAIN"/privkey.pem
NEED_CERT=0

say "1/8 checking prerequisites"
for bin in nginx /usr/bin/python3 curl openssl systemctl flock; do
  command -v "$bin" >/dev/null || { echo "missing: $bin" >&2; exit 1; }
done
# Check the interpreter used by both units, even if a virtualenv is active.
# Pillow is required for image reduction; orjson is an optional accelerator.
/usr/bin/python3 - <<'PY' || { echo "Pillow missing for /usr/bin/python3 (apt install python3-pil)" >&2; exit 1; }
from PIL import Image
PY
/usr/bin/python3 -c 'import orjson' 2>/dev/null || echo "note: orjson not installed (optional, falls back to json)"
if [ -f "$ACCOUNTS" ]; then
  # Reject an incompatible registry before replacing any installed code.
  /usr/bin/python3 "$SRC_DIR/deploy/cnb_accounts.py" --path "$ACCOUNTS" list >/dev/null
fi
if [ "$SKIP_TLS" -ne 1 ] && { [ ! -s "$CERT" ] || [ ! -s "$CERT_KEY" ]; }; then
  [ -n "$EMAIL" ] || { echo "missing TLS certificate or key; supply --email to obtain one" >&2; exit 1; }
  command -v certbot >/dev/null || { echo "missing: certbot" >&2; exit 1; }
  NEED_CERT=1
fi

say "2/8 installing relay code to /opt/cnb-imgre"
install -d -m 755 /opt/cnb-imgre
install -m 755 "$SRC_DIR/deploy/imgsanitize.py"    /opt/cnb-imgre/imgsanitize.py
install -m 755 "$SRC_DIR/deploy/cnb-register.py"   /opt/cnb-imgre/cnb-register.py
install -m 644 "$SRC_DIR/deploy/image_budget.py"   /opt/cnb-imgre/image_budget.py
install -m 644 "$SRC_DIR/deploy/cnb_accounts.py"   /opt/cnb-imgre/cnb_accounts.py
# The pool's quota detection and cursor live in their own module; both the relay
# and the CLI import it by path, so it must sit beside them.
install -m 644 "$SRC_DIR/deploy/cnb_pool.py"       /opt/cnb-imgre/cnb_pool.py

say "3/8 installing register service"
install -d -m 700 /etc/cnb-ai /etc/cnb-ai/config
# The registry holds per-account client-key digests and CNB tokens: root only.
if [ ! -f "$ACCOUNTS" ]; then
  printf '{\n  "version": 1,\n  "accounts": {}\n}\n' > "$ACCOUNTS"
  chmod 600 "$ACCOUNTS"
  echo "seeded empty account registry at $ACCOUNTS"
else
  chmod 600 "$ACCOUNTS"
  echo "kept existing account registry at $ACCOUNTS"
fi
# The CLI must be executable on its own; the services import the same module
# from /opt/cnb-imgre through the unit's PYTHONPATH. Do not copy cnb_pool.py
# beside it: Python puts the running script's directory first on sys.path, so a
# second copy would shadow the installed module and an upgrade that forgot to
# refresh it would turn `show-pool` into an AttributeError.
install -m 755 "$SRC_DIR/deploy/cnb_accounts.py" /usr/local/bin/cnb_accounts.py
# Existing cron entries execute this path. Refresh it along with the schema
# reader on every upgrade, preserving the operator's schedule and local config.
install -m 755 "$SRC_DIR/deploy/cnb-ai-watchdog.sh" /usr/local/bin/cnb-ai-watchdog.sh
WATCHDOG_ENV=/etc/cnb-ai-watchdog.env
if [ ! -e "$WATCHDOG_ENV" ]; then
  (umask 077; sed -e "s#ai\.example\.com#${DOMAIN}#g" \
    "$SRC_DIR/deploy/env/cnb-ai-watchdog.env.example" > "$WATCHDOG_ENV")
fi
chmod 600 "$WATCHDOG_ENV"
rm -f /usr/local/bin/cnb_pool.py
# Upgrading from the single-account layout: that copy is no longer the one the
# unit runs, and a stale second copy only invites editing the wrong file.
rm -f /usr/local/bin/cnb-register.py
install -m 644 "$SRC_DIR/deploy/systemd/cnb-register.service" /etc/systemd/system/
# Adopt a pre-multi-account install: the old shared REG_TOKEN plus the client key
# the workspace was started with become the `primary` account.
REG_ENV=/root/.cnb/register.env
if [ ! -f "$REG_ENV" ]; then
  install -d -m 700 /root/.cnb
  NEW_TOKEN="$(openssl rand -hex 24)"
  (umask 077; printf 'REG_TOKEN=%s\n' "$NEW_TOKEN" > "$REG_ENV")
  chmod 600 "$REG_ENV"
  echo "created $REG_ENV for legacy client-key adoption"
else
  chmod 600 "$REG_ENV"
  echo "kept existing $REG_ENV"
fi

say "4/8 installing request relay service"
install -m 644 "$SRC_DIR/deploy/systemd/cnb-imgsanitize.service" /etc/systemd/system/

say "5/8 installing nginx pieces"
# The multi-account design needs no nginx upstream map: the relay picks the
# upstream per request from accounts.json. Remove the old single-upstream map so
# a stale file cannot mislead an operator.
if [ -f /etc/nginx/conf.d/cnb-ai-upstream.conf ]; then
  rm -f /etc/nginx/conf.d/cnb-ai-upstream.conf
  echo "retired /etc/nginx/conf.d/cnb-ai-upstream.conf (obsolete single-upstream map)"
fi
install -m 644 "$SRC_DIR/deploy/nginx/conf.d/cnb-imgsanitize.conf" /etc/nginx/conf.d/
install -m 644 "$SRC_DIR/deploy/nginx/conf.d/cnb-register-ratelimit.conf" /etc/nginx/conf.d/

VHOST=/etc/nginx/sites-available/"$DOMAIN"
VHOST_KEEP=0
if [ -f "$VHOST" ] && [ "$ASSUME_YES" -ne 1 ]; then
  echo "$VHOST already exists; overwrite it? [y/N]"
  # `read` returns non-zero on EOF, which would abort the whole install under -e.
  answer=""
  read -r answer || true
  case "$answer" in y|Y) ;; *) echo "kept existing vhost"; VHOST_KEEP=1 ;; esac
fi
install -d -m 755 /etc/nginx/sites-available /etc/nginx/sites-enabled
render_vhost() {
  if [ "$VHOST_KEEP" -ne 1 ]; then
    sed -e "s#ai\.example\.com#${DOMAIN}#g" "$@" \
      "$SRC_DIR/deploy/nginx/sites-available/ai.example.com" > "$VHOST"
    chmod 644 "$VHOST"
  fi
  ln -sfn "$VHOST" /etc/nginx/sites-enabled/"$DOMAIN"
}

say "6/8 checking TLS"
if [ "$NEED_CERT" -eq 1 ]; then
  echo "obtaining Let's Encrypt certificate for $DOMAIN"
  # Only the first (HTTP) server block can load before the first certificate
  # exists. Keep the same webroot for renewals without certbot editing the vhost.
  install -d -m 755 /var/www/certbot-temp
  render_vhost -e '/^}/q'
  nginx -t
  systemctl reload nginx 2>/dev/null || systemctl restart nginx
  certbot certonly --webroot -w /var/www/certbot-temp -d "$DOMAIN" \
    --non-interactive --agree-tos -m "$EMAIL" --deploy-hook 'systemctl reload nginx'
fi
render_vhost
nginx -t

say "7/8 enabling services"
systemctl daemon-reload
systemctl enable cnb-register cnb-imgsanitize
systemctl restart cnb-register cnb-imgsanitize
systemctl reload nginx 2>/dev/null || systemctl restart nginx

say "8/8 local health check"
curl -fsS --retry 4 --retry-connrefused --retry-delay 1 --max-time 5 \
  http://127.0.0.1:9004/healthz >/dev/null
# Unauthenticated register health is forbidden only after the registry loaded.
register_status=$(curl -sS --retry 4 --retry-connrefused --retry-delay 1 --max-time 5 \
  -o /dev/null -w '%{http_code}' http://127.0.0.1:9003/healthz)
[ "$register_status" = 403 ] || { echo "unexpected register health: $register_status" >&2; exit 1; }
systemctl is-active cnb-register cnb-imgsanitize nginx
echo
/usr/bin/python3 /usr/local/bin/cnb_accounts.py --path "$ACCOUNTS" list
cat <<EOF

----------------------------------------------------------------
Installed. Remaining manual steps:

  * For each new account, the client key is what callers send and
    also what that account's workspace was started with (PROXY_KEY):

      umask 077
      id=primary
      test -s /root/.cnb/key.\$id || printf '%s' '<client key>' > /root/.cnb/key.\$id
      test -s /root/.cnb/cnb.\$id || printf '%s' '<CNB personal token>' > /root/.cnb/cnb.\$id
      test -s /root/.cnb/reg.\$id || openssl rand -hex 24 > /root/.cnb/reg.\$id
      python3 /usr/local/bin/cnb_accounts.py --path $ACCOUNTS put-account \\
        --id "\$id" --key-file /root/.cnb/key.\$id --repo '<org>/<repo>' \\
        --port $PORT --reg-token-file /root/.cnb/reg.\$id \\
        --cnb-token-file /root/.cnb/cnb.\$id
      python3 /usr/local/bin/cnb_accounts.py --path $ACCOUNTS list

    Set REG_TOKEN in the account's private secrets repo to the contents of
    /root/.cnb/reg.\$id. The CLI does not print credentials.

  * Watchdog config (recommended):
      Check FIXED_URL in $WATCHDOG_ENV. The watchdog script is installed.
      Use root's crontab -e to add this entry only if it is missing:
      * * * * * /usr/local/bin/cnb-ai-watchdog.sh >/dev/null 2>&1

  * CNB side, per account: put that account's REG_TOKEN and the shared
      REGISTER_URL=https://$DOMAIN/ops/register
    in its private secrets repo (see README, "部署" step 2-3).

  * Verify from a client network:
      curl https://$DOMAIN/healthz
      ./smoke-test.sh    # BASE_URL=https://$DOMAIN PROXY_KEY=... ./smoke-test.sh

  * After a certbot renewal, re-check that the vhost still contains the
    resolver-free relay location and no upstream map, then:
      nginx -t && systemctl reload nginx
----------------------------------------------------------------
EOF
