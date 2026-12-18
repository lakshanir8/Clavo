#!/usr/bin/env python3
"""Mock model server for Clavo's model layer: two routes, three dialects, one reply.

It exists so the engine's request shape can be checked and its overhead measured
without a model, a GPU, a key or a network. It answers exactly what the real
servers answer, and refuses anything the real ones would refuse:

  POST /completion           llama.cpp  (needs prompt, stream:false)
  POST /v1/chat/completions  OpenAI-compatible (needs messages; with --require-key,
                             needs an Authorization: Bearer header)
  POST /v1/messages          Anthropic (needs x-api-key and anthropic-version)
  GET  /health               {"status":"ok"}

Nothing it receives is stored; with --log it writes one line per request with the
path, the shape and the sizes, never the text.

    python3 bench/mock-model-server.py --port 8099 --delay-ms 50 --require-key
"""

import argparse
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPLY = "will send you the tracking number once it is picked up."


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _note(self, path, body, code):
        if not args.log:
            return
        prompt = body.get("prompt")
        shape = {
            "path": path,
            "status": code,
            "prompt_chars": len(prompt) if isinstance(prompt, str) else None,
            "messages": len(body.get("messages") or []),
            "max_tokens": body.get("max_tokens") or body.get("n_predict"),
            "model": body.get("model"),
            "bearer": bool(self.headers.get("Authorization")),
            "x_api_key": bool(self.headers.get("x-api-key")),
            "stream": body.get("stream"),
        }
        with open(args.log, "a", encoding="utf-8") as f:
            f.write(json.dumps(shape) + "\n")

    def do_GET(self):
        if self.path == "/health":
            return self._send(200, {"status": "ok"})
        return self._send(404, {"error": {"message": "no such path"}})

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw or b"{}")
        except Exception:
            return self._send(400, {"error": {"message": "body is not JSON"}})
        if not isinstance(body, dict):
            return self._send(400, {"error": {"message": "body must be an object"}})

        if args.delay_ms:
            time.sleep(args.delay_ms / 1000.0)

        path = self.path.split("?")[0]
        if path.endswith("/completion"):
            if not isinstance(body.get("prompt"), str) or not body["prompt"]:
                return self._send(400, {"error": {"message": "prompt is required"}})
            if body.get("stream") is not False:
                return self._send(400, {"error": {"message": "stream must be false"}})
            self._note(path, body, 200)
            return self._send(200, {
                "content": REPLY,
                "stop": True,
                "timings": {"predicted_n": 9, "predicted_ms": 300.0, "predicted_per_second": 31.5},
            })

        if path.endswith("/chat/completions"):
            if not isinstance(body.get("messages"), list) or not body["messages"]:
                return self._send(400, {"error": {"message": "messages are required"}})
            # A model name ending in -local marks a request that legitimately carries no key:
            # the local route sends none by design. Everything else must authenticate when
            # --require-key is on, which is how the key route's header is proved.
            is_local = str(body.get("model") or "").endswith("-local")
            if args.key and (self.headers.get("Authorization") or "") != "Bearer " + args.key:
                self._note(path, body, 401)
                return self._send(401, {"error": {"message": "invalid api key"}})
            if args.require_key and not is_local and not (self.headers.get("Authorization") or "").startswith("Bearer "):
                self._note(path, body, 401)
                return self._send(401, {"error": {"message": "missing bearer token"}})
            self._note(path, body, 200)
            return self._send(200, {
                "choices": [{"index": 0, "message": {"role": "assistant", "content": REPLY}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 40, "completion_tokens": 9},
            })

        if path.endswith("/messages"):
            if args.key and self.headers.get("x-api-key") != args.key:
                self._note(path, body, 401)
                return self._send(401, {"error": {"message": "invalid api key"}})
            if not self.headers.get("x-api-key"):
                self._note(path, body, 401)
                return self._send(401, {"error": {"message": "missing x-api-key"}})
            if not self.headers.get("anthropic-version"):
                self._note(path, body, 400)
                return self._send(400, {"error": {"message": "missing anthropic-version"}})
            if not isinstance(body.get("messages"), list) or not body["messages"]:
                return self._send(400, {"error": {"message": "messages are required"}})
            if any(m.get("role") == "system" for m in body["messages"]):
                return self._send(400, {"error": {"message": "system must be a top-level field"}})
            self._note(path, body, 200)
            return self._send(200, {"content": [{"type": "text", "text": REPLY}], "stop_reason": "end_turn"})

        return self._send(404, {"error": {"message": "no such path"}})


def main():
    global args
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8099)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--delay-ms", type=int, default=0)
    p.add_argument("--require-key", action="store_true")
    p.add_argument("--key", default="")   # exact bearer the mock will accept; a wrong one gets a 401
    p.add_argument("--log", default="")
    args = p.parse_args()
    srv = ThreadingHTTPServer((args.host, args.port), Handler)
    print("mock model server on http://%s:%d (delay %d ms)" % (args.host, args.port, args.delay_ms), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
