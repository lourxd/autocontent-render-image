#!/usr/bin/env python3
"""A stand-in for RunPod's REST API in the container tests (tests/container.sh runs it inside the container, next
to the watchdog it tests).

    python3 fake_runpod.py <port> <record.jsonl> <expected key>

Every request goes to the record as one JSON line: method, path, whether the bearer token was the expected key,
and the user agent (runpodctl sends runpod-cli/...). DELETE /v2/pods/<id> and DELETE /v1/pods/<id> answer 204
with the right key and 401 without it. A pod id that starts with "fail-cli" makes runpodctl's requests fail with a
500, so the watchdog has to end that pod through the REST API itself. Anything else is a 404.
"""

import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, RECORD, KEY = int(sys.argv[1]), sys.argv[2], sys.argv[3]


class Handler(BaseHTTPRequestHandler):
    def handle_any(self):
        agent = self.headers.get("User-Agent", "")
        auth_ok = self.headers.get("Authorization") == f"Bearer {KEY}"
        with open(RECORD, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path, "auth_ok": auth_ok, "agent": agent}) + "\n")
        parts = self.path.strip("/").split("/")
        if self.command == "DELETE" and len(parts) == 3 and parts[0] in ("v1", "v2") and parts[1] == "pods":
            if parts[2].startswith("fail-cli") and agent.startswith("runpod-cli"):
                self.reply(500, {"error": "test: this pod refuses runpodctl"})
            elif auth_ok:
                self.reply(204, None)
            else:
                self.reply(401, {"error": "bad key"})
        else:
            self.reply(404, {"error": "not found"})

    do_GET = do_POST = do_PATCH = do_PUT = do_DELETE = handle_any

    def reply(self, status, body):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if data:
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
