"""Public CLI contract with a controlled loopback server and disposable host state."""
from pathlib import Path
import http.server
import json
import os
import select
import sqlite3
import subprocess
import sys
import tempfile
import threading

cli = Path(sys.argv[1]).resolve()
posts = []
started = threading.Event()
resume = threading.Event()


def frame(delta, reason=None):
    return ('data: ' + json.dumps({'choices': [{'index': 0, 'delta': delta, 'finish_reason': reason}]}) + '\n\n').encode()


class Server(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(b'{"data":[{"id":"fixture","input_token_limit":65000}]}')

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        posts.append(body)
        last = body['messages'][-1]
        prompt = last['content'].split('\n')[0]
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        reason = 'stop'
        if prompt == 'delayed':
            self.wfile.write(frame({'content': 'first'}))
            self.wfile.flush()
            started.set()
            resume.wait(6)
            for part in [' second\nAuthoriz', 'ation: Bea', 'rer Planted', 'Credential\n', 'sk-', 'MorePlanted']:
                self.wfile.write(frame({'content': part}))
            delta = {'content': 'Value\n'}
        elif prompt == 'broken':
            self.wfile.write(b'data: {"error":{"code":"bad_request"}}\n\n')
            return
        elif prompt == 'pending':
            self.wfile.write(frame({'content': 'not complete'}))
            return
        elif prompt in ('approval', 'read nested'):
            tool, arguments = ('run_command', {'command': 'echo example'}) if prompt == 'approval' else (
                'read_file', {'path': 'src/deep/note'})
            delta = {'tool_calls': [{'id': 'one', 'index': 0, 'type': 'function',
                      'function': {'name': tool, 'arguments': json.dumps(arguments)}}]}
            reason = 'tool_calls'
        else:
            delta = {'content': 'OK'}
        self.wfile.write(frame(delta, reason) + b'data: [DONE]\n\n')


def terminal(lines, code):
    events = [json.loads(line) for line in lines.splitlines()]
    endings = [event for event in events if event.get('event') in
               ('turn_completed', 'turn_incomplete', 'verification_decision', 'verification_comparison', 'storage_unavailable')]
    assert len(endings) == 1 and endings[0] == events[-1], (code, events)
    last = endings[0]
    assert last.get('cli_exit_code', last.get('exit_code')) == code, last
    return events


with tempfile.TemporaryDirectory() as tmp, http.server.ThreadingHTTPServer(('127.0.0.1', 0), Server) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    root = Path(tmp) / 'workspace'
    root.mkdir()
    opts = dict(cwd=root, env={'HOME': tmp, 'TMPDIR': tmp, 'PATH': os.environ['PATH'], 'NO_PROXY': '*'},
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def run(*args, code=0, response=b''):
        with subprocess.Popen([cli, *args], **opts) as child:
            output, err = child.communicate(response, timeout=15)
            assert child.returncode == code, (args, child.returncode, output, err)
            return output.decode()

    def invoke(code, *args, response=b''):
        return terminal(run(*args, code=code, response=response), code)

    invoke(1, 'replay', '--json')
    invoke(2, '-p', 'bad', '--json', '--model-timeout-ms', 'invalid')
    invoke(1, 'verify', 'compare', 'missing-base', 'missing-candidate', '--json', 'true')
    invoke(2, 'resume', 'does-not-exist', '-p', 'bad', '--json')
    invoke(2, '-p', 'unconfigured', '--json')
    run('provider', 'add', 'local', '--dialect', 'openai_chat_completions', '--model', 'fixture',
        '--base-url', f'http://127.0.0.1:{server.server_port}/v1', '--credential-ref', 'none')
    assert not posts
    db, = Path(tmp).rglob('journal.db')
    with sqlite3.connect(db) as writer:
        for table, kind in [('sessions', None), ('journal_events', 'attempt_admitted'),
                            ('journal_events', 'attempt_settled')]:
            when = f"WHEN NEW.kind='{kind}'" if kind else ''
            for action in ['IGNORE', "ABORT, 'sk-PlantedStorageDiagnostic'"]:
                before = len(posts)
                writer.execute(f'''CREATE TRIGGER suppress BEFORE INSERT ON {table} {when}
                                   BEGIN SELECT RAISE({action}); END''')
                try:
                    with subprocess.Popen([cli, '-p', 'storage', '--json'], **opts) as child:
                        output, err = child.communicate(timeout=15)
                    assert b'PlantedStorageDiagnostic' not in output + err, (output, err)
                    assert child.returncode == 6, (table, kind, action, output, err)
                    events = terminal(output, 6)
                    assert events[-1]['event'] == 'storage_unavailable', events
                    assert len(posts) == before + int(kind == 'attempt_settled')
                    if not kind:
                        assert not writer.execute('''SELECT 1 FROM journal_events j WHERE NOT EXISTS
                            (SELECT 1 FROM sessions s WHERE s.id=j.session_id)''').fetchall()
                    elif kind == 'attempt_settled':
                        sid = events[0]['session_id']
                        info = json.loads(run('inspect', sid, '--json'))
                        assert info['pending_effects'] == 1, info
                        assert len(posts) == before + 1
                finally:
                    writer.execute('DROP TRIGGER suppress')
    print('Headless storage faults refused generation or retained its unresolved admission', flush=True)
    for js in (True, False):
        started.clear()
        resume.clear()
        with subprocess.Popen([cli, '-p', 'delayed'] + (['--json'] if js else []), **opts) as child:
            early = b''
            try:
                assert started.wait(5)
                while b'first' not in early and select.select([child.stdout], [], [], 1.5)[0]:
                    chunk = os.read(child.stdout.fileno(), 8192)
                    if not chunk:
                        break
                    early += chunk
                assert b'first' in early and child.poll() is None, early
            finally:
                resume.set()
            output, err = child.communicate(timeout=5)
            assert child.returncode == 0, err
            text = (early + output).decode()
            assert 'Planted' not in text and 'Credential' not in text, text
            if js:
                events = terminal(text, 0)
                assert any(e['event'] == 'text_buffered' for e in events)
                text = ''.join(e['delta'] for e in events if e['event'] == 'text_delta')
            assert text.strip() == 'first second\nAuthorization: Bearer [REDACTED]\n[REDACTED]', text
    invoke(1, '-p', 'broken', '--json')
    invoke(3, '-p', 'approval', '--json')
    invoke(4, 'verify', '--json', 'sh', '-c', 'exit 127')
    invoke(5, '-p', 'approval', '--json', '--review', response=b'cancel\n')
    pending = invoke(6, '-p', 'pending', '--json')[0]['session_id']
    invoke(6, 'reexecute', pending, '--confirm', '--json')
    print('Incremental redacted text, buffered credentials and one terminal event for exits 0–6 passed', flush=True)

    (root / 'src/deep').mkdir(parents=True)
    (root / 'other').mkdir()
    (root / 'src/deep/note').write_text('attachment')
    (root / 'src/AGENTS.md').write_text('FIRST_SCOPE')
    (root / 'src/deep/CLAUDE.md').write_text('DEEP_SCOPE')
    (root / 'other/AGENTS.md').write_text('OTHER_SCOPE')
    def pin():
        digest = run('trust', 'inspect').strip().split('policy_digest=')[1]
        run('trust', 'grant', digest)
        return digest

    session = None
    for size in (32768, 32769, 65536):
        (root / 'AGENTS.md').write_text('ROOT_POLICY'.ljust(size))
        digest = pin()
        args = ['resume', session] if session else []
        events = invoke(0, *args, '-p', 'inspect @src/deep/note', '--json')
        system = posts[-1]['messages'][0]['content']
        assert system.index('ROOT_POLICY') < system.index('FIRST_SCOPE') < system.index('DEEP_SCOPE')
        assert 'OTHER_SCOPE' not in system
        if session:
            assert any(e['event'] == 'instructions_changed' for e in events), events
        session = events[0]['session_id']
    invoke(0, '-p', 'root only', '--json')
    assert 'FIRST_SCOPE' not in posts[-1]['messages'][0]['content']
    invoke(0, '-p', 'read nested', '--json')
    assert 'FIRST_SCOPE' not in posts[-2]['messages'][0]['content']
    assert 'DEEP_SCOPE' in posts[-1]['messages'][0]['content']
    assert 'OTHER_SCOPE' not in posts[-1]['messages'][0]['content']
    (root / 'src/AGENTS.md').write_text('CHANGED_POLICY')
    assert 'trusted=false' in run('trust')
    run('trust', 'grant', digest, code=2)
    before = len(posts)
    invoke(3, 'resume', session, '-p', 'inspect @src/deep/note', '--json')
    assert len(posts) == before
    pin()
    events = invoke(0, 'resume', session, '-p', 'inspect @src/deep/note', '--json')
    assert 'CHANGED_POLICY' in posts[-1]['messages'][0]['content']
    assert any(e['event'] == 'instructions_changed' for e in events)
    before = len(posts)
    for value in (b'x' * 65537, b'\xff', b'a\0b'):
        (root / 'src/AGENTS.md').write_bytes(value)
        error = invoke(2, '-p', 'inspect @src/deep/note', '--json')[-1]
        assert 'AGENTS.md' in error['reason'], error
    (root / 'src/AGENTS.md').unlink()
    (root / 'src/AGENTS.md').symlink_to('missing')
    invoke(2, '-p', 'inspect @src/deep/note', '--json')
    assert len(posts) == before
    server.shutdown()
    print('Root and scoped nested instructions, byte bounds, changed grants and explicit refusal passed')
