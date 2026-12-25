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
                  "models": os.getenv("AGY_LLM_GATEWAY_MODELS"),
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

    def test_resume_recreates_missing_default_project_in_the_original_home(self):
        session_id = str(uuid.uuid4())
        home = Path(self.invoke("agy-launch")["home"])
        project = home / ".gemini/config/projects/default-cli-project.json"
        project.unlink()
        original = self.invoke("agy-launch", "--session-id", session_id)
        self.assertEqual(original["home"], str(home))
        self.assertEqual(original["args"], ["--model", "custom", "--conversation", session_id])
        self.assertEqual(json.loads(project.read_text()), {
            "id": "default-cli-project", "name": "CLI Project", "projectResources": {}})
        project.write_text('{"id":"default-cli-project","name":"custom","projectResources":{}}')
        self.invoke("agy-launch", "--session-id", session_id)
        self.assertEqual(json.loads(project.read_text())["name"], "custom")
        self.assertFalse((self.root / ".gemini/config/projects").exists())

    def test_permission_modes_reach_agy_and_keep_the_same_conversation_home(self):
        session_id = str(uuid.uuid4())
        homes = set()
        for mode, flags in (("standard", []), ("restricted", ["--sandbox"]),
                            ("dangerous", ["--dangerously-skip-permissions", "--sandbox=false"])):
            for resume in ([], ["--session-id", session_id]):
                result = self.invoke("agy-launch", "--agy-permission", mode, *resume)
                expected = ["--model", "custom"] + (["--conversation", session_id] if resume else [])
                self.assertEqual(result["args"], expected + flags)
                homes.add(result["home"])
        self.assertEqual(len(homes), 1)

    def test_native_tools_are_applied_on_launch_and_resume_in_private_home_only(self):
        def save(payload):
            result = subprocess.run([sys.executable, str(BACKEND), "tools-save", "--client", "agy"],
                                    input=json.dumps(payload), env=self.env, check=True, capture_output=True, text=True)
            return json.loads(result.stdout)
        config = {"remote": {"serverUrl": "https://example.org/mcp", "disabled": False, "headers": {"X-Test": "yes"}}}
        self.assertTrue(save({"config": json.dumps(config), "screen": True})["screen"])
        home = Path(self.invoke("agy-history")["home"])
        path = home / ".gemini/config/mcp_config.json"
        self.assertFalse(path.exists())
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"other": 5, "mcpServers": {"workbench_manual": {"command": "keep"}}}))
        self.invoke("agy-launch")
        native = json.loads(path.read_text())
        self.assertEqual(native["mcpServers"]["workbench_remote"],
                         {"serverUrl": "https://example.org/mcp", "headers": {"X-Test": "yes"}})
        self.assertEqual(native["mcpServers"]["workbench_screen"]["args"],
                         ["-B", str(BACKEND.with_name("screen_mcp.py"))])
        self.assertFalse((self.root / ".gemini").exists())
        save({"config": "{}"})
        self.invoke("agy-launch", "--session-id", str(uuid.uuid4()))
        self.assertEqual(json.loads(path.read_text()), {"other": 5, "mcpServers": {"workbench_manual": {"command": "keep"}}})

    def test_gemini_gateway_uses_its_version_path(self):
        result = self.invoke("agy-launch", "--agy-protocol", "genai")
        self.assertEqual(result["protocol"], "genai")
        self.assertTrue(result["url"].endswith("/v1beta"))
        self.assertEqual(result["args"], ["--model", "custom"])
        (self.config / "gateway.json").write_text('{"url":"https://example.com/gemini/v1beta"}')
        self.assertEqual(self.invoke("agy-launch", "--agy-protocol", "genai")["url"],
                         "https://example.com/gemini/v1beta")

    def test_genai_resource_name_resumes_in_existing_home_with_cli_model_id(self):
        catalog_id = "models/gemini-4-hydrogen"
        session_id = str(uuid.uuid4())
        args = ["--agy-protocol", "genai", "--model", catalog_id]
        row = self.invoke("agy-launch", *args, "--session-id", session_id)
        self.assertEqual(row["args"], ["--model", "gemini-4-hydrogen", "--conversation", session_id])
        self.assertEqual(row["models"], "gemini-4-hydrogen")
        self.assertEqual(json.loads((Path(row["home"]) / "workbench-profile.json").read_text())["model"], catalog_id)
        self.assertEqual(self.invoke("agy-history", *args)["home"], row["home"])
        self.assertEqual(self.invoke("agy-launch", "--model", catalog_id)["models"], catalog_id)

    def test_common_history_uses_original_home_and_directory_for_legacy_and_new_sessions(self):
        import sqlite3
        def add_summary(home, project):
            sid = str(uuid.uuid4())
            data = Path(home) / ".gemini/antigravity-cli"
            (data / "conversations").mkdir(parents=True, exist_ok=True)
            (data / "conversations" / (sid + ".db")).touch()
            with sqlite3.connect(data / "conversation_summaries.db") as db:
                db.execute("CREATE TABLE IF NOT EXISTS conversation_summaries (conversation_id, title, preview, "
                           "workspace_uris, last_modified_time, status, not_fully_idle)")
                db.execute("INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?)", (sid, "test", "preview",
                           json.dumps([project.as_uri()]), "2026-11-29 12:00:00+00:00", "CASCADE_RUN_STATUS_IDLE", 0))
            return sid
        def backend(action, args=(), payload=None):
            result = subprocess.run([sys.executable, str(BACKEND), action, *args], input=json.dumps(payload or {}),
                                    text=True, capture_output=True, check=True, env=self.env)
            return json.loads(result.stdout)
        home = self.invoke("agy-launch")["home"]
        local = add_summary(home, self.project.resolve())
        system = add_summary(self.root, self.root.resolve())
        select = ["--client", "agy", "--include-agy"]
        def listing(*more, **models):
            return backend("history-list-global", select + list(more), models)["sessions"]
        self.assertEqual({r["id"] for r in listing()}, {local, system})
        row, = listing("--workspace", str(self.project))
        self.assertEqual((row["profile_id"], row["model"], row["agy_protocol"], row["agy_idle"]),
                         ("free", "custom", "openai", True))
        (Path(home) / "workbench-profile.json").unlink()
        (self.config / "manager-last-launch.json").unlink()
        unmatched, = listing("--workspace", str(self.project), free=["wrong"])
        self.assertEqual(unmatched["profile_id"], "")
        legacy, = listing("--workspace", str(self.project), free=["custom"])
        self.assertEqual(legacy["profile_id"], "free")
        self.assertEqual(legacy["history_ref"], row["history_ref"])
        backend("history-rename-stdin", payload={"history_ref": row["history_ref"], "title": "Renamed"})
        backend("history-archive-stdin", payload={"history_ref": row["history_ref"], "history_id": local,
                                                 "client": "agy", "archived": True})
        self.assertEqual([r["id"] for r in listing()], [system])
        restored, = listing("--workspace", str(self.project), "--include-archived", free=["custom"])
        self.assertTrue(restored["archived"])
        self.assertEqual(restored["title"], "Renamed")

    def test_fork_uses_new_id_and_refuses_busy_or_unrecognized_sources(self):
        import sqlite3
        sys.path.insert(0, str(BACKEND.parent))
        import agy_history

        original_id = str(uuid.uuid4())
        original = self.root.resolve() / (original_id + ".db")
        with sqlite3.connect(original) as db:
            db.execute("CREATE TABLE trajectory_meta (trajectory_id TEXT, cascade_id TEXT)")
            db.execute("INSERT INTO trajectory_meta VALUES(?,?)", (str(uuid.uuid4()), original_id))
            db.execute("CREATE TABLE steps (idx INTEGER, payload TEXT)")
            db.execute("INSERT INTO steps VALUES(1,'first response')")
        before = original.read_bytes()
        source = {"id": original_id, "_path": str(original), "agy_idle": True}
        target = self.root / "target"
        branch_id = agy_history.fork_conversation(source, target)
        folder = target / ".gemini/antigravity-cli/conversations"
        branch = folder / (branch_id + ".db")
        self.assertNotEqual(branch_id, original_id)
        with sqlite3.connect(branch) as db:
            self.assertEqual(db.execute("SELECT cascade_id FROM trajectory_meta").fetchone(), (branch_id,))
            self.assertEqual(db.execute("SELECT payload FROM steps").fetchone(), ("first response",))
            db.execute("INSERT INTO steps VALUES(2,'independent reply')")
        self.assertEqual(original.read_bytes(), before)
        for invalid in [dict(source, agy_idle=False), dict(source, id=str(uuid.uuid4()))]:
            with self.assertRaises(ValueError):
                agy_history.fork_conversation(invalid, target)
        self.assertEqual(list(folder.iterdir()), [branch])
