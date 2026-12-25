import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import session_history


class SessionHistoryTests(unittest.TestCase):
    def test_project_archive_keeps_children_and_assignments(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            parent = session_history.create_project("研究", None, root)["id"]
            child = session_history.create_project("实验", parent, root)["id"]
            ref = "1" * 32
            session_history.assign_session_project(ref, child, root)
            session_history.set_project_archived(parent, True, root)
            projects = session_history.project_listing(session_history.load_metadata(root), root)
            self.assertTrue(all(p["archived"] for p in projects))
            self.assertTrue(projects[1]["parent_archived"])
            with self.assertRaises(ValueError):
                session_history.assign_session_project("2" * 32, child, root)
            self.assertEqual(session_history.apply_metadata([{"history_ref": ref}], root)[0]["project_path"], "研究/实验")
            session_history.set_project_archived(parent, False, root)
            self.assertFalse(any(p["archived"] for p in session_history.project_listing(session_history.load_metadata(root), root)))
            session_history.set_project_archived(child, True, root)
            session_history.set_project_archived(parent, True, root)
            session_history.set_project_archived(parent, False, root)
            self.assertTrue(session_history.project_listing(session_history.load_metadata(root), root)[1]["archived"])
            session_history.rename_session(ref, "记录", root)
            session_history.delete_project(child, root)
            row = session_history.apply_metadata([{"history_ref": ref}], root)[0]
            self.assertIsNone(row["project_id"])
            self.assertEqual(row["title"], "记录")
            self.assertFalse((root / "history-project-archive" / child).exists())

    def test_archive_survives_rescan_and_preserves_original_history_and_restore_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary) / "codex"
            session_id = "01a1ec86-bf14-70f2-8144-874b179beb72"
            path = home / "sessions" / f"rollout-test-{session_id}.jsonl"
            path.parent.mkdir(parents=True)
            path.write_text("\n".join(map(json.dumps, [
                {"type": "session_meta", "payload": {"id": session_id, "cwd": "/work/project"}},
                {"type": "response_item", "payload": {"role": "user", "content": "Keep this conversation"}},
            ])))
            original = path.read_bytes(), path.stat().st_mtime_ns
            roots = [(home, "p", "Profile")]
            archive = Path(temporary) / "workbench/history-archive"
            rows = session_history.scan_history(roots, [])
            self.assertFalse(session_history.archive_rows(rows, archive)[0]["archived"])
            session_history.set_archived(rows[0], archive, True)
            session_history.set_archived(rows[0], archive, True)
            rescanned = session_history.scan_history(roots, [])
            self.assertEqual(session_history.archive_rows(rescanned, archive), [])
            archived = session_history.archive_rows(rescanned, archive, include_archived=True)[0]
            self.assertTrue(archived["archived"])
            self.assertEqual(archived["history_ref"], rows[0]["history_ref"])
            source = session_history.resolve_history(archived["history_ref"], session_id, "codex", roots, [])
            self.assertEqual(source["_path"], str(path))
            self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original)
            self.assertEqual(len(session_history.scan_history(roots, [])), 1)
            session_history.set_archived(source, archive, False)
            session_history.set_archived(source, archive, False)
            self.assertEqual(len(session_history.archive_rows(rescanned, archive)), 1)
            self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original)
            with self.assertRaises(ValueError):
                session_history.set_archived(source, archive, "true")

    def test_instruction_prelude_is_not_a_history_title(self):
        prelude = "# AGENTS.md instructions for /Users/tester/research\n<INSTRUCTIONS>\nUse the installed tools\n</INSTRUCTIONS>\n<environment_context>local settings</environment_context>"
        self.assertEqual(session_history._title(prelude), "")
        self.assertEqual(session_history._title(prelude + "\nFix the project directory field"), "Fix the project directory field")
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            sid = "01a1ec86-bf14-70f2-8144-874b179beb72"
            path = home / f"sessions/rollout-test-{sid}.jsonl"
            path.parent.mkdir()
            path.write_text("\n".join(map(json.dumps, [
                {"type": "session_meta", "payload": {"id": sid, "cwd": "/work/project"}},
                {"type": "response_item", "payload": {"role": "user", "content": prelude}},
                {"type": "response_item", "payload": {"role": "user", "content": "Organize this library"}},
            ])))
            self.assertEqual(session_history.scan_history([(home, "global", "System")], [], title_only=True)[0]["title"], "Organize this library")

            # Codex AI-generated thread_name in session_index.jsonl takes priority over raw first prompt,
            # and newest entry wins.
            (home / "session_index.jsonl").write_text("\n".join(map(json.dumps, [
                {"id": sid, "thread_name": "旧概括", "updated_at": "2026-12-25T10:00:00Z"},
                {"id": sid, "thread_name": "查找未拆封实验数据的存放位置", "updated_at": "2026-12-25T10:05:00Z"},
            ])) + "\n", encoding="utf-8")
            rows = session_history.scan_history([(home, "global", "System")], [], title_only=True)
            self.assertEqual(rows[0]["title"], "查找未拆封实验数据的存放位置")

            # Manual Workbench rename still overrides Codex's AI thread_name.
            meta_root = home / "meta"
            session_history.rename_session(rows[0]["history_ref"], "我的手动命名", meta_root)
            merged = session_history.apply_metadata(rows, meta_root)
            self.assertEqual(merged[0]["title"], "我的手动命名")
            self.assertTrue(merged[0]["custom_title"])

            # Fallback to state_5.sqlite threads.name (not threads.title raw prompt) when session_index.jsonl is absent.
            (home / "session_index.jsonl").unlink()
            import sqlite3
            con = sqlite3.connect(home / "state_5.sqlite")
            con.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT)")
            con.execute("INSERT INTO threads VALUES (?, ?, ?)", (sid, "SQLite 概括标题", "很长的原始首条提示词"))
            con.commit()
            con.close()
            self.assertEqual(session_history.scan_history([(home, "global", "System")], [], title_only=True)[0]["title"], "SQLite 概括标题")

    def test_claude_prefers_custom_and_ai_titles_even_in_title_only_mode(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            sid = "22222222-2222-4222-8222-222222222222"
            path = home / "projects/demo" / f"{sid}.jsonl"
            path.parent.mkdir(parents=True)
            path.write_text("\n".join(map(json.dumps, [
                {"type": "user", "sessionId": sid, "cwd": "/work/demo", "message": {"role": "user", "content": "请帮我查一下目录"}},
                {"type": "assistant", "sessionId": sid, "message": {"model": "claude-sonnet"}},
                {"type": "summary", "summary": "目录排查"},
                {"type": "ai-title", "sessionId": sid, "aiTitle": "排查未拆封实验数据目录"},
            ])) + "\n", encoding="utf-8")
            rows = session_history.scan_history([], [(home, "p1", "Main")], title_only=True)
            self.assertEqual(rows[0]["title"], "排查未拆封实验数据目录")

            with path.open("a", encoding="utf-8") as stream:
                stream.write(json.dumps({"type": "custom-title", "sessionId": sid, "customTitle": "手动重命名 Claude"}) + "\n")
            rows = session_history.scan_history([], [(home, "p1", "Main")], title_only=True)
            self.assertEqual(rows[0]["title"], "手动重命名 Claude")
    def test_indexes_codex_and_claude_metadata_and_resolves_source_home(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            codex_home = root / "codex" / "p-codex" / "scope"
            codex_file = codex_home / "sessions/2026/11/19/rollout-test-01a1ec86-bf14-70f2-8144-874b179beb72.jsonl"
            codex_file.parent.mkdir(parents=True)
            (codex_home / "workbench-profile.json").write_text(json.dumps({
                "profile_id": "p-codex", "model": "model-a", "gateway": "https://gateway.test",
            }), encoding="utf-8")
            codex_file.write_text("\n".join([
                json.dumps({"type": "session_meta", "timestamp": "2026-11-19T10:00:00Z",
                            "payload": {"session_id": "01a1ec86-bf14-70f2-8144-874b179beb72", "cwd": "/work/project"}}),
                json.dumps({"type": "turn_context", "timestamp": "2026-11-19T10:01:00Z",
                            "payload": {"model": "model-a"}}),
                json.dumps({"type": "response_item", "payload": {"type": "message", "role": "user",
                            "content": [{"type": "input_text", "text": "Fix the startup regression"}]}}),
                json.dumps({"type": "response_item", "payload": {"message": {"role": "user",
                            "content": [{"type": "input_text", "text": "The latest Codex message"}]}}}),
            ]) + "\n", encoding="utf-8")

            claude_home = root / "claude" / "p-claude"
            claude_file = claude_home / "projects/project/8123cb5e-1984-435a-9803-976796d3075c.jsonl"
            claude_file.parent.mkdir(parents=True)
            claude_file.write_text("\n".join([
                json.dumps({"type": "user", "sessionId": "8123cb5e-1984-435a-9803-976796d3075c", "cwd": "/work/other",
                            "timestamp": "2026-11-19T11:00:00.000Z",
                            "message": {"content": [{"type": "text", "text": "Review this project"}]}}),
                json.dumps({"type": "assistant", "sessionId": "8123cb5e-1984-435a-9803-976796d3075c", "cwd": "/work/other",
                            "message": {"model": "model-b"}}),
                json.dumps({"type": "user", "sessionId": "8123cb5e-1984-435a-9803-976796d3075c", "cwd": "/work/other",
                            "timestamp": "2026-11-19T11:01:00.000Z",
                            "message": {"content": [{"type": "text", "text": "The latest Claude message"}]}}),
            ]) + "\n", encoding="utf-8")

            rows = session_history.scan_history(
                [(codex_home, "p-codex", "Codex profile")],
                [(claude_home, "p-claude", "Claude profile")],
            )
            by_id = {row["id"]: row for row in rows}
            self.assertEqual(set(by_id), {"01a1ec86-bf14-70f2-8144-874b179beb72", "8123cb5e-1984-435a-9803-976796d3075c"})
            self.assertEqual(by_id["01a1ec86-bf14-70f2-8144-874b179beb72"]["model"], "model-a")
            self.assertEqual(by_id["01a1ec86-bf14-70f2-8144-874b179beb72"]["gateway"], "https://gateway.test")
            self.assertEqual(by_id["01a1ec86-bf14-70f2-8144-874b179beb72"]["title"], "Fix the startup regression")
            self.assertEqual(by_id["01a1ec86-bf14-70f2-8144-874b179beb72"]["preview"], "The latest Codex message")
            self.assertEqual(by_id["8123cb5e-1984-435a-9803-976796d3075c"]["model"], "model-b")
            self.assertEqual(by_id["8123cb5e-1984-435a-9803-976796d3075c"]["profile_name"], "Claude profile")
            self.assertEqual(by_id["8123cb5e-1984-435a-9803-976796d3075c"]["preview"], "The latest Claude message")
            self.assertNotIn("_home", session_history.public_rows(rows)[0])

            resolved = session_history.resolve_history(
                by_id["01a1ec86-bf14-70f2-8144-874b179beb72"]["history_ref"], "01a1ec86-bf14-70f2-8144-874b179beb72", "codex",
                [(codex_home, "p-codex", "Codex profile")],
                [(claude_home, "p-claude", "Claude profile")],
            )
            self.assertEqual(Path(resolved["_home"]), codex_home)

            scoped = session_history.scan_history(
                [(codex_home, "p-codex", "Codex profile")],
                [(claude_home, "p-claude", "Claude profile")],
                workspace="/work/other",
            )
            self.assertEqual({row["client"] for row in scoped}, {"claude"})
            with self.assertRaisesRegex(ValueError, "找不到"):
                session_history.resolve_history(
                    by_id["01a1ec86-bf14-70f2-8144-874b179beb72"]["history_ref"],
                    "01a1ec86-bf14-70f2-8144-874b179beb72", "codex",
                    [(codex_home, "p-codex", "Codex profile")], [], workspace="/work/other")

    def test_all_history_marks_workbench_and_system_sources(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)

            def codex_home(name, session_id, workspace):
                home = root / name
                path = home / "sessions/2026/11/19" / f"rollout-test-{session_id}.jsonl"
                path.parent.mkdir(parents=True)
                path.write_text("\n".join(map(json.dumps, [
                    {"type": "session_meta", "payload": {"id": session_id, "cwd": workspace}},
                    {"type": "response_item", "payload": {"role": "user", "content": "A real request"}},
                ])) + "\n")
                return home

            workbench = codex_home("workbench", "01a1ec86-bf14-70f2-8144-874b179beb72", "/work/a")
            system = codex_home("system", "8123cb5e-1984-435a-9803-976796d3075c", "/work/b")
            rows = session_history.scan_all_history(
                [(workbench, "p-one", "One")], [], [(system, "global", "System")], [])
            self.assertEqual({row["scope"] for row in rows}, {"workbench", "global"})

    def test_rejects_mismatched_or_unknown_history_reference(self):
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaises(ValueError):
                session_history.resolve_history("x" * 32, "wrong-id", "codex", [], [])

    def test_in_place_resume_requires_matching_workbench_profile_and_model(self):
        row = {"scope": "workbench", "profile_id": "p-one", "model": "model-a",
               "gateway": "https://gateway.test"}
        self.assertTrue(session_history.can_resume_in_place(row, "p-one", "model-a", "https://gateway.test"))
        self.assertFalse(session_history.can_resume_in_place(row, "p-two", "model-a", "https://gateway.test"))
        self.assertFalse(session_history.can_resume_in_place(row, "p-one", "model-b", "https://gateway.test"))
        self.assertFalse(session_history.can_resume_in_place({**row, "scope": "global"}, "p-one", "model-a"))
        self.assertFalse(session_history.can_resume_in_place({**row, "profile_id": ""}, "p-one", "model-a"))
        self.assertFalse(session_history.can_resume_in_place({**row, "gateway": ""}, "p-one", "model-a"))
        self.assertFalse(session_history.can_resume_in_place(
            row, "p-one", "model-a", "https://other-gateway.test"))
        fingerprint = session_history.key_fingerprint("key-one")
        self.assertFalse(session_history.can_resume_in_place(
            {**row, "_key_fingerprint": fingerprint}, "p-one", "model-a", "https://gateway.test",
            session_history.key_fingerprint("key-two")))
        self.assertTrue(session_history.can_resume_in_place(
            {**row, "_key_fingerprint": fingerprint}, "p-one", "model-a", "https://gateway.test", fingerprint))
        self.assertTrue(session_history.can_resume_in_place(
            {**row, "model": "upstream-snapshot", "_configured_model": "model-a"},
            "p-one", "model-a", "https://gateway.test"))

    def test_branch_keeps_source_and_excludes_external_history_and_import_copy(self):
        with tempfile.TemporaryDirectory() as temporary:
            user = Path(temporary)
            source_home = user / "workbench" / "codex" / "original"
            external_home = user / ".codex"
            original_id = "8123cb5e-1984-435a-9803-976796d3075c"
            branch_id = "0855c25a-adf5-4270-80eb-4c4c7e545d7d"

            def rollout(home, session, model):
                file = home / "sessions/2026/11/19" / f"rollout-test-{session}.jsonl"
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text("\n".join(map(json.dumps, [
                    {"type": "session_meta", "payload": {"id": session, "cwd": str(user)}},
                    {"type": "response_item", "payload": {"type": "message", "role": "user", "content": "fixture"}},
                    {"type": "turn_context", "payload": {"model": model}},
                ])) + "\n")
                return file

            source_file = rollout(source_home, original_id, "original-model")
            external_file = rollout(external_home, original_id, "external-model")
            config = source_home / "config.toml"
            config.write_text('model_provider = "cchp_local"\n')
            original_files = {path: path.read_bytes() for path in (source_file, external_file, config)}
            (source_home / "sessions" / "linked").symlink_to(external_file.parent, target_is_directory=True)
            (source,) = session_history.scan_history([(source_home, "old", "Old profile")], [])
            branch, seed = session_history.stage_branch(
                source, user / "workbench" / "codex", "new", "New profile", "new-model", "https://new.example")
            self.assertEqual(seed.stat().st_mode & 0o777, 0o600)
            self.assertEqual(seed.read_bytes(), original_files[source_file])
            self.assertFalse((branch / "config.toml").exists())
            self.assertEqual(session_history.scan_history([(branch, "", "")], []), [])
            rollout(branch, branch_id, "new-model")
            (entry,) = session_history.scan_history([(branch, "", "")], [])
            self.assertEqual(entry["fork_source_ref"], source["history_ref"])
            self.assertEqual(entry["fork_source_id"], source["id"])
            self.assertEqual(entry["fork_source_title"], source["title"])
            self.assertEqual(entry["fork_source_profile"], "Old profile")
            self.assertEqual((entry["id"], entry["profile_id"], entry["gateway"]),
                             (branch_id, "new", "https://new.example"))
            self.assertEqual({path: path.read_bytes() for path in original_files}, original_files)

    def test_paginated_codex_branch_copies_ancestors_without_listing_them(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            original = "8123cb5e-1984-435a-9803-976796d3075c"
            first = "0855c25a-adf5-4270-80eb-4c4c7e545d7d"
            second = "cd098d88-ffdf-417b-9438-0fe77471509e"

            def write_rollout(home, session_id, parent=None):
                path = home / "sessions/2026/11/19" / f"rollout-test-{session_id}.jsonl"
                path.parent.mkdir(parents=True, exist_ok=True)
                meta = {"id": session_id, "cwd": str(root)}
                if parent:
                    meta["history_base"] = {"thread_id": parent, "end_ordinal_exclusive": 1,
                                            "end_byte_offset": 100}
                    items = []
                else:
                    items = [{"type": "response_item", "payload": {"type": "message", "role": "user", "content": "original title"}}]
                rows = [{"type": "session_meta", "payload": meta}, *items]
                path.write_text("\n".join(map(json.dumps, rows)) + "\n")
                return path

            source_home = root / "source"
            write_rollout(source_home, original)
            (entry,) = session_history.scan_history([(source_home, "", "")], [])
            first_home, first_seed = session_history.stage_branch(entry, root, "p-first", "", "first", "https://one.example")
            write_rollout(first_home, first, original)
            (first_entry,) = session_history.scan_history([(first_home, "", "")], [])
            self.assertEqual(first_entry["title"], "original title")
            second_home, _ = session_history.stage_branch(first_entry, root, "p-second", "", "second", "https://two.example")
            write_rollout(second_home, second, first)
            (second_entry,) = session_history.scan_history([(second_home, "", "")], [])
            self.assertEqual(second_entry["id"], second)
            self.assertEqual(second_entry["profile_id"], "p-second")
            self.assertTrue((second_home / first_seed.relative_to(first_home)).is_file())
            first_seed.unlink()
            with self.assertRaisesRegex(ValueError, "缺少"):
                session_history.stage_branch(first_entry, root, "p-second", "", "second", "https://two.example")


if __name__ == "__main__":
    unittest.main()
