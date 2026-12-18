import base64
import importlib.util
import io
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

    def test_external_join_uses_only_verified_owner_and_matches_history(self):
        path = self.rollout(self.homes / "p1/0123456789abcdef")
        thread = path.stem[-36:]
        ref = BACKEND.history_module()._session_ref("codex", path)
        target = dict(path=str(path), id=thread, endpoint=("/fixture.sock", 111))
        with patch.object(BACKEND, "load_profiles", return_value=[]), \
                patch.object(BACKEND, "codex_transcript_targets", return_value={"external": target}), \
                patch.object(BACKEND.codex_live, "verify_join") as check, \
                patch.object(BACKEND.os, "chdir"), patch.object(BACKEND.os, "execve") as execute, \
                patch.object(BACKEND, "launch_history") as restore:
            with self.assertRaises(ValueError):
                BACKEND.open_external_codex("0" * 32, thread, 101)
            execute.assert_not_called()
            BACKEND.open_external_codex(ref, thread, 101)
            check.assert_called_once_with(target)
            args = execute.call_args.args[1]
            self.assertEqual(args[1:5], ["--remote", "unix:///fixture.sock", "resume", thread])
            self.assertNotIn("WORKBENCH_GATEWAY_KEY", execute.call_args.args[2])
            with patch.object(BACKEND, "_require_unused_rollout", side_effect=RuntimeError("occupied")):
                with self.assertRaisesRegex(RuntimeError, "occupied"):
                    BACKEND.open_external_codex(ref, thread)
            restore.assert_not_called()
            with patch.object(BACKEND, "_require_unused_rollout"):
                BACKEND.open_external_codex(ref, thread)
            restore.assert_called_once_with(ref, thread, "codex", None, None, str(self.root), original=True)

    def test_handoff_matches_last_saved_turn_only(self):
        path = self.rollout(self.homes / "p1")
        def append(kind, turn):
            with path.open("a") as output:
                output.write(json.dumps(dict(type="event_msg", payload=dict(type=kind, turn_id=turn))) + "\n")
        append("task_complete", "first")
        row = {"_path": str(path)}
        BACKEND._check_handoff(row, "first")
        append("task_started", "second")
        with self.assertRaises(RuntimeError):
            BACKEND._check_handoff(row, "first")
        append("turn_aborted", "second")
        BACKEND._check_handoff(row, "second")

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
        # Run the signed system binary in place. macOS can kill a relocated
        # system executable before it appears in the process table.
        binary = Path("/bin/sleep")
        paths = [self.rollout(cli / "p1") for _ in range(2)]
        processes = []
        try:
            for path in paths:
                with path.open("ab") as writer:
                    processes.append(BACKEND.subprocess.Popen([str(binary), "15"], stdout=writer))
            rows = [dict(self.row, pid=proc.pid, instance=str(i)) for i, proc in enumerate(processes)]
            with patch.object(BACKEND.desktop_clients, "executable", return_value=binary):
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

    def test_codex_subagents_must_resolve_to_one_writable_main_thread(self):
        home = self.homes / "p1"
        main, child, grandchild, other = [self.rollout(home) for _ in range(4)]
        root_id = main.stem[-36:]
        source = BACKEND.history_module()._session_ref("codex", main)

        def as_agent(path, parent, **changes):
            parent_id = parent.stem[-36:]
            meta = dict(id=path.stem[-36:], cwd=str(self.root), session_id=root_id,
                        parent_thread_id=parent_id, thread_source="subagent",
                        source={"subagent": {"thread_spawn": {"parent_thread_id": parent_id}}})
            meta.update(changes)
            path.write_text(json.dumps({"type": "session_meta", "payload": meta}) + "\n")

        def match(*paths, **changes):
            with patch.object(BACKEND, "terminal_history_files", return_value={101: paths}):
                return BACKEND.codex_transcript_targets([{**self.row, **changes}])

        as_agent(child, main)
        as_agent(grandchild, child)
        expected = {"first": {"id": root_id, "path": str(main)}}
        self.assertEqual(match(child, main), expected)
        self.assertEqual(match(grandchild, child, main, source=source), expected)
        self.assertFalse(match(main, child, source="other"))
        self.assertFalse(match(main, child, fork=source))
        self.assertFalse(match(child))
        self.assertFalse(match(main, grandchild))
        self.assertFalse(match(other, child))
        self.assertFalse(match(main, child, other, source=source))
        as_agent(child, grandchild)
        self.assertFalse(match(main, child, grandchild))
        as_agent(child, main, session_id=other.stem[-36:])
        self.assertFalse(match(main, child))
        as_agent(child, main, parent_thread_id=other.stem[-36:])
        self.assertFalse(match(main, child))
        as_agent(child, main, source={"subagent": "review"})
        self.assertFalse(match(main, child))
        child.write_text("{")
        self.assertFalse(match(main, child))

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

    def test_paired_codex_requires_one_process_owning_both_socket_and_rollout(self):
        path = self.rollout(self.homes / "p1")
        alias = BACKEND.codex_live.address(self.root, 102)
        table = "102 101 /bin/python\n103 102 /bin/codex\n104 102 /bin/codex"
        for listener, writer, valid in [(103, 103, True), (104, 103, False), (103, 104, False)]:
            files = (f"p{listener}\0\nf4\0au\0n{alias}\0\n"
                     f"p{writer}\0\nf6\0aw\0n{path}\0").encode()
            with patch.object(BACKEND, "TEST_ROOT", self.root), patch.object(Path, "is_socket", return_value=True), \
                    patch.object(BACKEND.sys, "platform", "darwin"), patch.object(BACKEND.subprocess, "run", side_effect=[
                        BACKEND.subprocess.CompletedProcess([], 0, table),
                        BACKEND.subprocess.CompletedProcess([], 0, files)]):
                targets = BACKEND.codex_transcript_targets([self.row])
                if valid:
                    self.assertEqual(targets["first"]["endpoint"], (str(alias), listener))
                else:
                    self.assertFalse(targets)


class CodexQueueTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.home = self.root / "p1" / "branch-test"
        self.thread, self.token = (str(BACKEND.uuid.uuid4()) for _ in range(2))
        self.row = dict(instance="tab", pid=456, workspace=str(self.root), profile="p1")
        self.request = dict(terminal=self.row, thread_id=self.thread, input_id=self.token,
                            text="private-message\n继续检查", path="/wrong/home/sessions/file.jsonl")
        path = self.home / "sessions/2026/12/14" / f"rollout-date-{self.thread}.jsonl"
        self.target = dict(path=str(path), id=self.thread)
        self.cli = self.root / "codex"
        self.cli.touch()
        for key, value in (("USER_ROOT", self.root), ("CODEX", self.cli)):
            setting = patch.object(BACKEND, key, value)
            setting.start()
            self.addCleanup(setting.stop)
        targets = patch.object(BACKEND, "codex_transcript_targets", return_value={"tab": self.target})
        self.targets = targets.start()
        self.addCleanup(targets.stop)
        popen = patch.object(BACKEND.subprocess, "Popen")
        self.popen = popen.start()
        self.addCleanup(popen.stop)
        self.process = self.popen.return_value.__enter__.return_value
        self.init_reply = dict(id=1, result=dict(codexHome=str(self.home)))
        self.ack = dict(id="queued", clientUserMessageId=self.token,
                        input=[dict(type="text", text=self.request["text"], text_elements=[])])

    def replies(self, *packets):
        self.popen.reset_mock()
        self.process.stdout = io.BytesIO(b"".join(json.dumps(p).encode() + b"\n" for p in packets))

    def sent(self):
        return [json.loads(call.args[0]) for call in self.process.stdin.write.call_args_list]

    def test_private_stdin_queue_to_original_home_without_resuming_thread(self):
        self.replies(self.init_reply, dict(method="thread/queue/changed"), dict(id=99, error={}),
                     dict(id=2, result=dict(queuedSubmission=self.ack)))
        with patch.dict(BACKEND.os.environ, dict(CCH_API_KEY="test-key", OPENAI_API_KEY="test-key",
                                                 CODEX_HOME="/wrong/home", PATH="/bin"), clear=True):
            result = BACKEND.codex_queue_message(self.request)
        self.assertEqual(result, dict(thread_id=self.thread, input_id=self.token))
        self.targets.assert_called_once_with([self.row])
        self.popen.assert_called_once_with(
            [str(self.cli), "app-server", "--listen", "stdio://"],
            env=dict(HOME=str(self.root), CODEX_HOME=str(self.home), PATH="/bin"), cwd=str(self.root),
            stdin=BACKEND.subprocess.PIPE, stdout=BACKEND.subprocess.PIPE, stderr=BACKEND.subprocess.DEVNULL)
        packets = self.sent()
        self.assertEqual([p["method"] for p in packets], ["initialize", "initialized", "thread/queue/add"])
        self.assertTrue(packets[0]["params"]["capabilities"]["experimentalApi"])
        self.assertEqual(packets[-1]["params"], dict(threadId=self.thread, clientUserMessageId=self.token,
                                                 input=self.ack["input"]))
        self.assertNotIn("test-key", repr(packets))
        self.process.stdin.close.assert_called_once()

    def test_rejects_stale_terminal_or_invalid_message_before_launch(self):
        for targets in ({}, {"tab": dict(self.target, id=self.token)}, {"other": self.target}):
            self.targets.return_value = targets
            with self.assertRaisesRegex(RuntimeError, "原会话"):
                BACKEND.codex_queue_message(self.request)
        self.targets.return_value = {"tab": self.target}
        for invalid in (dict(thread_id="fake"), dict(input_id="fake"), dict(text=" \n"), dict(text="a\0b"),
                        dict(text="中" * 5462), dict(terminal=dict(self.row, pid=1))):
            with self.assertRaises(RuntimeError):
                BACKEND.codex_queue_message(dict(self.request, **invalid))
        self.popen.assert_not_called()

    def test_live_queue_verifies_loaded_thread_and_never_retries(self):
        endpoint = ("/private/tmp/fixture.sock", 102)
        self.target["endpoint"] = endpoint
        for loaded, ack in [([], True), ([self.thread], False), ([self.thread, self.token], True)]:
            packets = []
            replies = iter([self.init_reply, dict(id=3, result=dict(data=loaded)),
                            dict(id=2, result=dict(queuedSubmission=self.ack))])

            def receive():
                if not ack and packets[-1]["method"] == "thread/queue/add":
                    raise EOFError()
                return next(replies)

            def submit(actual, send):
                self.assertEqual(actual, endpoint)
                return send(lambda data: packets.append(json.loads(data)), receive)

            with patch.object(BACKEND.codex_live, "submit", side_effect=submit) as connect:
                if loaded and ack:
                    self.assertEqual(BACKEND.codex_queue_message(self.request)["input_id"], self.token)
                else:
                    with self.assertRaises(RuntimeError):
                        BACKEND.codex_queue_message(self.request)
                connect.assert_called_once()
            self.assertEqual([p["method"] for p in packets], ["initialize", "initialized", "thread/loaded/list"]
                             + (["thread/queue/add"] if loaded else []))
            self.popen.assert_not_called()

    def test_steer_only_reaches_the_live_turn_and_never_falls_back_to_queue(self):
        request = dict(self.request, steer_turn_id="now")
        with self.assertRaises(RuntimeError):
            BACKEND.codex_queue_message(request)
        self.target["endpoint"] = ("test", 10)
        for turn in ("now", "stale"):
            packets = iter([self.init_reply, dict(id=3, result=dict(data=[self.thread])),
                            dict(id=2, result=dict(turnId=turn))])
            sent = []
            def submit(_, send):
                return send(lambda data: sent.append(json.loads(data)), lambda: next(packets))
            with patch.object(BACKEND.codex_live, "submit", side_effect=submit):
                if turn == "now":
                    self.assertTrue(BACKEND.codex_queue_message(request)["steered"])
                else:
                    with self.assertRaises(RuntimeError):
                        BACKEND.codex_queue_message(request)
            self.assertEqual(sent[-1]["method"], "turn/steer")
            self.assertEqual(sent[-1]["params"]["expectedTurnId"], "now")
            self.assertNotIn("thread/queue/add", [row["method"] for row in sent])
        self.popen.assert_not_called()

    def interrupted(self, *replies, resume=False):
        path = Path(self.target["path"])
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(dict(type="event_msg", payload=dict(type="turn_aborted", turn_id="t1"))) + "\n")
        self.target["endpoint"] = ("test", 10)
        packets = iter([self.init_reply, dict(id=3, result=dict(data=[self.thread])), *replies])
        self.calls = []

        def submit(_, send):
            return send(lambda data: self.calls.append(json.loads(data)), lambda: next(packets, None) or eof())

        def eof():
            raise EOFError()

        with patch.object(BACKEND.codex_live, "submit", side_effect=submit):
            return BACKEND.codex_queue_message(dict(self.request, interrupted_turn_id="t1", require_live=True),
                                               start_only=resume)

    def test_interrupted_send_starts_only_newly_queued_head_once(self):
        receipt = self.interrupted(dict(id=4, result=dict(data=[])),
                                   dict(id=2, result=dict(queuedSubmission=self.ack)),
                                   dict(id=5, result=dict(data=[self.ack])),
                                   dict(id=6, result=dict(turn=dict(id="t2"))))
        self.assertEqual(receipt, dict(input_id=self.token, thread_id=self.thread))
        self.assertEqual([p["method"] for p in self.calls[3:]],
                         ["thread/queue/list", "thread/queue/add", "thread/queue/list", "thread/queue/start"])
        self.assertEqual(self.calls[-1]["params"], dict(threadId=self.thread, queuedSubmissionId="queued"))
        self.popen.assert_not_called()

    def test_continue_uses_existing_id_without_adding_a_second_copy(self):
        receipt = self.interrupted(dict(id=4, result=dict(data=[self.ack])),
                                   dict(id=6, result=dict(turn=dict(id="t2"))), resume=True)
        self.assertEqual(receipt["input_id"], self.token)
        self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list", "thread/queue/start"])
        self.assertEqual(self.calls[-1]["params"]["queuedSubmissionId"], "queued")

    def test_interrupted_image_uses_normalized_ack_and_resumes_without_rereading_the_file(self):
        image = self.root / "原图.png"
        image.write_bytes(b"\x89PNG\r\n\x1a\noriginal")
        self.request.update(attachments=[dict(kind="image", path=str(image))])
        # The CLI can resize large images and echo only their normalized data URL.
        resized = dict(type="image", url="data:image/png;base64," + base64.b64encode(b"resized").decode())
        prompt = dict(type="text", text=self.request["text"] + "\n📷 原图.png", text_elements=[])
        queued = dict(self.ack, input=[resized, prompt])
        ack = self.interrupted(dict(id=4, result=dict(data=[])),
                               dict(id=2, result=dict(queuedSubmission=queued)),
                               dict(id=5, result=dict(data=[queued])),
                               dict(id=6, result=dict(turn=dict(id="t2"))))
        self.assertEqual(self.calls[-1]["method"], "thread/queue/start")
        self.assertEqual(self.calls[4]["params"]["input"], [dict(type="localImage", path=str(image)), prompt])
        self.assertNotIn("queue_notice", ack)
        self.assertNotIn("data:image/", repr(ack))
        self.assertEqual(len(ack["queue_fingerprint"]), 64)
        image.unlink()
        self.request.update(queue_fingerprint=ack["queue_fingerprint"])
        self.interrupted(dict(id=4, result=dict(data=[queued])),
                         dict(id=6, result=dict(turn=dict(id="t3"))), resume=True)
        self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list", "thread/queue/start"])
        for changed in (dict(queued, id="other"), dict(queued, clientUserMessageId=self.thread),
                        dict(queued, input=[resized, dict(prompt, text="changed")]),
                        dict(queued, input=[dict(resized, url="data:image/png;base64,YQ=="), prompt]),
                        dict(queued, input=[dict(resized, url="data:image/png;base64,!"), prompt]),
                        dict(queued, input=[dict(type="localImage", path=str(image)), prompt])):
            with self.assertRaisesRegex(RuntimeError, "队首"):
                self.interrupted(dict(id=4, result=dict(data=[changed])), resume=True)
            self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list"])

    def test_unrelated_image_preserves_draft_and_ambiguous_receipt_does_not_start_queue(self):
        image = self.root / "test.png"
        image.write_bytes(b"\x89PNG\r\n\x1a\noriginal")
        self.request.update(attachments=[dict(kind="image", path=str(image))])
        earlier = dict(self.ack, input=[dict(type="image", url="data:image/png;base64,YQ=="),
                                        dict(type="text", text="previous")])
        with self.assertRaisesRegex(RuntimeError, "已保留"):
            self.interrupted(dict(id=4, result=dict(data=[earlier])))
        self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list"])
        receipt = self.interrupted(dict(id=4, result=dict(data=[])),
                                   dict(id=2, result=dict(queuedSubmission=earlier)))
        self.assertIn("已入队", receipt["queue_notice"])
        self.assertNotIn("queue_fingerprint", receipt)
        self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list", "thread/queue/add"])

    def test_interrupted_preserves_new_draft_when_earlier_input_is_waiting(self):
        earlier = dict(self.ack, clientUserMessageId=self.thread, input=[dict(type="text", text="earlier")])
        receipt = self.interrupted(dict(id=4, result=dict(data=[earlier])))
        self.assertEqual(receipt["paused_head"], dict(input_id=self.thread, text="earlier"))
        self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list"])
        for data in ([], [earlier], [dict(earlier, clientUserMessageId=self.token)],
                     [dict(self.ack, input=[dict(type="image")])]):
            with self.assertRaises(RuntimeError):
                self.interrupted(dict(id=4, result=dict(data=data)), resume=True)
            self.assertEqual([p["method"] for p in self.calls[3:]], ["thread/queue/list"])

    def test_lost_start_response_or_changed_queue_keeps_add_receipt(self):
        for head, reply in (([self.ack], None), ([self.ack], dict(id=6, error=dict(code=-32601))),
                            ([], None), ([dict(self.ack, id="changed")], None)):
            receipt = self.interrupted(dict(id=4, result=dict(data=[])),
                                       dict(id=2, result=dict(queuedSubmission=self.ack)),
                                       dict(id=5, result=dict(data=head)), reply)
            self.assertEqual(receipt["input_id"], self.token)
            self.assertTrue(receipt["queue_notice"])
            methods = [p["method"] for p in self.calls]
            self.assertEqual(methods.count("thread/queue/add"), 1)
            self.assertEqual(methods.count("thread/queue/start"), int(head == [self.ack]))

    def test_interrupted_requires_live_endpoint_and_current_turn(self):
        for flags in (dict(require_live=True), dict(interrupted_turn_id="t1")):
            with self.assertRaises(RuntimeError):
                BACKEND.codex_queue_message(dict(self.request, **flags))
        self.popen.assert_not_called()
        with patch.object(BACKEND, "_same_interruption", return_value=False):
            with self.assertRaisesRegex(RuntimeError, "状态已经变化"):
                self.interrupted()
            self.assertEqual(self.calls[-1]["method"], "thread/loaded/list")
        path = Path(self.target["path"])
        self.assertTrue(BACKEND._same_interruption(path, "t1"))
        self.assertFalse(BACKEND._same_interruption(path, "t2"))
        with path.open("a") as stream:
            stream.write(json.dumps(dict(type="event_msg", payload=dict(type="task_started"))) + "\n")
        self.assertFalse(BACKEND._same_interruption(path, "t1"))
        with path.open("ab") as stream:
            row = b'{"type":"event_msg","payload":{"type":"turn_aborted"}}\n'
            old = stream.tell()
            stream.write(row)
            latest = stream.tell()
            stream.write(row)
        self.assertFalse(BACKEND._same_interruption(path, f"offset-{old}"))
        self.assertTrue(BACKEND._same_interruption(path, f"offset-{latest}"))

    def test_live_queue_rechecks_socket_owner_before_sending(self):
        with patch.object(BACKEND.codex_live, "_peer", return_value=103), \
                patch.object(BACKEND.codex_live, "LocalQueue") as queue:
            with self.assertRaisesRegex(RuntimeError, "终端进程"):
                BACKEND.codex_live.submit(("fixture", 102), lambda *_: self.fail("sent"))
            queue.assert_not_called()

    def test_wrong_initialized_home_never_receives_message(self):
        self.replies(dict(id=1, result=dict(codexHome=str(self.root))))
        with self.assertRaisesRegex(RuntimeError, "目录不匹配"):
            BACKEND.codex_queue_message(self.request)
        self.assertEqual([p["method"] for p in self.sent()], ["initialize"])
        self.assertNotIn("private-message", repr(self.sent()))

    def test_queue_rejection_and_ambiguous_ack_do_not_resubmit_or_echo_data(self):
        for reply in (dict(id=2, error=dict(code=-32601, message="private-message")),
                      dict(id=3, result=dict(queuedSubmission=self.ack)),
                      dict(id=2, result=dict(queuedSubmission=dict(self.ack, clientUserMessageId=self.thread))),
                      dict(id=2, result=dict(queuedSubmission=dict(self.ack, id=""))),
                      dict(id=2, result={}), None):
            self.replies(self.init_reply, *([reply] if reply else []))
            with self.assertRaises(RuntimeError) as failure:
                BACKEND.codex_queue_message(self.request)
            self.assertIn("更新" if reply and "error" in reply else "避免重复", str(failure.exception))
            self.assertNotIn("private-message", str(failure.exception))
            self.assertEqual([p["method"] for p in self.sent()], ["initialize", "initialized", "thread/queue/add"])
            self.popen.assert_called_once()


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
