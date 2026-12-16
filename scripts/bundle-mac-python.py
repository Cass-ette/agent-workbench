"""Include relocatable CPython for both slices of the universal macOS build."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile

VERSION = "3.12.16"
RELEASE = "20261215"
DIGESTS = {
    "aarch64": "608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255",
    "x86_64": "c6383b7e07bfda82bde259e716b1a66b57e794601bc883c4a60a14d5685fa995",
}


def bundle(output):
    output.mkdir(exist_ok=True, parents=True)
    cache = Path(__file__).resolve().parents[1] / "build/verified-runtimes"
    cache.mkdir(exist_ok=True, parents=True)
    for arch, digest in DIGESTS.items():
        name = f"cpython-{VERSION}+{RELEASE}-{arch}-apple-darwin-install_only_stripped.tar.gz"
        archive = cache / name
        if not archive.exists() or hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
            url = f"https://github.com/astral-sh/python-build-standalone/releases/download/{RELEASE}/{name}"
            subprocess.run(["/usr/bin/curl", "-fSLsS", "--proto", "=https", "--retry", "3", "--max-time", "1200",
                            "-o", str(archive), url], check=True)
            if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
                raise RuntimeError(f"{name} SHA-256 mismatch")
        with tempfile.TemporaryDirectory(dir=output) as temp:
            subprocess.run(["/usr/bin/tar", "-xzf", str(archive), "-C", temp], check=True)
            runtime = Path(temp) / "python"
            if not (runtime / "bin/python3").is_file():
                raise RuntimeError("Missing portable interpreter")
            destination = output / arch
            if destination.exists():
                destination.rename(Path(temp) / "previous")
            runtime.rename(destination)


if __name__ == "__main__":
    bundle(Path(sys.argv[1]))
