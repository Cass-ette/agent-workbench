#!/usr/bin/env python3
"""Local loopback API route orchestrator & failover proxy for Agent Workbench.

Stores secret-free routing pipelines in `routes.json` (referencing profile IDs only).
When active, serves strictly on 127.0.0.1:<ephemeral-port> with random per-session
tokens, injects real upstream API keys solely in memory, supports model whitelists,
alias rewrites, sticky priority, pre-first-byte failover with graded cooldowns,
and zero-restart manual upstream pinning. Never logs prompt or response bodies.
"""

from __future__ import annotations

import fnmatch
import hmac
import http.client
import json
import os
import secrets
import socket
import ssl
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable


ROUTES_VERSION = 1
PROTOCOLS = ("anthropic", "openai_responses", "openai_chat")
DEFAULT_FALLBACK_STATUSES = [401, 402, 403, 429, 500, 502, 503, 504, 529]
HOP_BY_HOP = frozenset({
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "host", "content-length",
})
CLIENT_AUTH_HEADERS = frozenset({"authorization", "x-api-key", "api-key"})


def default_fallback() -> dict[str, Any]:
    return {
        "on_status": list(DEFAULT_FALLBACK_STATUSES),
        "on_timeout": True,
        "on_network": True,
        "cooldown_402_sec": 1800,
        "cooldown_429_sec": 60,
        "cooldown_5xx_sec": 30,
    }


def _clean_text(value: Any, max_len: int = 200) -> str:
    if not isinstance(value, str):
        return ""
    cleaned = value.strip()
    if len(cleaned) > max_len or any(c in cleaned for c in "\0\r\n"):
        return ""
    return cleaned


def _clamp_int(value: Any, default: int, low: int, high: int) -> int:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return default
    return max(low, min(high, parsed))


def normalize_fallback(raw: Any) -> dict[str, Any]:
    base = default_fallback()
    if not isinstance(raw, dict):
        return base
    statuses = raw.get("on_status")
    if isinstance(statuses, list):
        clean_codes = []
        for code in statuses:
            try:
                num = int(code)
            except (TypeError, ValueError):
                continue
            # Never allow 400/422 client validation errors in automatic failover.
            if num in (401, 402, 403, 408, 429, 500, 502, 503, 504, 529) and num not in clean_codes:
                clean_codes.append(num)
        base["on_status"] = clean_codes
    if isinstance(raw.get("on_timeout"), bool):
        base["on_timeout"] = raw["on_timeout"]
    if isinstance(raw.get("on_network"), bool):
        base["on_network"] = raw["on_network"]
    base["cooldown_402_sec"] = _clamp_int(raw.get("cooldown_402_sec"), 1800, 0, 86400)
    base["cooldown_429_sec"] = _clamp_int(raw.get("cooldown_429_sec"), 60, 0, 86400)
    base["cooldown_5xx_sec"] = _clamp_int(raw.get("cooldown_5xx_sec"), 30, 0, 86400)
    return base


def normalize_node(raw: Any, index: int = 0) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    profile_id = _clean_text(raw.get("profile_id"), 120)
    if not profile_id or profile_id.startswith("route-"):
        return None
    node_id = _clean_text(raw.get("id"), 80) or f"node-{uuid.uuid4().hex[:8]}"
    allowed: list[str] = []
    if isinstance(raw.get("allowed_models"), list):
        for item in raw["allowed_models"]:
            model = _clean_text(item, 200)
            if model and model not in allowed:
                allowed.append(model)
    model_map: dict[str, str] = {}
    if isinstance(raw.get("model_map"), dict):
        for src, dst in raw["model_map"].items():
            k = _clean_text(src, 200)
            v = _clean_text(dst, 200)
            if k and v:
                model_map[k] = v
    guardrail = raw.get("guardrail") if raw.get("guardrail") in ("none", "confirm") else "none"
    return {
        "id": node_id,
        "profile_id": profile_id,
        "allowed_models": allowed,
        "model_map": model_map,
        "timeout_sec": _clamp_int(raw.get("timeout_sec"), 20, 3, 300),
        "enabled": raw.get("enabled") is not False,
        "guardrail": guardrail,
        "fallback": normalize_fallback(raw.get("fallback")),
    }


def normalize_rule(raw: Any, index: int = 0) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    rule_id = _clean_text(raw.get("id"), 80) or f"rule-{uuid.uuid4().hex[:8]}"
    label = _clean_text(raw.get("label"), 80) or (f"规则 {index + 1}" if index > 0 else "默认主链路")
    pattern = _clean_text(raw.get("match_pattern"), 160) or "*"
    nodes = []
    if isinstance(raw.get("nodes"), list):
        for idx, item in enumerate(raw["nodes"]):
            node = normalize_node(item, idx)
            if node is not None:
                nodes.append(node)
    return {
        "id": rule_id,
        "label": label,
        "match_pattern": pattern,
        "nodes": nodes,
    }


def normalize_route(raw: Any) -> dict[str, Any]:
    if not isinstance(raw, dict):
        raise ValueError("路由配置格式无效。")
    name = _clean_text(raw.get("name"), 80)
    if not name:
        raise ValueError("请填写路由方案名称。")
    protocol = raw.get("protocol")
    if protocol not in PROTOCOLS:
        raise ValueError("不支持的路由协议。")
    route_id = _clean_text(raw.get("id"), 80)
    if route_id:
        if not route_id.startswith("route-") or not all(c.isalnum() or c in "-_" for c in route_id):
            raise ValueError("路由标识无效。")
    else:
        route_id = f"route-{uuid.uuid4().hex[:10]}"
    rules: list[dict[str, Any]] = []
    if isinstance(raw.get("rules"), list):
        for idx, item in enumerate(raw["rules"]):
            rule = normalize_rule(item, idx)
            if rule is not None:
                rules.append(rule)
    if not rules or not any(rule["nodes"] for rule in rules):
        raise ValueError("请至少在路由画布中拼入一个上游 API 节点。")
    recover_mode = raw.get("recover_mode") if raw.get("recover_mode") in ("cooldown", "manual") else "cooldown"
    default_model = _clean_text(raw.get("default_model"), 200)
    return {
        "id": route_id,
        "name": name,
        "protocol": protocol,
        "sticky": raw.get("sticky") is not False,
        "recover_mode": recover_mode,
        "default_model": default_model,
        "rules": rules,
    }


def _private_write_json(path: Path, payload: Any) -> None:
    if path.is_symlink() or (path.parent.exists() and path.parent.is_symlink()):
        raise RuntimeError("路由配置文件路径含符号链接，已停止。")
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = path.with_suffix(path.suffix + f".{os.getpid()}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
    except Exception:
        tmp.unlink(missing_ok=True)
        raise
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def routes_file(root: Path) -> Path:
    return root / "routes.json"


def runtime_file(root: Path) -> Path:
    return root / "route-proxy-runtime.json"


def load_routes(root: Path) -> list[dict[str, Any]]:
    path = routes_file(root)
    if path.is_symlink() or not path.is_file():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    items = data.get("routes") if isinstance(data, dict) else None
    if not isinstance(items, list):
        return []
    out: list[dict[str, Any]] = []
    for item in items:
        try:
            out.append(normalize_route(item))
        except ValueError:
            continue
    return out


def save_routes(root: Path, routes: list[dict[str, Any]]) -> None:
    _private_write_json(routes_file(root), {"version": ROUTES_VERSION, "routes": routes})


def upsert_route(root: Path, raw: dict[str, Any]) -> dict[str, Any]:
    route = normalize_route(raw)
    routes = load_routes(root)
    replaced = False
    for idx, existing in enumerate(routes):
        if existing["id"] == route["id"]:
            routes[idx] = route
            replaced = True
            break
    if not replaced:
        routes.append(route)
    save_routes(root, routes)
    return route


def delete_route(root: Path, route_id: str) -> bool:
    routes = load_routes(root)
    kept = [r for r in routes if r["id"] != route_id]
    if len(kept) == len(routes):
        return False
    save_routes(root, kept)
    return True


def read_live_runtime(root: Path) -> dict[str, Any] | None:
    path = runtime_file(root)
    if path.is_symlink() or not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    pid = data.get("pid")
    port = data.get("port")
    token = data.get("client_token")
    if not isinstance(pid, int) or pid <= 0 or not isinstance(port, int) or port <= 0 or not isinstance(token, str) or not token:
        return None
    try:
        os.kill(pid, 0)
    except OSError:
        return None
    return data


def model_matches_pattern(model: str, pattern: str) -> bool:
    pat = (pattern or "*").strip()
    if not pat or pat == "*":
        return True
    if not model:
        return False
    parts = [p.strip() for p in pat.split(",") if p.strip()]
    return any(fnmatch.fnmatchcase(model.lower(), part.lower()) for part in parts)


def node_supports_model(node: dict[str, Any], requested_model: str) -> bool:
    if not node.get("enabled", True):
        return False
    allowed = node.get("allowed_models") or []
    model_map = node.get("model_map") or {}
    if not allowed:
        return True
    if not requested_model:
        return True
    if requested_model in model_map:
        return True
    return any(model_matches_pattern(requested_model, pat) for pat in allowed)


def resolve_upstream_model(node: dict[str, Any], requested_model: str) -> str:
    model_map = node.get("model_map") or {}
    if requested_model and requested_model in model_map:
        return model_map[requested_model]
    if "*" in model_map:
        return model_map["*"]
    return requested_model


def select_rule(route: dict[str, Any], requested_model: str) -> dict[str, Any] | None:
    rules = route.get("rules") or []
    wildcard_fallback = None
    for rule in rules:
        pat = (rule.get("match_pattern") or "*").strip()
        if pat == "*":
            if wildcard_fallback is None:
                wildcard_fallback = rule
            continue
        if model_matches_pattern(requested_model, pat):
            return rule
    return wildcard_fallback or (rules[0] if rules else None)


def virtual_models_for_route(route: dict[str, Any], profile_models: dict[str, list[str]] | None = None) -> list[str]:
    profile_models = profile_models or {}
    models: list[str] = []
    seen: set[str] = set()

    def add(name: str) -> None:
        clean = _clean_text(name, 200)
        if clean and "*" not in clean and clean not in seen:
            seen.add(clean)
            models.append(clean)

    if route.get("default_model"):
        add(route["default_model"])
    for rule in route.get("rules") or []:
        for node in rule.get("nodes") or []:
            if not node.get("enabled", True):
                continue
            for alias in (node.get("model_map") or {}).keys():
                add(alias)
            allowed = node.get("allowed_models") or []
            if allowed:
                for item in allowed:
                    add(item)
            else:
                for item in profile_models.get(node["profile_id"], []):
                    add(item)
    return models


def cooldown_for_failure(fallback: dict[str, Any], status: int | None, retry_after: float | None = None) -> int:
    if status in (401, 402, 403):
        return int(fallback.get("cooldown_402_sec", 1800))
    if status == 429:
        if retry_after is not None and retry_after > 0:
            return int(min(3600, max(5, retry_after)))
        return int(fallback.get("cooldown_429_sec", 60))
    return int(fallback.get("cooldown_5xx_sec", 30))


def should_failover(fallback: dict[str, Any], *, status: int | None = None,
                    is_timeout: bool = False, is_network: bool = False) -> bool:
    if is_timeout:
        return bool(fallback.get("on_timeout", True))
    if is_network:
        return bool(fallback.get("on_network", True))
    if status is None or status in (400, 422):
        return False
    return status in set(fallback.get("on_status") or [])


def simulate_route(
    route: dict[str, Any],
    requested_model: str,
    faults: dict[str, int | str] | None = None,
    profile_names: dict[str, str] | None = None,
    pinned_node_id: str | None = None,
) -> dict[str, Any]:
    """Deterministic dry-run simulator used by the visual block composer."""
    faults = faults or {}
    profile_names = profile_names or {}
    rule = select_rule(route, requested_model)
    if rule is None:
        return {"matched_rule_id": None, "steps": [], "final_node_id": None, "final_model": "", "summary": "没有匹配的路由规则"}
    nodes = list(rule.get("nodes") or [])
    if pinned_node_id:
        nodes.sort(key=lambda n: 0 if n["id"] == pinned_node_id else 1)

    steps: list[dict[str, Any]] = []
    final_node_id: str | None = None
    final_model = ""
    for node in nodes:
        nid = node["id"]
        pname = profile_names.get(node["profile_id"], node["profile_id"])
        if final_node_id is not None:
            steps.append({
                "node_id": nid, "profile_name": pname, "status": "standby",
                "reason": "未触发（前置节点已命中）", "cooldown_sec": 0, "mapped_model": "",
            })
            continue
        if not node.get("enabled", True):
            steps.append({
                "node_id": nid, "profile_name": pname, "status": "disabled",
                "reason": "节点已停用", "cooldown_sec": 0, "mapped_model": "",
            })
            continue
        if not node_supports_model(node, requested_model):
            steps.append({
                "node_id": nid, "profile_name": pname, "status": "skipped_model",
                "reason": "不在该 API 模型白名单内", "cooldown_sec": 0, "mapped_model": "",
            })
            continue
        mapped = resolve_upstream_model(node, requested_model)
        fault = faults.get(nid)
        fb = normalize_fallback(node.get("fallback"))
        if fault is None or fault == "":
            final_node_id = nid
            final_model = mapped
            steps.append({
                "node_id": nid, "profile_name": pname, "status": "hit",
                "reason": "命中" + (f"（映射为 {mapped}）" if mapped and mapped != requested_model else ""),
                "cooldown_sec": 0, "mapped_model": mapped,
            })
            continue
        is_timeout = fault == "timeout"
        is_network = fault == "network"
        code = int(fault) if isinstance(fault, int) or (isinstance(fault, str) and fault.isdigit()) else None
        if should_failover(fb, status=code, is_timeout=is_timeout, is_network=is_network):
            cd = cooldown_for_failure(fb, code)
            reason = "首字节超时" if is_timeout else ("网络不可达" if is_network else f"HTTP {code}")
            steps.append({
                "node_id": nid, "profile_name": pname, "status": "tripped",
                "reason": f"{reason} · 冷却 {cd}s → 回退", "cooldown_sec": cd, "mapped_model": mapped,
            })
            continue
        reason = f"HTTP {code}（客户端错误，直接返回不回退）" if code else "错误直接返回"
        steps.append({
            "node_id": nid, "profile_name": pname, "status": "error_stop",
            "reason": reason, "cooldown_sec": 0, "mapped_model": mapped,
        })
        break

    if final_node_id:
        hit_step = next(s for s in steps if s["node_id"] == final_node_id)
        tripped = [s for s in steps if s["status"] == "tripped"]
        if tripped:
            chain = " → ".join(f"{s['profile_name']}({s['reason'].split(' ')[0]})" for s in tripped)
            summary = f"{requested_model or '默认模型'}：{chain} ↪ 命中 {hit_step['profile_name']}" + (
                f" ({final_model})" if final_model and final_model != requested_model else ""
            )
        else:
            summary = f"{requested_model or '默认模型'}：直连命中 {hit_step['profile_name']}" + (
                f" ({final_model})" if final_model and final_model != requested_model else ""
            )
    else:
        summary = f"{requested_model or '默认模型'}：所有候选节点均不可用或终止"
    return {
        "matched_rule_id": rule["id"],
        "steps": steps,
        "final_node_id": final_node_id,
        "final_model": final_model,
        "summary": summary,
    }


def _upstream_base(gateway: str, protocol: str) -> str:
    clean = gateway.rstrip("/")
    if protocol == "anthropic":
        if clean.endswith("/v1"):
            return clean[:-3]
        return clean
    if clean.endswith("/v1") or clean.endswith("/openai"):
        return clean
    return clean + "/v1"


def _join_upstream_url(base: str, subpath: str, query: str) -> urllib.parse.SplitResult:
    base_parsed = urllib.parse.urlsplit(base)
    base_path = base_parsed.path.rstrip("/")
    rel = "/" + subpath.lstrip("/")
    if base_path.endswith("/v1") and rel.startswith("/v1/"):
        rel = rel[3:]
    elif base_path.endswith("/v1") and rel == "/v1":
        rel = ""
    full_path = (base_path + rel) or "/"
    return urllib.parse.SplitResult(base_parsed.scheme, base_parsed.netloc, full_path, query, "")


def _parse_retry_after(header_value: str | None) -> float | None:
    if not header_value:
        return None
    try:
        return float(header_value.strip())
    except ValueError:
        return None


class RouteCoordinator:
    """In-memory cooldown, manual pin, and live telemetry tracker for RouteProxyServer."""

    def __init__(
        self,
        load_routes_fn: Callable[[], list[dict[str, Any]]],
        resolve_profile_fn: Callable[[str], dict[str, str] | None],
        *,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._load_routes = load_routes_fn
        self._resolve_profile = resolve_profile_fn
        self._clock = clock
        self._lock = threading.RLock()
        self._routes: dict[str, dict[str, Any]] = {}
        self._cooldowns: dict[tuple[str, str], dict[str, Any]] = {}
        self._pins: dict[str, str] = {}  # route_id -> node_id
        self._active: dict[str, dict[str, Any]] = {}  # route_id -> latest hit/failover status
        self._events: list[dict[str, Any]] = []
        self.reload()

    def reload(self) -> list[dict[str, Any]]:
        routes = self._load_routes()
        with self._lock:
            self._routes = {r["id"]: r for r in routes}
        return routes

    def get_route(self, route_id: str) -> dict[str, Any] | None:
        with self._lock:
            route = self._routes.get(route_id)
        if route is None:
            self.reload()
            with self._lock:
                route = self._routes.get(route_id)
        return route

    def resolve_profile(self, profile_id: str) -> dict[str, str] | None:
        return self._resolve_profile(profile_id)

    def pin_node(self, route_id: str, node_id: str | None) -> dict[str, Any]:
        with self._lock:
            if node_id:
                self._pins[route_id] = node_id
                self._cooldowns.pop((route_id, node_id), None)
            else:
                self._pins.pop(route_id, None)
        return self.status_snapshot(route_id)

    def reset_cooldowns(self, route_id: str | None = None) -> dict[str, Any]:
        with self._lock:
            if route_id:
                self._cooldowns = {k: v for k, v in self._cooldowns.items() if k[0] != route_id}
            else:
                self._cooldowns.clear()
        return self.status_snapshot(route_id)

    def record_cooldown(self, route_id: str, node_id: str, seconds: int, reason: str) -> None:
        if seconds <= 0:
            return
        now = self._clock()
        with self._lock:
            self._cooldowns[(route_id, node_id)] = {
                "until": now + seconds,
                "reason": reason,
            }

    def ordered_candidates(self, route: dict[str, Any], rule: dict[str, Any], requested_model: str) -> list[dict[str, Any]]:
        eligible = [n for n in (rule.get("nodes") or []) if node_supports_model(n, requested_model)]
        if not eligible:
            return []
        now = self._clock()
        with self._lock:
            pinned = self._pins.get(route["id"])
            # Expire elapsed cooldowns cleanly.
            expired = [k for k, v in self._cooldowns.items() if v["until"] <= now]
            for k in expired:
                self._cooldowns.pop(k, None)
            healthy: list[dict[str, Any]] = []
            cooling: list[tuple[float, dict[str, Any]]] = []
            for node in eligible:
                if pinned and node["id"] == pinned:
                    healthy.insert(0, node)
                    continue
                cd = self._cooldowns.get((route["id"], node["id"]))
                if cd is not None and cd["until"] > now:
                    cooling.append((cd["until"], node))
                else:
                    healthy.append(node)
        if healthy:
            return healthy
        # If every candidate is cooling down, try the one expiring soonest rather than deadlocking.
        cooling.sort(key=lambda item: item[0])
        return [item[1] for item in cooling]

    def record_outcome(
        self,
        route_id: str,
        *,
        node_id: str,
        profile_id: str,
        profile_name: str,
        requested_model: str,
        upstream_model: str,
        status: int,
        ttfb_ms: int,
        failovers: list[dict[str, Any]],
    ) -> None:
        event = {
            "timestamp": int(time.time()),
            "route_id": route_id,
            "node_id": node_id,
            "profile_id": profile_id,
            "profile_name": profile_name,
            "requested_model": requested_model,
            "upstream_model": upstream_model,
            "status": status,
            "ttfb_ms": ttfb_ms,
            "failovers": failovers,
        }
        with self._lock:
            self._active[route_id] = event
            self._events.append(event)
            if len(self._events) > 50:
                self._events = self._events[-50:]

    def status_snapshot(self, route_id: str | None = None) -> dict[str, Any]:
        now = self._clock()
        with self._lock:
            cooldowns: dict[str, dict[str, Any]] = {}
            for (rid, nid), info in list(self._cooldowns.items()):
                remaining = int(round(info["until"] - now))
                if remaining <= 0:
                    self._cooldowns.pop((rid, nid), None)
                    continue
                if route_id is None or rid == route_id:
                    cooldowns.setdefault(rid, {})[nid] = {
                        "remaining_sec": remaining,
                        "reason": info["reason"],
                    }
            pins = {k: v for k, v in self._pins.items() if route_id is None or k == route_id}
            active = {k: v for k, v in self._active.items() if route_id is None or k == route_id}
            events = [e for e in self._events if route_id is None or e["route_id"] == route_id][-20:]
        return {
            "active": active,
            "pins": pins,
            "cooldowns": cooldowns,
            "events": events,
        }


class _RouteRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:
        # Never log request lines or headers to stderr.
        return

    @property
    def proxy(self) -> "RouteProxyServer":
        return self.server.proxy  # type: ignore[attr-defined]

    def _read_body(self) -> bytes:
        transfer = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in transfer:
            chunks: list[bytes] = []
            while True:
                line = self.rfile.readline(65536)
                if not line:
                    break
                size_str = line.split(b";", 1)[0].strip()
                if not size_str:
                    break
                size = int(size_str, 16)
                if size == 0:
                    # Drain trailing CRLF / trailer headers.
                    while True:
                        trailer = self.rfile.readline(65536)
                        if trailer in (b"", b"\r\n", b"\n"):
                            break
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.read(2)  # CRLF
            return b"".join(chunks)
        length = int(self.headers.get("Content-Length") or "0")
        return self.rfile.read(length) if length > 0 else b""

    def _send_json(self, status: int, payload: Any) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()

    def _check_control_auth(self) -> bool:
        got = self.headers.get("X-Workbench-Control") or ""
        return bool(got) and hmac.compare_digest(got, self.proxy.control_token)

    def _check_client_auth(self) -> bool:
        auth = self.headers.get("Authorization") or ""
        bearer = auth[7:].strip() if auth.lower().startswith("bearer ") else ""
        x_key = (self.headers.get("x-api-key") or self.headers.get("api-key") or "").strip()
        expected = self.proxy.client_token
        return (bool(bearer) and hmac.compare_digest(bearer, expected)) or (
            bool(x_key) and hmac.compare_digest(x_key, expected)
        )

    def do_GET(self) -> None:
        self._dispatch("GET")

    def do_POST(self) -> None:
        self._dispatch("POST")

    def do_DELETE(self) -> None:
        self._dispatch("DELETE")

    def _dispatch(self, method: str) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        if path.startswith("/_workbench/"):
            self._handle_control(method, path, parsed.query)
            return
        if not self._check_client_auth():
            self._send_json(401, {"error": {"message": "Unauthorized local workbench route token"}})
            return
        if not path.startswith("/r/"):
            self._send_json(404, {"error": {"message": "Route path not found"}})
            return
        rest = path[3:]
        if "/" in rest:
            route_id, subpath = rest.split("/", 1)
        else:
            route_id, subpath = rest, ""
        route = self.proxy.coordinator.get_route(route_id)
        if route is None:
            self._send_json(404, {"error": {"message": f"Unknown route: {route_id}"}})
            return
        body = self._read_body()
        self._forward_with_failover(method, route, subpath, parsed.query, body)

    def _handle_control(self, method: str, path: str, query: str) -> None:
        if not self._check_control_auth():
            self._send_json(401, {"error": "unauthorized"})
            return
        qs = urllib.parse.parse_qs(query)
        route_id = qs.get("route_id", [None])[0]
        if method == "GET" and path == "/_workbench/status":
            self._send_json(200, self.proxy.coordinator.status_snapshot(route_id))
            return
        body = self._read_body()
        payload = json.loads(body.decode("utf-8")) if body else {}
        if method == "POST" and path == "/_workbench/reload":
            routes = self.proxy.coordinator.reload()
            self._send_json(200, {"count": len(routes)})
            return
        if method == "POST" and path == "/_workbench/pin":
            rid = payload.get("route_id")
            nid = payload.get("node_id") or None
            if not isinstance(rid, str) or not rid:
                self._send_json(400, {"error": "missing route_id"})
                return
            self._send_json(200, self.proxy.coordinator.pin_node(rid, nid))
            return
        if method == "POST" and path == "/_workbench/reset-cooldowns":
            rid = payload.get("route_id") if isinstance(payload, dict) else None
            self._send_json(200, self.proxy.coordinator.reset_cooldowns(rid))
            return
        self._send_json(404, {"error": "unknown control endpoint"})

    def _forward_with_failover(
        self,
        method: str,
        route: dict[str, Any],
        subpath: str,
        query: str,
        body: bytes,
    ) -> None:
        json_body: dict[str, Any] | None = None
        requested_model = ""
        if body and "json" in (self.headers.get("Content-Type") or "").lower():
            try:
                parsed = json.loads(body.decode("utf-8"))
                if isinstance(parsed, dict):
                    json_body = parsed
                    if isinstance(parsed.get("model"), str):
                        requested_model = parsed["model"]
            except (UnicodeDecodeError, ValueError):
                json_body = None

        rule = select_rule(route, requested_model)
        if rule is None:
            self._send_json(503, {"error": {"message": "路由方案没有可用规则"}})
            return
        candidates = self.proxy.coordinator.ordered_candidates(route, rule, requested_model)
        if not candidates:
            self._send_json(503, {"error": {"message": f"没有支持模型 {requested_model or '*'} 的已启用上游节点"}})
            return

        failovers: list[dict[str, Any]] = []
        last_error_status = 503
        last_error_body: bytes | None = None
        last_error_ct = "application/json"

        for idx, node in enumerate(candidates):
            profile = self.proxy.coordinator.resolve_profile(node["profile_id"])
            if not profile or not profile.get("gateway") or not profile.get("key"):
                failovers.append({
                    "node_id": node["id"],
                    "profile_name": node["profile_id"],
                    "reason": "missing_profile_or_key",
                })
                continue

            profile_name = profile.get("name") or node["profile_id"]
            upstream_model = resolve_upstream_model(node, requested_model)
            outbound_body = body
            if json_body is not None and upstream_model and upstream_model != requested_model:
                patched = dict(json_body)
                patched["model"] = upstream_model
                outbound_body = json.dumps(patched, ensure_ascii=False).encode("utf-8")

            base = _upstream_base(profile["gateway"], route["protocol"])
            target = _join_upstream_url(base, subpath, query)
            headers: dict[str, str] = {}
            for k, v in self.headers.items():
                lk = k.lower()
                if lk in HOP_BY_HOP or lk in CLIENT_AUTH_HEADERS:
                    continue
                headers[k] = v
            headers["Host"] = target.netloc
            if route["protocol"] == "anthropic":
                headers["x-api-key"] = profile["key"]
                headers["Authorization"] = f"Bearer {profile['key']}"
            else:
                headers["Authorization"] = f"Bearer {profile['key']}"
            if outbound_body:
                headers["Content-Length"] = str(len(outbound_body))

            fb = normalize_fallback(node.get("fallback"))
            timeout_sec = float(node.get("timeout_sec", 20))
            started = time.monotonic()
            conn: http.client.HTTPConnection | None = None
            try:
                if target.scheme == "https":
                    ctx = ssl.create_default_context()
                    conn = http.client.HTTPSConnection(target.hostname, target.port or 443, timeout=timeout_sec, context=ctx)
                else:
                    conn = http.client.HTTPConnection(target.hostname, target.port or 80, timeout=timeout_sec)
                req_target = target.path + (f"?{target.query}" if target.query else "")
                conn.request(method, req_target, body=outbound_body if outbound_body else None, headers=headers)
                resp = conn.getresponse()
                ttfb_ms = int((time.monotonic() - started) * 1000)
                status = resp.status

                # Pre-first-byte decision: fail over ONLY before committing any bytes to CLI.
                if status >= 400 and should_failover(fb, status=status) and idx < len(candidates) - 1:
                    retry_after = _parse_retry_after(resp.getheader("Retry-After"))
                    cd = cooldown_for_failure(fb, status, retry_after=retry_after)
                    self.proxy.coordinator.record_cooldown(route["id"], node["id"], cd, f"HTTP {status}")
                    last_error_status = status
                    last_error_ct = resp.getheader("Content-Type") or "application/json"
                    try:
                        last_error_body = resp.read(65536)
                    except Exception:
                        last_error_body = None
                    conn.close()
                    failovers.append({
                        "node_id": node["id"],
                        "profile_name": profile_name,
                        "status": status,
                        "reason": f"HTTP {status}",
                        "cooldown_sec": cd,
                    })
                    continue

                if status >= 400 and should_failover(fb, status=status):
                    # Last candidate also failed with retryable error: still record cooldown.
                    retry_after = _parse_retry_after(resp.getheader("Retry-After"))
                    cd = cooldown_for_failure(fb, status, retry_after=retry_after)
                    self.proxy.coordinator.record_cooldown(route["id"], node["id"], cd, f"HTTP {status}")

                # Commit response headers and stream body directly to CLI.
                self.proxy.coordinator.record_outcome(
                    route["id"],
                    node_id=node["id"],
                    profile_id=node["profile_id"],
                    profile_name=profile_name,
                    requested_model=requested_model,
                    upstream_model=upstream_model,
                    status=status,
                    ttfb_ms=ttfb_ms,
                    failovers=failovers,
                )
                self._stream_upstream_response(resp, conn)
                return
            except (TimeoutError, socket.timeout):
                if conn is not None:
                    try:
                        conn.close()
                    except Exception:
                        pass
                cd = cooldown_for_failure(fb, None)
                if should_failover(fb, is_timeout=True):
                    self.proxy.coordinator.record_cooldown(route["id"], node["id"], cd, "timeout")
                    failovers.append({
                        "node_id": node["id"],
                        "profile_name": profile_name,
                        "reason": "timeout",
                        "cooldown_sec": cd,
                    })
                    if idx < len(candidates) - 1:
                        continue
                self._send_json(504, {"error": {"message": f"上游 {profile_name} 首字节超时"}})
                return
            except OSError:
                if conn is not None:
                    try:
                        conn.close()
                    except Exception:
                        pass
                cd = cooldown_for_failure(fb, None)
                if should_failover(fb, is_network=True):
                    self.proxy.coordinator.record_cooldown(route["id"], node["id"], cd, "network")
                    failovers.append({
                        "node_id": node["id"],
                        "profile_name": profile_name,
                        "reason": "network",
                        "cooldown_sec": cd,
                    })
                    if idx < len(candidates) - 1:
                        continue
                self._send_json(502, {"error": {"message": f"无法连接上游 {profile_name}"}})
                return

        if last_error_body is not None:
            self.send_response(last_error_status)
            self.send_header("Content-Type", last_error_ct)
            self.send_header("Content-Length", str(len(last_error_body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(last_error_body)
            self.wfile.flush()
            return
        self._send_json(503, {"error": {"message": "所有上游节点均不可用", "attempts": failovers}})

    def _stream_upstream_response(self, resp: http.client.HTTPResponse, conn: http.client.HTTPConnection) -> None:
        try:
            content_length = resp.getheader("Content-Length")
            is_chunked = content_length is None
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                lk = k.lower()
                if lk in HOP_BY_HOP:
                    continue
                self.send_header(k, v)
            if is_chunked:
                self.send_header("Transfer-Encoding", "chunked")
            else:
                self.send_header("Content-Length", content_length)
            self.send_header("Connection", "close")
            self.end_headers()
            while True:
                chunk = resp.read(4096)
                if not chunk:
                    break
                if is_chunked:
                    self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                else:
                    self.wfile.write(chunk)
                self.wfile.flush()
            if is_chunked:
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass


class RouteProxyServer:
    """Thread-safe 127.0.0.1 ephemeral-port HTTP proxy server."""

    def __init__(
        self,
        coordinator: RouteCoordinator,
        *,
        client_token: str | None = None,
        control_token: str | None = None,
    ) -> None:
        self.coordinator = coordinator
        self.client_token = client_token or secrets.token_hex(24)
        self.control_token = control_token or secrets.token_hex(24)
        self._httpd = ThreadingHTTPServer(("127.0.0.1", 0), _RouteRequestHandler)
        self._httpd.daemon_threads = True
        self._httpd.proxy = self  # type: ignore[attr-defined]
        self.port = int(self._httpd.server_address[1])
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)

    def start(self) -> "RouteProxyServer":
        self._thread.start()
        return self

    def route_url(self, route_id: str) -> str:
        return f"http://127.0.0.1:{self.port}/r/{route_id}"

    def stop(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()
        self._thread.join(timeout=2)
