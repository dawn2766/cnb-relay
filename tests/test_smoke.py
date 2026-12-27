"""Offline end-to-end checks of the smoke script against a loopback relay."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

SCRIPT = Path(__file__).resolve().parents[1] / 'smoke-test.sh'
BASH = shutil.which('bash')
if os.name == 'nt':
    git = shutil.which('git')
    shell = Path(git).resolve().parents[1] / 'bin/bash.exe' if git else None
    BASH = str(shell) if shell and shell.is_file() else None


class Relay(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, body, status=200, sse=False):
        raw = (body if isinstance(body, str) else json.dumps(body)).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'text/event-stream; charset=utf-8' if sse else 'application/json')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == '/healthz':
            return self.answer('ok')
        auth = self.headers.get('Authorization')
        if auth not in ('Bearer mock-primary', 'Bearer mock-secondary'):
            return self.answer('invalid', 401)
        empty = self.server.case == ('empty' if auth.endswith('primary') else 'second-empty')
        self.answer({'object': 'list', 'data': [] if empty else [{'id': 'hy4.1-flash'}]})

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path == '/ops/register':
            return self.answer('forbidden', 403)
        if self.path == '/v1/messages/count_tokens':
            return self.answer({'input_tokens': 10}, 200 if self.headers.get('x-api-key') == 'mock-primary' else 401)
        if (self.headers.get('Authorization') != 'Bearer mock-primary'
                or data.get('model') != 'hy4.1-flash' or data.get('max_tokens', 0) < 2048):
            return self.answer('mock-primary', 400)
        case = self.server.case
        if not data['stream']:
            message = {'content': '' if case == 'empty-answer' else 'PING-OK', 'reasoning_content': 'thinking'}
            return self.answer({'choices': [{'message': message, 'finish_reason': 'stop'}]})
        lines = ['{"choices":[{"delta":{"content":"PING-OK"}}]}',
                 '{"choices":[{"delta":{},"finish_reason":"stop"}]}',
                 '{"choices":[],"usage":{"completion_tokens":1}}', '[DONE]']
        if case == 'truncated':
            lines.pop()
        if case == 'error':
            lines.insert(2, '{"error":{"message":"mock-primary"}}')
        if case == 'no-finish':
            lines.pop(1)
        self.answer(''.join(f'data: {line}\n\n' for line in lines), sse=True)


@unittest.skipUnless(BASH, 'requires Bash')
class SmokeTests(unittest.TestCase):
    def test_mock_relay(self):
        with HTTPServer(('127.0.0.1', 0), Relay) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                env = dict(os.environ, BASE_URL=f'http://127.0.0.1:{server.server_port}',
                           PYTHON=Path(sys.executable).as_posix(), TIMEOUT='5', MODEL='', MAX_TOKENS='',
                           PROXY_KEY='mock-primary', OTHER_KEY='mock-secondary')
                for case in ('ok', 'empty', 'second-empty', 'empty-answer', 'truncated', 'error', 'no-finish'):
                    with self.subTest(case=case):
                        server.case = case
                        run = subprocess.run([BASH, SCRIPT.name], cwd=SCRIPT.parent, env=env,
                                             text=True, capture_output=True, timeout=15)
                        self.assertEqual(run.returncode, int(case != 'ok'), run.stdout + run.stderr)
                        self.assertNotIn('mock-primary', run.stdout + run.stderr)
                        self.assertNotIn('mock-secondary', run.stdout + run.stderr)
            finally:
                server.shutdown()
                thread.join()
