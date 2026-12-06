"""Gateway and CLI contract shared by desktop, Debian and the Linux VM."""
import os
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

GATEWAY_ENV = ("AGY_LLM_GATEWAY_URL", "AGY_LLM_GATEWAY_WIRE_PROTOCOL",
               "AGY_LLM_GATEWAY_MODELS", "AGY_LLM_GATEWAY_API_KEY")


def gateway_base(gateway, protocol):
    if protocol not in ("openai", "genai"):
        raise ValueError("请选择 Antigravity 网关协议")
    base = gateway.rstrip("/")
    return base if urlsplit(base).path else base + ("/v1" if protocol == "openai" else "/v1beta")


def launch_options(gateway, protocol, model, key, permission, effort):
    cli_model = model.removeprefix("models/") if protocol == "genai" else model
    if not cli_model or cli_model.startswith("-") or any(c in cli_model for c in "\r\n\0"):
        raise ValueError("模型 ID 无效")
    env = dict(zip(GATEWAY_ENV, (gateway_base(gateway, protocol), protocol, cli_model, key)))
    args = ["--model", cli_model]
    if permission == "restricted":
        args.append("--sandbox")
    elif permission == "dangerous":
        args.extend(["--dangerously-skip-permissions", "--sandbox=false"])
    elif permission != "standard":
        raise ValueError("Antigravity 权限设置无效")
    if effort:
        args.extend(["--effort", effort])
    return args, env


def publish_new_file(staged, target):
    # Termux Python omits os.link. Serialize workbench publishers there and
    # rename the finished file within the same filesystem.
    if hasattr(os, "link"):
        os.link(staged, target)
        return
    import fcntl
    directory = os.open(target.parent, os.O_RDONLY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        if os.path.lexists(target):
            raise FileExistsError(str(target))
        os.rename(staged, target)
    finally:
        os.close(directory)


def ensure_default_project(home):
    # agy can restore by conversation ID before its new-chat initialization
    # creates this registry entry. Use the native empty project definition.
    folder = home / ".gemini/config/projects"
    path = folder / "default-cli-project.json"
    if folder.resolve() != home.resolve() / ".gemini/config/projects" or path.is_symlink():
        raise ValueError("Antigravity 私有项目路径无效。")
    if path.is_file():
        return
    folder.mkdir(parents=True, mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=folder, prefix=".workbench-project-") as staging:
        staged = Path(staging) / "project.json"
        staged.write_bytes(b'{"id":"default-cli-project","name":"CLI Project","projectResources":{}}\n')
        staged.chmod(0o600)
        try:
            publish_new_file(staged, path)
        except FileExistsError:
            if path.is_symlink() or not path.is_file():
                raise ValueError("Antigravity 默认项目路径无效。") from None
