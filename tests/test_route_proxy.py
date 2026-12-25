import http.client
import json
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import route_proxy


class _FakeClock:
    def __init__(self, start: float = 1000.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class _MockUpstream:
    def __init__(self, responder):
        self.calls = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length else b""
                payload = json.loads(raw.decode("utf-8")) if raw else {}
                outer.calls.append({
                    "path": self.path,
                    "auth": self.headers.get("Authorization"),
                    "x_api_key": self.headers.get("x-api-key"),
                    "body": payload,
                })
                status, headers, chunks = responder(self.path, payload, len(outer.calls))
                self.send_response(status)
                for k, v in headers.items():
                    self.send_header(k, v)
                if len(chunks) == 1 and "Transfer-Encoding" not in headers:
                    self.send_header("Content-Length", str(len(chunks[0])))
                    self.end_headers()
                    self.wfile.write(chunks[0])
                else:
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    for chunk in chunks:
                        self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                        self.wfile.write(chunk)
                        self.wfile.write(b"\r\n")
                        self.wfile.flush()
                    self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


class RouteProxyTests(unittest.TestCase):
    def test_persistence_validation_and_dry_run_simulator(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            route = route_proxy.upsert_route(root, {
                "name": "Claude 主备编排",
                "protocol": "anthropic",
                "default_model": "claude-opus-4-6",
                "rules": [
                    {
                        "id": "r-haiku",
                        "label": "轻量模型",
                        "match_pattern": "claude-haiku-*",
                        "nodes": [
                            {"id": "n-fast", "profile_id": "p-cheap", "allowed_models": ["claude-haiku-4-5"]},
                        ],
                    },
                    {
                        "id": "r-default",
                        "label": "主力编程链",
                        "match_pattern": "*",
                        "nodes": [
                            {
                                "id": "n-primary",
                                "profile_id": "p-main",
                                "allowed_models": ["claude-opus-4-6", "claude-sonnet-4-6"],
                                "fallback": {"on_status": [402, 429, 503, 400], "cooldown_402_sec": 1800},
                            },
                            {
                                "id": "n-backup",
                                "profile_id": "p-backup",
                                "allowed_models": [],
                                "model_map": {"claude-opus-4-6": "anthropic/claude-opus-4.6"},
                            },
                        ],
                    },
                ],
            })
            # 400 must be stripped from automatic failover list.
            self.assertNotIn(400, route["rules"][1]["nodes"][0]["fallback"]["on_status"])
            self.assertEqual(len(route_proxy.load_routes(root)), 1)

            # Virtual models aggregate whitelist + aliases.
            vmodels = route_proxy.virtual_models_for_route(route)
            self.assertIn("claude-opus-4-6", vmodels)
            self.assertIn("claude-sonnet-4-6", vmodels)
            self.assertIn("claude-haiku-4-5", vmodels)

            # Dry-run: simulating 402 on primary fails over to backup with alias rewrite.
            sim = route_proxy.simulate_route(
                route,
                "claude-opus-4-6",
                faults={"n-primary": 402},
                profile_names={"p-main": "主力中转", "p-backup": "备用 API"},
            )
            self.assertEqual(sim["matched_rule_id"], "r-default")
            self.assertEqual(sim["final_node_id"], "n-backup")
            self.assertEqual(sim["final_model"], "anthropic/claude-opus-4.6")
            self.assertEqual([s["status"] for s in sim["steps"]], ["tripped", "hit"])
            self.assertEqual(sim["steps"][0]["cooldown_sec"], 1800)

            # Dry-run: 400 stops immediately without failover.
            sim_400 = route_proxy.simulate_route(route, "claude-opus-4-6", faults={"n-primary": 400})
            self.assertIsNone(sim_400["final_node_id"])
            self.assertEqual(sim_400["steps"][0]["status"], "error_stop")

            # Dry-run: haiku matches dedicated fast rule.
            sim_haiku = route_proxy.simulate_route(route, "claude-haiku-4-5")
            self.assertEqual(sim_haiku["matched_rule_id"], "r-haiku")
            self.assertEqual(sim_haiku["final_node_id"], "n-fast")

            self.assertTrue(route_proxy.delete_route(root, route["id"]))
            self.assertEqual(route_proxy.load_routes(root), [])

    def test_live_failover_alias_rewrite_cooldown_400_passthru_and_hot_pin(self):
        # Upstream 1: returns 402 on first call, 400 on call 2, 200 after.
        def u1_resp(_path, body, call_n):
            if call_n == 1:
                return 402, {"Content-Type": "application/json"}, [b'{"error":"quota exceeded"}']
            if body.get("trigger_400"):
                return 400, {"Content-Type": "application/json"}, [b'{"error":"context too long"}']
            return 200, {"Content-Type": "text/event-stream"}, [b"data: from-u1\n\n", b"data: [DONE]\n\n"]

        def u2_resp(_path, body, _call_n):
            chunk = json.dumps({"upstream": "u2", "model": body.get("model")}).encode("utf-8")
            return 200, {"Content-Type": "text/event-stream"}, [b"data: " + chunk + b"\n\n"]

        u1 = _MockUpstream(u1_resp)
        u2 = _MockUpstream(u2_resp)
        clock = _FakeClock()
        route = route_proxy.normalize_route({
            "id": "route-test1",
            "name": "主备自动回退",
            "protocol": "anthropic",
            "rules": [{
                "id": "r1",
                "label": "默认",
                "match_pattern": "*",
                "nodes": [
                    {
                        "id": "n1",
                        "profile_id": "p1",
                        "allowed_models": ["claude-opus-4-6"],
                        "fallback": {"on_status": [402, 429, 503], "cooldown_402_sec": 600},
                    },
                    {
                        "id": "n2",
                        "profile_id": "p2",
                        "allowed_models": [],
                        "model_map": {"claude-opus-4-6": "anthropic/claude-opus-4.6"},
                    },
                ],
            }],
        })
        profiles = {
            "p1": {"name": "主力中转", "gateway": u1.url, "key": "secret-key-u1"},
            "p2": {"name": "备用 API", "gateway": u2.url, "key": "secret-key-u2"},
        }
        coord = route_proxy.RouteCoordinator(lambda: [route], profiles.get, clock=clock)
        proxy = route_proxy.RouteProxyServer(coord).start()
        try:
            def post(path, body, token=proxy.client_token):
                conn = http.client.HTTPConnection("127.0.0.1", proxy.port, timeout=5)
                conn.request("POST", path, body=json.dumps(body).encode("utf-8"), headers={
                    "Content-Type": "application/json",
                    "x-api-key": token,
                })
                resp = conn.getresponse()
                data = resp.read()
                conn.close()
                return resp.status, data

            # 1) Rejects bad client token
            st, _ = post("/r/route-test1/v1/messages", {"model": "claude-opus-4-6"}, token="wrong")
            self.assertEqual(st, 401)

            # 2) First request hits u1 (402) -> automatically fails over to u2 with rewritten model + real u2 key
            st, data = post("/r/route-test1/v1/messages", {"model": "claude-opus-4-6"})
            self.assertEqual(st, 200)
            self.assertIn(b"anthropic/claude-opus-4.6", data)
            self.assertEqual(len(u1.calls), 1)
            self.assertEqual(len(u2.calls), 1)
            self.assertEqual(u1.calls[0]["x_api_key"], "secret-key-u1")
            self.assertEqual(u2.calls[0]["x_api_key"], "secret-key-u2")
            self.assertEqual(u2.calls[0]["body"]["model"], "anthropic/claude-opus-4.6")

            # 3) Second request skips u1 while cooling down (no wasted roundtrip to u1!)
            st, _ = post("/r/route-test1/v1/messages", {"model": "claude-opus-4-6"})
            self.assertEqual(st, 200)
            self.assertEqual(len(u1.calls), 1)
            self.assertEqual(len(u2.calls), 2)

            # 4) Hot-pin u1 via control endpoint (clears its cooldown and routes immediately without restart)
            ctrl = http.client.HTTPConnection("127.0.0.1", proxy.port, timeout=5)
            ctrl.request("POST", "/_workbench/pin",
                         body=json.dumps({"route_id": "route-test1", "node_id": "n1"}).encode("utf-8"),
                         headers={"Content-Type": "application/json", "X-Workbench-Control": proxy.control_token})
            self.assertEqual(ctrl.getresponse().status, 200)
            ctrl.close()

            # 5) 400 Bad Request from u1 must NOT fail over to u2!
            st, data = post("/r/route-test1/v1/messages", {"model": "claude-opus-4-6", "trigger_400": True})
            self.assertEqual(st, 400)
            self.assertIn(b"context too long", data)
            self.assertEqual(len(u1.calls), 2)
            self.assertEqual(len(u2.calls), 2)

            # 6) Next healthy call goes straight to pinned u1 and streams SSE chunks
            st, data = post("/r/route-test1/v1/messages", {"model": "claude-opus-4-6"})
            self.assertEqual(st, 200)
            self.assertIn(b"from-u1", data)
            self.assertEqual(len(u1.calls), 3)

            # 7) Status snapshot exposes active upstream + failovers without leaking any API keys
            snap = coord.status_snapshot("route-test1")
            self.assertEqual(snap["active"]["route-test1"]["profile_name"], "主力中转")
            self.assertNotIn("secret-key", json.dumps(snap))
        finally:
            proxy.stop()
            u1.close()
            u2.close()


if __name__ == "__main__":
    unittest.main()
