import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid


BACKEND = Path(__file__).resolve().parents[1] / "backend/workbench_backend.py"


class OfficialCodexTests(unittest.TestCase):
    """Exercise the CLI boundary in a temporary HOME with an offline Codex stub."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.user = Path(tmp.name).resolve()
        self.project = self.user / "test project"
        self.project.mkdir()
        self.home = self.user / ".config/agent-workbench/codex/official-codex"
        self.system = self.user / ".codex"
        self.system.mkdir()
        (self.system / "config.toml").write_text("system config")
        stub = self.user / ".local/bin/codex"
        stub.parent.mkdir(parents=True)
        stub.write_text("""#!/bin/sh
set -eu
[ "$CODEX_HOME" = "$HOME/.config/agent-workbench/codex/official-codex" ] || exit 42
printf '%s\\n' "$@" > "$CODEX_HOME/args"
env > "$CODEX_HOME/env"
while [ "$1" = "-c" ]; do shift 2; done
case "$*" in
    'login status')
        if [ -f "$CODEX_HOME/wrong" ]; then echo 'Logged in using an API key - private-value' >&2
        elif [ -f "$CODEX_HOME/signed" ]; then echo 'Logged in using ChatGPT' >&2
        else echo 'Not logged in' >&2; exit 1; fi ;;
    login) touch "$CODEX_HOME/signed" ;;
    logout) rm "$CODEX_HOME/signed" ;;
    *) pwd > "$CODEX_HOME/launched" ;;
esac
""")
        stub.chmod(0o700)

    def invoke(self, *args, success=True):
        result = subprocess.run(
            [sys.executable, "-I", str(BACKEND), *args], capture_output=True, text=True,
            env={"HOME": str(self.user), "PATH": "/usr/bin:/bin", "CODEX_HOME": str(self.system),
                 "CCH_API_KEY": "private-value", "OPENAI_API_KEY": "private-value",
                 "OPENAI_BASE_URL": "https://custom.example", "HTTPS_PROXY": "http://localhost:1234"},
            cwd=self.project, timeout=15,
        )
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertNotIn("private-value", result.stdout + result.stderr)
        return result.stdout

    def status(self):
        return json.loads(self.invoke("codex-official-status"))["status"]

    def test_sign_in_launch_and_sign_out_are_isolated_from_system_and_gateway(self):
        self.assertEqual(self.status(), "signedOut")
        self.invoke("codex-official-launch", "--workspace", str(self.project), success=False)
        self.invoke("codex-official-login")
        self.assertEqual(self.status(), "signedIn")
        self.invoke("codex-official-launch", "--workspace", str(self.project), "--permission-mode", "standard")
        self.assertEqual((self.home / "launched").read_text().strip(), str(self.project))
        self.assertEqual(self.home.stat().st_mode & 0o777, 0o700)
        args = (self.home / "args").read_text().splitlines()
        self.assertIn('cli_auth_credentials_store="file"', args)
        self.assertIn('forced_login_method="chatgpt"', args)
        self.assertIn('model_provider="openai"', args)
        self.assertIn("sandbox_workspace_write.network_access=true", args)
        self.assertNotIn("--model", args)
        env = (self.home / "env").read_text()
        self.assertNotIn("private-value", env)
        self.assertNotIn("custom.example", env)
        self.assertIn("HTTPS_PROXY=http://localhost:1234", env)
        self.invoke("codex-official-logout")
        self.assertEqual(self.status(), "signedOut")
        self.assertEqual((self.system / "config.toml").read_text(), "system config")
        self.assertEqual(len(list(self.system.iterdir())), 1)

    def test_unknown_credentials_cannot_be_launched_or_leaked(self):
        self.invoke("codex-official-login")
        (self.home / "wrong").touch()
        self.assertEqual(self.status(), "unknown")
        self.invoke("codex-official-launch", "--workspace", str(self.project), success=False)
        self.assertFalse((self.home / "launched").exists())

    def test_symlinked_home_is_rejected(self):
        self.home.parent.mkdir(parents=True)
        self.home.symlink_to(self.system, target_is_directory=True)
        self.invoke("codex-official-login", success=False)
        self.assertFalse((self.system / "signed").exists())

    def test_resume_checks_private_home_id_and_workspace(self):
        self.invoke("codex-official-login")
        session = str(uuid.uuid4())
        path = self.home / "sessions/2026/11/21" / f"rollout-test-{session}.jsonl"
        path.parent.mkdir(parents=True)
        rows = [
            {"type": "session_meta", "payload": {"id": session, "cwd": str(self.project)}},
            {"type": "turn_context", "payload": {"model": "model-a"}},
            {"type": "response_item", "payload": {"role": "user", "content": "test request"}},
        ]
        path.write_text("\n".join(map(json.dumps, rows)) + "\n")
        (entry,) = json.loads(self.invoke("history-list", "--client", "codex"))["sessions"]
        self.assertEqual(entry["profile_id"], "official-codex")
        self.assertEqual(entry["profile_name"], "Codex 官方账号")
        args = ["codex-official-launch", "--history-ref", entry["history_ref"], "--workspace"]
        self.invoke(*args, str(self.user), "--session-id", session, success=False)
        self.invoke(*args, str(self.project), "--session-id", str(uuid.uuid4()), success=False)
        self.invoke(*args, str(self.project), success=False)
        self.assertFalse((self.home / "launched").exists())
        self.invoke(*args, str(self.project), "--session-id", session)
        launch_args = (self.home / "args").read_text().splitlines()
        self.assertEqual(launch_args[launch_args.index("resume") + 1], session)
        self.assertNotIn("fork", launch_args)
