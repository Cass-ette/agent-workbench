import importlib.util
import json
import sqlite3
import stat
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # Python 3.10 and older, without an extra dependency.
    tomllib = None


BACKEND_PATH = Path(__file__).resolve().parents[1] / "backend" / "workbench_backend.py"
SPEC = importlib.util.spec_from_file_location("workbench_backend", BACKEND_PATH)
BACKEND = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BACKEND)


class TerminalHistoryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.homes = self.root / "codex"
        for key, value in [("USER_ROOT", self.root), ("CODEX_HOME_ROOT", self.homes)]:
            mock = patch.object(BACKEND, key, value)
            mock.start()
            self.addCleanup(mock.stop)
        self.row = dict(instance="first", pid=101, profile="p1", workspace=str(self.root))

    def rollout(self, home, identifier=None):
        identifier = identifier or str(BACKEND.uuid.uuid4())
        path = home / "sessions/2026/12/12" / ("rollout-date-" + identifier + ".jsonl")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"type": "session_meta", "payload": {"id": identifier, "cwd": str(self.root)}}) + "\n")
        return path

    def test_batched_same_workspace_targets_follow_writer_and_do_not_cross(self):
        first = self.rollout(self.homes / "p1/0123456789abcdef")
        second = self.rollout(self.homes / "p1")
        table = "102 101 /bin/node\n103 102 /bin/codex\n202 201 /bin/codex"
        files = f"p202\0\nf5\0aw\0n{second}\0\np103\0\nf6\0au\0n{first}\0\nf7\0ar\0n{second}\0".encode()
        with patch.object(BACKEND.sys, "platform", "darwin"), patch.object(BACKEND.subprocess, "run", side_effect=[
            BACKEND.subprocess.CompletedProcess([], 0, table),
            BACKEND.subprocess.CompletedProcess([], 0, files)
        ]) as run:
            targets = BACKEND.codex_transcript_targets([self.row, dict(self.row, instance="second", pid=201)])
            self.assertEqual(run.call_count, 2)
            self.assertEqual(targets["first"]["path"], str(first))
            self.assertEqual(targets["second"]["path"], str(second))

    @unittest.skipUnless(BACKEND.sys.platform == "darwin", "uses macOS process and file tables")
    def test_real_process_uses_its_own_writable_rollout(self):
        # Two fixture processes hold different rollouts in the same directory. No API requests.
        cli = self.root / "codex"
        binary = self.root / "bin/codex"
        binary.parent.mkdir()
        BACKEND.shutil.copy("/bin/sleep", binary)
        paths = [self.rollout(cli / "p1") for _ in range(2)]
        processes = []
        try:
            for path in paths:
                with path.open("ab") as writer:
                    processes.append(BACKEND.subprocess.Popen([str(binary), "15"], stdout=writer))
            rows = [dict(self.row, pid=proc.pid, instance=str(i)) for i, proc in enumerate(processes)]
            targets = BACKEND.codex_transcript_targets(rows)
            self.assertEqual([targets[str(i)]["path"] for i in range(2)], [str(p) for p in paths])
        finally:
            for proc in processes:
                proc.terminate()
                proc.wait(timeout=5)

    def test_unconfirmed_transcript_is_never_guessed(self):
        path = self.rollout(self.homes / "p1")
        ref = BACKEND.history_module()._session_ref("codex", path)
        def match(paths, **changes):
            with patch.object(BACKEND, "terminal_history_files", return_value={101: paths}):
                return BACKEND.codex_transcript_targets([{**self.row, **changes}])
        self.assertTrue(match([path], source=ref))
        self.assertFalse(match([path], source="other"))
        self.assertFalse(match([path], fork=ref))
        self.assertFalse(match([path], workspace="/elsewhere"))
        self.assertFalse(match([path], profile="p2"))
        self.assertFalse(match([path], **{"global": True}))
        self.assertTrue(match([self.rollout(self.root / ".codex")], **{"global": True}))
        self.assertFalse(match([path, self.rollout(self.homes / "p1")]))
        self.assertFalse(match([self.rollout(self.homes / "p1", "invalid")]))
        link = path.with_name(path.name.replace("date", "link"))
        link.symlink_to(path)
        self.assertFalse(match([link]))
        branch = self.homes / "p1/branch-sample"
        imported = self.rollout(branch)
        (branch / "workbench-profile.json").write_text(json.dumps({"imported_session": imported.stem[-36:]}))
        self.assertFalse(match([imported]))
        path.write_text(imported.read_text())
        self.assertFalse(match([path]))

    def test_only_writable_conversation_files_in_the_target_cli_are_candidates(self):
        process_table = "101 1 /bin/zsh\n102 101 /opt/bin/codex\n103 102 /bin/codex\n104 1 /opt/bin/codex"
        files = b"p102\0\nf4\0ar\0n/tmp/other.jsonl\0\nf5\0aw\0n/tmp/current.jsonl\0"
        with patch.object(BACKEND.sys, "platform", "darwin"), patch.object(BACKEND.subprocess, "run", side_effect=[
            BACKEND.subprocess.CompletedProcess([], 0, process_table),
            BACKEND.subprocess.CompletedProcess([], 0, files)
        ]) as run:
            refs = BACKEND.terminal_history_refs(101, "codex")
            self.assertEqual(refs, [BACKEND.history_module()._session_ref("codex", Path("/tmp/current.jsonl"))])
            self.assertIn("102", run.call_args.args[0])

    def test_sibling_clients_are_ambiguous(self):
        proc = BACKEND.subprocess.CompletedProcess([], 0, "11 10 /bin/agy\n12 10 /opt/agy")
        with patch.object(BACKEND.sys, "platform", "darwin"), patch.object(BACKEND.subprocess, "run", return_value=proc) as run:
            self.assertEqual(BACKEND.terminal_history_refs(10, "agy"), [])
            self.assertEqual(run.call_count, 1)


class CodexConfigTests(unittest.TestCase):
    def test_claude_keeps_network_proxy_without_inheriting_other_model_auth(self):
        with patch.dict(BACKEND.os.environ, {
            "HTTPS_PROXY": "http://127.0.0.1:7890",
            "no_proxy": ".internal.test",
            "NO_PROXY": ".internal.test,build.test",
            "CLAUDE_CODE_OAUTH_TOKEN": "external-login",
        }):
            _, environment = BACKEND.build_launch("private-key", "test", workspace=Path("/tmp/project"))
            self.assertEqual(environment["HTTPS_PROXY"], "http://127.0.0.1:7890")
            self.assertEqual(environment["NO_PROXY"], "127.0.0.1,localhost,::1,.internal.test,build.test")
            self.assertEqual(environment["NO_PROXY"], environment["no_proxy"])
            self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", environment)

    def test_permission_modes_cover_new_resume_and_fork_without_disabling_approvals(self):
        for mode in ("restricted", "standard", "full"):
            for session_mode, history_id in (("new", None), ("continue", None), ("resume", None), ("resume", "test-history")):
                with self.subTest(mode=mode, session_mode=session_mode, history_id=history_id):
                    args = BACKEND.build_codex_command("test", Path("/tmp/project"), session_mode, history_id,
                                                       permission_mode=mode)
                    self.assertEqual(args[args.index("--ask-for-approval") + 1], "on-request")
                    self.assertEqual(args[args.index("--sandbox") + 1], "danger-full-access" if mode == "full" else "workspace-write")
                    self.assertIn("sandbox_workspace_write.network_access=" + ("false" if mode == "restricted" else "true"), args)
                    self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", args)
        with self.assertRaises(RuntimeError):
            BACKEND.agent_permission_args("codex", "invalid")

    def test_claude_requires_explicit_full_mode_to_skip_tool_confirmation(self):
        for mode in ("restricted", "standard", "full"):
            command, _ = BACKEND.build_launch("test", "test", workspace=Path("/tmp/project"), permission_mode=mode)
            self.assertEqual(command[command.index("--permission-mode") + 1], "bypassPermissions" if mode == "full" else "default")
        command, _ = BACKEND.build_launch("test", "test", smoke=True, permission_mode="full")
        self.assertNotIn("bypassPermissions", command)

    def test_session_modes_only_resume_when_requested(self):
        BACKEND.CODEX = Path("/fake/codex")
        workspace = Path("/tmp/project")

        new_command = BACKEND.build_codex_command("model-a", workspace, "new")
        continue_command = BACKEND.build_codex_command("model-a", workspace, "continue")
        resume_command = BACKEND.build_codex_command("model-a", workspace, "resume")

        self.assertNotIn("resume", new_command)
        self.assertEqual(continue_command[1:3], ["resume", "--last"])
        self.assertEqual(resume_command[1], "resume")
        with self.assertRaises(RuntimeError):
            BACKEND.build_codex_command("model-a", workspace, "unknown")

    def test_codex_environment_uses_workbench_key_and_drops_stale_names(self):
        with patch.dict(BACKEND.os.environ, {
            "CCH_API_KEY": "stale-legacy-key", "WORKBENCH_GATEWAY_KEY": "stale-workbench-key",
            "OPENAI_API_KEY": "external", "OPENAI_BASE_URL": "https://external.test", "CODEX_HOME": "/external/home",
        }):
            environment = BACKEND.codex_environment(Path("/isolated/home"), "fresh-key")
        self.assertEqual(environment["WORKBENCH_GATEWAY_KEY"], "fresh-key")
        self.assertEqual(environment["CCH_API_KEY"], "fresh-key")
        self.assertEqual(environment["CODEX_HOME"], "/isolated/home")
        for name in ("OPENAI_API_KEY", "OPENAI_BASE_URL", "CODEX_SQLITE_HOME"):
            self.assertNotIn(name, environment)

    def test_legacy_layout_moves_once_and_carries_the_backup_pointer(self):
        with tempfile.TemporaryDirectory() as home:
            legacy = Path(home) / ".config/cchp-client/claude-test"
            legacy.mkdir(parents=True)
            (legacy / "key-profiles.json").write_text("[]")
            (legacy / "keys").mkdir()
            (legacy / "keys/secret").write_text("x" * 30)
            (legacy / "keys/secret").chmod(0o600)
            (Path(home) / ".config/cchp-client/latest-backup.txt").write_text("/somewhere/backup\n")
            with patch.object(BACKEND, "LEGACY_TEST_ROOT", legacy), \
                 patch.object(BACKEND, "LEGACY_CLIENT_ROOT", legacy.parent), \
                 patch.object(BACKEND, "TEST_ROOT", Path(home) / ".config/agent-workbench"):
                BACKEND.migrate_legacy_layout()
                target = Path(home) / ".config/agent-workbench"
                self.assertEqual((target / "key-profiles.json").read_text(), "[]")
                self.assertEqual((target / "keys/secret").stat().st_mode & 0o777, 0o600)
                self.assertEqual((target / "latest-backup.txt").read_text().strip(), "/somewhere/backup")
                self.assertFalse(legacy.parent.exists())
                # Second run is a no-op.
                BACKEND.migrate_legacy_layout()
                self.assertTrue((target / "keys/secret").is_file())

    def test_legacy_layout_never_overwrites_an_existing_new_layout(self):
        with tempfile.TemporaryDirectory() as home:
            legacy = Path(home) / ".config/cchp-client/claude-test"
            legacy.mkdir(parents=True)
            (legacy / "key-profiles.json").write_text('[{"legacy": true}]')
            target = Path(home) / ".config/agent-workbench"
            target.mkdir(parents=True)
            (target / "key-profiles.json").write_text('[{"new": true}]')
            with patch.object(BACKEND, "LEGACY_TEST_ROOT", legacy), \
                 patch.object(BACKEND, "LEGACY_CLIENT_ROOT", legacy.parent), \
                 patch.object(BACKEND, "TEST_ROOT", target):
                BACKEND.migrate_legacy_layout()
            self.assertEqual((target / "key-profiles.json").read_text(), '[{"new": true}]')
            self.assertTrue(legacy.is_dir())

    def test_legacy_layout_keeps_a_non_empty_legacy_parent(self):
        with tempfile.TemporaryDirectory() as home:
            legacy = Path(home) / ".config/cchp-client/claude-test"
            legacy.mkdir(parents=True)
            (legacy / "key-profiles.json").write_text("[]")
            (legacy.parent / "unrelated").write_text("keep me")
            target = Path(home) / ".config/agent-workbench"
            with patch.object(BACKEND, "LEGACY_TEST_ROOT", legacy), \
                 patch.object(BACKEND, "LEGACY_CLIENT_ROOT", legacy.parent), \
                 patch.object(BACKEND, "TEST_ROOT", target):
                BACKEND.migrate_legacy_layout()
            self.assertFalse(legacy.exists())
            self.assertEqual((legacy.parent / "unrelated").read_text(), "keep me")

    def test_legacy_layout_is_a_no_op_without_the_old_directory(self):
        with tempfile.TemporaryDirectory() as home:
            target = Path(home) / ".config/agent-workbench"
            with patch.object(BACKEND, "LEGACY_TEST_ROOT", Path(home) / ".config/cchp-client/claude-test"), \
                 patch.object(BACKEND, "LEGACY_CLIENT_ROOT", Path(home) / ".config/cchp-client"), \
                 patch.object(BACKEND, "TEST_ROOT", target):
                BACKEND.migrate_legacy_layout()
            self.assertFalse(target.exists())
            self.assertFalse((Path(home) / ".config").exists())

    def test_codex_database_paths_follow_the_migrated_layout(self):
        with tempfile.TemporaryDirectory() as home:
            old_codex = Path(home) / ".config/cchp-client/claude-test/codex"
            new_codex = Path(home).resolve() / ".config/agent-workbench/codex"
            database = new_codex / "profile" / "state_5.sqlite"
            database.parent.mkdir(parents=True)
            old_rollout = str(old_codex / "profile/sessions/rollout-session.jsonl")
            new_rollout = str(new_codex / "profile/sessions/rollout-session.jsonl")
            Path(new_rollout).parent.mkdir()
            Path(new_rollout).touch()
            connection = sqlite3.connect(database)
            connection.executescript(
                """
                CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, agent_path TEXT);
                CREATE TABLE rollout_migration_skipped_rollouts (rollout_path TEXT);
                CREATE TABLE project_roots (path TEXT);
                """
            )
            connection.execute("INSERT INTO threads VALUES (?, ?, ?)", ("session-id", old_rollout, str(old_codex)))
            connection.execute("INSERT INTO rollout_migration_skipped_rollouts VALUES (?)", (old_rollout,))
            connection.execute("INSERT INTO project_roots VALUES (?)", (str(Path(home) / "Projects/demo"),))
            connection.commit()
            connection.close()

            with patch.object(BACKEND, "LEGACY_TEST_ROOT", old_codex.parent), \
                 patch.object(BACKEND, "CODEX_HOME_ROOT", new_codex):
                BACKEND.codex_environment(database.parent, "test-key")
                BACKEND.codex_environment(database.parent, "test-key")

            connection = sqlite3.connect(database)
            self.assertEqual(
                connection.execute("SELECT id, rollout_path, agent_path FROM threads").fetchone(),
                ("session-id", new_rollout, str(old_codex)),
            )
            self.assertEqual(connection.execute("SELECT rollout_path FROM rollout_migration_skipped_rollouts").fetchone()[0], new_rollout)
            self.assertEqual(connection.execute("SELECT path FROM project_roots").fetchone()[0], str(Path(home) / "Projects/demo"))
            connection.close()

    def test_history_launch_uses_native_fork(self):
        BACKEND.CODEX = Path("/fake/codex")
        command = BACKEND.build_codex_command(
            "model-a", Path("/tmp/project"), "resume", "01a1ec86-bf14-70f2-8144-874b179beb72")
        self.assertEqual(command[:3], ["/fake/codex", "fork", "01a1ec86-bf14-70f2-8144-874b179beb72"])
        self.assertNotIn("resume", command)

    def test_matching_history_resumes_in_place(self):
        BACKEND.CODEX = Path("/fake/codex")
        session_id = "01a1ec86-bf14-70f2-8144-874b179beb72"
        command = BACKEND.build_codex_command(
            "model-a", Path("/tmp/project"), "resume", session_id, fork_history=False)
        self.assertEqual(command[:3], ["/fake/codex", "resume", session_id])
        self.assertNotIn("fork", command)

    def test_creates_private_responses_provider_per_key(self):
        with tempfile.TemporaryDirectory() as temporary:
            BACKEND.CODEX_HOME_ROOT = Path(temporary)

            first_home = BACKEND.codex_config("p-test-one", "glm-5.3", "http://127.0.0.1:8091")
            second_home = BACKEND.codex_config("p-test-two", "kimi-for-coding-highspeed", "http://127.0.0.1:8092")

            first_path = first_home / "config.toml"
            first_text = first_path.read_text()
            second_text = (second_home / "config.toml").read_text()
            if tomllib is not None:
                first = tomllib.loads(first_text)
                second = tomllib.loads(second_text)
            else:
                first = second = None

            if first is not None:
                self.assertEqual(first["model"], "glm-5.3")
                self.assertEqual(first["model_provider"], "workbench_gateway")
                self.assertEqual(first["model_providers"]["workbench_gateway"]["base_url"], "http://127.0.0.1:8091/v1")
                self.assertEqual(first["model_providers"]["workbench_gateway"]["wire_api"], "responses")
                self.assertEqual(first["model_providers"]["workbench_gateway"]["env_key"], "WORKBENCH_GATEWAY_KEY")
                self.assertEqual(second["model"], "kimi-for-coding-highspeed")
            else:
                self.assertIn('model = "glm-5.3"', first_text)
                self.assertIn('model_provider = "workbench_gateway"', first_text)
                self.assertIn('base_url = "http://127.0.0.1:8091/v1"', first_text)
                self.assertIn('wire_api = "responses"', first_text)
                self.assertIn('env_key = "WORKBENCH_GATEWAY_KEY"', first_text)
                self.assertIn('model = "kimi-for-coding-highspeed"', second_text)
            self.assertNotEqual(first_home, second_home)
            self.assertEqual(stat.S_IMODE(first_path.stat().st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()
