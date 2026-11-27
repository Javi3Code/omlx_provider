#!/usr/bin/env python3
"""Fake OMLX upstream for the omlx CLI test suite.

Serves the subset of the OMLX HTTP API the CLI touches:
  GET  <api>/models
  POST <api>/chat/completions   (streaming chunked, streaming content-length, or JSON)

  Override with OMLX_FAKE_API_PREFIX, OMLX_FAKE_MODELS_PATH, OMLX_FAKE_CHAT_PATH.

Behaviour is driven by the environment:
  OMLX_FAKE_API_KEY   expected bearer token (default: testkey)
  OMLX_FAKE_AUTH_LOG  file that receives one Authorization header per request
  OMLX_FAKE_ALLOW_ANON=1  accept requests without a bearer token
"""

import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API_KEY = os.environ.get("OMLX_FAKE_API_KEY", "testkey")
AUTH_LOG = os.environ.get("OMLX_FAKE_AUTH_LOG", "")
ALLOW_ANON = os.environ.get("OMLX_FAKE_ALLOW_ANON") == "1"
# OMLX_FAKE_MODELS_MODE=empty reports no models, like a server with nothing loaded.
EMPTY_MODELS = os.environ.get("OMLX_FAKE_MODELS_MODE") == "empty"

# The fake upstream can live under any prefix and use any endpoint names, so the
# suite can prove that nothing in the client is tied to /v1, /models or
# /chat/completions.
API_PREFIX = os.environ.get("OMLX_FAKE_API_PREFIX", "/v1")
MODELS_PATH = os.environ.get("OMLX_FAKE_MODELS_PATH") or API_PREFIX + "/models"
CHAT_PATH = os.environ.get("OMLX_FAKE_CHAT_PATH") or API_PREFIX + "/chat/completions"

MODELS = [
    {
        "id": "fake-small",
        "object": "model",
        "owned_by": "omlx",
        "model_type": "llm",
        "max_model_len": 8192,
    },
    {
        "id": "fake-vision",
        "object": "model",
        "owned_by": "omlx",
        "model_type": "vlm",
        "max_model_len": 32768,
    },
]

PIECES = ["Hola", ", mun", "do"]
DONE_TEXT = "".join(PIECES)


def log_auth(value):
    if AUTH_LOG:
        with open(AUTH_LOG, "a", encoding="utf-8") as handle:
            handle.write(value + "\n")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep the test output readable
        if os.environ.get("OMLX_FAKE_VERBOSE") == "1":
            sys.stderr.write("fake: " + (fmt % args) + "\n")

    # -- helpers ---------------------------------------------------------
    def _authorized(self):
        header = self.headers.get("Authorization", "")
        log_auth(header)
        if ALLOW_ANON:
            return True
        return header == "Bearer " + API_KEY

    def _read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return b""
        return self.rfile.read(length)

    def _send_json(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def _send_unauthorized(self):
        self._send_json(401, {"error": {"message": "invalid api key", "type": "auth_error"}})

    def _send_chunk(self, payload):
        self.wfile.write(b"%x\r\n" % len(payload))
        self.wfile.write(payload)
        self.wfile.write(b"\r\n")
        self.wfile.flush()

    def _sse_events(self):
        events = []
        for piece in PIECES:
            events.append(
                "data: "
                + json.dumps({"choices": [{"index": 0, "delta": {"content": piece}}]})
                + "\n\n"
            )
        events.append("data: [DONE]\n\n")
        return [event.encode("utf-8") for event in events]

    # -- routes ----------------------------------------------------------
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path != MODELS_PATH:
            self._send_json(404, {"error": {"message": "not found", "type": "invalid_request"}})
            return
        if not self._authorized():
            self._send_unauthorized()
            return
        self._send_json(200, {"object": "list", "data": [] if EMPTY_MODELS else MODELS})

    def do_POST(self):
        path, _, query = self.path.partition("?")
        if path != CHAT_PATH:
            self._send_json(404, {"error": {"message": "not found", "type": "invalid_request"}})
            return
        body = self._read_body()
        if not self._authorized():
            self._send_unauthorized()
            return
        try:
            request = json.loads(body or b"{}")
        except ValueError:
            self._send_json(400, {"error": {"message": "bad json", "type": "invalid_request"}})
            return

        user_text = ""
        for message in request.get("messages") or []:
            if message.get("role") == "user":
                user_text = message.get("content") or ""

        if request.get("stream") and request.get("model") != "fake-json":
            self._send_stream(query)
            return

        self._send_json(
            200,
            {
                "id": "chatcmpl-fake",
                "object": "chat.completion",
                "model": request.get("model") or "fake-small",
                "choices": [
                    {
                        "index": 0,
                        "message": {"role": "assistant", "content": DONE_TEXT + "|" + user_text},
                        "finish_reason": "stop",
                    }
                ],
            },
        )

    def _send_stream(self, query):
        events = self._sse_events()
        if "framing=length" in query:
            body = b"".join(events)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()
        for event in events:
            self._send_chunk(event)
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()
        self.close_connection = True


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    sys.stdout.write("%d\n" % server.server_address[1])
    sys.stdout.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
