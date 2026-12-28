import io
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import workbench_backend as BACKEND


class VaultSnapshotTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.orig = {
            "TEST_ROOT": BACKEND.TEST_ROOT,
            "CONFIG_DIR": BACKEND.CONFIG_DIR,
            "WORKSPACE": BACKEND.WORKSPACE,
            "KEY_FILE": BACKEND.KEY_FILE,
            "KEY_DIR": BACKEND.KEY_DIR,
            "PROFILE_INDEX": BACKEND.PROFILE_INDEX,
            "SETTINGS": BACKEND.SETTINGS,
            "EMPTY_MCP": BACKEND.EMPTY_MCP,
        }
        BACKEND.TEST_ROOT = self.root
        BACKEND.CONFIG_DIR = self.root / "config"
        BACKEND.WORKSPACE = self.root / "workspace"
        BACKEND.KEY_FILE = self.root / "free-api-key"
        BACKEND.KEY_DIR = self.root / "keys"
        BACKEND.PROFILE_INDEX = self.root / "key-profiles.json"
        BACKEND.SETTINGS = BACKEND.CONFIG_DIR / "settings.json"
        BACKEND.EMPTY_MCP = self.root / "empty-mcp.json"

    def tearDown(self):
        for k, v in self.orig.items():
            setattr(BACKEND, k, v)
        self.tmp.cleanup()

    def test_apply_and_export_supports_cross_platform_uuid_and_0600_keys(self):
        win_uuid = "550e8400-e29b-41d4-a716-446655440000"
        snapshot = {
            "profiles": [
                {
                    "id": "p-mac123",
                    "name": "Mac Primary",
                    "gateway": "https://api.mac.example.com/v1",
                    "model_catalog_url": "",
                    "api_key": "sk-mac-secret-001",
                },
                {
                    "id": win_uuid,
                    "name": "Win Synced",
                    "gateway": "https://api.win.example.com/proxy/v1",
                    "model_catalog_url": "https://api.win.example.com/models",
                    "api_key": "sk-win-secret-002",
                },
            ],
            "routes": [
                {
                    "id": "route-auto1",
                    "name": "Smart Failover",
                    "protocol": "anthropic",
                    "sticky": True,
                    "recover_mode": "cooldown",
                    "default_model": "claude-sonnet-4-5",
                    "updated_at": 1798447200,
                    "rules": [
                        {
                            "id": "rule-1",
                            "label": "Default",
                            "match_pattern": "*",
                            "nodes": [
                                {"id": "node-1", "profile_id": "p-mac123", "allowed_models": ["claude-*"]},
                                {"id": "node-2", "profile_id": win_uuid, "allowed_models": []},
                            ],
                        }
                    ],
                }
            ],
        }

        out = io.StringIO()
        with patch("sys.stdin", io.StringIO(json.dumps(snapshot))), patch("sys.stdout", out):
            BACKEND.vault_snapshot_apply_stdin()
        summary = json.loads(out.getvalue())
        self.assertEqual(summary, {"profile_count": 2, "route_count": 1})

        # Verify 0o600 permissions on both key files.
        for pid in ("p-mac123", win_uuid):
            kp = BACKEND.KEY_DIR / f"{pid}.key"
            self.assertTrue(kp.is_file())
            self.assertEqual(stat.S_IMODE(kp.stat().st_mode), 0o600)

        # Export back and verify full roundtrip.
        exported_out = io.StringIO()
        with patch("sys.stdout", exported_out):
            BACKEND.vault_snapshot_export()
        exported = json.loads(exported_out.getvalue())
        by_id = {p["id"]: p for p in exported["profiles"]}
        self.assertEqual(set(by_id.keys()), {"p-mac123", win_uuid})
        self.assertEqual(by_id["p-mac123"]["api_key"], "sk-mac-secret-001")
        self.assertEqual(by_id[win_uuid]["api_key"], "sk-win-secret-002")
        self.assertEqual(by_id[win_uuid]["model_catalog_url"], "https://api.win.example.com/models")
        self.assertEqual(len(exported["routes"]), 1)
        self.assertEqual(exported["routes"][0]["id"], "route-auto1")

        # Applying snapshot without win_uuid removes its key file cleanly.
        snapshot["profiles"] = [snapshot["profiles"][0]]
        with patch("sys.stdin", io.StringIO(json.dumps(snapshot))), patch("sys.stdout", io.StringIO()):
            BACKEND.vault_snapshot_apply_stdin()
        self.assertFalse((BACKEND.KEY_DIR / f"{win_uuid}.key").exists())
        self.assertTrue((BACKEND.KEY_DIR / "p-mac123.key").exists())

    def test_apply_rejects_symlink_key_file(self):
        BACKEND.KEY_DIR.mkdir(parents=True)
        outside = self.root / "outside.txt"
        outside.write_text("keep")
        (BACKEND.KEY_DIR / "p-sym.key").symlink_to(outside)
        snapshot = {
            "profiles": [{
                "id": "p-sym",
                "name": "Sym",
                "gateway": "https://api.example.com",
                "api_key": "sk-test-12345",
            }],
            "routes": [],
        }
        with patch("sys.stdin", io.StringIO(json.dumps(snapshot))):
            with self.assertRaisesRegex(RuntimeError, "符号链接"):
                BACKEND.vault_snapshot_apply_stdin()
        self.assertEqual(outside.read_text(), "keep")


if __name__ == "__main__":
    unittest.main()
