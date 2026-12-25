"""Loopback PTY and chat host for Android. Python stdlib, no model calls here."""
import argparse
import base64
import fcntl
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import re
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from urllib.parse import parse_qs, urlsplit
import uuid

MAX_OUTPUT = 1024 * 1024
MAX_REQUEST = 64 * 1024
NETWORK_ENV = ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy",
               "NO_PROXY", "no_proxy")
from agy_client import GATEWAY_ENV

SENSITIVE_ENV = GATEWAY_ENV + ("MAX_THINKING_TOKENS", "CLAUDE_CODE_EFFORT_LEVEL", "WORKBENCH_GATEWAY_KEY", "CCH_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
                 "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CODEX_HOME", "CLAUDE_CONFIG_DIR",
                 "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                 "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_SMALL_FAST_MODEL",
                 "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
                 "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
                 "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS", "DISABLE_AUTOUPDATER", "CLAUDE_CODE_SIMPLE")
def usage_snapshot(home=None):
    """One shared scanner for all local clients; no API/admin key is needed."""
    from usage_records import scan_cached
    from model_pricing import apply_upstream_usage
    root = Path(home or Path.home()) / ".local/share/agent-workbench"
    snapshot = scan_cached(root / "claude", root / "codex", root / "usage")
    result = apply_upstream_usage(snapshot)
    result["note"] = result["pricing_notice"]
    result["scope_note"] = "本机共享目录中的 CLI 日志；SSH 电脑与未同步的 Linux 虚拟机日志不计入本机统计。"
    return result


def private_write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path.parent, 0o700)
    fd, temporary = tempfile.mkstemp(prefix=".write-", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary): os.unlink(temporary)


def history_context(home):
    import session_history
    root = home / ".local/share/agent-workbench"

    def homes(client):
        directory = root / client
        if not directory.is_dir() or directory.is_symlink():
            return []
        return [(path, "", "") for path in directory.iterdir()
                if path.is_dir() and not path.is_symlink()]

    return session_history, homes("codex"), homes("claude")


def agy_rows(home, workspace=None):
    from agy_history import rows
    from agy_client import gateway_base
    return rows(home / ".local/share/agent-workbench/agy", None, [], {}, gateway_base, workspace)


def resolve_local_history(home, payload):
    if payload.get("client") == "agy":
        for row in agy_rows(home):
            if row["history_ref"] == payload.get("history_ref") and row["id"] == payload.get("history_id"):
                return row
        raise ValueError("找不到这条 Antigravity 会话")
    history, codex, claude = history_context(home)
    return history.resolve_history(payload.get("history_ref"), payload.get("history_id"), payload.get("client"), codex, claude)


def jump_proxy(executable, target):
    alias, route = target.get("jump"), target.get("route")
    if not alias and not route:
        return None
    if (target.get("platform") not in ("macos", "windows") or target.get("host") != "127.0.0.1"
            or target.get("port") != 22 or not isinstance(alias, str)
            or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,252}", alias)
            or not isinstance(route, str) or str(uuid.UUID(route)) != route):
        raise ValueError("SSH 中转信息无效")
    # The outer connection is noninteractive and must already be trusted in
    # Termux. Only the inner, desktop-key-pinned SSH client can prompt.
    return shlex.join([executable, "-T", "-a", "-x", "-S", "none", "-o", "ControlMaster=no",
                       "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                       "-o", "ClearAllForwardings=yes", "-o", "ConnectTimeout=10",
                       "--", alias, "nc", "-U", f"/tmp/awb-{route}.sock"])


def paired_ssh_arguments(executable, home, env, target, host, user, port, remote_command=None):
    """Use an app-owned identity only for computers added via a connection code."""
    from contextlib import suppress
    target_id = str(uuid.UUID(str(target.get("id"))))
    if target.get("platform") not in ("macos", "windows") or not user:
        raise ValueError("配对信息无效")
    directory = home / ".local/share/agent-workbench/ssh" / target_id
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    known_hosts = directory / "known_hosts"
    host_key = target.get("host_key", "")
    if not re.fullmatch(r"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}", host_key):
        raise ValueError("电脑主机密钥格式无效")
    address = host if port == 22 else f"[{host}]:{port}"
    private_write(known_hosts, address + " " + host_key + "\n")
    args = [executable, "-F", "/dev/null", "-tt", "-o", "HostKeyAlgorithms=ssh-ed25519",
            "-o", "StrictHostKeyChecking=yes", "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UserKnownHostsFile=" + str(known_hosts), "-o", "UpdateHostKeys=no", "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3", "-o", "ConnectTimeout=10", "-o", "ConnectionAttempts=1", "-p", str(port), "-l", user]
    proxy = jump_proxy(executable, target)
    if proxy:
        args += ["-o", "ProxyCommand=" + proxy]
    password_args = args + ["-o", "PubkeyAuthentication=no", host]
    def launch(arguments):
        if remote_command is None:
            return shlex.join(arguments)
        return shlex.join([arg for arg in arguments[:-1] if arg != "-tt"] + ["-T", arguments[-1], remote_command])
    if target.get("remember") is not True:
        return launch(password_args)
    identity = directory / "id_ed25519"
    if not identity.is_file():
        keygen = shutil.which("ssh-keygen", path=env["PATH"])
        if not keygen:
            raise ValueError("请先安装 Termux OpenSSH")
        try:
            subprocess.run([keygen, "-q", "-t", "ed25519", "-N", "", "-C", "AgentWorkbench-Android", "-f", str(identity)],
                           check=True, timeout=10, stdin=subprocess.DEVNULL, capture_output=True)
        except (subprocess.SubprocessError, OSError):
            with suppress(OSError):
                identity.unlink()
            raise HistoryUnavailable("无法生成手机的配对密钥，请检查 Termux OpenSSH") from None
    public_key = identity.with_suffix(".pub").read_text(encoding="ascii").split()
    if len(public_key) < 2 or not re.fullmatch(r"AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}", public_key[1]):
        raise ValueError("手机配对密钥格式无效")
    args += ["-i", str(identity), "-o", "IdentitiesOnly=yes", host]
    setup = directory / "paired"
    if setup.exists():
        return launch(args)
    key = "ssh-ed25519 " + public_key[1] + " AgentWorkbench-Android-" + target_id
    if target["platform"] == "macos":
        command = """umask 077
dir="$HOME/.ssh"
keys="$dir/authorized_keys"
mkdir -p "$dir" || exit 1
key='@KEY@'
if [ ! -f "$keys" ] || ! grep -Fqx -- "$key" "$keys"; then
    printf '\\n%s\\n' "$key" >> "$keys" || exit 1
fi
""".replace("@KEY@", key)
    else:
        powershell = """$ErrorActionPreference = 'Stop'
$key = '@KEY@'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($identity.Groups.Value -contains 'S-1-5-32-544') {
    Write-Error 'Use a standard Windows user to remember this phone.'
    exit 1
}
$file = Join-Path $env:USERPROFILE '.ssh/authorized_keys'
[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
if (!(Test-Path -LiteralPath $file)) { [void](New-Item -Path $file -ItemType File) }
if (!(Select-String -LiteralPath $file -SimpleMatch -Pattern $key -Quiet)) {
    [IO.File]::AppendAllText($file, [Environment]::NewLine + $key + [Environment]::NewLine, [Text.Encoding]::ASCII)
}
""".replace("@KEY@", key)
        command = "powershell.exe -NoProfile -EncodedCommand " + base64.b64encode(powershell.encode("utf-16le")).decode()
    # A local-only probe verifies the key works before the pairing is remembered.
    # Force a fresh auth exchange so a successful password login cannot mask a bad key.
    setup_command = shlex.join(args + [command])
    probe_args = [arg for arg in args[:-1] if arg != "-tt"] + ["-T", "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey", args[-1], "exit 0"]
    return ("if " + setup_command + " && " + shlex.join(probe_args) + " && touch " + shlex.quote(str(setup))
            + "; then " + launch(args)
            + "; else printf '\\r\\n[未能记住此手机。按回车用密码连接，或按 Ctrl+C 取消。]\\r\\n'; "
            + "read -r reply && " + launch(password_args) + "; fi")


def agent_permission_args(client, mode):
    if mode not in {"restricted", "standard", "full", "dangerous"}:
        raise ValueError("权限模式无效，请重新设置")
    if client == "claude":
        if mode == "dangerous": return ["--dangerously-skip-permissions"]
        return ["--permission-mode", "bypassPermissions" if mode == "full" else "default"]
    if mode == "dangerous": return ["--dangerously-bypass-approvals-and-sandbox"]
    return ["--sandbox", "danger-full-access" if mode == "full" else "workspace-write",
            "--ask-for-approval", "on-request", "-c",
            "sandbox_workspace_write.network_access=" + ("false" if mode == "restricted" else "true")]


def local_network_bypass(environment):
    entries = ["127.0.0.1", "localhost", "::1"]
    for name in ("NO_PROXY", "no_proxy"):
        entries.extend(value.strip() for value in environment.get(name, "").split(",") if value.strip())
    return ",".join(dict.fromkeys(entries))


def launch_spec(payload, home=None, bundle=None, conversation=None):
    import agent_reasoning
    effort = agent_reasoning.normalize(payload.get("reasoning_effort"))
    home = Path(home or Path.home())
    client = payload.get("client", "shell")
    if client not in ("shell", "debian-shell", "vm-shell", "claude", "codex", "agy", "ssh"):
        raise ValueError("不支持的客户端")
    mode = payload.get("mode", "new")
    chat = payload.get("chat", False)
    if not isinstance(chat, bool):
        raise ValueError("会话类型无效")
    if chat and (client != "codex" or mode != "new" or any(
            name in payload for name in ("history_action", "history_id", "history_ref"))):
        raise HistoryUnavailable("图形对话仅支持新建 Codex 会话")
    if mode not in ("new", "continue", "resume"):
        raise ValueError("会话方式无效")
    source = None
    history_action = payload.get("history_action")
    if history_action is not None and (history_action not in ("original", "fork") or "history_ref" not in payload
            or payload.get("environment", "debian") != "debian"):
        raise ValueError("历史操作只适用于 Debian 中选定的历史会话")
    if "history_ref" in payload or "history_id" in payload:
        if mode != "resume" or client not in ("codex", "claude", "agy"):
            raise ValueError("历史会话标识无效")
        import session_history as history
        try:
            source = resolve_local_history(home, payload)
        except ValueError:
            raise HistoryUnavailable() from None
        if client == "agy" and not source["agy_idle"]:
            raise HistoryUnavailable("这条 Antigravity 对话仍在运行，请接续原终端")
    workspace = str(home) if client in ("ssh", "vm-shell") else str(payload.get("workspace") or "~/projects")
    if "\0" in workspace or "\n" in workspace:
        raise ValueError("项目路径无效")
    if workspace == "~" or workspace.startswith("~/"):
        workspace = str(home) + workspace[1:]
    workspace = Path(workspace)
    if not workspace.is_absolute():
        workspace = home / workspace
    if source and (not source["workspace"]
            or workspace.resolve() != Path(source["workspace"]).resolve()):
        raise HistoryUnavailable("恢复必须使用这条会话所属的项目目录")
    if source and not workspace.is_dir():
        raise HistoryUnavailable("项目目录不存在，请重新选择该会话")
    workspace.mkdir(parents=True, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if k not in SENSITIVE_ENV}
    env["PATH"] = str(home / ".local/bin") + ":" + str(home / "bin") + ":" + env.get("PATH", "")
    env.update(TERM="xterm-256color", COLORTERM="truecolor")
    bash = shutil.which("bash", path=env["PATH"])
    if not bash:
        raise ValueError("未找到 bash，请先在 Termux 安装 bash")
    if client == "shell":
        return [bash, "-l"], env, str(workspace)
    if client == "vm-shell":
        from linux_vm import LinuxVM
        vm = LinuxVM(home)
        if not vm.status()["installed"]:
            raise ValueError("请先在运行环境页选装完整 Linux 虚拟机")
        script = shlex.join([sys.executable, str(Path(__file__).with_name("linux_vm.py")), "shell"])
        script += "; result=$?; printf '\\r\\n[Linux VM Shell 已退出：%s。已返回 Termux，可在运行环境页管理虚拟机。]\\r\\n' \"$result\"; exec " + shlex.quote(bash) + " -l"
        return [bash, "--noprofile", "--norc", "-c", script], env, str(workspace)
    if client == "debian-shell":
        proot = shutil.which("proot-distro", path=env["PATH"])
        if not proot:
            raise ValueError("未找到 proot-distro，请先在工作台的运行环境中安装 Debian")
        command = [proot, "login", "debian", "--user", "workbench",
                   "--bind", str(home) + ":" + str(home), "--work-dir", str(workspace),
                   "--", "/bin/bash", "-l"]
        script = shlex.join(command) + "; result=$?; printf '\\r\\n[Debian Shell 已退出：%s；返回 Termux Shell]\\r\\n' \"$result\"; exec " + shlex.quote(bash) + " -l"
        return [bash, "--noprofile", "--norc", "-c", script], env, str(workspace)
    if client == "ssh":
        # Credentials, host aliases, ProxyJump and known_hosts stay with OpenSSH.
        # Never send the phone's model API key or an arbitrary remote command.
        target = payload.get("ssh")
        if not isinstance(target, dict):
            raise ValueError("请选择 SSH 电脑")
        host = str(target.get("host") or "").strip()
        user = str(target.get("user") or "").strip()
        port = int(target.get("port", 22))
        if not (1 <= len(host) <= 253 and (re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", host) or
                (":" in host and re.fullmatch(r"[0-9A-Fa-f:]+", host)))):
            raise ValueError("SSH 主机无效")
        if len(user) > 80 or (user and not re.fullmatch(r"[^\W\d][\w.@\\-]*|[0-9_][\w.@\\-]*", user)):
            raise ValueError("SSH 用户名无效")
        if not 1 <= port <= 65535:
            raise ValueError("SSH 端口无效")
        executable = shutil.which("ssh", path=env["PATH"])
        if not executable:
            raise ValueError("请先在 Termux 安装 openssh")
        args = [executable, "-tt", "-a", "-x", "-o", "StrictHostKeyChecking=ask", "-o", "ServerAliveInterval=30",
                "-o", "ServerAliveCountMax=3"]
        if target.get("config_port") is not True:
            args += ["-p", str(port)]
        if user: args += ["-l", user]
        if "ssh_agent" in payload:
            args += ["-S", "none", "-o", "ControlMaster=no", "-o", "ClearAllForwardings=yes"]
        args += [host]
        if "ssh_agent" in payload:
            agent, project = payload["ssh_agent"], payload.get("ssh_project")
            if (target.get("platform") or agent not in ("codex", "claude", "agy") or not isinstance(project, str)
                    or not (project == "~" or project.startswith(("~/", "/"))) or len(project.encode()) > 1024
                    or re.search(r"[\x00-\x1f\x7f]", project)):
                raise ValueError("请核对远端客户端与项目目录")
            path = "." + project[1:] if project.startswith("~") else project
            args += ["cd " + shlex.quote(path) + " && exec " + agent]
            # Never fall through to a local shell after the remote task ends.
            return args, env, str(workspace)
        ssh_command = paired_ssh_arguments(executable, home, env, target, host, user, port) if target.get("platform") else shlex.join(args)
        script = ssh_command + "; result=$?; printf '\\r\\n[SSH 已退出：%s；保留手机 Shell]\\r\\n' \"$result\"; exec " + shlex.quote(bash) + " -l"
        return [bash, "--noprofile", "--norc", "-c", script], env, str(workspace)
    model = str(payload.get("model") or "").strip()
    key = str(payload.get("key") or "")
    if not model or len(model) > 250 or any(c in model for c in "\0\r\n"):
        raise ValueError("请选择或填写模型 ID")
    if not key or any(c in key for c in "\0\r\n"):
        raise ValueError("调用 Key 无效")
    gateway = str(payload.get("gateway") or "").rstrip("/")
    uri = urlsplit(gateway)
    if uri.scheme not in ("http", "https") or not uri.hostname or "@" in uri.netloc or uri.query or uri.fragment:
        raise ValueError("网关地址无效")
    environment = payload.get("environment", "debian")
    if environment not in ("debian", "vm"):
        raise ValueError("请选择 Debian 轻量环境或完整 Linux 虚拟机")
    fingerprint = hashlib.sha256(key.encode()).hexdigest()
    scope = hashlib.sha256(json.dumps([payload.get("profile_id"), gateway, model, str(workspace), fingerprint], ensure_ascii=False).encode()).hexdigest()[:24]
    protocol = source["agy_protocol"] if client == "agy" and history_action == "original" else payload.get("agy_protocol", "openai")
    if client == "agy":
        from agy_client import gateway_base
        from agy_history import scope_id
        scope = scope_id(payload.get("profile_id"), gateway_base(gateway, protocol), protocol, model, workspace.resolve(), fingerprint)
    if environment == "vm":
        from linux_vm import LinuxVM
        vm = LinuxVM(home)
        if not vm.status()["installed"]:
            raise ValueError("请先在运行环境页安装完整 Linux 虚拟机")
        projects = (home / "projects").resolve()
        try:
            workspace.resolve().relative_to(projects)
        except ValueError:
            raise ValueError("Linux VM Agent 仅支持手机 ~/projects 下的项目目录") from None
        launch_file = home / ".local/share/agent-workbench" / ("vm-launch-" + uuid.uuid4().hex + ".json")
        private_write(launch_file, json.dumps({
            "client": client, "mode": mode, "profile_id": payload.get("profile_id"),
            "model": model, "gateway": gateway, "key": key, "agy_protocol": protocol,
            "workspace": str(workspace.resolve()), "codex_compatibility": payload.get("codex_compatibility") is True,
            "permission_mode": payload.get("permission_mode", "standard"),
            "reasoning_effort": effort, "chat": chat,
        }, ensure_ascii=False))
        command = [sys.executable, str(Path(__file__).with_name("linux_vm.py")), "agent", str(launch_file)]
        if chat:
            return command, env, str(workspace)
        vm_script = shlex.join(command)
        vm_script += "; result=$?; rm -f -- " + shlex.quote(str(launch_file))
        vm_script += "; printf '\\r\\n[VM Agent 已退出：%s；返回 Termux Shell]\\r\\n' \"$result\"; unset " + " ".join(SENSITIVE_ENV) + "; exec " + shlex.quote(bash) + " -l"
        return [bash, "--noprofile", "--norc", "-c", vm_script], env, str(workspace)
    proot = shutil.which("proot-distro", path=env["PATH"])
    runtime = Path(bundle) if bundle else home / ".local/share/agent-workbench/runtime"
    in_debian = bool(proot and (runtime / "debian_runner.py").is_file())
    if chat and not in_debian:
        raise HistoryUnavailable("请先在运行环境中安装 Debian 与 Codex")
    executable = None if in_debian else shutil.which(client, path=env["PATH"])
    if not executable and not in_debian:
        raise ValueError("未找到 " + client + "；请在 Debian 或 Termux 完成安装")
    parent = home / ".local/share/agent-workbench" / client
    seed = None
    matches_original = bool(source and (client != "agy" or source["agy_protocol"] == protocol) and history.can_resume_in_place(
        source, str(payload.get("profile_id") or ""), model, gateway, fingerprint))
    if history_action == "original" and not matches_original:
        raise HistoryUnavailable("无法确认原 Key 或网关仍可用，可从当前项目的历史创建分支")
    same_config = matches_original and history_action != "fork"
    if client == "agy":
        config = parent / scope
    elif source and not same_config:
        try:
            config, seed = history.stage_branch(source, parent, payload.get("profile_id"), "", model, gateway, fingerprint)
        except ValueError as exc:
            raise HistoryUnavailable(str(exc)) from None
        if client == "codex":
            seed = None  # Codex's native fork keeps references to these private input copies.
    elif source:
        config = Path(source["_home"])
    else:
        config = parent / scope
    config.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(config, 0o700)
    if not source or (client == "agy" and not same_config):
        private_write(config / "workbench-profile.json", json.dumps({
            "profile_id": payload.get("profile_id"), "gateway": gateway, "model": model,
            "key_fingerprint": fingerprint,
            **({"workspace": str(workspace.resolve()), "protocol": protocol} if client == "agy" else {}),
        }))
    command = [executable] if executable else [client]
    bypass = local_network_bypass(env)
    env.update(NO_PROXY=bypass, no_proxy=bypass)
    if client == "agy":
        from agy_client import ensure_default_project, launch_options
        from agy_history import fork_conversation
        ensure_default_project(config)
        options, gateway_env = launch_options(gateway, protocol, model, key, payload.get("permission_mode", "standard"), effort)
        env.update(gateway_env)
        args = command + options
        if source:
            args += ["--conversation", source["id"] if same_config else fork_conversation(source, config)]
        elif mode == "continue":
            args.append("--continue")
        elif mode == "resume":
            raise ValueError("请先选择要恢复的 Antigravity 对话")
    elif client == "codex":
        if conversation is not None and not chat and config.parent == parent and not config.is_symlink():
            # Only the launcher knows the actual profile/branch, including
            # after proot clears CODEX_HOME from the parent environment.
            conversation.update(home=config.resolve(), workspace=workspace.resolve())
        if not same_config or not (config / "config.toml").is_file():
            previous = (config / "config.toml").read_text() if (config / "config.toml").is_file() else ""
            private_write(config / "config.toml", "model = " + json.dumps(model) + '\nmodel_provider = "workbench_gateway"\n' + agent_reasoning.config_line(effort, previous) + 'sandbox_mode = "workspace-write"\n\n[model_providers.workbench_gateway]\nname = "Workbench gateway"\nwire_api = "responses"\nenv_key = "WORKBENCH_GATEWAY_KEY"\nbase_url = ' + json.dumps(gateway if uri.path else gateway + "/v1") + "\n")
        env["WORKBENCH_GATEWAY_KEY"] = key
        env["CODEX_HOME"] = str(config)
        args = command
        permission_mode = payload.get("permission_mode", "restricted")
        if in_debian and payload.get("codex_compatibility") is True:
            # Explicit user choice in the app. PRoot cannot run Codex's Linux
            # sandbox on tested Android kernels. Keep command approvals active.
            permission_mode = "full"
        if source:
            args += ["resume" if same_config else "fork", source["id"]]
        elif mode != "new":
            args += ["resume"] + (["--last"] if mode == "continue" else [])
        args += ["--model", model, "--cd", str(workspace), "--no-alt-screen"]
        args += agent_permission_args("codex", permission_mode) + agent_reasoning.arguments("codex", effort)
    else:
        if not (config / "settings.json").exists():
            private_write(config / "settings.json", "{}\n")
        # Claude Code sends ANTHROPIC_API_KEY as x-api-key. This also works
        # with Anthropic Messages-compatible gateways.
        env.update(CLAUDE_CONFIG_DIR=str(config), ANTHROPIC_BASE_URL=gateway[:-3] if gateway.endswith("/v1") else gateway, ANTHROPIC_API_KEY=key,
                   ANTHROPIC_MODEL=model, ANTHROPIC_DEFAULT_OPUS_MODEL=model,
                   ANTHROPIC_DEFAULT_SONNET_MODEL=model, ANTHROPIC_DEFAULT_HAIKU_MODEL=model,
                   ANTHROPIC_SMALL_FAST_MODEL=model, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
                   CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS="1", DISABLE_AUTOUPDATER="1")
        # The pinned CLI's ordinary first-run flow probes api.anthropic.com
        # even with BASE_URL set. Its documented --bare mode uses only API-key
        # authentication. Explicit --add-dir still supplies project CLAUDE.md.
        args = command + ["--bare", "--add-dir", str(workspace), "--model", model,
                          "--settings", str(config / "settings.json"),
                          "--append-system-prompt", "全程使用简体中文。",
                          *agent_permission_args("claude", payload.get("permission_mode", "standard")),
                          *agent_reasoning.arguments("claude", effort)]
        if mode == "continue": args += ["--continue"]
        if mode == "resume":
            args += ["--resume"]
            if source:
                args += [source["id"]]
                if not same_config:
                    args += ["--fork-session"]
    import tool_bridge
    tool_root = home / ".local/share/agent-workbench/tools/debian" / client
    if not in_debian:
        if (tool_root / "tools.json").exists():
            args += tool_bridge.apply_tools(tool_root, config, client)
    if in_debian:
        # A unique one-use file survives proot's environment clearing. The guest
        # reads and removes it before launching, so no key enters argv/profile.d.
        launch_file = config / ("launch-" + uuid.uuid4().hex + ".json")
        if conversation is not None and conversation.get("home"):
            conversation["launch_file"] = launch_file
        private_write(launch_file, json.dumps({"args": args, "workspace": str(workspace), "chat": chat,
            "history_seed": str(seed) if seed else None,
            "tools_root": str(tool_root), "client": client, "agent_home": str(config),
            "environment": {k: v for k, v in env.items() if k in SENSITIVE_ENV or k in NETWORK_ENV}}, ensure_ascii=False))
        env = {k: v for k, v in env.items() if k not in SENSITIVE_ENV}
        args = [proot, "login", "debian", "--user", "workbench", "--bind", str(home) + ":" + str(home),
                "--work-dir", str(workspace), "--", "/usr/bin/python3", str(runtime / "debian_runner.py"), str(launch_file)]
        if chat:
            # JSON stdin and stdout belong exclusively to the chat runtime.
            return args, env, str(workspace)
        # debian_runner retains a Debian shell; if guest bootstrap fails the
        # fallback Termux shell still works and removes the unconsumed key file.
        cleanup = "; rm -f -- " + shlex.quote(str(launch_file))
    else:
        cleanup = ""
    if seed:
        cleanup += "; rm -f -- " + shlex.quote(str(seed))
    # The command line and config files contain no credential. After the agent exits,
    # clear its environment and return to an ordinary shell in the same terminal.
    agent_prefix = ("HOME=" + shlex.quote(str(config)) + " ") if client == "agy" and not in_debian else ""
    script = agent_prefix + shlex.join(args) + "; result=$?" + cleanup + "; printf '\\r\\n[Agent 已退出：%s；保留终端]\\r\\n' \"$result\"; unset " + " ".join(SENSITIVE_ENV) + "; exec " + shlex.quote(bash) + " -l"
    return [bash, "--noprofile", "--norc", "-c", script], env, str(workspace)


class Session:
    def __init__(self, payload, bundle=None, *, prepared=None):
        if prepared is None:
            self.conversation = {}
            args, env, workspace = launch_spec(payload, bundle=bundle, conversation=self.conversation)
        else:
            (args, env, workspace), self.conversation = prepared
        self.resumed_thread = payload.get("history_id") if prepared is not None else None
        self.id = uuid.uuid4().hex
        self.lock = threading.Lock()
        self.output, self.base, self.exit_code = bytearray(), 0, None
        self.created = time.time()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                os.chdir(workspace)
                os.execvpe(args[0], args, env)
            except BaseException:
                os.write(2, "无法启动终端进程\r\n".encode())
                os._exit(127)
        self.resize(payload.get("cols", 80), payload.get("rows", 24))
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            while True:
                data = os.read(self.fd, 8192)
                if not data: break
                with self.lock:
                    self.output.extend(data)
                    if len(self.output) > MAX_OUTPUT:
                        removed = len(self.output) - MAX_OUTPUT
                        del self.output[:removed]
                        self.base += removed
        except OSError:
            return
        finally:
            _, status = os.waitpid(self.pid, 0)
            self.exit_code = os.waitstatus_to_exitcode(status)
            try: os.close(self.fd)
            except OSError: self.fd = -1

    def resize(self, cols, rows):
        cols, rows = max(10, min(int(cols), 400)), max(2, min(int(rows), 200))
        try: fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        except OSError: return

    def snapshot(self, after):
        with self.lock:
            after = max(0, after)
            start = max(after, self.base)
            data = bytes(self.output[max(0, start - self.base):max(0, start - self.base) + 65536])
            return {"id": self.id, "data": base64.b64encode(data).decode(), "after": start + len(data),
                    "truncated": after < self.base, "exit_code": self.exit_code}

    def stop(self):
        if self.exit_code is not None: return
        try: os.killpg(self.pid, signal.SIGTERM)
        except ProcessLookupError: return
        def force():
            time.sleep(2)
            if self.exit_code is None:
                try: os.killpg(self.pid, signal.SIGKILL)
                except ProcessLookupError: return
        threading.Thread(target=force, daemon=True).start()

    def write(self, data):
        if self.exit_code is not None:
            raise ValueError("终端已退出")
        view = memoryview(data)
        while view:
            view = view[os.write(self.fd, view):]


class HistoryUnavailable(ValueError):
    def __init__(self, message="找不到这条本地会话，请刷新对话历史"):
        super().__init__(message)


class ChatSession:
    """One guest chat runtime, separate from the PTY and its shell fallbacks."""
    MAX_LINE = 2 * 1024 * 1024 - 4096
    PHASES = ("starting", "idle", "working", "approval", "failed", "interrupted")

    def __init__(self, payload, bundle):
        from chat_uploads import ChatUploads
        self.uploads = ChatUploads(vm=payload.get("environment") == "vm")
        if payload.get("chat") is not True:
            raise ValueError("缺少图形对话标识")
        args, env, workspace = launch_spec(payload, bundle=bundle)
        # Both launch paths end in the one-use config. Also remove it when
        # proot/VM setup fails before the guest reads it.
        self.launch_file = Path(args[-1])
        # Preserve launch choices, never a second copy of the credential.
        self.terminal_profile = "" if self.uploads.vm else payload.get("profile_id") or ""
        self.original = {k: payload[k] for k in ("profile_id", "model", "gateway", "codex_compatibility",
                                                 "permission_mode", "reasoning_effort") if k in payload}
        self.original["workspace"] = workspace
        self.sent_id = ""
        self.id = uuid.uuid4().hex
        self.changed = threading.Condition()
        self.writer = threading.Lock()
        self.exit_code = None
        self.stopped = False
        self.state = dict(phase="starting", messages=[], activities=[], diff="", turn_id="", thread_id="",
                          last_input_id="", error="", model=payload["model"], revision="initial", closed=False)
        try:
            self.process = subprocess.Popen(args, env=env, cwd=workspace, stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                            start_new_session=True)
        except (ValueError, OSError):
            self.launch_file.unlink(missing_ok=True)
            raise
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            with self.process.stdout as stream:
                while line := stream.readline(self.MAX_LINE + 1):
                    if len(line) > self.MAX_LINE:
                        break
                    try:
                        value = json.loads(line)
                    except ValueError:
                        continue  # proot startup notices are never chat output.
                    if not (isinstance(value, dict) and value.get("phase") in self.PHASES
                            and isinstance(value.get("messages"), list)
                            and isinstance(value.get("revision"), str)
                            and isinstance(value.get("closed"), bool)):
                        continue
                    with self.changed:
                        self.state = value
                        if value.get("rejected_input_id") == self.sent_id:
                            self.sent_id = value["last_input_id"]
                        self.changed.notify_all()
        finally:
            with self.changed:
                if not self.state["closed"]:
                    self.state = dict(self.state, phase="failed", turn_id="", closed=True, revision="closed",
                                      error="图形对话已退出，请检查本地环境和 Codex 版本。")
                    self.state.pop("approval", None)
                self.changed.notify_all()
            self.stop()
            self.exit_code = self.process.wait()

    def snapshot(self):
        return dict(self.state, session_id=self.id, chat_attachments=True, terminal_profile=self.terminal_profile)

    def to_terminal(self, payload, bundle):
        """Prepare an exact Debian resume before retiring the only chat writer."""
        import session_history
        with self.writer:
            with self.changed:
                state = self.state
                thread = state.get("thread_id")
                if (not self.terminal_profile or self.stopped or state["closed"] or not thread
                        or payload.get("thread_id") != thread or payload.get("revision") != state["revision"]
                        or state["phase"] not in ("idle", "failed", "interrupted") or state["turn_id"]
                        or state.get("approval") or self.sent_id != state.get("last_input_id")
                        or self.uploads.pending):
                    raise HistoryUnavailable("会话已变化或仍有待处理的操作，请刷新后重试")
            home = self.launch_file.parent
            history = [row for row in session_history.scan_history([(home, "", "")], [], workspace=self.original["workspace"])
                       if row["id"] == thread]
            if len(history) != 1 or not state.get("last_input_id"):
                raise HistoryUnavailable("未找到唯一的原对话记录，请先完成一轮对话")
            if payload.get("gateway") != self.original["gateway"]:
                raise HistoryUnavailable("原网关已变化，请保留当前对话")
            fingerprint = history[0].get("_key_fingerprint")
            if (not fingerprint or not isinstance(payload.get("key"), str)
                    or fingerprint != session_history.key_fingerprint(payload["key"])):
                raise HistoryUnavailable("无法确认仍在使用原调用配置，请保留当前对话")
            # 'original' requires matching profile, key fingerprint, model and
            # directory. Never fork or resume whichever session ran last.
            launch = dict(self.original, client="codex", mode="resume", history_action="original",
                          history_id=thread, history_ref=history[0]["history_ref"], key=payload.get("key"))
            conversation = {}
            spec = launch_spec(launch, bundle=bundle, conversation=conversation)
            try:
                with self.changed:
                    if (self.state is not state or self.stopped or conversation.get("home") != home.resolve()
                            or not conversation.get("launch_file")):
                        raise HistoryUnavailable("无法确认原会话或 Debian 环境，请刷新后重试")
                    self.stop()
                if self.process.wait(timeout=6) != 0:
                    raise HistoryUnavailable("图形进程未正常退出，未启动第二个进程，请核对历史")
                terminal = Session(launch, prepared=(spec, conversation))
                terminal.id = self.id
                return terminal
            except Exception as error:
                if conversation.get("launch_file"):
                    conversation["launch_file"].unlink(missing_ok=True)
                if isinstance(error, (subprocess.TimeoutExpired, OSError)):
                    raise HistoryUnavailable("终端未启动，请检查运行环境后从历史恢复") from None
                raise

    def action(self, payload):
        operation = payload.get("action")
        if operation == "state":
            with self.changed:
                return self.snapshot()
        # Never forward generic JSON-RPC, terminal bytes, or arbitrary fields.
        with self.writer:
            with self.changed:
                state = self.state
                if self.stopped or state["closed"]:
                    raise HistoryUnavailable("该对话已经结束")
                if operation == "send":
                    text, identity = payload.get("text"), payload.get("input_id")
                    ids = payload.get("attachment_ids", [])
                    if ("attachments" in payload or not isinstance(text, str) or "\0" in text or
                            not (text.strip() or ids) or len(text.encode()) > 16384
                            or not isinstance(identity, str) or str(uuid.UUID(identity)) != identity.lower()):
                        raise ValueError("消息无效")
                    if identity == state["last_input_id"]:
                        return self.snapshot()
                    if state["phase"] not in ("idle", "failed", "interrupted") or state["turn_id"]:
                        raise HistoryUnavailable("当前对话还未准备好，请等待本轮结束")
                    request = dict(action=operation, text=text, input_id=identity)
                    attachments = self.uploads.resolve(ids)
                    if attachments:
                        request["attachments"] = attachments
                        for key in ids:
                            self.uploads.pending.pop(key)
                    self.sent_id = identity
                    def accepted(): return identity in (self.state["last_input_id"], self.state.get("rejected_input_id"))
                elif operation == "stop":
                    turn = payload.get("turn_id")
                    if not turn or turn != state["turn_id"] or state["phase"] not in ("working", "approval"):
                        raise HistoryUnavailable("该轮已经结束，请刷新对话")
                    request = dict(action=operation, turn_id=turn)
                    def accepted(): return self.state["turn_id"] != turn
                elif operation == "decision":
                    identity, allow = payload.get("request_id"), payload.get("allow")
                    if (not identity or not isinstance(allow, bool) or state["phase"] != "approval"
                            or identity != (state.get("approval") or {}).get("id")):
                        raise HistoryUnavailable("审批已失效或操作无效，请刷新对话")
                    request = dict(action=operation, request_id=identity, allow=allow)
                    def accepted(): return (self.state.get("approval") or {}).get("id") != identity
                else:
                    raise ValueError("不支持的对话操作")
            self.process.stdin.write((json.dumps(request, ensure_ascii=False) + "\n").encode())
            self.process.stdin.flush()
            with self.changed:
                # Never retry a write. A slow guest may acknowledge on a later poll.
                self.changed.wait_for(lambda: self.stopped or self.state["closed"] or accepted(), timeout=.8)
                return self.snapshot()

    def stop(self):
        with self.changed:
            if self.stopped: return
            self.stopped = True
            self.changed.notify_all()
        self.launch_file.unlink(missing_ok=True)
        # EOF lets the guest reap its own children. Only the bridge's process
        # group is terminated on timeout, never a shared VM or sibling sessions.
        def reap():
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    self.process.wait(timeout=2)
                    return
                except subprocess.TimeoutExpired:
                    try: os.killpg(self.process.pid, sig)
                    except ProcessLookupError: return
        threading.Thread(target=reap, daemon=True).start()
        try:
            self.process.stdin.close()
        except OSError:
            pass


class BridgeServer(ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self, address, token, version="", build=0):
        if address[0] != "127.0.0.1" or len(token) < 32:
            raise ValueError("桥接只允许本机回环与随机凭据")
        self.token, self.sessions, self.guard = token, {}, threading.Lock()
        self.remotes = {}
        self.version, self.build = version, build
        self.runtime = None
        self.bundle = Path(__file__).resolve().parent
        if str(self.bundle) not in sys.path:
            sys.path.insert(0, str(self.bundle))
        runtime_dir = Path.home() / ".local/share/agent-workbench/runtime"
        if (self.bundle / "workbench_runtime.py").is_file():
            import importlib.util
            spec = importlib.util.spec_from_file_location("workbench_runtime", self.bundle / "workbench_runtime.py")
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            self.runtime = module.RuntimeInstaller(runtime_dir, bundle=self.bundle)
        super().__init__(address, Handler)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): return

    def reply(self, code, value):
        data = json.dumps(value, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try: self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError): return

    def handle_request(self):
        if not hmac.compare_digest(self.headers.get("Authorization", ""), "Bearer " + self.server.token):
            return self.reply(401, {"error": "未授权的本机桥接请求"})
        uri = urlsplit(self.path)
        try:
            if self.command == "GET" and uri.path == "/health":
                return self.reply(200, {"service": "agent-workbench-termux", "version": self.server.version,
                                        "build": self.server.build, "capabilities": ["pty", "chat-v1", "ssh", "ssh-pairing", "ssh-address-verification", "ssh-jump-agent-v1", "remote-workbench", "remote-connection-state", "remote-observe", "debian-runtime", "debian-shell", "linux-vm", "vm-agent", "versioned-runtime", "agy-client", "usage", "history", "history-actions", "history-archive", "history-projects", "history-project-archive", "tool-bridge"]})
            if self.command == "GET" and uri.path == "/usage":
                return self.reply(200, usage_snapshot())
            if self.command == "GET" and uri.path == "/tools":
                query = parse_qs(uri.query)
                client = query.get("client", [""])[0]
                environment = query.get("environment", ["debian"])[0]
                if client not in ("codex", "claude", "agy") or environment not in ("debian", "vm"):
                    raise ValueError("请选择本地运行环境与客户端")
                if environment == "vm":
                    from linux_vm import LinuxVM
                    return self.reply(200, LinuxVM().manage_tools("get", client, {}))
                import tool_bridge
                return self.reply(200, tool_bridge.public_settings(Path.home() / ".local/share/agent-workbench/tools/debian" / client))
            if self.command == "GET" and uri.path == "/history":
                history, codex_homes, claude_homes = history_context(Path.home())
                query = parse_qs(uri.query)
                selected_workspace = None if query.get("scope") == ["all"] else query.get("workspace", [""])[0]
                selected_client = query.get("client", [None])[0]
                rows = history.scan_history(codex_homes, claude_homes, limit=500,
                                            workspace=selected_workspace, client=selected_client)
                if selected_client in (None, "agy"):
                    rows = sorted(rows + agy_rows(Path.home(), selected_workspace), key=lambda row: row["updated_at"], reverse=True)[:500]
                rows = history.archive_rows(rows, Path.home() / ".local/share/agent-workbench/history-archive",
                                            include_archived=query.get("archive") == ["all"])
                return self.reply(200, {"sessions": history.public_rows(
                    history.apply_metadata(history.mark_scope(rows, "workbench"), Path.home() / ".local/share/agent-workbench"))})
            payload = {}
            if self.command == "POST":
                length = int(self.headers.get("Content-Length", 0))
                limit = 1024 * 1024 if uri.path.startswith("/remote/") and uri.path.endswith("/rpc") else MAX_REQUEST
                if re.fullmatch(r"/sessions/[0-9a-f]{32}/attachment", uri.path):
                    limit = 192 * 1024
                if not 0 <= length <= limit: return self.reply(413, {"error": "请求过大"})
                payload = json.loads(self.rfile.read(length) or b"{}")
                if not isinstance(payload, dict): raise ValueError("请求格式错误")
            if self.command == "POST" and uri.path == "/history/archive":
                import session_history as history
                row = resolve_local_history(Path.home(), payload)
                history.set_archived(row, Path.home() / ".local/share/agent-workbench/history-archive", payload.get("archived"))
                return self.reply(200, {"archived": payload["archived"]})
            if self.command == "GET" and uri.path == "/history/projects":
                history, _, _ = history_context(Path.home())
                root = Path.home() / ".local/share/agent-workbench"
                projects = history.project_listing(history.load_metadata(root), root)
                if parse_qs(uri.query).get("archive") != ["all"]:
                    projects = [p for p in projects if not p["archived"]]
                return self.reply(200, {"projects": projects})
            if self.command == "POST" and uri.path == "/history/rename":
                history, _, _ = history_context(Path.home())
                history.rename_session(payload.get("history_ref"), payload.get("title"), Path.home() / ".local/share/agent-workbench")
                return self.reply(200, {"renamed": True})
            if self.command == "POST" and uri.path == "/history/project":
                history, _, _ = history_context(Path.home())
                root = Path.home() / ".local/share/agent-workbench"
                action = payload.get("action")
                if action == "create": value = history.create_project(payload.get("name"), payload.get("parent_id"), root)
                elif action == "rename": value = history.rename_project(payload.get("project_id"), payload.get("name"), root)
                elif action == "archive":
                    history.set_project_archived(payload.get("project_id"), payload.get("archived"), root)
                    value = {"archived": payload["archived"]}
                elif action == "delete": history.delete_project(payload.get("project_id"), root); value = {"deleted": True}
                elif action == "assign": history.assign_session_project(payload.get("history_ref"), payload.get("project_id"), root); value = {"assigned": True}
                else: raise ValueError("历史项目操作无效")
                return self.reply(200, {"project": value} if action in ("create", "rename") else value)
            if self.command == "POST" and uri.path == "/remote/verify-address":
                from remote_workbench import verify_ssh_address
                return self.reply(200, verify_ssh_address(payload.get("ssh", {}), payload.get("host"), payload.get("port", 22)))
            if self.command == "POST" and uri.path == "/remote/connect":
                from remote_workbench import RemoteConnection, remote_command, verify_ssh_address
                target = payload.get("ssh", {})
                target_id = str(uuid.UUID(str(target.get("id"))))
                if not jump_proxy("ssh", target):
                    verified = verify_ssh_address(target, target.get("host"), target.get("port", 22))
                    if not verified.get("verified"):
                        raise ValueError("仅支持局域网内身份已核对的电脑，请确认两端连接同一 Wi-Fi 后重连")
                    target = {**target, "host": verified["host"]}
                # Apply the exact same host/user validation as the ordinary SSH launcher.
                launch_spec({"client": "ssh", "ssh": target}, bundle=self.server.bundle)
                with self.server.guard:
                    previous = self.server.remotes.get(target_id)
                    # One computer gets one login tunnel.  Reuse a ready tunnel
                    # as well as a password prompt; replacing it created several
                    # identical "电脑登录" tabs on the tablet.
                    if (previous and previous.exit_code is None and not previous.stopped and not payload.get("replace_connection")
                            and getattr(previous, "route", "") == target.get("route", "")):
                        return self.reply(200, {"id": previous.id})
                    if previous:
                        previous.stop()
                        self.server.sessions.pop(previous.id, None)
                    marker = "WB1:" + uuid.uuid4().hex + ":"
                    env = os.environ.copy()
                    env["PATH"] = str(Path.home().parent / "usr/bin") + ":" + env.get("PATH", "")
                    executable = shutil.which("ssh", path=env["PATH"])
                    if not executable: raise ValueError("请安装 Termux OpenSSH")
                    command = paired_ssh_arguments(executable, Path.home(), env, target, target["host"], target["user"], target.get("port", 22),
                                                   remote_command(target["platform"], marker))
                    connection = RemoteConnection.open(command, target_id, marker)
                    connection.route = target.get("route", "")
                    self.server.remotes[target_id] = connection
                    from remote_workbench import RemoteSession
                    for session in self.server.sessions.values():
                        if isinstance(session, RemoteSession) and session.connection.owner == target_id:
                            session.connection = connection
                    self.server.sessions[connection.id] = connection
                return self.reply(201, {"id": connection.id})
            remote_match = re.fullmatch(r"/remote/([0-9a-f-]{36})(/rpc|/attach|/observe)?", uri.path)
            if remote_match:
                from remote_workbench import RemoteSession
                target_id = str(uuid.UUID(remote_match.group(1)))
                connection = self.server.remotes.get(target_id)
                if self.command == "GET":
                    return self.reply(200, {"connected": bool(connection and connection.ready),
                                            "error": connection.error if connection else "", "schema": 1,
                                            "login_id": connection.id if connection else "",
                                            "retryable": bool(connection and connection.retryable),
                                            "phase": "idle" if connection is None else "ready" if connection.ready else
                                                     "failed" if connection.exit_code is not None else "connecting"})
                if connection is None: raise HistoryUnavailable("请先连接电脑工作台")
                if self.command == "POST" and remote_match.group(2) == "/rpc":
                    return self.reply(200, connection.call(payload))
                if self.command == "POST" and remote_match.group(2) in ("/observe", "/attach"):
                    # Old bridges unconditionally claim control on /attach. Keep
                    # viewing on a distinct route that cannot fall back to it.
                    observe = remote_match.group(2) == "/observe"
                    request = {"op": "observe" if observe else "attach", "session_id": payload.get("session_id")}
                    if not observe:
                        request["take_control"] = True
                    value = connection.call(request)
                    if value["id"] != request["session_id"]:
                        raise ValueError("电脑返回的会话不匹配，请刷新后重试")
                    read_only = observe or value.get("can_write") is False
                    with self.server.guard:
                        if self.server.remotes.get(target_id) is not connection:
                            raise ValueError("电脑连接已切换，请刷新后重试")
                        existing = next((s for s in self.server.sessions.values() if isinstance(s, RemoteSession)
                                         and s.connection is connection and s.remote_id == value["id"]), None)
                        proxy = existing or RemoteSession(connection, value, read_only=read_only)
                        proxy.read_only = read_only
                        self.server.sessions[proxy.id] = proxy
                    return self.reply(200, {**value, "id": proxy.id, "remote_id": value["id"], "can_write": not read_only})
            if self.command == "POST" and uri.path == "/tools":
                client, environment = payload.get("client"), payload.get("environment", "debian")
                action = payload.get("action")
                if client not in ("codex", "claude", "agy") or environment not in ("debian", "vm") or action not in ("save", "import"):
                    raise ValueError("工具操作参数无效")
                if action == "import" and payload.get("kind") == "plugin" and client not in ("claude", "agy"):
                    raise ValueError("Codex 支持 MCP 与 Skills；Claude 和 Antigravity 还可导入各自格式的插件")
                if environment == "vm":
                    from linux_vm import LinuxVM
                    return self.reply(200, LinuxVM().manage_tools(action, client, payload))
                import tool_bridge
                root = Path.home() / ".local/share/agent-workbench/tools/debian" / client
                value = tool_bridge.save_settings(root, payload, client) if action == "save" else tool_bridge.import_directory(root, payload.get("path", ""), payload.get("kind"), client)
                return self.reply(200, value)
            if uri.path == "/runtime" and self.server.runtime:
                if self.command == "GET": return self.reply(200, self.server.runtime.status())
                if self.command == "POST": return self.reply(202, self.server.runtime.start(payload.get("clients"), payload.get("environment", "debian")))
            if uri.path == "/vm" and self.command == "POST":
                from linux_vm import LinuxVM
                vm = LinuxVM()
                action = payload.get("action")
                if action == "start": result = vm.start()
                elif action == "stop": result = vm.stop()
                else: raise ValueError("虚拟机操作无效")
                return self.reply(200, result)
            if uri.path == "/sessions" and self.command == "POST":
                with self.server.guard:
                    if (payload.get("client") == "codex" and payload.get("history_action") == "original"
                            and payload.get("history_id")):
                        thread = payload["history_id"]
                        for existing in self.server.sessions.values():
                            if existing.exit_code is None and (getattr(existing, "resumed_thread", None) == thread
                                    or isinstance(existing, ChatSession) and existing.state.get("thread_id") == thread):
                                raise HistoryUnavailable("原会话已在运行，请切回对应标签")
                    if sum(s.exit_code is None for s in self.server.sessions.values()) >= 8:
                        return self.reply(409, {"error": "最多同时运行 8 个终端"})
                    session_class = ChatSession if payload.get("chat") is True else Session
                    session = session_class(payload, bundle=self.server.bundle)
                    self.server.sessions[session.id] = session
                created = {"id": session.id}
                if isinstance(session, ChatSession):
                    created["chat"] = True
                elif session.conversation:
                    created["conversation"] = True
                return self.reply(201, created)
            pairing = re.fullmatch(r"/ssh-pairing/([0-9a-f-]{36})", uri.path)
            if self.command == "DELETE" and pairing:
                pairing_id = str(uuid.UUID(pairing.group(1)))
                directory = Path.home() / ".local/share/agent-workbench/ssh" / pairing_id
                with self.server.guard:
                    for file in ("id_ed25519", "id_ed25519.pub", "known_hosts", "paired"):
                        (directory / file).unlink(missing_ok=True)
                    if directory.is_dir() and not any(directory.iterdir()):
                        directory.rmdir()
                return self.reply(200, {"ok": True})
            match = re.fullmatch(r"/sessions/([0-9a-f]{32})(/input|/resize|/terminate|/chat|/conversation|/conversation-file|/attachment)?", uri.path)
            if not match: return self.reply(404, {"error": "接口不存在"})
            session = self.server.sessions.get(match.group(1))
            if self.command == "POST" and match.group(2) == "/chat" and payload.get("action") in ("state", "terminal"):
                # Only serialize chat transitions. Other PTYs must keep polling,
                # resizing and accepting input while the helper exits.
                with self.server.guard:
                    session = self.server.sessions.get(match.group(1))
                    if isinstance(session, ChatSession) and payload.get("action") == "terminal":
                        session = session.to_terminal(payload, self.server.bundle)
                        self.server.sessions[session.id] = session
                # Reconcile a lost handoff reply via the same tab ID.
                if isinstance(session, Session) and session.resumed_thread:
                    return self.reply(200, dict(session_id=session.id, terminal=True,
                                                thread_id=session.resumed_thread))
            if session is None: return self.reply(404, {"error": "终端不存在，Termux 可能已重启"})
            if self.command == "POST" and match.group(2) == "/conversation-file":
                from local_conversation import preview_document, snapshot
                if isinstance(session, ChatSession) and not session.uploads.vm and not session.stopped:
                    workspace = session.original["workspace"]
                elif isinstance(session, Session) and session.conversation and snapshot(session)["available"]:
                    workspace = session.conversation["workspace"]
                else:
                    raise HistoryUnavailable("当前会话不支持预览")
                try:
                    document = preview_document(workspace, payload.get("path"))
                except (OSError, ValueError, RuntimeError):
                    raise HistoryUnavailable("当前项目无法预览此文件") from None
                if self.server.sessions.get(session.id) is not session or session.exit_code is not None:
                    raise HistoryUnavailable("当前会话已变化")
                return self.reply(200, document)
            if isinstance(session, ChatSession):
                if self.command == "POST" and match.group(2) == "/attachment":
                    with session.writer:
                        if session.stopped or session.state["closed"]:
                            raise HistoryUnavailable("该对话已经结束")
                        try:
                            return self.reply(200, session.uploads.receive(payload))
                        except subprocess.SubprocessError:
                            raise HistoryUnavailable("未能传输附件至 Linux VM，请检查连接") from None
                if self.command == "POST" and match.group(2) == "/chat":
                    return self.reply(200, session.action(payload))
                if self.command == "DELETE" and not match.group(2):
                    with self.server.guard:
                        if self.server.sessions.get(session.id) is not session:
                            raise HistoryUnavailable("会话类型已变化，请刷新后重试")
                        self.server.sessions.pop(session.id, None)
                    session.stop()
                    return self.reply(200, {"stopping": True})
                return self.reply(405, {"error": "该操作仅用于终端"})
            if self.command == "POST" and match.group(2) == "/conversation":
                if not isinstance(session, Session) or not session.conversation:
                    return self.reply(405, {"error": "当前终端不支持对话视图"})
                from local_conversation import snapshot
                return self.reply(200, snapshot(session, payload.get("if_revision")))
            if self.command == "GET" and not match.group(2):
                query = parse_qs(uri.query)
                after = int(query.get("after", [0])[0])
                if query.get("read_only") == ["1"]:
                    from remote_workbench import RemoteSession
                    if isinstance(session, RemoteSession):
                        return self.reply(200, session.snapshot(after, read_only=True))
                return self.reply(200, session.snapshot(after))
            if self.command == "DELETE" and not match.group(2):
                with self.server.guard:
                    for target_id, connection in list(self.server.remotes.items()):
                        if connection is session:
                            self.server.remotes.pop(target_id, None)
                    if hasattr(session, "owner"):
                        self.server.sessions.pop(session.id, None)
                session.stop()
                if hasattr(session, "remote_id"):
                    with self.server.guard:
                        self.server.sessions.pop(session.id, None)
                return self.reply(200, {"stopping": True})
            if self.command == "POST" and match.group(2) == "/input":
                data = base64.b64decode(payload.get("data", ""), validate=True)
                session.write(data)
                return self.reply(200, {"ok": True})
            if self.command == "POST" and match.group(2) == "/terminate":
                if hasattr(session, "terminate"): session.terminate()
                else: session.stop()
                return self.reply(200, {"stopping": True})
            if self.command == "POST" and match.group(2) == "/resize":
                session.resize(payload.get("cols", 80), payload.get("rows", 24))
                return self.reply(200, {"ok": True})
            return self.reply(405, {"error": "操作不支持"})
        except HistoryUnavailable as exc:
            return self.reply(409, {"error": str(exc)})
        except ValueError as exc:
            if uri.path.startswith("/remote/") or "/sessions/" in uri.path and hasattr(locals().get("session"), "remote_id"):
                return self.reply(409, {"error": str(exc)[:240]})
            return self.reply(400, {"error": "参数无效；请检查模型、目录及已安装的客户端"})
        except (TypeError, KeyError):
            # Expected validation messages never contain the submitted key or body.
            return self.reply(400, {"error": "参数无效；请检查模型、目录及已安装的客户端"})
        except OSError:
            return self.reply(409, {"error": "进程无法启动或已经退出，请检查 Termux 环境"})

    do_GET = handle_request
    do_POST = handle_request
    do_DELETE = handle_request


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--token", required=True)
    parser.add_argument("--version", default="")
    parser.add_argument("--build", type=int, default=0)
    options = parser.parse_args()
    os.umask(0o077)
    BridgeServer(("127.0.0.1", options.port), options.token, options.version, options.build).serve_forever()
