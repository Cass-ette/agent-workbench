"""Install the verified Google Linux CLI inside the selected guest."""
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
from urllib.request import urlopen

BASE = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.25-4542227695927296/"
PACKAGES = {
    ("aarch64", "glibc"): ("linux-arm/cli_linux_arm64.tar.gz", "dc0b974affde9623b159eec34d72fd48f0d220538a7fa60c68ff78615e65b732a3e02069f0c46c3c7d25493a19f9a6da6fe60dd71d35dc3eb1dc5718b747d446"),
    ("x86_64", "glibc"): ("linux-x64/cli_linux_x64.tar.gz", "b14aeb6be86ba4111ed327e18c6b7b624bb17d34dbf9d72b9e3abb77af7caf1108a45fe6f480764f1e95adeb684bc4112642bc0ce4d5a7637a6eef74edf85e0a"),
    ("aarch64", "musl"): ("linux-arm-musl/cli_linux_arm64_musl.tar.gz", "cb8e95157889f8b38b32eaa75b530473e602cdc800b7026ca30aae31fe3acd0ccfe7ad4f77f682350455f9507756811fe83d6835e7198eb89109cef1bf250195"),
    ("x86_64", "musl"): ("linux-x64-musl/cli_linux_x64_musl.tar.gz", "2b61481376d21aae1bd1f940b23b10a84aa7c123e7fd6c07983b9de1899969eabdc1a19a480d4aa94a30eed02ab7f4a6eefae5922c67f486aea93fb8b5f8820a"),
}


def main(libc):
    installed = shutil.which("agy")
    if installed and subprocess.run([installed, "--version"]).returncode == 0:
        return
    package = PACKAGES.get((platform.machine(), libc))
    if not package:
        raise SystemExit("此架构没有匹配的 Antigravity Linux 安装包")
    filename, checksum = package
    print("WB_CLIENT:agy:installing", flush=True)
    dest = Path("/usr/local/bin")
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest) as temporary:
        archive = Path(temporary) / "package.tgz"
        digest = hashlib.sha512()
        with urlopen(BASE + filename, timeout=60) as response, archive.open("wb") as output:
            while chunk := response.read(1024 * 1024):
                digest.update(chunk)
                output.write(chunk)
        if digest.hexdigest() != checksum:
            raise SystemExit("Antigravity 安装包 SHA-512 校验失败")
        candidate = Path(temporary) / "agy"
        with tarfile.open(archive) as tar, candidate.open("wb") as output:
            binary = tar.getmember("antigravity")
            if not binary.isfile():
                raise SystemExit("安装包中缺少 Antigravity 可执行文件")
            with tar.extractfile(binary) as source:
                shutil.copyfileobj(source, output)
        candidate.chmod(0o755)
        subprocess.run([candidate, "--version"], check=True)
        os.replace(candidate, dest / "agy")


if __name__ == "__main__":
    main(sys.argv[1])
