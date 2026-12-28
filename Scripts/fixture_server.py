#!/usr/bin/env python3
"""Controllable mock llama-swap v286 HTTP + SSE server for integration tests."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import queue
import sys
import threading
import time
from urllib.parse import urlparse


DEFAULT_MODELS = [
    {
        "id": "qwen4-cloudroom",
        "name": "Qwen4 35B-A3B Cloudroom 3-bit",
        "description": "Cloudroom IQ3_S weights; 65536-token text context; Q4_0 KV cache.",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
        "aliases": ["qwen4", "cloudroom"],
        "capabilities": {"function_calling": True},
        "context_length": 65536,
    },
    {
        "id": "qwen4-35b-a3b",
        "name": "Qwen4 35B-A3B Standard",
        "description": "",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
        "aliases": ["qwen4-standard"],
        "capabilities": {"function_calling": True, "vision": True},
        "context_length": 65536,
    },
    {
        "id": "embeddinggemma-2",
        "name": "EmbeddingGemma 2 270M Q8_0",
        "description": "Google EmbeddingGemma 2 Q8_0 local 768d Matryoshka embeddings; 16384-token 8-slot context.",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
        "capabilities": {"embeddings": True},
        "context_length": 2048,
    },
    {
        "id": "nomic-embed-text",
        "name": "Nomic Embed Text v1.5",
        "description": "",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
        "capabilities": {"embeddings": True},
        "context_length": 2048,
    },
    {
        "id": "hidden-model",
        "name": "Hidden Utility",
        "description": "",
        "state": "stopped",
        "unlisted": True,
        "peerID": "",
    },
    {
        "id": "paused-test",
        "name": "Paused Test",
        "description": "",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
    },
    {
        "id": "bad-health-test",
        "name": "Bad Health Test",
        "description": "",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
    },
    {
        "id": "stuck-unload-test",
        "name": "Stuck Unload Test",
        "description": "",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
    },
    {
        "id": "model-paused-test",
        "name": "Model Paused Test",
        "description": "",
        "state": "stopped",
        "unlisted": False,
        "peerID": "",
    },
    {
        "id": "m1-air/lfm3-vl-2b",
        "name": "LFM3-VL 2B",
        "description": "Fast remote vision model on M1 Air",
        "state": "",
        "unlisted": False,
        "peerID": "m1-air",
        "capabilities": {"vision": True},
        "context_length": 16384,
    },
]


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.models = [dict(m) for m in DEFAULT_MODELS]
        self.paused = False
        self.paused_models = {}
        self.sse_blocked = False
        self.inflight = {}
        self.activities = [
            {
                "id": 26,
                "timestamp": "2026-12-26T00:21:25+04:00",
                "model": "qwen4-35b-a3b",
                "resp_status_code": 200,
                "tokens": {
                    "input_tokens": 1200,
                    "output_tokens": 64,
                    "prompt_per_second": 210.5,
                    "tokens_per_second": 18.4,
                },
            }
        ]
        self.perf_enabled = True
        self.load_delay_sec = 0.0
        self.perf_calls = 0
        self.running_calls = 0
        self.sse_connections = 0
        self.active_sse = 0
        self.required_bearer_token = ""
        self.custom_running = None
        self.subscribers = []

    def _frame(self, event_type, obj):
        envelope = {"type": event_type, "data": json.dumps(obj, separators=(",", ":"))}
        return f"event:message\ndata:{json.dumps(envelope, separators=(',', ':'))}\n\n".encode(
            "utf-8"
        )

    def broadcast_locked(self, event_type, obj):
        payload = self._frame(event_type, obj)
        for q in list(self.subscribers):
            q.put(payload)

    def drop_all_sse(self):
        with self.lock:
            for q in list(self.subscribers):
                q.put(None)

    def reset(self):
        with self.lock:
            self.models = [dict(m) for m in DEFAULT_MODELS]
            self.paused = False
            self.inflight = {}
            self.perf_enabled = True
            self.load_delay_sec = 0.0
            self.perf_calls = 0
            self.running_calls = 0
            self.required_bearer_token = ""
            self.custom_running = None
            self.activities = [
                {
                    "id": 26,
                    "timestamp": "2026-12-26T00:21:25+04:00",
                    "model": "qwen4-35b-a3b",
                    "resp_status_code": 200,
                    "tokens": {
                        "input_tokens": 1200,
                        "output_tokens": 64,
                        "prompt_per_second": 210.5,
                        "tokens_per_second": 18.4,
                    },
                }
            ]
            self.broadcast_locked("modelStatus", self.models)
            self.broadcast_locked("pauseChanged", {"paused": False, "models": {}})
            self.broadcast_locked("inflight", {"operation": "snapshot", "requests": []})


STATE = State()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send_json(self, obj, status=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0:
            return {}
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/events":
            with STATE.lock:
                blocked = STATE.sse_blocked
            if blocked:
                self._send_json({"error": "restarting"}, status=503)
                return
            self._serve_sse()
            return

        if path == "/running":
            with STATE.lock:
                STATE.running_calls += 1
                required_token = STATE.required_bearer_token
                custom_running = STATE.custom_running
                models_snapshot = [dict(m) for m in STATE.models]
            if required_token:
                auth_header = self.headers.get("Authorization", "")
                if auth_header != f"Bearer {required_token}":
                    self._send_json(
                        {
                            "src": "llama-swap",
                            "error": {
                                "message": "forbidden: operator not granted",
                                "type": "authentication_error",
                                "code": "forbidden",
                            },
                        },
                        status=403,
                    )
                    return
            if custom_running is not None:
                self._send_json({"running": custom_running})
                return
            running_entries = [
                {
                    "model": m["id"],
                    "state": m["state"],
                    "name": m.get("name", ""),
                    "description": m.get("description", ""),
                }
                for m in models_snapshot
                if not m.get("peerID")
                and m.get("state") in ("ready", "starting", "stopping")
            ]
            self._send_json({"running": running_entries})
            return

        if path == "/api/performance":
            with STATE.lock:
                STATE.perf_calls += 1
                enabled = STATE.perf_enabled
            if not enabled:
                self._send_json({"enabled": False, "devices": [], "series": []})
                return
            self._send_json(
                {
                    "enabled": True,
                    "now": int(time.time() * 1000),
                    "devices": [
                        {
                            "id": "system",
                            "kind": "system",
                            "index": 0,
                            "name": "system",
                        },
                        {"id": "cpu:0", "kind": "cpu", "index": 0, "name": "core 0"},
                        {"id": "cpu:1", "kind": "cpu", "index": 1, "name": "core 1"},
                    ],
                    "series": [
                        {
                            "device": "system",
                            "metric": "mem.used",
                            "unit": "bytes",
                            "t": [1],
                            "v": [19327352832],
                        },
                        {
                            "device": "system",
                            "metric": "mem.total",
                            "unit": "bytes",
                            "t": [1],
                            "v": [25769803776],
                        },
                        {
                            "device": "cpu:0",
                            "metric": "cpu.util",
                            "unit": "percent",
                            "t": [1],
                            "v": [12.0],
                        },
                        {
                            "device": "cpu:1",
                            "metric": "cpu.util",
                            "unit": "percent",
                            "t": [1],
                            "v": [20.0],
                        },
                    ],
                }
            )
            return

        if path == "/api/metrics/activity":
            with STATE.lock:
                data = list(STATE.activities)
            self._send_json(
                {
                    "data": data,
                    "page": 1,
                    "limit": 5,
                    "total": len(data),
                    "total_pages": 1,
                }
            )
            return

        if path.startswith("/upstream/") and path.endswith("/health"):
            model_id = path.split("/")[2]
            with STATE.lock:
                delay = STATE.load_delay_sec
                is_paused = STATE.paused
                is_model_paused = bool(STATE.paused_models.get(model_id))
            if delay > 0:
                time.sleep(delay)
            if is_paused or model_id == "paused-test":
                self._send_json({"message": "all inference is paused"}, status=503)
                return
            if is_model_paused or model_id == "model-paused-test":
                self._send_json({"message": "model inference is paused"}, status=503)
                return
            if model_id == "bad-health-test":
                self._send_json({"status": "loading"}, status=200)
                return
            with STATE.lock:
                target = next((m for m in STATE.models if m["id"] == model_id), None)
                if target is None:
                    self._send_json({"error": "unknown model"}, status=404)
                    return
                target_is_embed = bool(
                    (target.get("capabilities") or {}).get("embeddings")
                )
                for m in STATE.models:
                    if m["id"] == model_id:
                        m["state"] = "ready"
                    elif not target_is_embed and not m.get("peerID"):
                        m_is_embed = bool(
                            (m.get("capabilities") or {}).get("embeddings")
                        )
                        if not m_is_embed:
                            m["state"] = "stopped"
                STATE.broadcast_locked("modelStatus", STATE.models)
            self._send_json({"status": "ok"})
            return

        if path == "/__test/counters":
            with STATE.lock:
                self._send_json(
                    {
                        "perf_calls": STATE.perf_calls,
                        "running_calls": STATE.running_calls,
                        "sse_connections": STATE.sse_connections,
                        "active_sse": STATE.active_sse,
                    }
                )
            return

        self._send_json({"error": "not found"}, status=404)

    def do_POST(self):
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/models/unload":
            with STATE.lock:
                for m in STATE.models:
                    m["state"] = "stopped"
                STATE.broadcast_locked("modelStatus", STATE.models)
            self._send_json({"status": "ok"})
            return

        if path.startswith("/api/models/unload/"):
            model_id = path[len("/api/models/unload/") :]
            if model_id == "stuck-unload-test":
                self._send_json({"error": "busy"}, status=409)
                return
            with STATE.lock:
                for m in STATE.models:
                    if m["id"] == model_id:
                        m["state"] = "stopped"
                STATE.broadcast_locked("modelStatus", STATE.models)
            self._send_json({"status": "ok"})
            return

        if path == "/api/models/pause":
            with STATE.lock:
                STATE.paused = True
                for m in STATE.models:
                    m["state"] = "stopped"
                STATE.broadcast_locked("pauseChanged", {"paused": True, "models": {}})
                STATE.broadcast_locked("modelStatus", STATE.models)
            self._send_json({"status": "ok"})
            return

        if path == "/api/models/resume":
            with STATE.lock:
                STATE.paused = False
                STATE.broadcast_locked("pauseChanged", {"paused": False, "models": {}})
            self._send_json({"status": "ok"})
            return

        if path.startswith("/api/inflight/") and path.endswith("/cancel"):
            req_id = path.split("/")[3]
            with STATE.lock:
                if req_id not in STATE.inflight:
                    self._send_json({"error": "not found"}, status=404)
                    return
                del STATE.inflight[req_id]
                STATE.broadcast_locked(
                    "inflight", {"operation": "remove", "id": req_id}
                )
            self._send_json({"msg": "ok"})
            return

        if path == "/__test/inflight/start":
            body = self._read_json()
            entry = {
                "id": str(body.get("id", "42")),
                "model": body.get("model", "qwen4-35b-a3b"),
                "req_path": body.get("req_path", "/v1/chat/completions"),
                "timestamp": body.get("timestamp", "2026-12-26T00:30:00Z"),
                "elapsed_ms": int(body.get("elapsed_ms", 1200)),
            }
            with STATE.lock:
                STATE.inflight[entry["id"]] = entry
                STATE.broadcast_locked(
                    "inflight", {"operation": "upsert", "request": entry}
                )
            self._send_json(entry)
            return

        if path == "/__test/activity":
            body = self._read_json()
            with STATE.lock:
                if body.get("clear"):
                    STATE.activities = []
                else:
                    row = {
                        "id": int(body.get("id", 99)),
                        "timestamp": "2026-12-26T00:40:00+04:00",
                        "model": body.get("model", "qwen4-cloudroom"),
                        "resp_status_code": 200,
                        "tokens": {
                            "input_tokens": 500,
                            "output_tokens": 50,
                            "prompt_per_second": 240.0,
                            "tokens_per_second": float(
                                body.get("tokens_per_second", 22.5)
                            ),
                        },
                    }
                    STATE.activities.insert(0, row)
                    STATE.broadcast_locked("activity", {"id": row["id"]})
            self._send_json({"ok": True})
            return

        if path == "/__test/perf_disabled":
            body = self._read_json()
            with STATE.lock:
                STATE.perf_enabled = not bool(body.get("disabled", True))
            self._send_json({"enabled": STATE.perf_enabled})
            return

        if path == "/__test/load_delay":
            body = self._read_json()
            with STATE.lock:
                STATE.load_delay_sec = float(body.get("seconds", 0.0))
            self._send_json({"seconds": STATE.load_delay_sec})
            return

        if path == "/__test/drop_sse":
            STATE.drop_all_sse()
            self._send_json({"dropped": True})
            return

        if path == "/__test/sse_block":
            body = self._read_json()
            with STATE.lock:
                STATE.sse_blocked = bool(body.get("blocked", True))
            if STATE.sse_blocked:
                STATE.drop_all_sse()
            self._send_json({"blocked": STATE.sse_blocked})
            return

        if path == "/__test/model_pause":
            body = self._read_json()
            with STATE.lock:
                STATE.paused_models = dict(body.get("models", {}))
                STATE.broadcast_locked(
                    "pauseChanged",
                    {"paused": STATE.paused, "models": STATE.paused_models},
                )
            self._send_json({"models": STATE.paused_models})
            return

        if path == "/__test/require_auth":
            body = self._read_json()
            with STATE.lock:
                STATE.required_bearer_token = str(body.get("token", ""))
            self._send_json({"required": bool(STATE.required_bearer_token)})
            return

        if path == "/__test/set_running":
            body = self._read_json()
            with STATE.lock:
                if body.get("clear"):
                    STATE.custom_running = None
                else:
                    STATE.custom_running = list(body.get("running", []))
            self._send_json({"ok": True})
            return

        if path == "/__test/reset":
            STATE.reset()
            self._send_json({"reset": True})
            return

        self._send_json({"error": "not found"}, status=404)

    def _serve_sse(self):
        q = queue.Queue()
        with STATE.lock:
            STATE.sse_connections += 1
            STATE.active_sse += 1
            STATE.subscribers.append(q)
            initial = [
                STATE._frame("modelStatus", STATE.models),
                STATE._frame(
                    "pauseChanged",
                    {"paused": STATE.paused, "models": STATE.paused_models},
                ),
                STATE._frame(
                    "inflight",
                    {
                        "operation": "snapshot",
                        "requests": list(STATE.inflight.values()),
                    },
                ),
            ]

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        try:
            for chunk in initial:
                self.wfile.write(chunk)
            self.wfile.flush()
            while True:
                try:
                    msg = q.get(timeout=0.5)
                except queue.Empty:
                    continue
                if msg is None:
                    break
                self.wfile.write(msg)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            with STATE.lock:
                STATE.active_sse = max(0, STATE.active_sse - 1)
                if q in STATE.subscribers:
                    STATE.subscribers.remove(q)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.daemon_threads = True
    actual_port = server.server_address[1]
    print(f"READY {actual_port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
