#!/bin/bash
# End-to-end smoke test. Export BASE_URL, PROXY_KEY and optionally OTHER_KEY,
# MODEL (e.g. hy4.1-flash), TIMEOUT (seconds per request), MAX_TOKENS.
# Read credentials in-process. No curl arguments, redirects or response files.
set +x
set -eu
: "${BASE_URL:?set BASE_URL, e.g. https://ai.example.com}"
: "${PROXY_KEY:?set PROXY_KEY (the client key, not REG_TOKEN)}"
exec "${PYTHON:-python3}" - <<'PY'
import http.client
import json
import os
import signal
import sys
from urllib.parse import urlsplit

base = urlsplit(os.environ['BASE_URL'])
if (base.scheme not in ('http', 'https') or not base.hostname or base.username is not None
        or base.query or base.fragment):
    sys.exit('Expected an HTTP(S) base URL without credentials, query or fragment')
timeout = int(os.environ.get('TIMEOUT') or '90')
# Budget includes hidden reasoning. Small limits can return only reasoning
# and finish_reason=length on hy4.1-flash.
budget = int(os.environ.get('MAX_TOKENS') or '4096')
if timeout <= 0 or budget <= 0:
    sys.exit('TIMEOUT and MAX_TOKENS must be positive')
key = os.environ.pop('PROXY_KEY')
other = os.environ.pop('OTHER_KEY', '')
passed = failed = 0
limit = 4 * 1024 * 1024


def expire(*_):
    raise TimeoutError()


if hasattr(signal, 'SIGALRM'):
    signal.signal(signal.SIGALRM, expire)


def check(label, path, expected=200, headers=None, payload=None, validate=None):
    global passed, failed
    connection = http.client.HTTPSConnection if base.scheme == 'https' else http.client.HTTPConnection
    conn = connection(base.hostname, base.port, timeout=timeout)
    status = None
    try:
        if hasattr(signal, 'SIGALRM'):
            signal.alarm(timeout)
        fields = dict(headers or {})
        body = None
        if payload is not None:
            fields['Content-Type'] = 'application/json'
            body = json.dumps(payload).encode()
        conn.request('POST' if body else 'GET', base.path.rstrip('/') + path, body, fields)
        response = conn.getresponse()
        status = response.status
        if status != expected:
            raise ValueError()
        data = response.read(limit + 1)
        if len(data) > limit:
            raise ValueError()
        value = validate(data, response) if validate else True
        if not value:
            raise ValueError()
    except (OSError, http.client.HTTPException, ValueError, TypeError, KeyError, IndexError,
            AttributeError, RecursionError) as exc:
        # Never print exception strings or upstream text: either may echo keys.
        failed += 1
        print(f'FAIL {label} HTTP {status or "n/a"} (expected {expected}, {type(exc).__name__})', flush=True)
        return None
    finally:
        if hasattr(signal, 'SIGALRM'):
            signal.alarm(0)
        conn.close()
    passed += 1
    print(f'PASS {label} HTTP {status}', flush=True)
    return value


def models(data, _):
    doc = json.loads(data)
    entries = doc['data']
    if doc.get('object') != 'list' or not isinstance(entries, list):
        return None
    return next((item['id'] for item in entries if isinstance(item, dict)
                 and isinstance(item.get('id'), str) and item['id'].strip()), None)


def completion(data, _):
    doc = json.loads(data)
    choice = doc['choices'][0]
    content = choice['message']['content']
    return (not doc.get('error') and choice.get('finish_reason') == 'stop'
            and isinstance(content, str) and content.strip())


def stream(data, response):
    if response.headers.get_content_type() != 'text/event-stream':
        return False
    content = finished = done = False
    for line in data.decode('utf-8').split('\n'):
        field, _, value = line.strip().partition(':')
        if field == 'event' and value.strip() == 'error':
            return False
        if field != 'data':
            continue
        value = value.strip()
        if done:
            return False
        if value == '[DONE]':
            done = True
            continue
        chunk = json.loads(value)
        if chunk.get('error') is not None or chunk.get('type') == 'error':
            return False
        if not chunk.get('choices'):
            continue  # optional usage-only tail
        choice = chunk['choices'][0]
        text = (choice.get('delta') or {}).get('content')
        if isinstance(text, str) and text.strip():
            content = True
        if choice.get('finish_reason'):
            if choice['finish_reason'] != 'stop':
                return False
            finished = True
    return content and finished and done


def auth(token):
    return {'Authorization': 'Bearer ' + token}


check('relay health', '/healthz', validate=lambda data, _: data.strip() == b'ok')
first = check('workspace models', '/v1/models', headers=auth(key), validate=models)
check('reject unknown key', '/v1/models', 401, auth('definitely-not-the-key'))
if other:
    check('second workspace models', '/v1/models', headers=auth(other), validate=models)
model = os.environ.get('MODEL') or first
if model:
    messages = [{'role': 'user', 'content': 'Reply with only PING-OK.'}]
    for streaming, validator in ((False, completion), (True, stream)):
        payload = dict(model=model, messages=messages, max_tokens=budget, stream=streaming)
        check('streaming SSE' if streaming else 'completion', '/v1/chat/completions',
              headers=auth(key), payload=payload, validate=validator)
    check('Anthropic token count', '/v1/messages/count_tokens',
          headers={'x-api-key': key, 'anthropic-version': '2023-06-01'},
          payload=dict(model=model, messages=messages),
          validate=lambda data, _: json.loads(data)['input_tokens'] > 0)
check('reject unknown registration token', '/ops/register', 403,
      {'X-Reg-Token': 'smoke-test-not-the-token'}, {'uri': 'https://aaaa00000000-9001.cnb.run'})
print(f'{passed} passed, {failed} failed')
sys.exit(bool(failed))
PY
