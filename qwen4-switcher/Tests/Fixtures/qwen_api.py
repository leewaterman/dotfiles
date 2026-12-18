import fcntl
import json
import os
import signal
import subprocess
import sys
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

role = os.environ['QWEN_ROLE']
public_model = os.environ['QWEN_PUBLIC_MODEL']
splash_model = os.environ['QWEN_SPLASH_MODEL']
public_port = int(os.environ['QWEN_PUBLIC_PORT'])
private_port = int(os.environ['QWEN_PRIVATE_PORT'])


def record(event):
    with open(os.environ['QWEN_TRACE'], 'a', encoding='utf-8') as trace:
        print(event, role, file=trace, flush=True)


class API(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if role == 'relay':
            try:
                with urllib.request.urlopen(f'http://127.0.0.1:{private_port}{self.path}', timeout=2) as upstream:
                    data = json.load(upstream)
            except OSError:
                self.send_error(503)
                return
            if self.path == '/v1/models':
                data['data'][0]['id'] = public_model
        elif self.path == '/health':
            data = {'status': 'ok'}
        elif self.path == '/v1/models':
            row = {'id': public_model if role == 'server' else splash_model, 'object': 'model'}
            if role == 'splash':
                row.update(context_length=131_072, max_model_len=131_072)
            data = {'object': 'list', 'data': [row]}
        elif self.path == '/props' and role == 'server':
            data = {'default_generation_settings': {'n_ctx': 65_536}}
        else:
            self.send_error(404)
            return
        body = json.dumps(data).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def shutdown(*_):
    raise SystemExit(0)


if role == 'native':
    # The native process retains the inherited model lock after the HTTP parent exits.
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    record('ready')
    deadline = time.monotonic() + 45
    while not os.path.exists(os.environ['QWEN_RELEASE']) and time.monotonic() < deadline:
        time.sleep(0.02)
    record('exit')
    sys.exit(0)

signal.signal(signal.SIGTERM, shutdown)
with open(os.environ['QWEN_ENGINE_LOCK'], 'a', encoding='utf-8') as lock:
    if role != 'relay':
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            record('overlap')
            raise
    if role == 'splash':
        child_env = dict(os.environ, QWEN_ROLE='native')
        subprocess.Popen([os.environ['QWEN_NATIVE'], '-u', os.environ['QWEN_SCRIPT'], 'serve-native'],
                         env=child_env, pass_fds=(lock.fileno(),))
    with HTTPServer(('127.0.0.1', private_port if role == 'splash' else public_port), API) as server:
        record('ready')
        try:
            server.serve_forever()
        finally:
            record('exit')
