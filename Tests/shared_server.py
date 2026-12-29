"""Two real Tandem Chat clients and a real Codex server. Local scripted model only."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Model(BaseHTTPRequestHandler):
    def do_POST(self):
        assert self.path == "/v1/responses"
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        calls.append(data)
        n = len(calls)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def event(kind, **fields):
            kind = "response." + kind
            payload = json.dumps({"type": kind, **fields})
            self.wfile.write(f"event: {kind}\ndata: {payload}\n\n".encode())

        rid = f"response_{n}"
        event("created", response={"id": rid})
        if n == 3:
            event("output_item.done", item={
                "type": "function_call", "name": "exec_command", "call_id": "approval",
                "arguments": json.dumps({"cmd": "python3 -c 'print(314159)'"})})
        else:
            item = {"type": "message", "role": "assistant", "id": f"msg_{n}"}
            event("output_item.added", item={**item, "content": []})
            text = ""
            parts = {
                1: [("", "第一段"), ("middle", " / 第二段"), ("finish", " / 第三段")],
                2: [("", "interrupt me"), ("stopped", "")],
                4: [("", "declined")],
                5: [("", "long reply")],
                6: [("", "compacted")],
                7: [("", "native")],
                8: [("", "draft")],
                9: [("", "handoff")],
                10: [("", "phone"), ("phoneDone", " done")],
            }[n]
            for gate, part in parts:
                deadline = time.monotonic() + 30
                while gate and not (home / gate).exists():
                    assert time.monotonic() < deadline
                    time.sleep(.02)
                if n == 2 and gate:
                    return
                event("output_text.delta", delta=part)
                text += part
            event("output_item.done", item={
                **item, "content": [{"type": "output_text", "text": text}]})
        response = {"id": rid, "status": "completed", "output": []}
        if n in (5, 7, 8, 9):
            response["usage"] = {"input_tokens": 204000, "output_tokens": 10, "total_tokens": 204010}
        event("completed", response=response)


calls = []
with tempfile.TemporaryDirectory(dir="/tmp") as folder:
    home = Path(folder).resolve()
    control = home / "app-server-control"
    control.mkdir(mode=0o700)
    endpoint = control / "app-server-control.sock"
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as api:
        threading.Thread(target=api.serve_forever, daemon=True).start()
        (home / "config.toml").write_text(f'''model="gpt-5.4"
model_provider="fixture"
[model_providers.fixture]
name="fixture"
base_url="http://127.0.0.1:{api.server_port}/v1"
wire_api="responses"
''')
        env = dict(HOME=str(home), CODEX_HOME=str(home), CFFIXED_USER_HOME=str(home),
                   PATH=os.environ["PATH"], CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED="1")
        server = subprocess.Popen(
            [sys.argv[1], "app-server", "--listen", f"unix://{endpoint}"],
            cwd=home, env=env)
        try:
            deadline = time.monotonic() + 8
            while not endpoint.exists():
                assert server.poll() is None and time.monotonic() < deadline
                time.sleep(.025)
            subprocess.run([sys.argv[2]], check=True, cwd=home, env=env, timeout=70)
            assert len(calls) == (10 if sys.platform == "darwin" else 4)
            assert "保留草稿" not in json.dumps(calls, ensure_ascii=False)
            assert server.poll() is None
        finally:
            server.terminate()
            try:
                server.wait(3)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
            api.shutdown()
