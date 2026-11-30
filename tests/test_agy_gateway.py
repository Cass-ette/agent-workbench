import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid


BACKEND = Path(__file__).resolve().parents[1] / "backend" / "workbench_backend.py"


class AntigravityGatewayTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.project = self.root / "project"
        self.project.mkdir()
        self.bin = self.root / ".local/bin"
        self.bin.mkdir(parents=True)
        shim = self.bin / "agy"
        shim.write_text("#!" + sys.executable + "\n" + """
import json, os, sys
print(json.dumps({"home": os.environ["HOME"], "args": sys.argv[1:], "cwd": os.getcwd(),
                  "url": os.getenv("AGY_LLM_GATEWAY_URL"), "protocol": os.getenv("AGY_LLM_GATEWAY_WIRE_PROTOCOL"),
                  "key_matches": os.getenv("AGY_LLM_GATEWAY_API_KEY") == "test-only",
                  "global_key": "GEMINI_API_KEY" in os.environ, "xdg": "XDG_CONFIG_HOME" in os.environ}))
""")
        shim.chmod(0o700)
        self.config = self.root / ".config/agent-workbench"
        self.config.mkdir(parents=True)
        key = self.config / "free-api-key"
        key.write_text("test-only")
        key.chmod(0o600)
        self.env = dict(HOME=str(self.root), PATH=str(self.bin), GEMINI_API_KEY="external",
                        XDG_CONFIG_HOME=str(self.root / "global"))

    def invoke(self, action, *extra):
        result = subprocess.run([sys.executable, str(BACKEND), action, "--profile-id", "free",
                                 "--model", "custom", "--workspace", str(self.project), *extra],
                                env=self.env, check=True, capture_output=True, text=True)
        return json.loads(result.stdout)

    def test_launch_and_history_share_scope_without_exposing_credentials_to_history(self):
        (self.config / "gateway.json").write_text('{"url":"https://example.com/proxy/v1"}')
        row_id = str(uuid.uuid4())
        launch = self.invoke("agy-launch", "--reasoning-effort", "high", "--session-id", row_id)
        self.assertEqual(launch["args"], ["--model", "custom", "--conversation", row_id, "--effort", "high"])
        self.assertEqual(launch["url"], "https://example.com/proxy/v1")
        self.assertEqual(launch["cwd"], str(self.project.resolve()))
        self.assertTrue(launch["key_matches"])
        self.assertFalse(launch["global_key"] or launch["xdg"])
        (self.config / "free-api-key").chmod(0o644)  # Browsing history doesn't read the key.
        history = self.invoke("agy-history")
        self.assertEqual(history["home"], launch["home"])
        self.assertFalse(history["key_matches"])
        self.assertEqual(history["args"], ["conversations", "list", "--sort", "age", "--limit", "0"])
        self.assertNotEqual(self.invoke("agy-history", "--model", "another")["home"], history["home"])
        self.assertNotEqual(self.invoke("agy-history", "--workspace", str(self.root))["home"], history["home"])
        self.assertNotEqual(self.invoke("agy-history", "--agy-protocol", "genai")["home"], history["home"])

    def test_gemini_gateway_uses_its_version_path(self):
        result = self.invoke("agy-launch", "--agy-protocol", "genai")
        self.assertEqual(result["protocol"], "genai")
        self.assertTrue(result["url"].endswith("/v1beta"))
        self.assertEqual(result["args"], ["--model", "custom"])
        (self.config / "gateway.json").write_text('{"url":"https://example.com/gemini/v1beta"}')
        self.assertEqual(self.invoke("agy-launch", "--agy-protocol", "genai")["url"],
                         "https://example.com/gemini/v1beta")
