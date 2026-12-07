#!/usr/bin/python3 -I
"""A stand-in for llama-server, for the tests of AssistantLlama: the same command line, the
same two endpoints (GET /health, POST /v1/chat/completions as server-sent events), the same
key check, and the ways the real one fails. Standard library only; listens on 127.0.0.1.

Environment:
  LLAMA_API_KEY        the key every /v1 request must carry (as the real server)
  FAKE_LLAMA_MODE      ok (default) | oom | badmodel | port-once | die-once | hang | context | slow | deaf
                       (deaf: does not end when asked to, SIGTERM, as a helper that is busy with a model may not for a while)
  FAKE_LLAMA_ANSWERS   a JSON file with a list of answers, given in order (the last one repeats)
  FAKE_LLAMA_STATE     a directory: requests.jsonl (every start and request), and counters
"""
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = os.environ.get("FAKE_LLAMA_MODE", "ok")
STATE = os.environ.get("FAKE_LLAMA_STATE", "")
KEY = os.environ.get("LLAMA_API_KEY", "")
args = sys.argv[1:]
def arg(name, default=None):
    return args[args.index(name) + 1] if name in args and args.index(name) + 1 < len(args) else default
PORT = int(arg("--port", "0"))
HOST = arg("--host", "127.0.0.1")

def note(obj):
    if STATE:
        with open(os.path.join(STATE, "requests.jsonl"), "a") as f:
            f.write(json.dumps(obj) + "\n")

def count(name):
    """How often this was reached before, across launches."""
    path = os.path.join(STATE, name)
    n = int(open(path).read()) if os.path.exists(path) else 0
    open(path, "w").write(str(n + 1))
    return n

note({"start": args, "key_in_arguments": bool(KEY) and KEY in " ".join(args), "has_key": bool(KEY),
      "environment": sorted(os.environ.keys())})
if MODE == "oom":
    print("ggml_metal_buffer_init: error: failed to allocate buffer, size = 5417.32 MiB", flush=True)
    print("llama_model_load: error loading model: unable to allocate Metal buffer", flush=True)
    sys.exit(1)
if MODE == "badmodel":
    print("gguf_init_from_file_impl: invalid magic characters: 'NOPE', expected 'GGUF'", flush=True)
    print("srv    load_model: failed to load model, '%s'" % arg("-m"), flush=True)
    sys.exit(1)
if MODE == "port-once" and count("port") == 0:
    print("srv  start: couldn't bind HTTP server socket, hostname: %s, port: %d" % (HOST, PORT), flush=True)
    sys.exit(1)
if MODE == "deaf":
    import signal
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
LOADED_AT = time.time() + (0.6 if MODE == "slow" else 0.0)
answers = json.load(open(os.environ["FAKE_LLAMA_ANSWERS"])) if os.environ.get("FAKE_LLAMA_ANSWERS") else ["```sql\nSELECT 42 AS answer\n```"]
served = 0

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def log_message(self, *a): pass
    def reply(self, status, obj):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        if self.path == "/health":
            if time.time() < LOADED_AT:
                return self.reply(503, {"error": {"message": "Loading model", "type": "unavailable_error", "code": 503}})
            return self.reply(200, {"status": "ok"})
        self.reply(404, {"error": {"message": "not found"}})
    def do_POST(self):
        global served
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        auth = self.headers.get("Authorization", "")
        if not KEY or auth != "Bearer " + KEY:
            note({"unauthorized": self.path})
            return self.reply(401, {"error": {"message": "Invalid API Key", "type": "authentication_error", "code": 401}})
        request = json.loads(body)
        note({"path": self.path, "body": request})
        if MODE == "context":
            return self.reply(400, {"error": {"code": 400, "message": "request (20000 tokens) exceeds the available context size (16384 tokens), try increasing it", "type": "exceed_context_size_error"}})
        answer = answers[min(served, len(answers) - 1)]
        served += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        def send(obj):
            self.wfile.write(("data: " + (obj if isinstance(obj, str) else json.dumps(obj)) + "\n\n").encode())
            self.wfile.flush()
        send({"choices": [{"index": 0, "delta": {"role": "assistant", "content": None}, "finish_reason": None}]})
        if isinstance(answer, dict):
            # A tool call, as the real server streams it: the name with an id, then the arguments' JSON in pieces.
            text = json.dumps(answer.get("arguments", {}))
            if answer.get("say"):
                send({"choices": [{"index": 0, "delta": {"content": answer["say"]}, "finish_reason": None}]})
            send({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_%d" % served, "type": "function", "function": {"name": answer["tool"], "arguments": ""}}]}, "finish_reason": None}]})
            for i in range(0, len(text), 9):
                send({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": text[i:i + 9]}}]}, "finish_reason": None}]})
            send({"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]})
            send({"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 10, "total_tokens": 110},
                  "timings": {"cache_n": 60, "prompt_n": 40, "prompt_ms": 20.0, "predicted_n": 10, "predicted_ms": 50.0}})
            send("[DONE]")
            return
        pieces = [answer[i:i + 7] for i in range(0, len(answer), 7)]
        for index, piece in enumerate(pieces):
            send({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
            if MODE == "die-once" and index == 0 and count("die") == 0:
                os._exit(9)
            if MODE == "hang" and index == 0:
                try:
                    while True:
                        time.sleep(0.05)
                        self.wfile.write(b": waiting\n\n")
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    note({"disconnected": True})
                    return
        send({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
        send({"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": len(pieces), "total_tokens": 100 + len(pieces)},
              "timings": {"cache_n": 60, "prompt_n": 40, "prompt_ms": 20.0, "predicted_n": len(pieces), "predicted_ms": 50.0}})
        send("[DONE]")

server = ThreadingHTTPServer((HOST, PORT), Handler)
print("srv  server_on_li: listening on http://%s:%d" % (HOST, PORT), flush=True)
server.serve_forever()
