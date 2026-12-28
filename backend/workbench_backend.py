#!/usr/bin/env python3
"""Isolated Claude Code / Codex launcher for Anthropic- and OpenAI-compatible gateways. Stdlib only."""

import argparse
import base64
from contextlib import closing
import getpass
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import time
import uuid
import urllib.request as urlrequest
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True
import agent_reasoning
import codex_live
import desktop_clients


USER_ROOT = Path.home()
TEST_ROOT = USER_ROOT / ".config/agent-workbench"
LEGACY_CLIENT_ROOT = USER_ROOT / ".config/cchp-client"
LEGACY_TEST_ROOT = LEGACY_CLIENT_ROOT / "claude-test"
CONFIG_DIR = TEST_ROOT / "config"
WORKSPACE = TEST_ROOT / "workspace"
KEY_FILE = TEST_ROOT / "free-api-key"
KEY_DIR = TEST_ROOT / "keys"
PROFILE_INDEX = TEST_ROOT / "key-profiles.json"
WORKSPACE_INDEX = TEST_ROOT / "workspaces.json"
LAST_LAUNCH = TEST_ROOT / "last-launch.json"
MANAGER_LAST_LAUNCH = TEST_ROOT / "manager-last-launch.json"
SETTINGS = CONFIG_DIR / "settings.json"
EMPTY_MCP = TEST_ROOT / "empty-mcp.json"
CODEX_HOME_ROOT = TEST_ROOT / "codex"
OFFICIAL_CODEX = "official-codex"
OFFICIAL_CODEX_LABEL = "Codex 官方账号"
CLAUDE_BRANCH_ROOT = TEST_ROOT / "claude-branches"
CLAUDE = desktop_clients.executable("claude") or USER_ROOT / ".local/bin/claude"
CODEX = desktop_clients.executable("codex") or USER_ROOT / ".local/bin/codex"
GATEWAY = "http://127.0.0.1:8081"
DEFAULT_MODEL = "kimi-for-coding-highspeed"
GATEWAY_CONFIG = TEST_ROOT / "gateway.json"


def is_loopback(host):
    if host.lower() == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def normalize_gateway(value):
    value = value.strip().rstrip("/")
    parsed = urlparse(value)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        raise RuntimeError("网关地址必须是完整的 http:// 或 https:// 地址。")
    if parsed.query or parsed.fragment or "@" in parsed.netloc:
        raise RuntimeError("网关地址不能包含查询参数、片段或账号密码。")
    try:
        port = parsed.port
    except ValueError:
        raise RuntimeError("网关端口无效。") from None
    if not parsed.hostname or port == 0 or any(c.isspace() or ord(c) < 32 for c in value) or "\\" in value:
        raise RuntimeError("网关地址格式无效。")
    path = parsed.path.rstrip("/")
    if parsed.scheme == "http" and not is_loopback(parsed.hostname):
        raise RuntimeError("远程网关必须使用 HTTPS，避免下游调用 Key 明文传输。")
    if path == "/v1":
        value = value[:-3]
    return value


def gateway_api_base(gateway):
    """Use an explicit API prefix as-is; only bare hosts get the OpenAI /v1 default."""
    parsed = urlparse(gateway)
    return gateway.rstrip("/") if parsed.path.rstrip("/") else gateway.rstrip("/") + "/v1"


def gateway_claude_base(gateway):
    # Claude's SDK appends /v1/messages itself.
    gateway = gateway.rstrip("/")
    return gateway[:-3] if gateway.endswith("/v1") else gateway


def normalize_model_catalog_url(value):
    if value is None or value == "":
        return ""
    if not isinstance(value, str):
        raise RuntimeError("模型目录地址必须是完整的 HTTP(S) URL。")
    value = value.strip()
    if not value:
        return ""
    normalize_gateway(value)  # Same credential, transport and redirect policy as the call address.
    return value.rstrip("/")  # This is an exact endpoint, not an API prefix.


def gateway_model_urls(gateway, model_catalog_url=""):
    model_catalog_url = normalize_model_catalog_url(model_catalog_url)
    if model_catalog_url:
        return [model_catalog_url]
    gateway = gateway.rstrip("/")
    urls = [gateway_api_base(gateway) + "/models"]
    path = urlparse(gateway).path
    if path and not path.endswith("/v1"):
        urls.append(gateway + "/v1/models")
    return urls


class ModelCatalogUnavailable(RuntimeError):
    ...


def model_catalog(key, gateway, read_models=True, model_catalog_url=""):
    if not read_models:
        return {"models": [], "catalog_notice": "已跳过模型列表读取；Key 和模型尚未验证，请手动填写模型 ID。"}
    try:
        efforts = {}
        models = fetch_models(key, gateway, model_catalog_url=model_catalog_url, effort_levels=efforts)
        return {"models": models, "effort_levels": efforts,
                "catalog_notice": "" if models else "网关返回了空模型列表，请手动填写模型 ID；实际可用性由客户端请求确认。"}
    except ModelCatalogUnavailable:
        return {"models": [], "catalog_notice": "网关未提供模型列表接口；Key 尚未验证，请手动填写模型 ID。"}


def validate_model_id(model):
    if not isinstance(model, str) or not model.strip() or len(model) > 250 or any(c in model for c in "\0\r\n"):
        raise RuntimeError("请选择或填写有效模型 ID。")


def gateway_url():
    if GATEWAY_CONFIG.is_file():
        try:
            data = json.loads(GATEWAY_CONFIG.read_text())
            if isinstance(data, dict) and isinstance(data.get("url"), str):
                return normalize_gateway(data["url"])
        except (OSError, ValueError, RuntimeError):
            data = {}
    configured = os.environ.get("WORKBENCH_GATEWAY_URL", "").strip() or os.environ.get("CCHP_GATEWAY_URL", "").strip()
    if configured:
        return normalize_gateway(configured)
    return GATEWAY


def default_model_catalog_url():
    if GATEWAY_CONFIG.is_file():
        data = json.loads(GATEWAY_CONFIG.read_text())
        if isinstance(data, dict):
            return normalize_model_catalog_url(data.get("model_catalog_url"))
    return ""


def save_gateway(value, model_catalog_url=None):
    value = normalize_gateway(value)
    catalog_url = default_model_catalog_url() if model_catalog_url is None else normalize_model_catalog_url(model_catalog_url)
    prepare_isolated_config()
    private_write(GATEWAY_CONFIG, json.dumps({"url": value, "model_catalog_url": catalog_url}, ensure_ascii=False, indent=2) + "\n")
    return value


def private_write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temporary = tempfile.mkstemp(prefix=".write-", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(content)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def tools_module():
    directory = str(Path(__file__).resolve().parent)
    if directory not in sys.path:
        sys.path.insert(0, directory)
    import tool_bridge
    return tool_bridge


def tool_args(home, client):
    root = TEST_ROOT / "tools" / client
    if not (root / "tools.json").exists():
        return None
    # The MCP child starts the interpreter directly, bypassing run-python.
    # Keep its bytecode cache out of the signed macOS bundle too.
    return tools_module().apply_tools(root, home, client,
        [sys.executable, "-B", str(Path(__file__).with_name("screen_mcp.py"))])


def migrate_legacy_layout():
    """Move the pre-rename ~/.config/cchp-client/claude-test to ~/.config/agent-workbench once.

    Renames the directory in place so permissions, keys, histories and Codex homes are
    preserved. Never merges into or overwrites an existing new layout. The small
    latest-backup.txt pointer that used to live one level up is carried along.
    """
    if not LEGACY_TEST_ROOT.is_dir() or TEST_ROOT.exists():
        return
    TEST_ROOT.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        LEGACY_TEST_ROOT.rename(TEST_ROOT)
    except OSError:
        return  # Different filesystem or busy; the user can move it manually.
    pointer = LEGACY_CLIENT_ROOT / "latest-backup.txt"
    if pointer.is_file() and not (TEST_ROOT / "latest-backup.txt").exists():
        try:
            pointer.rename(TEST_ROOT / "latest-backup.txt")
        except OSError:
            ...
    try:
        LEGACY_CLIENT_ROOT.rmdir()  # Only succeeds once the legacy parent is empty.
    except OSError:
        ...


def migrate_codex_database_paths(home):
    """Rebase rollout pointers in the isolated home being launched."""
    root = CODEX_HOME_ROOT
    if not home.is_relative_to(root) or home.resolve() != home or not home.is_dir():
        return
    legacy_home = LEGACY_TEST_ROOT / "codex" / home.relative_to(root)
    prefix = str(legacy_home) + "/"
    for database in home.glob("state_*.sqlite"):
        if database.is_symlink():
            continue
        try:
            with closing(sqlite3.connect(database.as_uri() + "?mode=rw", uri=True, timeout=1)) as db, db:
                for table in ("threads", "rollout_migration_skipped_rollouts"):
                    columns = db.execute(f"PRAGMA table_info({table})")
                    if not any(column[1] == "rollout_path" for column in columns):
                        continue
                    paths = db.execute(
                        f"SELECT DISTINCT rollout_path FROM {table} WHERE instr(rollout_path, ?) = 1",
                        (prefix,),
                    ).fetchall()
                    for (old,) in paths:
                        relative = Path(old).relative_to(legacy_home)
                        target = home / relative
                        if relative.parts[:1] not in (("sessions",), ("archived_sessions",)):
                            continue
                        if target.suffix == ".jsonl" and target.resolve() == target and target.is_file():
                            db.execute(f"UPDATE OR IGNORE {table} SET rollout_path = ? WHERE rollout_path = ?",
                                       (str(target), old))
        except (OSError, sqlite3.Error) as exc:
            print(f"会话索引路径检查未完成（{database.name}）：{exc}", file=sys.stderr)


def prepare_isolated_config():
    for directory in (TEST_ROOT, CONFIG_DIR):
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(directory, 0o700)
    WORKSPACE.mkdir(parents=True, exist_ok=True, mode=0o700)

    if not SETTINGS.exists():
        private_write(SETTINGS, "{}\n")
    else:
        settings = json.loads(SETTINGS.read_text())
        if not isinstance(settings, dict):
            raise RuntimeError("隔离 Claude 设置文件不是 JSON 对象，已停止且未覆盖。")

    if not EMPTY_MCP.exists():
        private_write(EMPTY_MCP, '{"mcpServers":{}}\n')
    else:
        mcp = json.loads(EMPTY_MCP.read_text())
        if not isinstance(mcp, dict) or not isinstance(mcp.get("mcpServers", {}), dict):
            raise RuntimeError("隔离 MCP 配置不正确，已停止且未覆盖。")


def read_key():
    if not KEY_FILE.is_file():
        raise RuntimeError("请先运行 workbench_backend setup，填入本机免费调用 Key。")
    if KEY_FILE.is_symlink() or KEY_FILE.stat().st_mode & 0o077:
        raise RuntimeError("密钥文件权限不符合要求；请重新运行 setup。")
    value = KEY_FILE.read_text().strip()
    if not value or len(value) > 4096 or any(c.isspace() for c in value):
        raise RuntimeError("本机密钥文件格式不正确，请重新运行 setup。")
    return value


def is_valid_profile_id(profile_id):
    return (
        isinstance(profile_id, str)
        and 2 <= len(profile_id) <= 80
        and profile_id not in {"free", "global", OFFICIAL_CODEX}
        and not profile_id.startswith("route-")
        and Path(profile_id).name == profile_id
        and ".." not in profile_id
        and all(c.isalnum() or c in "-_" for c in profile_id)
    )


def load_profiles():
    profiles = []
    if KEY_FILE.is_file():
        profiles.append({"id": "free", "name": "默认调用配置", "path": KEY_FILE,
                         "gateway": gateway_url(), "model_catalog_url": default_model_catalog_url()})
    if PROFILE_INDEX.is_file():
        data = json.loads(PROFILE_INDEX.read_text())
        if not isinstance(data, dict):
            raise RuntimeError("本机 Key 配置索引损坏，已停止且未修改。")
        valid_profiles = []
        for profile_id, value in data.items():
            if not is_valid_profile_id(profile_id):
                continue
            if isinstance(value, str):
                label, profile_gateway = value, gateway_url()
                catalog_url = ""
            elif isinstance(value, dict) and isinstance(value.get("name"), str):
                label = value["name"]
                profile_gateway = value.get("gateway", gateway_url())
                if not isinstance(profile_gateway, str):
                    profile_gateway = gateway_url()
                catalog_url = normalize_model_catalog_url(value.get("model_catalog_url"))
            else:
                continue
            valid_profiles.append((profile_id, label, normalize_gateway(profile_gateway), catalog_url))
        for profile_id, label, profile_gateway, catalog_url in sorted(valid_profiles, key=lambda item: item[1]):
            path = KEY_DIR / (profile_id + ".key")
            if path.is_file():
                profiles.append({"id": profile_id, "name": label, "path": path, "gateway": profile_gateway, "model_catalog_url": catalog_url})
    return profiles


def read_profile_key(profile):
    path = profile["path"]
    if not path.is_file():
        raise RuntimeError("所选本机调用 Key 不存在，请先添加。")
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise RuntimeError("密钥文件权限不符合要求，请重新保存该 Key。")
    value = path.read_text().strip()
    if not value or len(value) > 4096 or any(c.isspace() for c in value):
        raise RuntimeError("本机密钥文件格式不正确，请重新保存该 Key。")
    return value


def profile_label(label, exclude=None):
    if not isinstance(label, str):
        raise RuntimeError("名称格式不正确。")
    label = label.strip()
    if not label or len(label) > 80:
        raise RuntimeError("名称不能为空，且最多 80 个字符。")
    if any(p["id"] != exclude and p["name"] == label for p in load_profiles()):
        raise RuntimeError("已有同名 Key 配置；请换一个名称，避免意外覆盖。")
    return label


def validated_profile_key(key):
    if not isinstance(key, str):
        raise RuntimeError("调用 Key 格式不正确。")
    key = key.strip()
    if not key or len(key) > 4096 or any(c.isspace() for c in key) or key[:1] in {"'", '"'}:
        raise RuntimeError("格式不正确；请粘贴完整 Key，不带引号、空格或换行。")
    return key


def save_profile_key(label, key, gateway=None, read_models=True, model_catalog_url=""):
    label = profile_label(label)
    key = validated_profile_key(key)
    gateway = normalize_gateway(gateway) if gateway else gateway_url()
    model_catalog_url = normalize_model_catalog_url(model_catalog_url)
    catalog = model_catalog(key, gateway, read_models, model_catalog_url)
    prepare_isolated_config()
    KEY_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(KEY_DIR, 0o700)
    profile_id = "p-" + hashlib.sha256(label.encode("utf-8")).hexdigest()[:12]
    index = {}
    if PROFILE_INDEX.is_file():
        loaded = json.loads(PROFILE_INDEX.read_text())
        if not isinstance(loaded, dict):
            raise RuntimeError("本机 Key 配置索引损坏，已停止且未覆盖。")
        index = loaded
    # Renaming keeps the original ID. Reusing the old display name must never
    # overwrite the renamed profile or an orphaned key file.
    while profile_id in index or os.path.lexists(KEY_DIR / (profile_id + ".key")):
        profile_id = "p-" + uuid.uuid4().hex[:12]
    index[profile_id] = {"name": label, "gateway": gateway, "model_catalog_url": model_catalog_url}
    private_write(KEY_DIR / (profile_id + ".key"), key + "\n")
    private_write(PROFILE_INDEX, json.dumps(index, ensure_ascii=False, indent=2) + "\n")
    return {"id": profile_id, "name": label, "gateway": gateway, "model_catalog_url": model_catalog_url, "model_count": len(catalog["models"]), **catalog}


def add_profile_key():
    if not sys.stdin.isatty():
        raise RuntimeError("请在你自己的终端或桌面入口运行此操作；密钥输入会隐藏。")
    label = input("给这把本机调用 Key 起个名字（例如个人开发）：")
    key = getpass.getpass("模型 API 或网关调用 Key（输入隐藏）：")
    profile = save_profile_key(label, key)
    print("已安全保存；只校验模型列表，没有发起推理。")
    print("名称：" + profile["name"] + "；此 Key 可用模型：" + str(profile["model_count"]))


def add_profile_from_stdin():
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict) or not isinstance(payload.get("name"), str) or not isinstance(payload.get("key"), str):
        raise RuntimeError("新增 Key 请求格式不正确。")
    profile = save_profile_key(payload["name"], payload["key"], payload.get("gateway"), payload.get("read_models", True) is not False, payload.get("model_catalog_url"))
    print(json.dumps(profile, ensure_ascii=False))


def remove_profile_key(profile_id):
    if profile_id == "free":
        raise RuntimeError("默认免费配置不能删除。")
    if not is_valid_profile_id(profile_id):
        raise RuntimeError("调用配置标识无效。")
    if PROFILE_INDEX.is_symlink() or not PROFILE_INDEX.is_file():
        raise RuntimeError("找不到本机调用配置索引，未删除任何文件。")
    index = json.loads(PROFILE_INDEX.read_text(encoding="utf-8"))
    if not isinstance(index, dict) or profile_id not in index:
        raise RuntimeError("找不到这把调用 Key；请刷新列表。")
    if KEY_DIR.is_symlink():
        raise RuntimeError("Key 目录是符号链接，已停止删除。")

    key_path = KEY_DIR / (profile_id + ".key")
    if key_path.is_symlink():
        raise RuntimeError("本机 Key 文件是符号链接，已停止删除。")
    if not key_path.is_file():
        raise RuntimeError("本机 Key 文件不存在或不是普通文件，已停止删除。")

    name = index.pop(profile_id)
    if isinstance(name, dict):
        name = name.get("name", "未知配置")
    if not isinstance(name, str):
        name = "未知配置"
    key_path.unlink()
    private_write(PROFILE_INDEX, json.dumps(index, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"id": profile_id, "name": name, "removed": True}, ensure_ascii=False))


def route_module():
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import route_proxy
    return route_proxy


def vault_snapshot_export():
    profiles = []
    for item in load_profiles():
        if not is_valid_profile_id(item["id"]):
            continue
        try:
            api_key = read_profile_key(item)
        except RuntimeError:
            api_key = ""
        profiles.append({
            "id": item["id"],
            "name": item["name"],
            "gateway": item["gateway"],
            "model_catalog_url": item.get("model_catalog_url", ""),
            "api_key": api_key,
        })
    routes = route_module().load_routes(TEST_ROOT)
    print(json.dumps({"profiles": profiles, "routes": routes}, ensure_ascii=False))


def vault_snapshot_apply_stdin():
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict):
        raise RuntimeError("同步快照格式无效。")
    raw_profiles = payload.get("profiles", [])
    raw_routes = payload.get("routes", [])
    if not isinstance(raw_profiles, list) or not isinstance(raw_routes, list):
        raise RuntimeError("同步快照缺少 profiles 或 routes 列表。")

    prepare_isolated_config()
    if KEY_DIR.is_symlink() or PROFILE_INDEX.is_symlink():
        raise RuntimeError("密钥目录或索引是符号链接，已拒绝写入同步数据。")
    KEY_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(KEY_DIR, 0o700)

    existing_index = {}
    if PROFILE_INDEX.is_file():
        loaded = json.loads(PROFILE_INDEX.read_text(encoding="utf-8"))
        if isinstance(loaded, dict):
            existing_index = loaded

    next_index = {}
    kept_ids = set()
    for row in raw_profiles:
        if not isinstance(row, dict):
            continue
        pid = row.get("id")
        name = row.get("name")
        gateway = row.get("gateway")
        if not is_valid_profile_id(pid) or not isinstance(name, str) or not name.strip() or not isinstance(gateway, str):
            continue
        clean_name = name.strip()[:80]
        try:
            clean_gateway = normalize_gateway(gateway)
            clean_catalog = normalize_model_catalog_url(row.get("model_catalog_url") or "")
        except RuntimeError:
            continue
        api_key = row.get("api_key", "")
        key_path = KEY_DIR / (pid + ".key")
        if key_path.is_symlink():
            raise RuntimeError("检测到密钥文件为符号链接，已中止同步写入。")
        if isinstance(api_key, str) and api_key.strip():
            clean_key = validated_profile_key(api_key)
            private_write(key_path, clean_key + "\n")
        elif not key_path.is_file():
            continue

        prev_entry = existing_index.get(pid)
        entry = dict(prev_entry) if isinstance(prev_entry, dict) else {}
        entry["name"] = clean_name
        entry["gateway"] = clean_gateway
        entry["model_catalog_url"] = clean_catalog
        next_index[pid] = entry
        kept_ids.add(pid)

    # Remove keys for profiles deleted by sync (never touch unrelated or symlink files).
    for old_id in list(existing_index.keys()):
        if old_id not in kept_ids and is_valid_profile_id(old_id):
            old_key = KEY_DIR / (old_id + ".key")
            if old_key.is_file() and not old_key.is_symlink():
                old_key.unlink()

    private_write(PROFILE_INDEX, json.dumps(next_index, ensure_ascii=False, indent=2) + "\n")

    rm = route_module()
    valid_routes = []
    for raw_route in raw_routes:
        try:
            valid_routes.append(rm.normalize_route(raw_route))
        except ValueError:
            continue
    rm.save_routes(TEST_ROOT, valid_routes)
    print(json.dumps({"profile_count": len(next_index), "route_count": len(valid_routes)}, ensure_ascii=False))


def resolve_profile_or_route(profile_id, gateway_value=None):
    if isinstance(profile_id, str) and profile_id.startswith("route-"):
        rm = route_module()
        route = next((item for item in rm.load_routes(TEST_ROOT) if item["id"] == profile_id), None)
        if route is None:
            raise RuntimeError("找不到所选路由方案；请刷新编排列表。")
        runtime = rm.read_live_runtime(TEST_ROOT)
        if runtime is None:
            raise RuntimeError("本地路由代理尚未就绪，请重试启动。")
        live_gateway = f"http://127.0.0.1:{runtime['port']}/r/{route['id']}"
        profile = {"id": route["id"], "name": route["name"], "gateway": f"route://{route['id']}", "is_route": True}
        return profile, runtime["client_token"], live_gateway, True
    profile = next((item for item in load_profiles() if item["id"] == profile_id), None)
    if profile is None:
        raise RuntimeError("找不到所选调用 Key；请刷新列表。")
    gateway = normalize_gateway(gateway_value) if gateway_value else profile["gateway"]
    return profile, read_profile_key(profile), gateway, False


def load_routes_safe():
    try:
        return route_module().load_routes(TEST_ROOT)
    except Exception:
        return []


def gui_state():
    prepare_isolated_config()
    print(json.dumps({
        "gateway": gateway_url(),
        "profiles": [{"id": item["id"], "name": item["name"], "gateway": item["gateway"], "model_catalog_url": item.get("model_catalog_url", "")}
                     for item in load_profiles()],
        "routes": load_routes_safe(),
        "last_launch": load_last_launch(MANAGER_LAST_LAUNCH),
        "workspaces": load_workspaces(),
    }, ensure_ascii=False))


def profile_models(profile_id, gateway_value=None):
    if isinstance(profile_id, str) and profile_id.startswith("route-"):
        rm = route_module()
        route = next((item for item in rm.load_routes(TEST_ROOT) if item["id"] == profile_id), None)
        if route is None:
            raise RuntimeError("找不到所选路由方案；请刷新编排列表。")
        discovered = {}
        profiles_by_id = {item["id"]: item for item in load_profiles()}
        for rule in route.get("rules") or []:
            for node in rule.get("nodes") or []:
                pid = node["profile_id"]
                if not node.get("enabled", True) or node.get("allowed_models") or pid in discovered:
                    continue
                prof = profiles_by_id.get(pid)
                if not prof:
                    continue
                try:
                    cat = model_catalog(read_profile_key(prof), prof["gateway"], model_catalog_url=prof.get("model_catalog_url", ""))
                    discovered[pid] = cat.get("models") or []
                except Exception:
                    discovered[pid] = []
        models = rm.virtual_models_for_route(route, discovered)
        print(json.dumps({
            "profile_id": profile_id,
            "gateway": f"route://{profile_id}",
            "model_catalog_url": "",
            "models": models,
            "effort_levels": {},
            "catalog_notice": "" if models else "路由节点未限定白名单且未能读取目录，可手动填写模型 ID。",
        }, ensure_ascii=False))
        return
    profile = next((item for item in load_profiles() if item["id"] == profile_id), None)
    if profile is None:
        raise RuntimeError("找不到所选调用 Key；请刷新列表。")
    gateway = normalize_gateway(gateway_value) if gateway_value else profile["gateway"]
    print(json.dumps({"profile_id": profile_id, "gateway": gateway,
                      "model_catalog_url": profile.get("model_catalog_url", ""),
                      **model_catalog(read_profile_key(profile), gateway, model_catalog_url=profile.get("model_catalog_url", ""))}, ensure_ascii=False))


def usage_snapshot():
    """Read isolated records and explicitly retained upstream costs, without network."""
    # Importing a bundled helper must not add files to the signed application.
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from usage_records import scan_cached
    from model_pricing import apply_upstream_usage
    branches = (home for home in CLAUDE_BRANCH_ROOT.glob("*")
                if home.name.startswith(("branch-", "scope-")) and not home.is_symlink())
    snapshot = scan_cached(CONFIG_DIR / "projects", CODEX_HOME_ROOT, TEST_ROOT / "usage", claude_branches=branches)
    names = {p["id"]: p["name"] for p in load_profiles()}
    names.update({r["id"]: r["name"] for r in load_routes_safe()})
    for session in snapshot["sessions"]:
        session["profile_name"] = session.get("profile_name") or names.get(session.get("profile_id"), "")
        for record in session.get("_pricing_records", []):
            record["profile_name"] = record.get("profile_name") or names.get(record.get("profile_id"), "")
    print(json.dumps(apply_upstream_usage(snapshot), ensure_ascii=False))


def pricing_service(online=False, force=False):
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from pricing_service import PricingService
    return PricingService(load_profiles(), TEST_ROOT / "pricing", private_write, online, force)


def profile_pricing(profile_id, force=False):
    profile = pricing_profile(profile_id)
    service = pricing_service(online=True, force=force)
    # Prime routing for all historic profiles, so the selected Key cannot change
    # how unrelated sessions are priced. Only public price sources are used here.
    for identity in service.profiles:
        service.context(identity)
    models_path = TEST_ROOT / "pricing" / (profile_id + "-models.json")
    from model_pricing import read_json
    cached = read_json(models_path) or {}
    catalog_url = profile.get("model_catalog_url", "")
    same_catalog = cached.get("gateway") == profile["gateway"] and cached.get("model_catalog_url", "") == catalog_url
    models = cached.get("models", []) if same_catalog else []
    if force or not models or time.time() - cached.get("fetched_at", 0) >= 21600:
        try:
            models = fetch_models(read_profile_key(profile), profile["gateway"], catalog_url)
            private_write(models_path, json.dumps({"gateway": profile["gateway"], "model_catalog_url": catalog_url,
                                                  "models": models, "fetched_at": int(time.time())}))
        except (OSError, RuntimeError, ValueError):
            models = models or list(service.context(profile_id)["catalog"].get("models", {}))
    print(json.dumps(service.snapshot(profile_id, models), ensure_ascii=False))


def save_pricing_source(profile_id):
    profile = pricing_profile(profile_id)
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict) or not isinstance(payload.get("url"), str):
        raise RuntimeError("价格来源格式不正确。")
    url = payload["url"].strip()
    if url:
        from model_pricing import public_get, catalog_models
        catalog_models(json.loads(public_get(url)))  # public URL only; no credentials
    private_write(TEST_ROOT / "pricing" / (profile_id + "-source.json"),
                  json.dumps({"gateway": profile["gateway"], "url": url}))
    profile_pricing(profile_id, force=True)


def pricing_profile(profile_id):
    profile = next((p for p in load_profiles() if p["id"] == profile_id), None)
    if profile is None:
        raise RuntimeError("找不到所选调用配置。")
    return profile

def set_gateway_from_stdin():
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict) or not isinstance(payload.get("url"), str):
        raise RuntimeError("网关配置请求格式不正确。")
    gateway = save_gateway(payload["url"], payload.get("model_catalog_url"))
    print(json.dumps({"gateway": gateway, "model_catalog_url": default_model_catalog_url()}, ensure_ascii=False))


def set_profile_gateway_from_stdin(profile_id):
    profile = next((item for item in load_profiles() if item["id"] == profile_id), None)
    if profile is None or profile_id == "free":
        raise RuntimeError("找不到可编辑的 Key 配置。")
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict) or not isinstance(payload.get("url"), str):
        raise RuntimeError("网关配置请求格式不正确。")
    if PROFILE_INDEX.is_symlink() or KEY_DIR.is_symlink() or Path(profile_id).name != profile_id:
        raise RuntimeError("配置路径无效，未修改。")
    name = profile_label(payload.get("name", profile["name"]), exclude=profile_id)
    gateway = normalize_gateway(payload["url"])
    catalog_url = normalize_model_catalog_url(payload.get("model_catalog_url", profile.get("model_catalog_url", "")))
    catalog = model_catalog(read_profile_key(profile), gateway, payload.get("read_models", True) is not False, catalog_url)
    data = json.loads(PROFILE_INDEX.read_text())
    if not isinstance(data, dict) or profile_id not in data or profile not in load_profiles():
        raise RuntimeError("调用配置已经变化，请刷新后重试。")
    entry = data[profile_id]
    data[profile_id] = {**(entry if isinstance(entry, dict) else {}), "name": name, "gateway": gateway, "model_catalog_url": catalog_url}
    private_write(PROFILE_INDEX, json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({"profile_id": profile_id, "name": name, "gateway": gateway, "model_catalog_url": catalog_url, "model_count": len(catalog["models"]), **catalog}, ensure_ascii=False))


def replace_profile_key_from_stdin(profile_id):
    # Separate from endpoint edits: a replacement is one atomic file write,
    # and the new credential can only be tested against the saved addresses.
    payload = json.load(sys.stdin)
    profile = next((p for p in load_profiles() if p["id"] == profile_id), None)
    if not profile or not isinstance(payload, dict) or Path(profile_id).name != profile_id:
        raise RuntimeError("找不到可编辑的调用配置。")
    if KEY_DIR.is_symlink() or PROFILE_INDEX.is_symlink() or profile["path"].is_symlink():
        raise RuntimeError("配置路径无效，未修改。")
    if payload.get("url") != profile["gateway"] or payload.get("model_catalog_url", "") != profile["model_catalog_url"]:
        raise RuntimeError("连接地址已经变化，请重新打开配置并确认。")
    key = validated_profile_key(payload.get("key"))
    before = profile["path"].stat()
    catalog = model_catalog(key, profile["gateway"], payload.get("read_models", True) is not False, profile["model_catalog_url"])
    if profile not in load_profiles() or profile["path"].lstat() != before:
        raise RuntimeError("调用配置已经变化，请刷新后重试。")
    private_write(profile["path"], key + "\n")
    print(json.dumps({"profile_id": profile_id, "name": profile["name"], "gateway": profile["gateway"],
                      "model_catalog_url": profile["model_catalog_url"], **catalog}, ensure_ascii=False))


def agy_base(gateway, protocol):
    from agy_client import gateway_base
    return gateway_base(gateway, protocol)


def local_agy_rows(workspace=None, models=None, warnings=None, *, include_system=True):
    import agy_history
    models = models or {}
    last = load_last_launch(MANAGER_LAST_LAUNCH)
    if last and last.get("client") == "agy":
        models.setdefault(last["profile_id"], []).append(last["model"])
    return agy_history.rows(TEST_ROOT / "agy", USER_ROOT if include_system else None,
                            load_profiles(), models, agy_base, workspace, warnings)


def run_agy(arguments):
    profile = next((p for p in load_profiles() if p["id"] == arguments.profile_id), None)
    if not profile or not arguments.workspace:
        raise RuntimeError("请选择调用配置和工作目录。")
    workspace = Path(arguments.workspace).expanduser().resolve(strict=True)
    if not workspace.is_dir():
        raise RuntimeError("工作目录必须是文件夹。")
    validate_model_id(arguments.model)
    path = os.pathsep.join([os.environ.get("PATH", os.defpath), str(USER_ROOT / ".local/bin"),
                            "/opt/homebrew/bin", "/usr/local/bin"])
    executable = str(desktop_clients.executable("agy") or "")
    if not executable:
        raise RuntimeError("请到「更新与客户端」安装 Antigravity。")
    gateway = profile["gateway"]
    if arguments.gateway_url and normalize_gateway(arguments.gateway_url) != gateway:
        raise RuntimeError("调用配置地址已变更，请刷新配置后重试。")
    protocol = arguments.agy_protocol
    # Keep the catalog ID for history lookup, but give agy the GenAI model ID.
    cli_model = arguments.model.removeprefix("models/") if protocol == "genai" else arguments.model
    validate_model_id(cli_model)
    import agy_history
    base = agy_base(gateway, protocol)
    home = TEST_ROOT / "agy" / agy_history.scope_id(profile["id"], base, protocol, arguments.model, workspace)
    home.mkdir(mode=0o700, parents=True, exist_ok=True)
    private_write(home / "workbench-profile.json", json.dumps(dict(profile_id=profile["id"], model=arguments.model,
                  workspace=str(workspace), gateway=gateway, protocol=protocol)))
    allowed = {"TERM", "COLORTERM", "LANG", "LC_CTYPE", "TMPDIR", "SHELL"}
    environment = {k: v for k, v in os.environ.items()
                   if k in allowed or k.lower() in {"http_proxy", "https_proxy", "all_proxy", "no_proxy"}}
    environment.update(HOME=str(home), PATH=path)
    if arguments.action == "agy-history":
        command = ["conversations", "list", "--sort", "age", "--limit", "0"]
    else:
        agy_history.ensure_default_project(home)
        tool_args(home, "agy")
        from agy_client import launch_options
        command, gateway_env = launch_options(gateway, protocol, arguments.model, read_profile_key(profile),
                                                   arguments.agy_permission, agent_reasoning.normalize(arguments.reasoning_effort))
        environment.update(gateway_env)
        apply_gateway_network(environment, gateway)
        session_id = str(uuid.UUID(arguments.session_id)) if arguments.session_id else None
        if arguments.fork_history:
            source = next((r for r in local_agy_rows(workspace)
                           if r["id"] == session_id and r["history_ref"] == arguments.history_ref), None)
            if not source:
                raise RuntimeError("当前目录找不到指定的 Antigravity 原对话。")
            session_id = agy_history.fork_conversation(source, home)
            print("已创建独立 Antigravity 分支：" + session_id, flush=True)
        if session_id:
            command[2:2] = ["--conversation", session_id]
        remember_workspace(workspace)
        save_last_launch(profile, arguments.model, workspace, "resume" if arguments.session_id else "new",
                         "agy", MANAGER_LAST_LAUNCH)
    os.chdir(workspace)
    os.execve(executable, [executable, *command], environment)


def launch_profile(profile_id, model, workspace_value, session_mode, gateway_value=None, permission_mode="restricted", reasoning_effort=None, session_id=None):
    agent_reasoning.normalize(reasoning_effort)
    profile, key, gateway, is_route = resolve_profile_or_route(profile_id, gateway_value)
    workspace = Path(workspace_value).expanduser()
    try:
        workspace = workspace.resolve(strict=True)
    except OSError:
        raise RuntimeError("工作目录不存在或无法访问。") from None
    if not workspace.is_dir():
        raise RuntimeError("工作目录必须是文件夹。")
    if session_mode not in {"new", "continue", "resume"}:
        raise RuntimeError("会话方式无效。")
    validate_model_id(model)
    remember_workspace(workspace)
    save_last_launch(profile, model, workspace, session_mode, "claude", MANAGER_LAST_LAUNCH)
    prepare_isolated_config()
    stored_gateway = profile["gateway"] if is_route else gateway
    fingerprint = "route" if is_route else history_module().key_fingerprint(key)
    scope = json.dumps([profile_id, model, stored_gateway, str(workspace), fingerprint], ensure_ascii=False)
    home = CLAUDE_BRANCH_ROOT / ("scope-" + hashlib.sha256(scope.encode()).hexdigest()[:24])
    home.mkdir(parents=True, exist_ok=True, mode=0o700)
    if not (home / "settings.json").exists():
        private_write(home / "settings.json", SETTINGS.read_text())
    private_write(home / "workbench-profile.json", json.dumps({
        "profile_id": profile_id, "profile_name": profile["name"], "model": model,
        "gateway": stored_gateway, "key_fingerprint": fingerprint,
    }, ensure_ascii=False))
    return launch(model, selected_key=key, selected_name=profile["name"],
                  workspace=workspace, session_mode=session_mode, gateway=gateway, config_dir=home,
                  permission_mode=permission_mode, reasoning_effort=reasoning_effort, session_id=session_id)


def codex_config(profile_id, model, gateway=None, workspace=None, branch_home=None, fingerprint="", reasoning_effort=None, stored_gateway=None):
    agent_reasoning.normalize(reasoning_effort)
    gateway = gateway or gateway_url()
    identity_gateway = stored_gateway or gateway
    identity = [profile_id, model, identity_gateway, str(workspace or "")]
    if fingerprint:
        identity.append(fingerprint)
    scope = json.dumps(identity, ensure_ascii=False, separators=(",", ":"))
    scope_id = hashlib.sha256(scope.encode("utf-8")).hexdigest()[:16]
    home = branch_home or CODEX_HOME_ROOT / profile_id / scope_id
    home.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(home, 0o700)
    previous = (home / "config.toml").read_text() if (home / "config.toml").is_file() else ""
    config = (
        'model = ' + json.dumps(model, ensure_ascii=False) + '\n'
        'model_provider = "workbench_gateway"\n'
        + agent_reasoning.config_line(reasoning_effort, previous) +
        'sandbox_mode = "workspace-write"\n'
        'disable_response_storage = true\n\n'
        '[model_providers.workbench_gateway]\n'
        'name = "Workbench gateway"\n'
        'base_url = ' + json.dumps(gateway_api_base(gateway or gateway_url()), ensure_ascii=False) + '\n'
        'wire_api = "responses"\n'
        'env_key = "WORKBENCH_GATEWAY_KEY"\n'
    )
    private_write(home / "config.toml", config)
    if branch_home is None:
        private_write(home / "workbench-profile.json", json.dumps({
            "profile_id": profile_id, "model": model, "gateway": identity_gateway, "key_fingerprint": fingerprint,
        }, ensure_ascii=False))
    return home


def agent_permission_args(client, mode="restricted"):
    if mode not in {"restricted", "standard", "full", "dangerous"}:
        raise RuntimeError("权限模式无效；请重新设置。")
    if client == "claude":
        if mode == "dangerous":
            return ["--dangerously-skip-permissions"]
        return ["--permission-mode", "bypassPermissions" if mode == "full" else "default"]
    if client != "codex":
        raise RuntimeError("未知客户端权限。")
    if mode == "dangerous":
        return ["--dangerously-bypass-approvals-and-sandbox"]
    return ["--sandbox", "danger-full-access" if mode == "full" else "workspace-write",
            "--ask-for-approval", "on-request",
            "-c", "sandbox_workspace_write.network_access=" + ("false" if mode == "restricted" else "true")]

def local_network_bypass(environment):
    entries = ["127.0.0.1", "localhost", "::1"]
    for name in ("NO_PROXY", "no_proxy"):
        entries.extend(value.strip() for value in environment.get(name, "").split(",") if value.strip())
    return ",".join(dict.fromkeys(entries))


GATEWAY_PROXY_VARIABLES = ("https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY")


def gateway_proxy(url, environment):
    target = urlparse(url)
    if target.scheme != "https" or not target.hostname or is_loopback(target.hostname):
        return None
    bypass = local_network_bypass(environment)
    if "*" in bypass.split(",") or urlrequest.proxy_bypass_environment(target.netloc, {"no": bypass}):
        return None
    for name in GATEWAY_PROXY_VARIABLES:
        if environment.get(name):
            return environment[name]
    # urllib.getproxies() ignores macOS settings even when only NO_PROXY is set.
    system = getattr(urlrequest, "getproxies_macosx_sysconf", None)
    if system is not None:
        proxy = system().get("https")
        if proxy and not urlrequest.proxy_bypass_macosx_sysconf(target.hostname):
            return proxy
    return None


def apply_gateway_network(environment, gateway):
    proxy = gateway_proxy(gateway, environment)
    if proxy and not any(environment.get(k) for k in GATEWAY_PROXY_VARIABLES):
        environment["HTTPS_PROXY"] = proxy
    bypass = local_network_bypass(environment)
    environment.update(NO_PROXY=bypass, no_proxy=bypass)


def codex_environment(home, key, gateway=""):
    migrate_codex_database_paths(home)
    """Child environment for Codex: the workbench key under its own name, nothing else."""
    environment = dict(os.environ)
    for name in ("OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_SQLITE_HOME", "CODEX_HOME",
                 "WORKBENCH_GATEWAY_KEY", "CCH_API_KEY"):
        environment.pop(name, None)
    apply_gateway_network(environment, gateway)
    environment.update({
        "CODEX_HOME": str(home),
        "WORKBENCH_GATEWAY_KEY": key,
        # Older isolated Codex homes may still name the provider key CCH_API_KEY.
        "CCH_API_KEY": key,
    })
    return environment


def official_codex_context():
    """Use one private native profile across projects, never the gateway or system home."""
    home = CODEX_HOME_ROOT / OFFICIAL_CODEX
    for path in (TEST_ROOT, CODEX_HOME_ROOT, home, home / "config.toml", home / "auth.json",
                 home / "sessions", home / "skills"):
        if path.is_symlink():
            raise RuntimeError("官方账号配置目录含符号链接，已停止。")
    home.mkdir(parents=True, exist_ok=True, mode=0o700)
    home.chmod(0o700)
    # Deliberately do not source the user's shell profile. Use the same CLI for
    # sign-in, status, logout and PTY launches. Never read its credential files.
    search = [USER_ROOT / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")]
    search += [Path(p) for p in os.environ.get("PATH", "").split(os.pathsep) if os.path.isabs(p)]
    search += [Path("/usr/bin"), Path("/bin"), Path("/usr/sbin"), Path("/sbin")]
    executable = next((p for p in [CODEX, *(d / "codex" for d in search)]
                       if p.is_file() and os.access(p, os.X_OK)), None)
    if executable is None:
        raise RuntimeError("请到「更新与客户端」安装 Codex。")
    allowed = ("USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "TERM", "COLORTERM",
               "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy",
               "SSL_CERT_FILE", "SSL_CERT_DIR", "SSH_AUTH_SOCK")
    environment = {name: os.environ[name] for name in allowed if name in os.environ}
    bypass = local_network_bypass(os.environ)
    environment.update(HOME=str(USER_ROOT), CODEX_HOME=str(home), NO_PROXY=bypass, no_proxy=bypass,
                       PATH=os.pathsep.join(dict.fromkeys(str(d) for d in search)))
    command = [str(executable), "-c", 'cli_auth_credentials_store="file"',
               "-c", 'forced_login_method="chatgpt"', "-c", 'model_provider="openai"']
    return home, environment, command


def official_codex_status(home, environment, command):
    try:
        result = subprocess.run([*command, "login", "status"], cwd=home, env=environment,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=12)
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"
    # Status may be written to stderr and can mention a key. Only expose an enum.
    messages = {line.strip().lower() for line in result.stdout.splitlines()}
    if result.returncode == 0 and b"logged in using chatgpt" in messages:
        return "signedIn"
    if result.returncode != 0 and b"not logged in" in messages:
        return "signedOut"
    return "unknown"


def official_codex_auth(action):
    home, environment, command = official_codex_context()
    if action == "status":
        print(json.dumps({"status": official_codex_status(home, environment, command)}))
        return
    if action not in {"login", "logout"}:
        raise RuntimeError("无效的账号操作。")
    # The GUI launches this as a separate local process with null stdio. Replacing
    # it rather than spawning a child lets cancellation stop the login listener.
    os.chdir(home)
    os.execve(command[0], [*command, action], environment)


def launch_official_codex(workspace_value, history_ref=None, session_id=None,
                          permission_mode="restricted", reasoning_effort=None, chat=False, check_only=False, finished_turn=None):
    home, environment, command = official_codex_context()
    if not workspace_value or not Path(workspace_value).is_dir():
        raise RuntimeError("请选择存在的项目目录。")
    workspace = Path(workspace_value).resolve(strict=True)
    if history_ref or session_id:
        row = history_module().resolve_history(history_ref, session_id, "codex",
            [(home, OFFICIAL_CODEX, OFFICIAL_CODEX_LABEL)], [], workspace=workspace)
        if finished_turn:
            _check_handoff(row, finished_turn)
    if official_codex_status(home, environment, command) != "signedIn":
        raise RuntimeError("未能确认工作台的 ChatGPT 登录状态，请在电脑上打开「官方账号」检查。")
    if check_only:
        return 0
    if session_id:
        command += ["resume", session_id]
    command += ["--cd", str(workspace), "--no-alt-screen", "--no-daemon",
                *agent_permission_args("codex", permission_mode),
                *agent_reasoning.arguments("codex", reasoning_effort)]
    command += tool_args(home, "codex") or []
    remember_workspace(workspace)
    if chat:
        import chat_runtime
        return chat_runtime.run(command, environment, str(workspace))
    status = codex_live.launch(TEST_ROOT, command, environment, workspace)
    if status is not None:
        return status
    os.chdir(workspace)
    os.execve(command[0], command, environment)


def build_codex_command(model, workspace, session_mode, history_id=None, fork_history=True, permission_mode="restricted", reasoning_effort=None):
    options = ["--model", model, "--cd", str(workspace), "--no-alt-screen", "--no-daemon",
               *agent_permission_args("codex", permission_mode), *agent_reasoning.arguments("codex", reasoning_effort)]
    command = [str(CODEX), *options]
    if history_id:
        action = "fork" if fork_history else "resume"
        return [str(CODEX), action, history_id, *command[1:]]
    if session_mode == "continue":
        return [str(CODEX), "resume", "--last", *options]
    if session_mode == "resume":
        return [str(CODEX), "resume", *options]
    if session_mode != "new":
        raise RuntimeError("会话方式无效。")
    return command


def history_module():
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import session_history
    return session_history


def history_roots():
    profiles = {item["id"]: item["name"] for item in load_profiles()}
    profiles.update({r["id"]: r["name"] for r in load_routes_safe()})
    profiles[OFFICIAL_CODEX] = OFFICIAL_CODEX_LABEL
    codex_roots = []
    try:
        parents = [] if CODEX_HOME_ROOT.is_symlink() else list(CODEX_HOME_ROOT.iterdir())
    except OSError:
        parents = []
    for profile_dir in parents:
        if profile_dir.is_symlink() or not profile_dir.is_dir():
            continue
        label = profiles.get(profile_dir.name, "已移除的调用配置")
        codex_roots.append((profile_dir, profile_dir.name, label))
        if profile_dir.name == OFFICIAL_CODEX:
            continue
        try:
            homes = [p for p in profile_dir.iterdir()
                     if p.name.startswith("branch-") or (len(p.name) == 16
                     and all(c in "0123456789abcdef" for c in p.name))]
        except OSError:
            continue
        for home in homes:
            if home.is_dir() and not home.is_symlink():
                codex_roots.append((home, profile_dir.name, label))
    claude_roots = [(CONFIG_DIR, "", "")]
    if CLAUDE_BRANCH_ROOT.is_dir() and not CLAUDE_BRANCH_ROOT.is_symlink():
        claude_roots.extend((p, "", "") for p in CLAUDE_BRANCH_ROOT.iterdir()
                            if p.name.startswith(("branch-", "scope-")))
    return codex_roots, claude_roots


def global_history_roots():
    """Return user-level client homes only when the user explicitly imports them."""
    codex = [(USER_ROOT / ".codex", "global", "系统全局")]
    claude = [(USER_ROOT / ".claude", "global", "系统全局")]
    return codex, claude


def history_list(workspace=None, client=None, include_archived=False, *, navigator_models=None,
                 session_id=None, history_ref=None):
    session_history = history_module()
    codex_roots, claude_roots = history_roots()
    rows = session_history.mark_scope(
        session_history.scan_history(codex_roots, claude_roots, workspace=workspace, client=client,
                                     title_only=navigator_models is not None,
                                     session_id=session_id, history_ref=history_ref), "workbench")
    warnings = []
    if navigator_models is not None:
        rows += local_agy_rows(workspace, navigator_models, warnings, include_system=False)
        rows.sort(key=lambda r: r["updated_at"], reverse=True)
    rows = session_history.archive_rows(rows, TEST_ROOT / "history-archive", include_archived)
    rows = session_history.apply_metadata(rows, TEST_ROOT)
    if navigator_models is not None:
        projects = session_history.project_listing(session_history.load_metadata(TEST_ROOT), TEST_ROOT)
        hidden = {p["id"] for p in projects if p["archived"]}
        rows = [r for r in rows if r.get("project_id") not in hidden and r.get("workspace")]
        for row in rows:
            row.pop("preview", None)
    print(json.dumps({"sessions": session_history.public_rows(rows), "warnings": warnings}, ensure_ascii=False))


def global_history_list(workspace=None, client=None, include_archived=False, agy_models=None,
                        *, session_id=None, history_ref=None):
    session_history = history_module()
    codex_roots, claude_roots = global_history_roots()
    workbench_codex, workbench_claude = history_roots()
    rows = session_history.scan_all_history(
        workbench_codex, workbench_claude, codex_roots, claude_roots, workspace=workspace, client=client,
        session_id=session_id, history_ref=history_ref)
    warnings = []
    if agy_models is not None and client in (None, "agy"):
        rows = sorted(rows + local_agy_rows(workspace, agy_models, warnings), key=lambda r: r["updated_at"], reverse=True)
    rows = session_history.archive_rows(rows, TEST_ROOT / "history-archive", include_archived)
    rows = session_history.apply_metadata(rows, TEST_ROOT)
    print(json.dumps({"sessions": session_history.public_rows(rows), "warnings": list(dict.fromkeys(warnings))}, ensure_ascii=False))


def terminal_history_files(pids, client, *, endpoints=None):
    """One process snapshot and one lsof for all PTYs, keyed by the launching PID."""
    if sys.platform != "darwin" or not pids or client not in ("codex", "claude", "agy"):
        return {}
    try:
        table = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,comm="], capture_output=True,
                               text=True, check=True, timeout=3).stdout
        children = {}
        programs = {}
        parents = {}
        installed = (desktop_clients.executable(client) or USER_ROOT / ".local/bin" / client).resolve()
        for line in table.splitlines():
            fields = line.split(None, 2)
            if len(fields) == 3:
                child, parent = map(int, fields[:2])
                children.setdefault(parent, []).append(child)
                parents[child] = parent
                programs[child] = Path(fields[2])
        owners = {}
        paired = {}
        for pid in pids:
            if not isinstance(pid, int) or pid <= 1:
                continue
            layer = [pid]
            visited = set()
            while layer:
                matches = [child for child in layer if child in programs and
                           (programs[child].name == client or programs[child] == installed)]
                if matches:
                    if len(matches) == 1:
                        owners.setdefault(matches[0], set()).add(pid)
                    elif client == "codex" and len(matches) == 2:
                        # Only the per-terminal app-server and TUI may share a
                        # launcher. An arbitrary sibling CLI remains ambiguous.
                        launcher = parents[matches[0]]
                        if launcher == parents[matches[1]] and launcher in visited:
                            alias = codex_live.address(TEST_ROOT, launcher)
                            if alias.is_socket():
                                paired[pid] = alias.resolve()
                                for child in matches:
                                    owners.setdefault(child, set()).add(pid)
                    break
                visited.update(layer)
                layer = [child for parent in layer for child in children.get(parent, []) if child not in visited]
        if not owners:
            return {}
        files = subprocess.run(["/usr/sbin/lsof", "-nP", "-p", ",".join(map(str, owners)), "-Ffan0"],
                               capture_output=True, timeout=4).stdout
    except (OSError, ValueError, subprocess.SubprocessError):
        return {}
    result = {}
    listeners = {}
    writers = {}
    pid = None
    writable = False
    for field in files.split(b"\0"):
        field = field.lstrip(b"\n")
        if field.startswith(b"p"):
            writable = False
            process = int(field[1:]) if field[1:].isdigit() else None
            roots = owners.get(process)
            pid = next(iter(roots)) if roots and len(roots) == 1 else None
        elif field.startswith(b"f"):
            writable = False
        elif field.startswith(b"a"):
            writable = field in (b"aw", b"au")
        if not pid or not writable or not field.startswith(b"n/"):
            continue
        path = Path(os.fsdecode(field[1:]))
        if path == paired.get(pid):
            listeners.setdefault(pid, set()).add(process)
        if ((client == "agy" and path.parent.name == "conversations" and path.suffix == ".db")
                or (client != "agy" and path.suffix == ".jsonl")):
            result.setdefault(pid, set()).add(path)
            if pid in paired and path.name.startswith("rollout-"):
                writers.setdefault(pid, set()).add(process)
    for pid, path in paired.items():
        # The same process must own both the socket and the writable rollout.
        if len(listeners.get(pid, ())) != 1 or writers.get(pid) != listeners[pid]:
            result.pop(pid, None)
        elif endpoints is not None:
            endpoints[pid] = (str(path), next(iter(listeners[pid])))
    return result


def terminal_history_refs(pid, client):
    paths = terminal_history_files([pid], client).get(pid, ())
    return sorted({history_module()._session_ref(client, path) for path in paths})


def terminal_tab_refs(pids, client):
    """Bind only a unique writable conversation file; never guess by mtime."""
    found = {}
    for pid, paths in terminal_history_files(pids, client).items():
        candidates = [p for p in paths if history_module()._valid_id(p.stem)]
        if len(candidates) == 1:
            found[str(pid)] = history_module()._session_ref(client, candidates[0])
    return found


def codex_transcript_target(row, path):
    history = history_module()
    session_id = path.stem[-36:]
    if not history._valid_id(session_id) or not path.name.startswith("rollout-") or path.suffix != ".jsonl":
        return None
    if row.get("global") is True:
        home = USER_ROOT / ".codex"
    else:
        profile = row.get("profile")
        if not profile or profile in (".", "..") or Path(profile).name != profile:
            return None
        home = CODEX_HOME_ROOT / profile
        parts = path.relative_to(home).parts
        if len(parts) > 1 and (parts[0].startswith("branch-") or
                               (len(parts[0]) == 16 and all(c in "0123456789abcdef" for c in parts[0]))):
            home = home / parts[0]
    if not path.is_relative_to(home / "sessions") or path.resolve(strict=True) != path or not path.is_file():
        return None
    if history.branch_usage_context(home, path)[0]:
        return None
    with path.open("rb") as stream:
        header = json.loads(stream.readline(1024 * 1024))
    meta = header.get("payload") if isinstance(header, dict) and header.get("type") == "session_meta" else None
    if (not isinstance(meta, dict) or meta.get("id") != session_id
            or not history._same_workspace(meta.get("cwd"), row.get("workspace", ""))):
        return None
    # A single Codex process can own writable rollouts for the main thread
    # and its agents. A child is never a valid input target on its own.
    source = meta.get("source")
    if isinstance(source, dict) and "subagent" in source:
        agent = source["subagent"]
        spawn = agent.get("thread_spawn") if isinstance(agent, dict) else None
        parent = spawn.get("parent_thread_id") if isinstance(spawn, dict) else None
        if (not history._valid_id(parent) or meta.get("parent_thread_id", parent) != parent
                or meta.get("thread_source", "subagent") != "subagent"):
            return None
        return {"id": session_id, "parent": parent, "session": meta.get("session_id"), "home": home}
    if (meta.get("parent_thread_id") is not None or meta.get("thread_source") == "subagent"
            or source == "subagent" or meta.get("session_id", session_id) != session_id):
        return None
    ref = history._session_ref("codex", path)
    if (row.get("source") and row["source"] != ref) or row.get("fork") == ref:
        return None
    return {"path": str(path), "id": session_id}


def codex_transcript_targets(rows):
    endpoints = {}
    files = terminal_history_files([row["pid"] for row in rows], "codex", endpoints=endpoints)
    result = {}
    for row in rows:
        paths = [p for p in files.get(row["pid"], ()) if p.name.startswith("rollout-")]
        if not paths:
            continue
        try:
            candidates = [codex_transcript_target(row, path) for path in paths]
        except (OSError, RuntimeError, ValueError, TypeError):
            continue
        if any(item is None for item in candidates):
            continue
        roots = [item for item in candidates if "parent" not in item]
        if len(roots) != 1 or len({item["id"] for item in candidates}) != len(candidates):
            continue
        target = roots[0]
        children = [item for item in candidates if "parent" in item]
        if any((child["session"] is not None and child["session"] != target["id"])
               or not Path(target["path"]).is_relative_to(child["home"] / "sessions")
               for child in children):
            continue
        # Prove every other writer descends from this root, including nested
        # subagents. Missing links, cycles and unrelated roots stay ambiguous.
        connected = {target["id"]}
        while children:
            linked = {child["id"] for child in children if child["parent"] in connected}
            if not linked:
                break
            connected.update(linked)
            children = [child for child in children if child["id"] not in linked]
        if not children:
            if row["pid"] in endpoints:
                target["endpoint"] = endpoints[row["pid"]]
            result[row["instance"]] = target
    return result


def _check_handoff(row, turn):
    if not _same_interruption(row["_path"], turn, handoff=True):
        raise RuntimeError("最后一轮尚未保存或已变化，请稍后再试。")


def _same_interruption(path, expected, *, handoff=False):
    """Match the latest turn boundary. Handoffs also accept completed turns."""
    with Path(path).open("rb") as stream:
        length = stream.seek(0, os.SEEK_END)
        start = max(0, length - 256 * 1024)
        stream.seek(start)
        data = stream.read(256 * 1024)
    if not data.endswith(b"\n"):
        return False
    position = length
    for line in reversed(data.splitlines(keepends=True)[int(start > 0):]):
        position -= len(line)
        if b"event_msg" not in line:
            continue
        row = json.loads(line)
        if row.get("type") != "event_msg":
            continue
        event = row["payload"]
        kind = event.get("type")
        if handoff and kind in ("task_complete", "turn_complete", "turn_aborted", "turn_failed"):
            return event.get("turn_id") == expected
        if kind == "turn_aborted":
            return (event.get("turn_id") or f"offset-{position}") == expected
        if kind in ("task_started", "turn_started", "task_complete", "turn_complete",
                    "turn_failed", "thread_rolled_back"):
            return False
    return False


def _queue_projection(token, inputs):
    """Compare normalized image bytes. Never open any path supplied by the queue."""
    text, images = "", []
    if not isinstance(inputs, list) or not 1 <= len(inputs) <= 9:
        return None
    for part in inputs:
        if not isinstance(part, dict):
            return None
        if part.get("type") == "image" and not text and part.get("detail") is None and len(images) < 8:
            url = part.get("url")
            if not isinstance(url, str) or not url.startswith("data:image/") or ";base64," not in url:
                return None
            try:
                data = base64.b64decode(url.split(";base64,", 1)[1], validate=True)
            except ValueError:
                return None
            if not data:
                return None
            images.append(hashlib.sha256(data).hexdigest())
        elif part.get("type") == "text" and not text and not part.get("text_elements"):
            text = part.get("text")
            if not isinstance(text, str) or not text.strip() or "\0" in text or len(text.encode()) > 16384:
                return None
        else:
            return None
    if not text:
        return None
    result = dict(input_id=token, text=text)
    if images:
        result["image_digests"] = images
    return result


def _queue_fingerprint(request, queued_id, projection):
    # The CLI may resize a local image. Bind the exact bytes in its queue/add
    # receipt to this submission so retry never has to reopen the source file.
    parts = [request["thread_id"], request["input_id"], request["text"],
             request.get("attachments", []), queued_id, projection]
    return hashlib.sha256(json.dumps(parts, sort_keys=True).encode()).hexdigest()


def _queue_head(rpc, thread, seq):
    rows = rpc("thread/queue/list", dict(threadId=thread, limit=1), seq)["data"]
    if not rows:
        return None
    item = rows[0]
    projection = _queue_projection(item.get("clientUserMessageId"), item["input"])
    if (not isinstance(item.get("id"), str) or not item["id"]
            or not isinstance(item.get("clientUserMessageId"), str)
            or not history_module()._valid_id(item["clientUserMessageId"])
            or projection is None):
        raise RuntimeError("队首含无法核对的内容，未操作队列。请回到原终端检查。")
    return item["id"], projection


def codex_queue_message(request, *, start_only=False):
    """Submit to the verified TUI's own queue. Never resume a second writer or send PTY keys."""
    if not isinstance(request, dict):
        raise RuntimeError("无效的会话请求。")
    row, thread = request.get("terminal"), request.get("thread_id")
    text, token = request.get("text"), request.get("input_id")
    interrupted = request.get("interrupted_turn_id")
    steer = request.get("steer_turn_id")
    if steer is not None and (start_only or interrupted is not None or not isinstance(steer, str)
                              or not steer.strip() or len(steer) > 128):
        raise RuntimeError("无法确认当前轮次，请刷新对话。")
    if (start_only or interrupted is not None) and (
            not isinstance(interrupted, str) or not interrupted or len(interrupted) > 128):
        raise RuntimeError("无法确认中断的轮次，请刷新对话。")
    if (not isinstance(row, dict) or not isinstance(row.get("pid"), int) or row["pid"] < 2
            or not isinstance(row.get("instance"), str) or not row["instance"]
            or not isinstance(thread, str) or not history_module()._valid_id(thread)
            or not isinstance(token, str) or not history_module()._valid_id(token)):
        raise RuntimeError("请检查会话和消息内容，单次最多 16 KiB。")

    # Don't trust a cached transcript, a user-supplied path or the current UI profile.
    target = codex_transcript_targets([row]).get(row["instance"])
    if not target or target["id"] != thread:
        raise RuntimeError("未确认原会话，消息未发送。请返回终端检查。")
    home = next(p.parent for p in Path(target["path"]).parents if p.name == "sessions")
    endpoint = target.get("endpoint")
    if (request.get("require_live") or steer is not None) and not endpoint:
        raise RuntimeError("未找到原终端的实时连接，消息未发送。")
    if interrupted and not endpoint:
        raise RuntimeError("原终端已中断，当前连接不支持启动队列。消息未发送，请在原终端操作。")
    fingerprint = request.get("queue_fingerprint") if start_only else None
    if fingerprint is not None:
        if not isinstance(fingerprint, str) or len(fingerprint) != 64 or not isinstance(text, str):
            raise RuntimeError("无法确认原消息，请在原终端核对。")
    else:
        import chat_runtime
        try:
            inputs, _ = chat_runtime.compose_input(text, request.get("attachments", []))
        except chat_runtime.AttachmentError as exc:
            raise RuntimeError(str(exc)) from None

    def send(write, receive):
        def rpc(method, params, seq=None):
            packet = dict(method=method, params=params)
            if seq is not None:
                packet["id"] = seq
            write(json.dumps(packet, ensure_ascii=False).encode())
            if seq is None:
                return
            while True:
                reply = receive()
                if "method" in reply or reply.get("id") != seq:
                    continue
                if "error" in reply:
                    raise RuntimeError("Codex 未接受消息。请切回终端检查，或更新支持消息队列的 Codex CLI。")
                return reply["result"]

        info = rpc("initialize", dict(clientInfo=dict(name="agent_workbench", version="1.0"),
                                      capabilities=dict(experimentalApi=True)), 1)
        if Path(info.get("codexHome", "")).resolve() != home:
            raise RuntimeError("Codex 会话目录不匹配，消息未发送。")
        rpc("initialized", {})
        if endpoint:
            loaded = rpc("thread/loaded/list", {}, 3)
            if thread not in loaded["data"]:
                raise RuntimeError("当前终端已切换会话，消息未发送。")
        receipt = dict(thread_id=thread, input_id=token)
        if steer is not None:
            # Bind the input to the actual TUI turn. Never fall back to queue/add on an ambiguous response.
            result = rpc("turn/steer", dict(threadId=thread, expectedTurnId=steer, input=inputs), 2)
            if result.get("turnId") != steer:
                raise RuntimeError("未收到当前轮次的回执，请先在终端核对。")
            return dict(receipt, steered=True)
        if interrupted:
            if not _same_interruption(target["path"], interrupted):
                raise RuntimeError("对话状态已经变化，请刷新后核对原会话。")
            head = _queue_head(rpc, thread, 4)
            if start_only:
                if fingerprint is not None:
                    matches = head and head[1]["input_id"] == token and _queue_fingerprint(request, *head) == fingerprint
                else:
                    matches = head and head[1] == _queue_projection(token, inputs)
                if not matches:
                    raise RuntimeError("队首消息已变化，未启动其他消息。请在原终端核对。")
                queued_id = head[0]
            elif head:
                if "image_digests" in head[1]:
                    raise RuntimeError("队首已有图片，当前草稿已保留。请先在原终端核对并处理。")
                return dict(receipt, paused_head=head[1], queue_notice="有更早的待发消息，已保留当前草稿。")
        if not start_only:
            result = rpc("thread/queue/add", dict(threadId=thread, clientUserMessageId=token,
                                                  input=inputs), 2)
            item = result["queuedSubmission"]
            if item.get("clientUserMessageId") != token or not isinstance(item.get("id"), str) or not item["id"]:
                raise ValueError()
            queued_id = item["id"]
            if len(inputs) > 1:  # Images precede the text part.
                expected = _queue_projection(token, item.get("input"))
                if (not expected or expected["text"] != inputs[-1]["text"]
                        or len(expected.get("image_digests", [])) != len(inputs) - 1):
                    return dict(receipt, queue_notice="消息已入队，无法核对图片。请到原终端检查，勿重复发送。")
                receipt["queue_fingerprint"] = _queue_fingerprint(request, queued_id, expected)
            else:
                expected = _queue_projection(token, inputs)
        if interrupted:
            # Interrupted Codex threads intentionally ignore queue/add. Only
            # start the exact FIFO head on an explicit user gesture. A race
            # with automatic dispatch must never enqueue a second copy.
            try:
                if not start_only and _queue_head(rpc, thread, 5) != (queued_id, expected):
                    return dict(receipt, queue_notice="队列已变化，正在等待原会话确认，请勿重复发送。")
                if not _same_interruption(target["path"], interrupted):
                    return dict(receipt, queue_notice="对话状态已变化，消息已入队，请勿重复发送。")
                started = rpc("thread/queue/start",
                              dict(threadId=thread, queuedSubmissionId=queued_id), 6)
                if not started["turn"]["id"]:
                    raise ValueError()
            except (KeyError, TypeError, AttributeError, ValueError, EOFError, OSError, RuntimeError):
                return dict(receipt, queue_notice="消息已入队，尚未确认启动。可继续发送原消息，请勿重新输入。")
        return receipt

    try:
        if endpoint:
            return codex_live.submit(endpoint, send)
        return _legacy_queue(home, row, send)
    except (KeyError, TypeError, AttributeError, ValueError, EOFError, OSError):
        # Repeating clientUserMessageId is NOT idempotent on current Codex.
        raise RuntimeError("无法确认是否已排队，请先在终端核对，避免重复发送。") from None


def _legacy_queue(home, row, send):
    """Existing standalone and system CLIs share their queue on disk."""
    executable = CODEX if CODEX.is_file() else shutil.which("codex")
    if not executable:
        raise RuntimeError("找不到 Codex CLI，请返回终端。")
    env = {k: os.environ[k] for k in ("PATH", "LANG", "TMPDIR", "USER", "LOGNAME") if k in os.environ}
    env.update(HOME=str(USER_ROOT), CODEX_HOME=str(home))
    args = [str(executable), "app-server", "--listen", "stdio://"]
    # The queue is shared via CODEX_HOME. No credentials or message text on the command line.
    import threading
    with subprocess.Popen(args, env=env, cwd=row["workspace"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        def write(packet):
            process.stdin.write(packet + b"\n")
            process.stdin.flush()

        timeout = threading.Timer(12, process.kill)
        timeout.start()
        try:
            return send(write, lambda: json.loads(process.stdout.readline(codex_live.MAX_QUEUE_PACKET)))
        finally:
            try:
                process.stdin.close()
            except OSError:
                pass
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            timeout.cancel()


def archive_history_from_stdin():
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict) or not isinstance(payload.get("archived"), bool):
        raise RuntimeError("归档请求格式不正确。")
    session_history = history_module()
    if payload.get("client") == "agy":
        row = next((r for r in local_agy_rows() if r["history_ref"] == payload.get("history_ref")
                    and r["id"] == payload.get("history_id")), None)
        if row is None:
            raise RuntimeError("找不到原 Antigravity 会话。")
    else:
        codex_roots, claude_roots = history_roots()
        global_codex, global_claude = global_history_roots()
        row = session_history.resolve_history(payload.get("history_ref"), payload.get("history_id"), payload.get("client"),
                                              codex_roots + global_codex, claude_roots + global_claude)
    session_history.set_archived(row, TEST_ROOT / "history-archive", payload["archived"])
    print(json.dumps({"archived": payload["archived"]}))


def history_metadata_from_stdin(action: str):
    payload = json.load(sys.stdin)
    if not isinstance(payload, dict):
        raise RuntimeError("历史整理请求格式不正确。")
    import fcntl
    TEST_ROOT.mkdir(parents=True, mode=0o700, exist_ok=True)
    with (TEST_ROOT / ".history-metadata.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        write_history_metadata(action, payload)


def write_history_metadata(action, payload):
    session_history = history_module()
    if action == "rename":
        session_history.rename_session(payload.get("history_ref"), payload.get("title"), TEST_ROOT)
        print(json.dumps({"history_ref": payload.get("history_ref"), "title": payload.get("title").strip()}, ensure_ascii=False))
        return
    if action == "project-create":
        project = session_history.create_project(payload.get("name"), payload.get("parent_id"), TEST_ROOT)
        print(json.dumps(project, ensure_ascii=False))
        return
    if action == "project-rename":
        project = session_history.rename_project(payload.get("project_id"), payload.get("name"), TEST_ROOT)
        print(json.dumps(project, ensure_ascii=False))
        return
    if action == "project-archive":
        session_history.set_project_archived(payload.get("project_id"), payload.get("archived"), TEST_ROOT)
        print(json.dumps({"archived": payload["archived"]}))
        return
    if action == "project-delete":
        session_history.delete_project(payload.get("project_id"), TEST_ROOT)
        print(json.dumps({"deleted": payload.get("project_id")}))
        return
    if action == "project-assign":
        session_history.assign_session_project(payload.get("history_ref"), payload.get("project_id"), TEST_ROOT)
        print(json.dumps({"history_ref": payload.get("history_ref"), "project_id": payload.get("project_id")}))
        return
    raise RuntimeError("未知的历史整理操作。")


def history_projects(include_archived=False):
    history = history_module()
    projects = history.project_listing(history.load_metadata(TEST_ROOT), TEST_ROOT)
    print(json.dumps({"projects": [p for p in projects if include_archived or not p["archived"]]}, ensure_ascii=False))


def launch_history(history_ref, session_id, client, profile_id, model, workspace_value,
                   gateway_value=None, include_global=False, *, original=False, force_fork=False,
                   permission_mode="restricted", reasoning_effort=None, check_only=False, finished_turn=None):
    agent_reasoning.normalize(reasoning_effort)
    session_history = history_module()
    codex_roots, claude_roots = history_roots()
    if include_global:
        global_codex, global_claude = global_history_roots()
        codex_roots += global_codex
        claude_roots += global_claude
    row = session_history.resolve_history(
        history_ref, session_id, client, codex_roots, claude_roots, workspace=workspace_value)
    workspace = Path(workspace_value or row["workspace"]).expanduser()
    try:
        workspace = workspace.resolve(strict=True)
    except OSError:
        raise RuntimeError("原项目目录不存在或无法访问；请在历史记录中重新选择目录。") from None
    if not workspace.is_dir():
        raise RuntimeError("工作目录必须是文件夹。")
    if not row["workspace"] or workspace != Path(row["workspace"]).resolve():
        raise RuntimeError("恢复必须使用这条会话所属的项目目录；请从该目录的历史列表重新选择。")
    if original:
        profile_id = row["profile_id"]
        model = row["_configured_model"]
    profile, key, gateway, is_route = resolve_profile_or_route(profile_id, None)
    if not isinstance(model, str) or not model.strip() or len(model) > 250 or any(c in model for c in "\0\r\n"):
        raise RuntimeError("无法识别原模型；可从当前项目的历史创建分支。" if original else "目标模型无效。")
    stored_gateway = profile["gateway"]
    if gateway_value and not is_route and normalize_gateway(gateway_value) != stored_gateway:
        raise RuntimeError("目标网关已变更；请刷新配置后重新确认。")

    executable = CODEX if client == "codex" else CLAUDE
    if not executable.is_file():
        raise RuntimeError("未找到对应客户端；没有恢复会话。")
    fingerprint = "route" if is_route else session_history.key_fingerprint(key)
    matches = session_history.can_resume_in_place(row, profile_id, model, stored_gateway, fingerprint)
    if original and not matches:
        raise RuntimeError("无法确认原 Key 或网关仍可用；可从当前项目的历史创建分支。")
    if finished_turn:
        _check_handoff(row, finished_turn)
    if check_only:
        return 0
    same_config = matches and not force_fork
    if same_config:
        home, seed = Path(row["_home"]), Path(row["_path"])
    else:
        parent = CODEX_HOME_ROOT / profile_id if client == "codex" else CLAUDE_BRANCH_ROOT
        home, seed = session_history.stage_branch(row, parent, profile_id, profile["name"], model, stored_gateway, fingerprint)
    print("恢复方式：" + ("原地续接（保留原会话 ID）" if same_config else "独立分支（保留来源会话）"), flush=True)
    try:
        if client == "codex":
            if not same_config or is_route:
                codex_config(profile_id, model, gateway, workspace, branch_home=home, reasoning_effort=reasoning_effort, stored_gateway=stored_gateway)
            environment = codex_environment(home, key, gateway)
            command = build_codex_command(model, workspace, "resume", session_id, fork_history=not same_config,
                                          permission_mode=permission_mode, reasoning_effort=reasoning_effort)
            command += tool_args(home, "codex") or []
            status = codex_live.launch(TEST_ROOT, command, environment, workspace)
            if status is not None:
                return status
        else:
            if not (home / "settings.json").exists():
                private_write(home / "settings.json", "{}\n")
            command, environment = build_launch(key, model, workspace=workspace, gateway=gateway,
                                               config_dir=home, isolated_branch=True, permission_mode=permission_mode, reasoning_effort=reasoning_effort)
            command += ["--resume", session_id]
            if not same_config:
                command += ["--fork-session"]
        with subprocess.Popen(command, cwd=workspace, env=environment) as child:
            # The CLI owns terminal interrupts; keep the wrapper alive to remove its input copy.
            previous = signal.signal(signal.SIGINT, signal.SIG_IGN)
            try:
                return child.wait()
            finally:
                signal.signal(signal.SIGINT, previous)
    finally:
        # Codex paginated history references its input rollouts from the new session.
        if client == "claude" and not same_config:
            seed.unlink(missing_ok=True)


def launch_codex_profile(profile_id, model, workspace_value, session_mode, gateway_value=None, permission_mode="restricted", reasoning_effort=None, chat=False):
    agent_reasoning.normalize(reasoning_effort)
    profile, key, gateway, is_route = resolve_profile_or_route(profile_id, gateway_value)
    workspace = Path(workspace_value).expanduser()
    try:
        workspace = workspace.resolve(strict=True)
    except OSError:
        raise RuntimeError("工作目录不存在或无法访问。") from None
    if not workspace.is_dir():
        raise RuntimeError("工作目录必须是文件夹。")
    if session_mode not in {"new", "continue", "resume"}:
        raise RuntimeError("会话方式无效。")
    validate_model_id(model)
    if not CODEX.is_file():
        raise RuntimeError("请到「更新与客户端」安装 Codex。")
    stored_gateway = profile["gateway"] if is_route else gateway
    fingerprint = "route" if is_route else history_module().key_fingerprint(key)
    codex_home = codex_config(profile_id, model, gateway, workspace,
                              fingerprint=fingerprint, reasoning_effort=reasoning_effort, stored_gateway=stored_gateway)
    remember_workspace(workspace)
    save_last_launch(profile, model, workspace, session_mode, "codex", MANAGER_LAST_LAUNCH)
    environment = codex_environment(codex_home, key, gateway)
    command = build_codex_command(model, workspace, session_mode, permission_mode=permission_mode, reasoning_effort=reasoning_effort)
    command += tool_args(codex_home, "codex") or []
    if chat:
        import chat_runtime
        return chat_runtime.run(command, environment, str(workspace))
    status = codex_live.launch(TEST_ROOT, command, environment, workspace)
    if status is not None:
        return status
    os.chdir(workspace)
    os.execve(CODEX, command, environment)


def choose_profile():
    profiles = load_profiles()
    if not profiles:
        raise RuntimeError("还没有保存本机调用 Key；请先选菜单 1 或 6。")
    print("\n选择本机调用 Key：")
    for number, profile in enumerate(profiles, 1):
        print(str(number) + ". " + profile["name"])
    choice = input("编号：").strip()
    if not choice.isdigit() or not 1 <= int(choice) <= len(profiles):
        raise RuntimeError("Key 编号无效。")
    return profiles[int(choice) - 1]


def choose_model(profile):
    key = read_profile_key(profile)
    models = model_catalog(key, profile["gateway"], model_catalog_url=profile.get("model_catalog_url", ""))["models"]
    if not models:
        model = input("此网关未提供模型目录，请输入模型 ID：").strip()
        if not model or len(model) > 250 or any(c in model for c in "\0\r\n"):
            raise RuntimeError("模型 ID 无效。")
        return key, model
    print("\n" + profile["name"] + " 可用模型（网关返回的模型目录）：")
    for number, model in enumerate(models, 1):
        print(str(number) + ". " + model)
    choice = input("输入模型编号或完整模型名：").strip()
    if choice.isdigit() and 1 <= int(choice) <= len(models):
        return key, models[int(choice) - 1]
    if choice in models:
        return key, choice
    raise RuntimeError("该模型不在所选 Key 的白名单中；没有启动 Claude。")


def load_workspaces():
    paths = [str(WORKSPACE.resolve())]
    if WORKSPACE_INDEX.is_file():
        data = json.loads(WORKSPACE_INDEX.read_text())
        if not isinstance(data, list) or any(not isinstance(item, str) for item in data):
            raise RuntimeError("最近使用的目录索引损坏，已停止且未修改。")
        for item in data:
            path = Path(item).expanduser()
            if path.is_dir():
                resolved = str(path.resolve())
                if resolved not in paths:
                    paths.append(resolved)
    return paths


def remember_workspace(path):
    paths = [str(path)]
    if WORKSPACE_INDEX.is_file():
        data = json.loads(WORKSPACE_INDEX.read_text())
        if not isinstance(data, list) or any(not isinstance(item, str) for item in data):
            raise RuntimeError("最近使用的目录索引损坏，已停止且未修改。")
        paths.extend(item for item in data if item != str(path))
    private_write(WORKSPACE_INDEX, json.dumps(paths[:12], ensure_ascii=False, indent=2) + "\n")


def choose_workspace():
    paths = load_workspaces()
    print("\n选择 Claude 工作目录（会话按目录区分）：")
    for number, path in enumerate(paths, 1):
        print(str(number) + ". " + path)
    print("0. 输入其他目录路径")
    choice = input("编号：").strip()
    if choice == "0":
        raw_path = input("粘贴目录完整路径：").strip().strip("\"").strip("'")
        path = Path(raw_path).expanduser()
        try:
            path = path.resolve(strict=True)
        except OSError:
            raise RuntimeError("目录不存在或无法访问；没有启动 Claude。") from None
        if not path.is_dir():
            raise RuntimeError("所选路径不是文件夹；没有启动 Claude。")
    elif choice.isdigit() and 1 <= int(choice) <= len(paths):
        path = Path(paths[int(choice) - 1])
    else:
        raise RuntimeError("目录编号无效；没有启动 Claude。")
    remember_workspace(path)
    print("Claude 工作目录：" + str(path))
    return path


def choose_session_mode():
    print("\n会话：")
    print("1. 新建会话")
    print("2. 继续此目录最近的会话")
    print("3. 从此目录的会话列表中恢复")
    choice = input("编号：").strip()
    if choice == "1":
        return "new"
    if choice not in {"2", "3"}:
        raise RuntimeError("会话选项无效；没有启动 Claude。")
    print("恢复会话会把该会话的历史上下文发送给所选配置对应的服务商。")
    if input("确认恢复？输入 Y 继续：").strip().lower() != "y":
        raise RuntimeError("已取消恢复；原会话未修改。")
    return "continue" if choice == "2" else "resume"


def load_last_launch(path=LAST_LAUNCH):
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text())
    except (ValueError, OSError):
        return None
    if not isinstance(data, dict):
        return None
    if not all(isinstance(data.get(name), str) for name in ("profile_id", "model", "workspace", "session_mode")):
        return None
    if data["session_mode"] not in {"new", "continue", "resume"}:
        return None
    return data


def save_last_launch(profile, model, workspace, session_mode, client="claude", path=LAST_LAUNCH):
    private_write(path, json.dumps({
        "client": client,
        "profile_id": profile["id"],
        "model": model,
        "workspace": str(workspace),
        "session_mode": session_mode,
    }, ensure_ascii=False, indent=2) + "\n")


def quick_launch():
    previous = load_last_launch()
    if previous:
        profiles = {profile["id"]: profile for profile in load_profiles()}
        profile = profiles.get(previous["profile_id"])
        workspace = Path(previous["workspace"])
        if profile and workspace.is_dir():
            key = read_profile_key(profile)
            if previous["model"]:
                mode_label = {"new": "新会话", "continue": "继续最近会话", "resume": "打开会话选择器"}[previous["session_mode"]]
                print("\n上次配置：" + profile["name"] + " / " + previous["model"])
                print("工作目录：" + str(workspace))
                print("会话方式：" + mode_label)
                print("回车快速启动；输入 c 更改；输入 q 取消。")
                choice = input("请选择：").strip().lower()
                if choice == "q":
                    return 0
                if choice == "":
                    if previous["session_mode"] in {"continue", "resume"}:
                        print("这会把所选会话历史提供给当前 Key/上游模型。")
                        if input("确认继续？输入 Y：").strip().lower() != "y":
                            print("已取消；没有启动 Claude。")
                            return 0
                    return launch(previous["model"], selected_key=key, selected_name=profile["name"],
                                  workspace=workspace, session_mode=previous["session_mode"], gateway=profile["gateway"])
                if choice != "c":
                    print("请输入回车、c 或 q。")
                    return 0
            else:
                print("上次没有记录模型 ID，请重新选择。")
        else:
            print("上次 Key 或工作目录不可用，请重新选择。")
    profile = choose_profile()
    key, model = choose_model(profile)
    workspace = choose_workspace()
    session_mode = choose_session_mode()
    save_last_launch(profile, model, workspace, session_mode)
    return launch(model, selected_key=key, selected_name=profile["name"],
                  workspace=workspace, session_mode=session_mode, gateway=profile["gateway"])


class NoModelListRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def close_http_error(exc):
    # Test doubles and some urllib handlers do not provide a closable response body.
    if getattr(exc, "fp", None) is not None:
        exc.close()


def catalog_opener(url):
    proxy = gateway_proxy(url, os.environ)
    if proxy and "://" in proxy and not proxy.lower().startswith("http://"):
        raise RuntimeError("模型列表需要 HTTP 代理，请检查 HTTPS_PROXY 或系统代理设置。")
    return build_opener(ProxyHandler({"https": proxy} if proxy else {}), NoModelListRedirect())


def fetch_models(key, gateway=None, model_catalog_url="", *, effort_levels=None):
    if gateway is None and not model_catalog_url:
        model_catalog_url = default_model_catalog_url()
    gateway = gateway or gateway_url()
    headers = {"User-Agent": "agent-workbench-metadata/1.0"}
    for url in gateway_model_urls(gateway, model_catalog_url):
        opener = catalog_opener(url)
        try:
            try:
                response = opener.open(Request(url + "?limit=1000", headers={
                    **headers, "x-api-key": key, "anthropic-version": "2023-06-01",
                }), timeout=12)
            except HTTPError as exc:
                if exc.code not in (401, 403):
                    raise
                close_http_error(exc)
                response = opener.open(Request(url, headers={**headers, "Authorization": "Bearer " + key}), timeout=12)
            with response:
                payload = json.load(response)
        except HTTPError as exc:
            close_http_error(exc)
            if exc.code in (404, 405, 501):
                continue
            if 300 <= exc.code < 400:
                raise RuntimeError("模型列表接口要求重定向，请填写服务的最终地址。") from None
            raise RuntimeError("网关模型列表读取失败：HTTP " + str(exc.code)) from None
        except (URLError, OSError) as exc:
            reason = getattr(exc, "reason", exc)
            if isinstance(reason, TimeoutError):
                raise RuntimeError("连接网关超时，请检查网络和 HTTPS 代理设置。") from None
            if isinstance(reason, socket.gaierror):
                raise RuntimeError("无法解析网关或代理域名，请检查地址和 DNS。") from None
            if isinstance(reason, ssl.SSLError):
                raise RuntimeError("网关 TLS 连接失败，请检查证书和 HTTPS 代理设置。") from None
            raise RuntimeError("无法连接网关，请检查地址、网络、代理和服务状态。") from None
        except (ValueError, TypeError):
            raise RuntimeError("模型列表不是预期的 JSON，请检查网关地址。") from None
        rows = payload.get("data", payload.get("models")) if isinstance(payload, dict) else None
        if not isinstance(rows, list):
            raise RuntimeError("网关没有返回有效模型列表；可取消读取列表后保存并手动填写模型 ID。")
        models = set()
        for row in rows:
            if not isinstance(row, dict):
                continue
            name = row.get("id") or row.get("name")
            if not isinstance(name, str) or not name.strip():
                continue
            models.add(name)
            if effort_levels is not None:
                levels = agent_reasoning.catalog_levels(row)
                if levels is not None:
                    effort_levels[name] = levels
        return sorted(models)
    raise ModelCatalogUnavailable("网关未提供模型列表接口。")


def setup_key():
    if not sys.stdin.isatty():
        raise RuntimeError("请在你自己的终端或桌面测试入口中运行 setup；密钥输入会隐藏。")
    print("请填写当前默认 API 地址对应的调用 Key。")
    print("输入不显示。本步骤仅查询模型列表，不调用模型。")
    key = getpass.getpass("本机免费调用 Key：").strip()
    if not key or len(key) > 4096 or any(c.isspace() for c in key) or key[:1] in {"'", '"'}:
        raise RuntimeError("格式不正确；请粘贴完整 Key，不带引号、空格或换行。")
    models = fetch_models(key)
    if DEFAULT_MODEL not in models:
        raise RuntimeError("此 Key 的模型列表没有 " + DEFAULT_MODEL + "，因此没有保存。请核对是否选了免费调用 Key。")
    prepare_isolated_config()
    private_write(KEY_FILE, key + "\n")
    if KEY_FILE.stat().st_mode & 0o077:
        raise RuntimeError("密钥文件权限校验失败；请删除该文件后重试。")
    private_write(TEST_ROOT / "model-list-check.json", json.dumps({"checked_at": time.strftime("%Y-%m-%d %H:%M:%S%z"), "gateway": gateway_url(), "model_count": len(models), "models": models, "inference_sent": False}, ensure_ascii=False, indent=2) + "\n")
    print("已保存到本机私有文件（权限 600）。模型列表校验通过，共 " + str(len(models)) + " 个。")
    print("尚未发起推理。可以回聊天告诉我“密钥已填”，或选择菜单中的连通性测试。")


def build_launch(key, model, smoke=False, workspace=None, session_mode="new", gateway=None, config_dir=None,
                 isolated_branch=False, permission_mode="restricted", reasoning_effort=None):
    effort_args = agent_reasoning.arguments("claude", reasoning_effort)
    gateway = normalize_gateway(gateway) if gateway else gateway_url()
    environment = dict(os.environ)
    for name in list(environment):
        if name.startswith("ANTHROPIC_") or name in {
            "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK",
            "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "DEBUG",
        }:
            environment.pop(name, None)
    environment.pop("MAX_THINKING_TOKENS", None)
    environment.pop("CLAUDE_CODE_EFFORT_LEVEL", None)
    apply_gateway_network(environment, gateway)
    environment.update({
        "CLAUDE_CONFIG_DIR": str(config_dir or CONFIG_DIR),
        "ANTHROPIC_BASE_URL": gateway_claude_base(gateway),
        # Installed Claude's --bare mode reads API_KEY, not AUTH_TOKEN/OAuth/keychain.
        "ANTHROPIC_API_KEY": key,
        "ANTHROPIC_MODEL": model,
        "ANTHROPIC_DEFAULT_OPUS_MODEL": model,
        "ANTHROPIC_DEFAULT_SONNET_MODEL": model,
        "ANTHROPIC_DEFAULT_HAIKU_MODEL": model,
        "ANTHROPIC_SMALL_FAST_MODEL": model,
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1",
        "DISABLE_AUTOUPDATER": "1",
    })
    settings = config_dir / "settings.json" if isolated_branch else SETTINGS
    mcp = '{"mcpServers":{}}' if isolated_branch else str(EMPTY_MCP)
    command = [str(CLAUDE), "--bare", "--setting-sources", "user", "--settings", str(settings),
               "--model", model,
               "--append-system-prompt", "全程使用简体中文。", *effort_args]
    command += (tool_args(config_dir or CONFIG_DIR, "claude") if not smoke else None) or ["--strict-mcp-config", "--mcp-config", mcp]
    if smoke:
        environment["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] = "256"
        command += ["--print", "--no-session-persistence", "--tools", "", "--",
                    "只回复：本机网关已连通。不要调用工具，不要读取文件，不要执行命令。"]
    else:
        command += ["--add-dir", str(workspace or WORKSPACE), *agent_permission_args("claude", permission_mode)]
        if session_mode == "continue":
            command.append("--continue")
        elif session_mode == "resume":
            command.append("--resume")
        elif session_mode != "new":
            raise RuntimeError("会话选项无效；没有启动 Claude。")
    return command, environment


def launch(model, smoke=False, selected_key=None, selected_name=None, workspace=None, session_mode="new", gateway=None,
           config_dir=None, permission_mode="restricted", reasoning_effort=None, session_id=None):
    if not CLAUDE.is_file():
        raise RuntimeError("请到「更新与客户端」安装 Claude Code。")
    key = selected_key if selected_key is not None else read_key()
    gateway = normalize_gateway(gateway) if gateway else gateway_url()
    validate_model_id(model)
    prepare_isolated_config()
    cwd = workspace or WORKSPACE
    command, environment = build_launch(key, model, smoke, cwd, session_mode, gateway,
                                        config_dir=config_dir, isolated_branch=config_dir is not None,
                                        permission_mode=permission_mode, reasoning_effort=reasoning_effort)
    if session_id is not None:
        if smoke or session_mode != "new":
            raise RuntimeError("只有新建 Claude 会话可指定新的会话 ID。")
        command += ["--session-id", str(uuid.UUID(session_id))]
    if selected_name:
        print("本机调用 Key：" + selected_name, flush=True)
    print("网关：" + gateway + "；模型：" + model, flush=True)
    print("Claude 工作目录：" + str(cwd), flush=True)
    if smoke:
        print("现在将发起单轮模型请求，禁用工具，不加载原有项目、插件、MCP 或钩子。", flush=True)
        started = time.monotonic()
        try:
            result = subprocess.run(command, env=environment, cwd=cwd, capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            raise RuntimeError("请求超过 120 秒，已停止本次客户端测试；请查看服务商的用量记录。") from None
        stdout = result.stdout.replace(key, "[密钥已隐藏]")
        stderr = result.stderr.replace(key, "[密钥已隐藏]")
        private_write(TEST_ROOT / "latest-smoke.json", json.dumps({"model": model, "gateway": gateway_url(), "exit_code": result.returncode, "duration_seconds": round(time.monotonic()-started, 2), "stdout": stdout, "stderr": stderr}, ensure_ascii=False, indent=2) + "\n")
        if stdout.strip(): print(stdout.strip())
        if stderr.strip(): print(stderr.strip(), file=sys.stderr)
        return result.returncode
    os.chdir(cwd)
    os.execve(CLAUDE, command, environment)


def status():
    prepare_isolated_config()
    latest = TEST_ROOT / "latest-backup.txt"
    if not latest.is_file() and (LEGACY_CLIENT_ROOT / "latest-backup.txt").is_file():
        latest = LEGACY_CLIENT_ROOT / "latest-backup.txt"
    backup = Path(latest.read_text().strip()) if latest.is_file() else None
    checks = {}
    if backup and (backup / "manifest.json").is_file():
        manifest = json.loads((backup / "manifest.json").read_text())
        for row in manifest.get("files", []):
            source = Path(row["source"])
            checks[str(source)] = source.is_file() and hashlib.sha256(source.read_bytes()).hexdigest() == row["sha256"]
        for row in manifest.get("entrypoints", []):
            source = Path(row["path"])
            checks[str(source)] = source.is_symlink() and os.readlink(source) == row["target"] if row["symlink"] else source.is_file()
    print(json.dumps({"gateway": gateway_url(), "default_model": DEFAULT_MODEL, "key_saved": KEY_FILE.is_file(),
                      "additional_key_profiles": [profile["name"] for profile in load_profiles() if profile["id"] != "free"],
                      "last_launch": load_last_launch(),
                      "isolated_settings_ready": SETTINGS.is_file() and EMPTY_MCP.is_file(),
                      "config_directory": str(CONFIG_DIR), "workspaces": load_workspaces(), "backup": str(backup) if backup else None,
                      "original_file_checks": checks, "all_originals_unchanged": all(checks.values()) if checks else None}, ensure_ascii=False, indent=2))


def plan(model):
    command, environment = build_launch("<not-a-real-key>", model, workspace=WORKSPACE)
    print(json.dumps({"command": command, "base_url": environment["ANTHROPIC_BASE_URL"],
                      "config_directory": environment["CLAUDE_CONFIG_DIR"], "auth_variable": "ANTHROPIC_API_KEY",
                      "legacy_auth_token_removed": "ANTHROPIC_AUTH_TOKEN" not in environment,
                      "model": model, "workspace": str(WORKSPACE), "session_mode": "new",
                      "all_tier_models_pinned": all(environment[name] == model for name in ("ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL")),
                      "inference_sent": False}, ensure_ascii=False, indent=2))


def menu():
    while True:
        print("\nClaude 本机网关（独立入口；原来的 claude、Codex 不变）")
        print("1  填入/更新本机免费调用 Key（隐藏输入，只查询模型列表）")
        print("2  查看配置、备份和原文件校验（不调用模型）")
        print("3  快速启动 Claude（回车沿用上次配置；c 切换）")
        print("4  单轮连通性测试（选择 Key 和模型；会调用模型，禁用工具）")
        print("5  查看某把 Key 的可用模型（不调用模型）")
        print("6  添加其他本机调用 Key（只查询白名单，不调用模型）")
        print("0  退出")
        choice = input("请选择：").strip()
        try:
            if choice == "0": return 0
            if choice == "1": setup_key()
            elif choice == "2": status()
            elif choice == "3":
                return quick_launch()
            elif choice == "4":
                profile = choose_profile()
                key, model = choose_model(profile)
                launch(model, True, selected_key=key, selected_name=profile["name"], gateway=profile["gateway"])
            elif choice == "5":
                profile = choose_profile()
                print("\n".join(fetch_models(read_profile_key(profile), profile["gateway"], profile.get("model_catalog_url", ""))))
            elif choice == "6": add_profile_key()
            else: print("请输入 0 至 6。")
        except (RuntimeError, ValueError, OSError) as exc:
            print("未完成：" + str(exc), file=sys.stderr)


def _require_unused_rollout(handle):
    """Require a successful scan, including our own descriptor, before restoring."""
    try:
        result = subprocess.run(["/usr/sbin/lsof", "-nP", "-Fpa", "--", handle.name],
                                capture_output=True, check=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        raise RuntimeError("未能确认原会话是否空闲，请稍后再试。") from None
    fields = result.stdout.splitlines()
    if b"p%d" % os.getpid() not in fields or any(field.startswith(b"a") and field != b"ar" for field in fields):
        raise RuntimeError("这条对话仍在使用。请等本轮结束并关闭原标签，再执行同一条命令。")


def open_external_codex(ref, thread, pid=0, *, system=False):
    """A copied command refers to one local history record. Never inherit an arbitrary CODEX_HOME."""
    import fcntl
    history = history_module()
    roots, _ = global_history_roots() if system else history_roots()
    row = history.resolve_history(ref, thread, "codex", roots, [])
    path, home = Path(row["_path"]), Path(row["_home"])
    workspace = row["workspace"]
    if not workspace or not Path(workspace).is_absolute() or not Path(workspace).is_dir():
        raise RuntimeError("原项目目录不可用，请在工作台核对。")
    binding = {"pid": pid, "instance": "external", "profile": row["profile_id"],
               "global": system, "workspace": workspace, "source": ref}
    confirmed = codex_transcript_target(binding, path)
    if not confirmed or confirmed.get("path") != str(path) or confirmed["id"] != thread:
        raise RuntimeError("未能确认原会话，已取消接续。")
    if pid > 1 and not system:
        target = codex_transcript_targets([binding]).get("external")
        if target and target.get("endpoint") and target["id"] == thread and target["path"] == str(path):
            endpoint, _ = target["endpoint"]
            codex_live.verify_join(target)
            env = dict(os.environ, CODEX_HOME=str(home))
            for name in ("CODEX_SQLITE_HOME", "OPENAI_API_KEY", "OPENAI_BASE_URL", "WORKBENCH_GATEWAY_KEY", "CCH_API_KEY"):
                env.pop(name, None)
            print("正在连接原终端。请保留工作台标签，两边共用同一条对话。", flush=True)
            os.chdir(workspace)
            os.execve(CODEX, [str(CODEX), "--remote", "unix://" + str(endpoint), "resume", thread,
                               "--cd", workspace, "--no-alt-screen"], env)
            return
    with path.open("rb") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise RuntimeError("另一个终端已在接续此会话。") from None
        _require_unused_rollout(handle)
        if system:
            os.chdir(workspace)
            os.set_inheritable(handle.fileno(), True)
            os.execvpe("codex", ["codex", "resume", thread, "--cd", workspace],
                       dict(os.environ, CODEX_HOME=str(home)))
            return
        print("将使用原账号和项目恢复历史，默认限制联网并按需审批。", flush=True)
        if row["profile_id"] == OFFICIAL_CODEX:
            return launch_official_codex(workspace, ref, thread)
        return launch_history(ref, thread, "codex", None, None, workspace, original=True)


def serve_route_proxy():
    rm = route_module()
    prepare_isolated_config()

    def resolve_profile(pid):
        prof = next((item for item in load_profiles() if item["id"] == pid), None)
        if prof is None:
            return None
        try:
            key = read_profile_key(prof)
        except Exception:
            return None
        return {"id": prof["id"], "name": prof["name"], "gateway": prof["gateway"], "key": key}

    coord = rm.RouteCoordinator(lambda: rm.load_routes(TEST_ROOT), resolve_profile)
    server = rm.RouteProxyServer(coord).start()
    rt_path = rm.runtime_file(TEST_ROOT)
    info = {
        "pid": os.getpid(),
        "port": server.port,
        "client_token": server.client_token,
        "control_token": server.control_token,
    }
    rm._private_write_json(rt_path, info)
    print(json.dumps(info), flush=True)
    stop_event = threading.Event()

    def handle_signal(_sig, _frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    def watch_stdin():
        try:
            for _ in sys.stdin:
                pass
        finally:
            stop_event.set()

    import threading
    threading.Thread(target=watch_stdin, daemon=True).start()
    try:
        while not stop_event.wait(0.5):
            pass
    finally:
        server.stop()
        try:
            if rt_path.is_file():
                current = json.loads(rt_path.read_text(encoding="utf-8"))
                if current.get("pid") == os.getpid():
                    rt_path.unlink(missing_ok=True)
        except Exception:
            pass
    return 0


def main():
    parser = argparse.ArgumentParser(description="独立启动 Claude / Codex，不修改原客户端配置")
    parser.add_argument("action", nargs="?", default="menu", choices=[
        "clients-list", "clients-install", "menu", "setup", "status", "models", "plan", "chat", "smoke", "usage",
        "profile-pricing", "save-pricing-source-stdin",
        "gui-state", "terminal-history-refs", "history-list", "history-list-global", "history-archive-stdin", "history-rename-stdin", "history-projects", "history-project-archive-stdin", "history-project-create-stdin", "history-project-rename-stdin", "history-project-delete-stdin", "history-project-assign-stdin", "history-launch", "history-import-launch", "history-resume-original",
        "profile-models", "add-profile-stdin", "remove-profile", "set-gateway-stdin",
        "set-profile-gateway-stdin", "replace-profile-key-stdin", "project-navigator-stdin", "terminal-tab-refs-stdin",
        "routes-list", "route-save-stdin", "route-delete", "route-proxy-serve",
        "vault-snapshot-export", "vault-snapshot-apply-stdin",
        "launch", "codex-launch", "agy-launch", "agy-history",
        "tools-get", "tools-save", "tools-import",
        "screen-probe", "codex-open", "codex-transcripts-stdin", "codex-queue-stdin", "codex-queue-start-stdin", "codex-official-status",
        "codex-official-login", "codex-official-logout", "codex-official-launch",
    ])
    parser.add_argument("--terminal-pid", type=int, default=0)
    parser.add_argument("--system-history", action="store_true")
    parser.add_argument("--chat", action="store_true")
    parser.add_argument("--check-resume", action="store_true")
    parser.add_argument("--finished-turn")
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--profile-id")
    parser.add_argument("--workspace")
    parser.add_argument("--session-mode", choices=["new", "continue", "resume"], default="new")
    parser.add_argument("--gateway-url")
    parser.add_argument("--history-ref")
    parser.add_argument("--include-archived", action="store_true")
    parser.add_argument("--session-id")
    parser.add_argument("--client", choices=["codex", "claude", "agy"])
    parser.add_argument("--client-progress", action="store_true")
    parser.add_argument("--include-agy", action="store_true")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--fork-history", action="store_true")
    parser.add_argument("--permission-mode", choices=["restricted", "standard", "full", "dangerous"], default="restricted")
    parser.add_argument("--reasoning-effort", choices=["default", *agent_reasoning.LEVELS])
    parser.add_argument("--agy-permission", choices=["standard", "restricted", "dangerous"], default="standard")
    parser.add_argument("--agy-protocol", choices=["openai", "genai"], default="openai")
    arguments = parser.parse_args()
    if arguments.chat and (arguments.action not in {"codex-launch", "codex-official-launch"}
                           or arguments.session_mode != "new" or arguments.history_ref
                           or arguments.session_id or arguments.fork_history
                           or arguments.client not in (None, "codex")):
        parser.error("图形对话目前只支持在工作台新建 Codex 会话。")
    if (arguments.check_resume or arguments.finished_turn) and (arguments.action not in ("history-resume-original", "codex-official-launch")
                                   or not arguments.history_ref or not arguments.session_id or arguments.chat):
        parser.error("请指定原会话以检查接续条件。")
    if arguments.action in ("clients-list", "clients-install"):
        if arguments.action == "clients-install":
            def report(stage, received=0, attempt=1):
                if arguments.client_progress:
                    print(json.dumps(dict(stage=stage, received=received, attempt=attempt)), flush=True)
            desktop_clients.install(arguments.client, report)
        print(json.dumps(desktop_clients.inventory()))
        return 0
    if arguments.action == "codex-open":
        return open_external_codex(arguments.history_ref, arguments.session_id, arguments.terminal_pid,
                                   system=arguments.system_history)
    if arguments.action == "codex-transcripts-stdin":
        requests = json.load(sys.stdin)
        targets = codex_transcript_targets(requests)
        visible = {row["instance"] for row in requests if row.get("checkInteraction")}
        views = {}
        for key, target in targets.items():
            live = bool(target.get("endpoint"))
            page = dict(path=target["path"], id=target["id"], live=live,
                        history_ref=history_module()._session_ref("codex", Path(target["path"])))
            if live and key in visible:
                page["interaction"] = codex_live.interaction(target)
            views[key] = page
        print(json.dumps(views))
        return 0
    if arguments.action in ("codex-queue-stdin", "codex-queue-start-stdin"):
        print(json.dumps(codex_queue_message(json.load(sys.stdin),
                                            start_only=arguments.action == "codex-queue-start-stdin")))
        return 0
    migrate_legacy_layout()
    if arguments.action == "codex-official-launch":
        return launch_official_codex(arguments.workspace, arguments.history_ref, arguments.session_id,
                                     arguments.permission_mode, arguments.reasoning_effort, chat=arguments.chat,
                                     check_only=arguments.check_resume, finished_turn=arguments.finished_turn)
    if arguments.action.startswith("codex-official-"):
        return official_codex_auth(arguments.action.removeprefix("codex-official-"))
    if arguments.action.startswith("tools-"):
        if arguments.client not in ("codex", "claude", "agy"):
            raise RuntimeError("请选择客户端")
        module = tools_module()
        root = TEST_ROOT / "tools" / arguments.client
        if arguments.action == "tools-get": result = module.public_settings(root)
        else:
            payload = json.load(sys.stdin)
            if arguments.action == "tools-save":
                result = module.save_settings(root, payload, arguments.client)
            else:
                if payload.get("kind") == "plugin" and arguments.client == "codex":
                    raise RuntimeError("完整 Claude 插件仅能导入 Claude；Codex 可分别接入其 MCP 和 Skills")
                result = module.import_directory(root, payload["path"], payload["kind"], arguments.client)
        print(json.dumps(result, ensure_ascii=False)); return 0
    if arguments.action == "menu": return menu()
    if arguments.action == "setup": setup_key(); return 0
    if arguments.action == "status": status(); return 0
    if arguments.action == "usage": usage_snapshot(); return 0
    if arguments.action == "screen-probe":
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import screen_mcp
        print(json.dumps(screen_mcp.probe(), ensure_ascii=False))
        return 0
    if arguments.action in {"profile-pricing", "save-pricing-source-stdin"}:
        if not arguments.profile_id: raise RuntimeError("缺少 profile-id。")
        pricing_service()  # initialise bundled imports without writing bytecode
        if arguments.action == "profile-pricing": profile_pricing(arguments.profile_id, arguments.force)
        else: save_pricing_source(arguments.profile_id)
        return 0
    if arguments.action == "plan": plan(arguments.model); return 0
    if arguments.action == "gui-state": gui_state(); return 0
    if arguments.action == "project-navigator-stdin":
        history_list(navigator_models=json.load(sys.stdin))
        return 0
    if arguments.action == "terminal-tab-refs-stdin":
        print(json.dumps(terminal_tab_refs(json.load(sys.stdin), arguments.client)))
        return 0
    if arguments.action == "terminal-history-refs":
        print(json.dumps(terminal_history_refs(arguments.terminal_pid, arguments.client)))
        return 0
    if arguments.action == "history-list":
        history_list(arguments.workspace, arguments.client, arguments.include_archived,
                     session_id=arguments.session_id, history_ref=arguments.history_ref)
        return 0
    if arguments.action == "history-list-global":
        global_history_list(arguments.workspace, arguments.client, arguments.include_archived,
                            json.load(sys.stdin) if arguments.include_agy else None,
                            session_id=arguments.session_id, history_ref=arguments.history_ref)
        return 0
    if arguments.action == "history-archive-stdin": archive_history_from_stdin(); return 0
    if arguments.action == "history-rename-stdin": history_metadata_from_stdin("rename"); return 0
    if arguments.action == "history-projects": history_projects(arguments.include_archived); return 0
    if arguments.action == "history-project-archive-stdin": history_metadata_from_stdin("project-archive"); return 0
    if arguments.action == "history-project-create-stdin": history_metadata_from_stdin("project-create"); return 0
    if arguments.action == "history-project-rename-stdin": history_metadata_from_stdin("project-rename"); return 0
    if arguments.action == "history-project-delete-stdin": history_metadata_from_stdin("project-delete"); return 0
    if arguments.action == "history-project-assign-stdin": history_metadata_from_stdin("project-assign"); return 0
    if arguments.action == "history-resume-original":
        if not all((arguments.history_ref, arguments.session_id, arguments.client, arguments.workspace)):
            raise RuntimeError("恢复会话缺少历史来源或工作目录。")
        return launch_history(arguments.history_ref, arguments.session_id, arguments.client,
                              None, None, arguments.workspace, original=True, permission_mode=arguments.permission_mode,
                              reasoning_effort=arguments.reasoning_effort, check_only=arguments.check_resume,
                              finished_turn=arguments.finished_turn)
    if arguments.action in {"history-launch", "history-import-launch"}:
        if not all((arguments.history_ref, arguments.session_id, arguments.client,
                    arguments.profile_id, arguments.workspace)):
            raise RuntimeError("恢复会话缺少历史来源、目标配置或工作目录。")
        return launch_history(arguments.history_ref, arguments.session_id, arguments.client,
                              arguments.profile_id, arguments.model, arguments.workspace,
                              arguments.gateway_url,
                              include_global=arguments.action == "history-import-launch",
                              force_fork=arguments.fork_history, permission_mode=arguments.permission_mode, reasoning_effort=arguments.reasoning_effort)
    if arguments.action == "routes-list":
        print(json.dumps({"routes": route_module().load_routes(TEST_ROOT)}, ensure_ascii=False)); return 0
    if arguments.action == "route-save-stdin":
        saved = route_module().upsert_route(TEST_ROOT, json.load(sys.stdin))
        print(json.dumps(saved, ensure_ascii=False)); return 0
    if arguments.action == "route-delete":
        if not arguments.profile_id: raise RuntimeError("缺少 route id。")
        print(json.dumps({"deleted": route_module().delete_route(TEST_ROOT, arguments.profile_id)})); return 0
    if arguments.action == "route-proxy-serve":
        return serve_route_proxy()
    if arguments.action == "vault-snapshot-export":
        vault_snapshot_export(); return 0
    if arguments.action == "vault-snapshot-apply-stdin":
        vault_snapshot_apply_stdin(); return 0
    if arguments.action == "profile-models":
        if not arguments.profile_id: raise RuntimeError("缺少 profile-id。")
        profile_models(arguments.profile_id, arguments.gateway_url); return 0
    if arguments.action == "add-profile-stdin": add_profile_from_stdin(); return 0
    if arguments.action == "replace-profile-key-stdin":
        replace_profile_key_from_stdin(arguments.profile_id); return 0
    if arguments.action == "remove-profile":
        if not arguments.profile_id: raise RuntimeError("缺少 profile-id。")
        remove_profile_key(arguments.profile_id); return 0
    if arguments.action == "set-gateway-stdin": set_gateway_from_stdin(); return 0
    if arguments.action == "set-profile-gateway-stdin":
        if not arguments.profile_id: raise RuntimeError("缺少 profile-id。")
        set_profile_gateway_from_stdin(arguments.profile_id); return 0
    if arguments.action in {"agy-launch", "agy-history"}:
        return run_agy(arguments)
    if arguments.action == "launch":
        if not arguments.profile_id or not arguments.workspace:
            raise RuntimeError("启动 Claude 时必须指定 profile-id 和工作目录。")
        return launch_profile(arguments.profile_id, arguments.model, arguments.workspace, arguments.session_mode, arguments.gateway_url,
                              permission_mode=arguments.permission_mode, reasoning_effort=arguments.reasoning_effort,
                              session_id=arguments.session_id)
    if arguments.action == "codex-launch":
        if not arguments.profile_id or not arguments.workspace:
            raise RuntimeError("启动 Codex 时必须指定 profile-id 和工作目录。")
        return launch_codex_profile(arguments.profile_id, arguments.model, arguments.workspace, arguments.session_mode, arguments.gateway_url,
                                    permission_mode=arguments.permission_mode, reasoning_effort=arguments.reasoning_effort, chat=arguments.chat)
    if arguments.action == "models": print("\n".join(fetch_models(read_key()))); return 0
    return launch(arguments.model, arguments.action == "smoke")


if __name__ == "__main__":
    try:
        sys.exit(main() or 0)
    except (RuntimeError, ValueError, OSError) as error:
        print("未完成：" + str(error), file=sys.stderr)
        sys.exit(1)
    except (KeyboardInterrupt, EOFError):
        print("\n已退出，原客户端配置未修改。")
        sys.exit(130)
