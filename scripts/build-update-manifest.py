"""Create the shared update manifest from the packages staged for a GitHub release."""

import argparse
import hashlib
import json
import plistlib
import re
import shutil
import subprocess
import zipfile
from pathlib import Path

REPO = "https://github.com/Cass-ette/agent-workbench"
VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"


def one_file(directory: Path, pattern: str) -> Path:
    matches = list(directory.glob(pattern))
    if len(matches) != 1:
        raise ValueError(f"Expected one {pattern} in {directory}")
    return matches[0]


def copy_previous_preview(previous: dict, output: Path, platforms: set[str]) -> list[dict]:
    """Carry forward the exact Windows and Android packages from the public preview feed."""
    retained = []
    for platform, arch, suffix in (("windows", "x64", "-setup.exe"), ("android", "universal", ".apk")):
        if platform not in platforms:
            continue
        entries = [p for p in previous["packages"] if p["platform"] == platform]
        item = entries[0]
        if not all((p["url"], p["sha256"], p["version"], p["size"], p.get("build"), p.get("release_version")) ==
                   (item["url"], item["sha256"], item["version"], item["size"], item.get("build"), item.get("release_version"))
                   for p in entries):
            raise ValueError(f"Conflicting retained {platform} packages")
        version = item["version"]
        if not re.fullmatch(VERSION, version) or item["channel"] != "preview" or item["arch"] != arch:
            raise ValueError(f"Invalid retained {platform} preview")
        name = f"Agent-Workbench-{platform}-{arch}-{item.get('release_version', version)}{suffix}"
        match = re.fullmatch(re.escape(REPO) + r"/releases/download/(workbench-preview-[0-9]+-[0-9]+)/" + re.escape(name), item["url"])
        if not match:
            raise ValueError(f"Unexpected download URL for {platform}")
        subprocess.run(["gh", "release", "download", match[1], "--repo", "Cass-ette/agent-workbench",
                        "--pattern", name, "--dir", str(output)], check=True)
        asset = output / name
        with asset.open("rb") as file:
            if asset.stat().st_size != item["size"] or hashlib.file_digest(file, "sha256").hexdigest() != item["sha256"]:
                raise ValueError(f"Previous {platform} installer checksum mismatch")
        retained.extend(entries)
    return retained


def build_manifest(artifacts: Path, notes: str, tag: str, output: Path, channel: str = "preview",
                   android_development_compatible: bool = False, preview_base: dict | None = None, preview_platform: str = "all") -> dict:
    if not re.fullmatch(f"(?:workbench-v{VERSION}|workbench-preview-[0-9]+-[0-9]+)", tag):
        raise ValueError("Release tag must use workbench-vMAJOR.MINOR.PATCH or workbench-preview-RUN-ATTEMPT")
    if channel not in {"preview", "stable"}:
        raise ValueError("Unknown release channel")
    if android_development_compatible and channel != "stable":
        raise ValueError("Android migration alias requires a stable release APK")
    if not notes.strip() or len(notes.encode("utf-8")) > 64 * 1024:
        raise ValueError("Provide release notes, up to 64 KiB")

    def package(source: Path, platform: str, arch: str, version: str, suffix: str, **extra) -> dict:
        if not re.fullmatch(VERSION, version):
            raise ValueError(f"Invalid {platform} version: {version}")
        size = source.stat().st_size
        if not 0 < size <= 1_073_741_824:
            raise ValueError(f"Invalid {platform} installer size: {size}")
        name = f"Agent-Workbench-{platform}-{arch}-{public_version or version}{suffix}"
        digest = hashlib.sha256()
        with source.open("rb") as file:
            for chunk in iter(lambda: file.read(1024 * 1024), b""):
                digest.update(chunk)
        digest = digest.hexdigest()
        shutil.copyfile(source, output / name)
        # Release metadata does not determine product maturity or update eligibility.
        if public_version:
            extra["release_version"] = public_version
        status = channel if public_version else ("preview" if version.split(".")[0] == "0" else "stable")
        return dict(platform=platform, arch=arch, channel=status, version=version,
                    url=f"{REPO}/releases/download/{tag}/{name}", size=size, sha256=digest, **extra)

    mac = one_file(artifacts / "macos-agent-workbench", "*.zip")
    with zipfile.ZipFile(mac) as archive:
        info = plistlib.loads(archive.read("Agent Workbench.app/Contents/Info.plist"))
    public_version = info.get("WorkbenchReleaseVersion")
    if public_version and (("-" in public_version) != (channel == "preview") or public_version.split("-")[0] != info["CFBundleShortVersionString"]):
        raise ValueError("Public and installer versions disagree")
    if info["CFBundleIdentifier"] != "com.cassette.agentworkbench":
        raise ValueError("Unexpected macOS bundle identifier")
    if preview_platform not in ("all", "desktop", "macos") or (preview_base is None) != (preview_platform == "all"):
        raise ValueError("A targeted preview requires a previous manifest")
    if preview_base is not None:
        if channel != "preview" or not tag.startswith("workbench-preview-") or (not public_version and not info["CFBundleShortVersionString"].startswith("0.")):
            raise ValueError("Single-platform builds are available only on the preview channel")
        output.mkdir(parents=True, exist_ok=False)
        packages = [package(mac, "macos", "universal", info["CFBundleShortVersionString"], ".zip")]
        retained_platforms = {"android", "windows"}
        if preview_platform == "desktop":
            windows_dir = artifacts / "windows-agent-workbench-installer"
            version = (windows_dir / "version.txt").read_text(encoding="utf-8").strip()
            packages.append(package(one_file(windows_dir, "*-setup.exe"), "windows", "x64", version, "-setup.exe"))
            retained_platforms.remove("windows")
        packages.extend(copy_previous_preview(preview_base, output, retained_platforms))
    else:
        windows_dir = artifacts / "windows-agent-workbench-installer"
        windows_version = (windows_dir / "version.txt").read_text(encoding="utf-8").strip()
        android_dir = artifacts / ("android-agent-workbench-preview-apk" if channel == "preview" else "android-agent-workbench-stable")
        metadata = json.loads((android_dir / "output-metadata.json").read_text(encoding="utf-8"))
        variant = "debug" if channel == "preview" else "release"
        if metadata["applicationId"] != "com.cassette.workbench" or metadata["variantName"] != variant:
            raise ValueError(f"Expected the {variant} APK for com.cassette.workbench")
        apk_info, = metadata["elements"]
        if apk_info["filters"] or not 0 < apk_info["versionCode"] <= 2_100_000_000:
            raise ValueError("Expected one universal APK with a valid versionCode")
        if channel == "stable":
            expected = tag.removeprefix("workbench-v")
            versions = (info["CFBundleShortVersionString"], windows_version, apk_info["versionName"])
            if not tag.startswith("workbench-v") or any(v != expected for v in versions):
                raise ValueError("Stable packages must all match the stable release tag version")

        output.mkdir(parents=True, exist_ok=False)
        packages = [
            package(mac, "macos", "universal", info["CFBundleShortVersionString"], ".zip"),
            package(one_file(windows_dir, "*-setup.exe"), "windows", "x64", windows_version, "-setup.exe"),
            package(one_file(android_dir, "*.apk"), "android", "universal", apk_info["versionName"], ".apk",
                    build=apk_info["versionCode"], signing="development" if variant == "debug" else "release"),
        ]
    (output / "SHA256SUMS.txt").write_text(
        "".join(f"{p['sha256']}  {p['url'].rsplit('/', 1)[-1]}\n" for p in packages), encoding="utf-8")
    if channel == "preview" and public_version and preview_base is None:
        # CI verified the same persistent certificate for development and release installs.
        packages.append(dict(packages[-1], signing="release"))
    if android_development_compatible:
        # Older clients select by build type, not certificate. Both entries point to
        # the same verified release APK signed with the existing persistent key.
        packages.append(dict(packages[-1], signing="development"))
    return {"schema": 1, "notes": notes.strip(), "packages": packages}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--notes", type=Path, required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--channel", choices=("preview", "stable"), default="preview")
    parser.add_argument("--android-development-compatible", action="store_true",
                        help="Also offer the release APK to preview installs; requires verifying the same signing certificate")
    parser.add_argument("--preview-base", type=Path, help="Retain unselected installers from this public preview manifest")
    parser.add_argument("--preview-platform", choices=("all", "desktop", "macos"), default="all")
    args = parser.parse_args()
    notes = args.notes.read_text(encoding="utf-8")
    manifest = build_manifest(args.artifacts, notes, args.tag, args.output, args.channel, args.android_development_compatible,
                              json.loads(args.preview_base.read_text()) if args.preview_base else None, args.preview_platform)
    (args.output / "update.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
