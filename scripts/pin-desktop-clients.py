"""Refresh the desktop catalog after choosing versions for the next build."""
import base64
import concurrent.futures
import json
import os
from pathlib import Path
import re
import subprocess

CODEX = "0.177.4"
CLAUDE = "2.1.345"
PLATFORMS = {
    "darwin-arm64": ("darwin_arm64", "aarch64-apple-darwin"),
    "darwin-x64": ("darwin_amd64", "x86_64-apple-darwin"),
    "win32-x64": ("windows_amd64", "x86_64-pc-windows-msvc"),
}


def get(url):
    return json.loads(subprocess.check_output(["curl", "--proto", "=https", "-fsS", "--retry", "3", url]))


def package_size(url):
    # npm may omit Content-Length even on HEAD. Pin the actual archive size.
    headers = subprocess.check_output(["curl", "-q", "--proto", "=https", "-fsS", "--retry", "3",
                                       "--range", "0-0", "--max-filesize", "1", "-D", "-", "-o", os.devnull, url])
    match = re.search(rb"(?im)^content-range: bytes 0-0/(\d+)\r?$", headers)
    if not match or not 0 < int(match[1]) <= 512 * 1024 ** 2:
        raise ValueError("Invalid client archive size")
    return int(match[1])


def npm(name, version):
    package = get(f"https://registry.npmjs.org/{name.replace('/', '%2f')}/{version}")
    assert package["name"] == name and package["version"] == version
    dist = package["dist"]
    assert dist["tarball"].startswith(f"https://registry.npmjs.org/{name}/-/")
    assert dist["integrity"].startswith("sha512-")
    return dict(url=dist["tarball"], size=package_size(dist["tarball"]),
                sha512=base64.b64decode(dist["integrity"][7:]).hex())


def catalog(platform):
    google, target = PLATFORMS[platform]
    agy = get(f"https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/{google}.json")
    assert agy["url"].startswith("https://storage.googleapis.com/antigravity-public/antigravity-cli/")
    assert re.fullmatch(r"\d+\.\d+\.\d+", agy["version"]) and re.fullmatch("[0-9a-f]{128}", agy["sha512"])
    return platform, {
        "codex": dict(version=CODEX, target=target, **npm("@openai/codex", f"{CODEX}-{platform}")),
        "claude": dict(version=CLAUDE, **npm(f"@anthropic-ai/claude-code-{platform}", CLAUDE)),
        "agy": dict(version=agy["version"], url=agy["url"], size=package_size(agy["url"]), sha512=agy["sha512"]),
    }


if __name__ == "__main__":
    with concurrent.futures.ThreadPoolExecutor() as pool:
        result = dict(pool.map(catalog, PLATFORMS))
    (Path(__file__).resolve().parents[1] / "shared/desktop-clients.json").write_text(
        json.dumps(result, indent=2) + "\n")
