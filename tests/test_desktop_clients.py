import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "backend"))
import desktop_clients as clients


class DesktopClientTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        env = mock.patch.dict(os.environ, HOME=str(self.home), PATH="/usr/bin:/bin")
        env.start()
        self.addCleanup(env.stop)
        # Don't discover a developer's system packages during the test.
        original = Path.is_file
        patch = mock.patch.object(Path, "is_file", lambda path: path.is_relative_to(self.home) and original(path))
        patch.start()
        self.addCleanup(patch.stop)
        pinned = clients.catalog()
        catalog = mock.patch.object(clients, "catalog", return_value=pinned)
        catalog.start()
        self.addCleanup(catalog.stop)
        self.pinned = pinned

    def package(self, client, version, member=None):
        row = self.pinned[client]
        archive = self.home / "test.tgz"
        filename = {"codex": "package/vendor/" + row.get("target", "") + "/bin/codex",
                    "claude": "package/claude", "agy": "antigravity"}[client]
        with tarfile.open(archive, "w:gz") as tar:
            data = f"#!/bin/sh\necho {version}\n".encode()
            info = tarfile.TarInfo(member or filename)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
        row["sha512"] = hashlib.sha512(archive.read_bytes()).hexdigest()
        return mock.patch.object(clients, "download", side_effect=lambda _, file, progress: shutil.copyfile(archive, file))

    def test_all_platforms_have_pins(self):
        data = json.loads((ROOT / "shared/desktop-clients.json").read_text())
        self.assertEqual(set(data), {"darwin-arm64", "darwin-x64", "win32-x64"})
        for rows in data.values():
            self.assertEqual(set(rows), set(clients.CLIENTS))
            for item in rows.values():
                self.assertTrue(0 < item["size"] <= clients.MAX_BYTES)
                self.assertRegex(item["sha512"], r"^[0-9a-f]{128}$")
                self.assertRegex(item["version"], r"^\d+\.\d+\.\d+$")
                self.assertTrue(item["url"].startswith(("https://registry.npmjs.org/", "https://storage.googleapis.com/antigravity-public/")))

    def test_partial_transfer_resumes_and_reports_real_bytes(self):
        package = dict(self.pinned["codex"], size=6, sha512=hashlib.sha512(b"abcdef").hexdigest())
        archive = self.home / "download"
        events = []
        def attempt(command, **kwargs):
            resumed = "--continue-at" in command
            child = mock.MagicMock()
            child.__enter__.return_value = child
            child.returncode = 0 if resumed else 18
            def communicate(timeout):
                if resumed:
                    self.assertEqual(archive.read_bytes(), b"abc")
                    with archive.open("ab") as output:
                        output.write(b"def")
                    return b"206", None
                archive.write_bytes(b"abc")
                return b"200", None
            child.communicate.side_effect = communicate
            return child
        with mock.patch.object(clients.subprocess, "Popen", side_effect=attempt), mock.patch.object(clients.time, "sleep"):
            clients.download(package, archive, lambda *event: events.append(event))
        clients.verify(archive, package)
        self.assertEqual(events, [("connecting", 0, 1), ("downloading", 3, 1),
                                  ("connecting", 3, 2), ("downloading", 6, 2)])

    def test_download_retry_is_bounded_and_does_not_retry_permanent_failures(self):
        for code, http, count, message in [(28, b"000", 3, "超时"), (22, b"503", 3, "503"),
                                          (22, b"404", 1, "404"), (60, b"000", 1, "证书"),
                                          (23, b"200", 1, "磁盘")]:
            with self.subTest(code=code, http=http), mock.patch.object(clients.subprocess, "Popen") as run, \
                    mock.patch.object(clients.time, "sleep"):
                child = run.return_value.__enter__.return_value
                child.returncode = code
                child.communicate.return_value = (http, None)
                with self.assertRaisesRegex(RuntimeError, message):
                    clients.download(self.pinned["codex"], self.home / "download")
                self.assertEqual(run.call_count, count)

    def test_clean_install_and_managed_upgrade(self):
        self.assertTrue(all(item["source"] == "missing" for item in clients.inventory()))
        for client in clients.CLIENTS:
            stages = []
            with self.package(client, self.pinned[client]["version"]):
                clients.install(client, stages.append)
            self.assertEqual(stages, ["checking", "verifying", "unpacking", "validating", "activating"])
            self.assertEqual(clients.executable(client), clients.managed(client))
            self.assertEqual(clients.version(clients.executable(client)), self.pinned[client]["version"])
            with self.assertRaises(RuntimeError):
                clients.install(client)
        old = clients.executable("codex").resolve()
        self.pinned["codex"]["version"] = "9.9.9"
        with self.package("codex", "9.9.9"):
            clients.install("codex")
        self.assertTrue(old.is_file())
        self.assertEqual(clients.version(clients.executable("codex")), "9.9.9")
        self.pinned["codex"]["version"] = "1.0.0"
        self.assertFalse(clients.inspect("codex", self.pinned["codex"])["installable"])

    def test_system_version_is_never_overwritten(self):
        for client in clients.CLIENTS:
            path = self.home / ".local/bin" / client
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("#!/bin/sh\necho 0.0.1\n")
            path.chmod(0o755)
            row = clients.inspect(client, self.pinned[client])
            self.assertTrue(row["newer"])
            self.assertFalse(row["installable"])
            with mock.patch.object(clients, "download") as download, self.assertRaises(RuntimeError):
                clients.install(client)
            download.assert_not_called()
            self.assertEqual(clients.version(path), "0.0.1")

    def test_reject_corruption_mismatch_and_unsafe_archive_before_switch(self):
        with self.package("codex", self.pinned["codex"]["version"]):
            clients.install("codex")
        old = clients.executable("codex").resolve()
        pin = self.pinned["codex"]
        pin["version"] = "9.9.9"
        with self.package("codex", "9.9.9"), self.assertRaisesRegex(ValueError, "校验失败"):
            pin["sha512"] = "0" * 128
            clients.install("codex")
        with self.package("codex", "9.9.8"), self.assertRaisesRegex(ValueError, "版本验证失败"):
            clients.install("codex")
        with self.package("codex", "9.9.9", "package/vendor/" + pin["target"] + "/../bad"), self.assertRaises(ValueError):
            clients.install("codex")
        self.assertEqual(old, clients.executable("codex").resolve())
        with self.assertRaises(ValueError):
            clients.install("../other")
