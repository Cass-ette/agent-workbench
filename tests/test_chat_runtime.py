"""Offline protocol tests; never start the user's CLI or read their profile."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid

BACKEND = Path(__file__).resolve().parents[1] / "backend"
sys.path.insert(0, str(BACKEND))
import chat_runtime as runtime
import workbench_backend as wb


class ChatTests(unittest.TestCase):
    def setUp(self):
        self.packets = []
        args, params, network = runtime.launch_spec(
            wb.build_codex_command("offline", "/project", "new"), "/project")
        self.chat = runtime.CodexChat(self.packets.append, params, network)
        self.state = self.chat.state
        self.chat.start()
        self.answer({})
        self.assertEqual(self.packets[-1]["method"], "thread/start")
        self.assertFalse(self.packets[-1]["params"]["ephemeral"])
        self.started = dict(thread=dict(id="T"), model="offline", approvalPolicy="on-request",
                            approvalsReviewer="user", sandbox=dict(type="workspaceWrite", networkAccess=False))
        self.answer(self.started)

    def answer(self, result):
        self.chat.receive(dict(id=self.packets[-1]["id"], result=result))

    def send(self, ack=True):
        self.input_id = str(uuid.uuid4()).upper()
        self.chat.action(dict(action="send", input_id=self.input_id, text="继续\n工作"))
        if ack:
            self.answer(dict(turn=dict(id="turn")))

    def event(self, method, server_id=None, **params):
        packet = dict(method=method, params=dict(threadId="T", turnId="turn") | params)
        if server_id is not None:
            packet.update(id=server_id)
        self.chat.receive(packet)

    def test_new_only_preserves_explicit_launch_flags(self):
        for mode, sandbox, policy, network in [
            ("restricted", "workspace-write", "on-request", False),
            ("standard", "workspace-write", "on-request", True),
            ("full", "danger-full-access", "on-request", True),
            ("dangerous", "danger-full-access", "never", None)
        ]:
            command = wb.build_codex_command("test", "/project", "new", permission_mode=mode, reasoning_effort="high")
            args, params, actual = runtime.launch_spec(command + ["-c", "skills.config=[]"], "/project")
            self.assertEqual(args[1:4], ["app-server", "--listen", "stdio://"])
            self.assertIn('model_reasoning_effort="high"', args)
            self.assertIn("skills.config=[]", args)
            self.assertEqual((params["sandbox"], params["approvalPolicy"], actual), (sandbox, policy, network))
        for invalid in (["resume", "abc"], ["--unknown"], ["--cd", "/different"]):
            with self.assertRaises(ValueError):
                runtime.launch_spec(command + invalid, "/project")

    def test_fail_closed_if_permissions_do_not_match(self):
        self.chat.response("thread/start", dict(self.started, sandbox=dict(type="dangerFullAccess")))
        self.assertTrue(self.state["closed"])
        self.assertEqual(self.state["phase"], "failed")

    def test_images_are_visual_inputs_and_documents_stay_references(self):
        with tempfile.TemporaryDirectory() as tmp:
            image = Path(tmp) / "截图 1.png"
            document = Path(tmp) / '报告 "2".md'
            image.write_bytes(b"\x89PNG\r\n\x1a\nimage")
            document.write_text("DO_NOT_INLINE")
            attachments = [dict(kind="file", path=str(document)), dict(kind="image", path=str(image))]
            key = str(uuid.uuid4())
            self.chat.action(dict(action="send", input_id=key, text="", attachments=attachments))
            inputs = self.packets[-1]["params"]["input"]
            self.assertEqual(inputs[0], dict(type="localImage", path=str(image)))
            self.assertTrue(inputs[1]["text"].startswith("📷 截图 1.png"))
            self.assertEqual(json.loads(inputs[1]["text"].split("文件路径 ")[-1]), [str(document)])
            self.assertNotIn("DO_NOT_INLINE", repr(inputs))
            self.assertNotIn(tmp, repr(self.state))
            self.assertEqual(self.state["messages"][-1]["text"], '📎 报告 "2".md\n📷 截图 1.png')
            image.unlink()
            count = len(self.packets)
            self.chat.action(dict(action="send", input_id=key, text="", attachments=attachments))
            self.assertEqual(len(self.packets), count)

    def test_attachment_validation_is_atomic_and_does_not_consume_an_input_id(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "private.png"
            path.write_bytes(b"not an image")
            link = Path(tmp) / "alias"
            link.symlink_to(path)
            image = dict(kind="image", path=str(path))
            file = dict(kind="file", path=str(path))
            key = str(uuid.uuid4())
            count = len(self.packets)
            for files, text in (([file, image], ""), ([file, file], ""), ([image], ""), ([file] * 9, ""),
                                ([file], "a" * 16384), ([dict(file, path=str(link))], ""),
                                ([dict(file, path="relative")], ""), ([dict(file, path=tmp)], "")):
                with self.assertRaises(runtime.AttachmentError) as failure:
                    self.chat.action(dict(action="send", input_id=key, text=text, attachments=files))
                self.assertNotIn(str(path), str(failure.exception))
            self.assertEqual(len(self.packets), count)
            self.assertEqual(self.state["last_input_id"], "")
            self.assertEqual(self.state["rejected_input_id"], key)
            path.write_bytes(b"\x89PNG\r\n\x1a\nimage")
            self.chat.action(dict(action="send", input_id=key, text="", attachments=[image]))
            self.assertEqual(self.packets[-1]["params"]["input"][1]["text"], "📷 private.png")
            self.assertEqual(self.state["last_input_id"], key)
            self.assertNotIn("rejected_input_id", self.state)

    def test_early_deltas_and_final_are_exactly_one_message(self):
        self.send(ack=False)
        self.event("item/agentMessage/delta", itemId="m", delta="他", threadId="wrong")
        self.event("item/agentMessage/delta", itemId="m", delta="他", turnId="previous")
        self.event("item/agentMessage/delta", itemId="m", delta="好")
        self.answer(dict(turn=dict(id="turn")))
        self.assertEqual(self.state["messages"][-1]["text"], "好")
        self.event("item/completed", item=dict(id="m", type="agentMessage", text="好的"))
        self.event("turn/diff/updated", diff="+第一行")
        self.event("turn/completed", turn=dict(id="turn", status="completed"))
        self.chat.action(dict(action="send", input_id=self.input_id.lower(), text="继续\n工作"))
        self.assertEqual(self.state["last_input_id"], self.input_id)
        self.assertEqual([m["text"] for m in self.state["messages"]], ["继续\n工作", "好的"])
        self.assertEqual(self.state["diff"], "+第一行")
        self.send()
        self.assertFalse(self.state["diff"])

    def test_scoped_single_use_approval_queue(self):
        self.send()
        method = "item/commandExecution/requestApproval"
        self.event(method, 11, command="pwd", turnId="old")
        self.assertEqual(self.packets[-1]["result"]["decision"], "decline")
        self.event(method, 12, command="pwd", cwd="/project")
        key = self.state["approval"]["id"]
        self.event("item/started", item=dict(id="file", type="fileChange", changes=[dict(path="/test")]))
        self.event("item/fileChange/requestApproval", 13, itemId="file")
        with self.assertRaises(ValueError):
            self.chat.action(dict(action="decision", request_id=key, allow=1))
        self.chat.action(dict(action="decision", request_id=key, allow=True))
        self.assertEqual(self.packets[-1], dict(id=12, result=dict(decision="accept")))
        self.assertIn("/test", self.state["approval"]["command"])
        with self.assertRaises(ValueError):
            self.chat.action(dict(action="decision", request_id=key, allow=True))
        self.chat.action(dict(action="decision", request_id=self.state["approval"]["id"], allow=False))
        self.assertEqual(self.packets[-1], dict(id=13, result=dict(decision="decline")))
        self.assertEqual(self.state["phase"], "working")
        self.event(method, 14, command="ls")
        self.event("serverRequest/resolved", requestId=14)
        self.assertNotIn("approval", self.state)

    def test_interrupt_declines_pending_operation_and_keeps_thread(self):
        self.send()
        self.event("item/commandExecution/requestApproval", 5, command="pwd")
        with self.assertRaises(ValueError):
            self.chat.action(dict(action="stop", turn_id="old"))
        self.chat.action(dict(action="stop", turn_id="turn"))
        self.assertEqual(self.packets[-2]["method"], "turn/interrupt")
        self.assertEqual(self.packets[-1], dict(id=5, result=dict(decision="decline")))
        self.event("turn/completed", turn=dict(id="turn", status="interrupted"))
        self.assertEqual(self.state["phase"], "interrupted")
        self.assertEqual(self.state["thread_id"], "T")
        self.assertNotIn("approval", self.state)

    def test_unknown_requests_and_invalid_input(self):
        self.send()
        self.event("item/tool/requestUserInput", 1)
        self.assertIn("error", self.packets[-1])
        self.event("item/commandExecution/requestApproval", 2, command="a" * 20000)
        self.assertEqual(self.packets[-1]["result"]["decision"], "decline")
        self.event("turn/completed", turn=dict(id="turn", status="failed", error=dict(message="private-value")))
        self.assertNotIn("private-value", json.dumps(self.state))
        for text in ("  ", "啊" * 6000):
            with self.assertRaises(ValueError):
                self.chat.action(dict(action="send", input_id=str(uuid.uuid4()), text=text))
        self.send()
        self.assertFalse(self.state["error"])

    def test_bounded_view(self):
        for _ in range(100):
            self.chat.message("assistant", "a" * 4000)
            self.chat.activity("Read")
        self.chat.trim()
        self.assertLessEqual(len(self.state["messages"]), 24)
        self.assertLessEqual(len(self.state["activities"]), 40)

    def test_invalid_chat_flags_do_not_migrate_or_fall_back_to_terminal(self):
        with tempfile.TemporaryDirectory() as tmp:
            for args in [("launch",), ("codex-launch", "--session-mode", "continue"),
                         ("codex-official-launch", "--session-id", "x")]:
                p = subprocess.run([sys.executable, "-I", str(BACKEND / "workbench_backend.py"), *args, "--chat"],
                                   env=dict(HOME=tmp), cwd=tmp, capture_output=True, timeout=10)
                self.assertEqual(p.returncode, 2)
                self.assertEqual(p.stdout, b"")
            self.assertFalse(list(Path(tmp).iterdir()))
