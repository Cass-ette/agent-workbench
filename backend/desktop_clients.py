"""Versioned, per-user macOS clients. Only the bundled catalog can select a package."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tarfile
import tempfile
import uuid

CLIENTS = ("codex", "claude", "agy")
MAX_BYTES = 512 * 1024 * 1024
BASE = Path(__file__).resolve().parent


def catalog():
    path = BASE / "desktop-clients.json"
    if not path.is_file():
        path = BASE.parent / "shared/desktop-clients.json"
    arch = {"arm64": "darwin-arm64", "x86_64": "darwin-x64"}[platform.machine()]
    return json.loads(path.read_text())[arch]


def root(client):
    if client not in CLIENTS:
        raise ValueError("未知的客户端")
    return Path.home() / ".config/agent-workbench/clients" / client


def managed(client):
    return root(client) / "current/bin" / client


def executable(client):
    local = Path.home() / ".local/bin"
    path = [Path(d) for d in os.environ.get("PATH", "").split(":") if d.startswith("/")]
    common = [local, Path("/opt/homebrew/bin"), Path("/usr/local/bin")]
    directories = path + common if client == "agy" else common + path
    for candidate in [managed(client), *(d / client for d in directories)]:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    return None


def version(path):
    # No gateway variables, launch arguments, or project working directory.
    env = {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "LANG") if k in os.environ}
    env["DISABLE_AUTOUPDATER"] = "1"
    try:
        result = subprocess.run([str(path), "--version"], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env,
                                cwd=Path.home(), timeout=8, check=True)
        match = re.search(rb"\b\d+\.\d+\.\d+\b", result.stdout[:1024])
        return match[0].decode() if match else None
    except (OSError, subprocess.SubprocessError):
        return None


def inspect(client, package):
    path = executable(client)
    current = version(path) if path else None
    target = package["version"]
    source = "missing" if not path else "managed" if path == managed(client) else "system"
    newer = bool(current and tuple(map(int, current.split("."))) < tuple(map(int, target.split("."))))
    return dict(id=client, source=source, path=str(path) if path else None, version=current,
                target=target, newer=newer, installable=not path or (source == "managed" and newer))


def inventory():
    packages = catalog()
    with ThreadPoolExecutor(max_workers=3) as pool:
        return list(pool.map(lambda name: inspect(name, packages[name]), CLIENTS))


def download(package, archive):
    # Fixed origin, no redirects or user curl configuration.
    url = package["url"]
    if not url.startswith(("https://registry.npmjs.org/@openai/codex/-/",
                           "https://registry.npmjs.org/@anthropic-ai/claude-code-darwin-",
                           "https://storage.googleapis.com/antigravity-public/antigravity-cli/")):
        raise ValueError("客户端来源不匹配")
    result = subprocess.run(["/usr/bin/curl", "-q", "--proto", "=https", "-fs", "--connect-timeout", "20",
                             "--max-time", "900", "--max-filesize", str(MAX_BYTES), "-o", str(archive), url])
    if result.returncode:
        raise RuntimeError("无法从官方来源下载客户端，请检查网络和磁盘空间后重试。")


def verify(archive, package):
    if archive.stat().st_size > MAX_BYTES:
        raise ValueError("安装包过大")
    digest = hashlib.sha512()
    with archive.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    if digest.hexdigest() != package["sha512"]:
        raise ValueError("安装包 SHA-512 校验失败，未更改客户端。")


def extract(archive, package, client, output):
    prefix = "package/vendor/" + package.get("target", "") + "/"
    binary = output / "bin" / client
    size = 0
    try:
        with tarfile.open(archive, "r|gz") as tar:
            for item in tar:
                if not item.isfile():
                    continue
                if client == "codex" and item.name.startswith(prefix):
                    relative = Path(item.name[len(prefix):])
                    if relative.is_absolute() or ".." in relative.parts:
                        raise ValueError("安装包路径无效")
                    dest = output / relative
                elif (client == "agy" and item.name == "antigravity") or (
                        client == "claude" and item.name == "package/claude"):
                    dest = binary
                elif item.name in ("package/LICENSE.md", "package/README.md", "package/LICENSE"):
                    dest = output / Path(item.name).name
                else:
                    continue
                size += item.size
                if size > 1024 ** 3:
                    raise ValueError("安装包解压后过大")
                dest.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(item) as source, dest.open("xb") as target:
                    shutil.copyfileobj(source, target)
                if dest == binary or item.mode & 0o111:
                    dest.chmod(0o755)
    except tarfile.TarError as error:
        raise ValueError("无法解压客户端") from error
    if not binary.is_file() or version(binary) != package["version"]:
        raise ValueError("客户端启动或版本验证失败，原版本未改动。")


def install(client):
    base = root(client)
    package = catalog()[client]
    base.mkdir(parents=True, mode=0o700, exist_ok=True)
    with (base / "install.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError("正在准备此客户端，请稍后再试。") from error
        before = inspect(client, package)
        if not before["installable"]:
            raise RuntimeError("已有可用版本，请刷新安装状态。")
        with tempfile.TemporaryDirectory(dir=base) as directory:
            stage = Path(directory)
            archive = stage / "package.tgz"
            download(package, archive)
            verify(archive, package)
            output = stage / "payload"
            extract(archive, package, client, output)
            if inspect(client, package) != before:
                raise RuntimeError("本机安装已变化，请刷新后重试。")
            release = base / (package["version"] + "-" + uuid.uuid4().hex)
            output.rename(release)
            # Publish only the complete directory. Existing processes keep their files.
            link = stage / "active"
            link.symlink_to(release.name, target_is_directory=True)
            os.replace(link, base / "current")
