"""Exercise the local chat API with the actual runners and an offline fake CLI."""
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen
import uuid

ROOT = Path(__file__).resolve().parents[2]
ASSETS = ROOT / "android/app/src/main/assets"
sys.path[:0] = [str(ASSETS), str(ROOT / "backend")]
import chat_runtime
import chat_uploads
import linux_vm
import termux_bridge as bridge


LAUNCH = dict(client="codex", model="test-model", gateway="https://gateway.test", key="dummy-test-key",
              chat=True, permission_mode="standard", reasoning_effort="high")

CLI = r'''
import json, os, sys
assert not sys.stdin.isatty() and not sys.stdout.isatty()
assert os.environ["WORKBENCH_GATEWAY_KEY"] == "dummy-test-key"
assert sys.argv[1] == "app-server" and "dummy-test-key" not in str(sys.argv)
assert 'model_reasoning_effort="high"' in sys.argv
def send(**packet): print(json.dumps(packet), flush=True)
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method == "initialized": continue
    identity = request["id"]
    if method == "initialize":
        send(id=identity, result={})
    elif method == "thread/start":
        params = request["params"]
        assert params["approvalPolicy"] == "on-request" and params["sandbox"] == "workspace-write"
        send(id=identity, result=dict(thread=dict(id="thread"), model=params["model"],
             sandbox=dict(type="workspaceWrite", networkAccess=True), approvalPolicy="on-request"))
    elif method == "turn/start":
        inputs = request["params"]["input"]
        if len(inputs) > 1:
            assert inputs[0]["type"] == "localImage" and inputs[0]["path"].endswith("示例.png")
            assert inputs[1]["type"] == "text" and "notes.txt" in inputs[1]["text"]
        send(id=identity, result=dict(turn=dict(id="one")))
        send(method="item/commandExecution/requestApproval", id="check", params=dict(
            threadId="thread", turnId="one", command="echo preview", reason="test"))
    elif identity == "check":
        send(method="item/agentMessage/delta", params=dict(
            threadId="thread", turnId="one", itemId="answer", delta=request["result"]["decision"]))
    elif method == "turn/interrupt":
        send(id=identity, result={})
        send(method="turn/completed", params=dict(threadId="thread", turn=dict(id="one", status="interrupted")))
'''


class ChatTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()

    def test_chat_never_falls_back_to_shell_history_or_another_client(self):
        for change in (dict(client="claude"), dict(client="agy"), dict(client="ssh"), dict(client="shell"),
                       dict(mode="continue"), dict(mode="resume"), dict(history_ref="old"), dict(chat="true")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                bridge.launch_spec({**LAUNCH, **change}, home=self.home, bundle=ASSETS)
        with patch.object(bridge.shutil, "which", return_value="/bin/sh"):
            with self.assertRaises(bridge.HistoryUnavailable):
                bridge.launch_spec(LAUNCH, home=self.home, bundle=self.home)
        with patch.object(bridge.shutil, "which", return_value="/bin/missing"), \
             patch.object(bridge.Path, "home", return_value=self.home), \
             patch.object(bridge.subprocess, "Popen", side_effect=FileNotFoundError()):
            with self.assertRaises(FileNotFoundError):
                bridge.ChatSession(LAUNCH, ASSETS)
            self.assertFalse(list(self.home.rglob("launch-*.json")))

    def test_chat_http_and_debian_runner_send_dedup_decide_stop_and_delete(self):
        executable = self.home / "offline-cli"
        executable.write_text("#!" + sys.executable + "\n" + CLI)
        executable.chmod(0o700)
        launch = bridge.launch_spec

        def skip_proot(payload, bundle):
            with patch.object(bridge.shutil, "which", return_value="proot-distro"):
                args, env, cwd = launch(payload, home=self.home, bundle=bundle)
            self.assertEqual(args[0], "proot-distro")
            self.assertNotIn(LAUNCH["key"], repr((args, env)))
            self.assertEqual(args[-2], str(ASSETS / "debian_runner.py"))
            path = Path(args[-1])
            data = json.loads(path.read_text())
            self.assertTrue(data["chat"])
            self.assertEqual(data["args"][0], "codex")
            data["args"][0] = str(executable)
            path.write_text(json.dumps(data))
            return [sys.executable, *args[-2:]], dict(HOME=str(self.home), PYTHONPATH=str(ROOT / "backend")), cwd

        server = bridge.BridgeServer(("127.0.0.1", 0), "a" * 64)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)

        def request(path, payload=None, method=None):
            req = Request("http://127.0.0.1:%s%s" % (server.server_port, path),
                          data=json.dumps(payload).encode() if payload else None, method=method,
                          headers={"Authorization": "Bearer " + server.token})
            with urlopen(req, timeout=4) as response:
                return json.load(response)
        self.assertIn("chat-v1", request("/health")["capabilities"])
        with patch.object(bridge, "launch_spec", side_effect=skip_proot):
            session = request("/sessions", LAUNCH)
        self.assertTrue(session["chat"])
        host = server.sessions[session["id"]]
        self.addCleanup(host.stop)
        path = "/sessions/" + host.id
        def action(**data): return request(path + "/chat", data)
        def wait_for(predicate):
            until = time.monotonic() + 5
            while time.monotonic() < until:
                state = action(action="state")
                self.assertEqual(state["session_id"], session["id"])
                self.assertFalse(state["closed"], state)
                self.assertNotIn(LAUNCH["key"], str(state))
                if predicate(state): return state
                time.sleep(.02)
            self.fail("state not observed: " + str(state))
        wait_for(lambda value: value["phase"] == "idle")
        self.assertFalse(host.launch_file.exists())
        preview = Path(host.original["workspace"]) / "示例.md"
        preview.write_text("## 预览")
        self.assertEqual(request(path + "/conversation-file", dict(path=preview.name)),
                         dict(name=preview.name, text="## 预览"))
        with self.assertRaises(HTTPError):
            request(path + "/conversation-file", dict(path="../other.md"))
        for suffix, body in (("/input", {"data": "YQ=="}), ("/resize", {"cols": 10}), ("/chat", {"action": "rpc"}),
                             ("/chat", {"action": "send", "input_id": str(uuid.uuid4()), "text": "界" * 5500})):
            with self.assertRaises(HTTPError):
                request(path + suffix, body)
        send = dict(action="send", input_id=str(uuid.uuid4()), text="检查\n中文")
        action(**send)
        current = wait_for(lambda value: value["phase"] == "approval")
        self.assertEqual(action(**send)["messages"], [dict(role="user", text=send["text"])])
        approval = current["approval"]["id"]
        for bad in (dict(action="decision", request_id="stale", allow=True),
                    dict(action="decision", request_id=approval, allow=1),
                    dict(action="stop", turn_id="stale")):
            with self.assertRaises(HTTPError):
                action(**bad)
        action(action="decision", request_id=approval, allow=False)
        wait_for(lambda value: value["messages"][-1] == {"role": "assistant", "text": "decline"})
        action(action="stop", turn_id="one")
        wait_for(lambda value: value["phase"] == "interrupted")
        host.uploads = chat_uploads.ChatUploads(home=self.home)
        image, document = str(uuid.uuid4()), str(uuid.uuid4())
        for key, name, data in [(image, "示例.png", b"\x89PNG\r\n\x1a\nsample"), (document, "notes.txt", b"private")]:
            for offset, part in [(0, data[:4]), (4, data[4:])]:
                response = request(path + "/attachment", dict(op="attachment", upload_id=key, name=name, size=len(data),
                                   offset=offset, data=base64.b64encode(part).decode()))
                self.assertEqual(response["complete"], offset == 4)
                if offset == 0:
                    with self.assertRaises(ValueError):
                        host.uploads.resolve([key])
        for bad in ({"attachments": [{"path": "/unrelated", "kind": "file"}]},
                    {"attachment_ids": [image, image]}, {"attachment_ids": [str(uuid.uuid4())]}):
            with self.assertRaises(HTTPError):
                action(action="send", text="text", input_id=str(uuid.uuid4()), **bad)
        broken, rejected = str(uuid.uuid4()), str(uuid.uuid4())
        request(path + "/attachment", dict(op="attachment", upload_id=broken, name="bad.jpg",
                                           size=3, offset=0, data="YWJj"))
        action(action="send", text="", input_id=rejected, attachment_ids=[broken])
        rejected_state = wait_for(lambda value: value.get("rejected_input_id") == rejected)
        self.assertEqual(rejected_state["last_input_id"], send["input_id"])
        self.assertEqual(host.sent_id, send["input_id"])
        send = dict(action="send", input_id=str(uuid.uuid4()), text="", attachment_ids=[image, document])
        action(**send)
        current = wait_for(lambda value: value["phase"] == "approval")
        self.assertEqual(current["messages"][-1]["text"], "📷 示例.png\n📎 notes.txt")
        self.assertEqual(action(**send)["messages"], current["messages"])
        self.assertNotIn(str(self.home), str(current))
        self.assertFalse(host.uploads.pending)
        self.assertTrue(request(path, method="DELETE")["stopping"])
        self.assertNotIn(host.id, server.sessions)
        self.assertEqual(host.process.wait(timeout=5), 0)

    def test_terminal_handoff_validates_exact_original_and_quiesces_writer_before_resume(self):
        # Use real profile creation, history resolution and launch composition.
        # Only stand in for the Android process boundary on the host.
        from unittest.mock import Mock
        thread = str(uuid.uuid4())
        launch = dict(LAUNCH, profile_id="selected")
        with patch.object(bridge.Path, "home", return_value=self.home), \
             patch.object(bridge.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name), \
             patch.object(bridge, "threading", wraps=threading) as threads, \
             patch.object(bridge.subprocess, "Popen") as popen:
            threads.Thread = Mock()
            threads.Condition, threads.Lock = threading.Condition, threading.Lock
            chat = bridge.ChatSession(launch, ASSETS)
            popen.return_value.wait.return_value = 0
            config = chat.launch_file.parent
            chat.launch_file.unlink()
            path = config / "sessions" / ("rollout-test-" + thread + ".jsonl")
            path.parent.mkdir()
            path.write_text(json.dumps(dict(type="session_meta", payload=dict(
                id=thread, cwd=str(self.home / "projects")))) + "\n")
            chat.state.update(phase="interrupted", revision="4", thread_id=thread, last_input_id="ack")
            chat.sent_id = "ack"
            transfer = dict(thread_id=thread, revision="4", key=launch["key"], gateway=launch["gateway"])
            for change in [dict(thread_id="other"), dict(revision="3"), dict(key="changed"), dict(gateway="elsewhere")]:
                with self.assertRaises(bridge.HistoryUnavailable):
                    chat.to_terminal({**transfer, **change}, ASSETS)
            for field, bad in [("phase", "approval"), ("turn_id", "active"), ("last_input_id", "pending")]:
                with patch.dict(chat.state, {field: bad}), self.assertRaises(bridge.HistoryUnavailable):
                    chat.to_terminal(transfer, ASSETS)
            self.assertFalse(chat.stopped)
            self.assertFalse(list(config.glob("launch-*.json")))
            def fork():
                popen.return_value.stdin.close.assert_called_once()
                popen.return_value.wait.assert_called_with(timeout=6)
                return 100, -1
            with patch.object(bridge.pty, "fork", side_effect=fork), patch.object(bridge.Session, "resize"):
                terminal = chat.to_terminal(transfer, ASSETS)
            self.assertEqual(terminal.id, chat.id)
            self.assertEqual(terminal.resumed_thread, thread)
            self.assertTrue(chat.stopped)
            received = json.loads(terminal.conversation["launch_file"].read_text())
            self.assertEqual(received["args"][:3], ["codex", "resume", thread])
            self.assertFalse(received["chat"])
            self.assertIn("on-request", received["args"])
            self.assertNotIn(launch["key"], str(chat.original))
            self.assertNotIn(launch["key"], str(chat.snapshot()))

    def test_vm_uses_pipes_and_transfers_matching_runtime_with_private_config(self):
        projects = self.home / "projects"
        vm = linux_vm.LinuxVM(self.home)
        with patch.object(linux_vm.LinuxVM, "status", return_value={"installed": True}):
            args, env, cwd = bridge.launch_spec(dict(LAUNCH, environment="vm"), self.home, ASSETS)
            self.assertEqual(args[:3], [sys.executable, str(ASSETS / "linux_vm.py"), "agent"])
            self.assertNotIn(LAUNCH["key"], repr((args, env)))
            payload = json.loads(Path(args[-1]).read_text())
            self.assertTrue(payload["chat"])
            with patch.object(vm, "start"), patch.object(vm, "wait_ready"), \
                 patch.object(vm, "ssh", return_value=SimpleNamespace(returncode=0)) as ssh:
                self.assertEqual(vm.run_agent(payload), 0)
        sync, _, _, transfer, execute, cleanup = ssh.call_args_list
        self.assertEqual(sync.args[0], "sh -s")
        script = sync.kwargs["input"]
        self.assertIn(b"/chat_runtime.py", script)
        self.assertIn(b"/runner.py", script)
        subprocess.run(["sh", "-n"], input=script, check=True)
        self.assertNotIn(LAUNCH["key"], repr([call.args for call in ssh.call_args_list]))
        self.assertFalse(execute.kwargs["terminal"])
        self.assertIn("/wb-chat-", execute.args[0])
        self.assertIn("rm -f", cleanup.args[0])
        data = json.loads(transfer.kwargs["input"])
        self.assertTrue(data["chat"])
        self.assertEqual(data["key"], LAUNCH["key"])
        # Run the exact guest script with a local stand-in for the VM's /projects.
        data["workspace"] = str(projects)
        launch = Path(args[-1])
        launch.write_text(json.dumps(data))
        runner = linux_vm.AGENT_RUNNER.replace('Path("/projects")', "Path(" + repr(str(projects)) + ")")
        previous = os.getcwd()
        try:
            with patch.object(Path, "home", return_value=self.home), \
                 patch.object(sys, "argv", ["runner.py", str(launch)]), \
                 patch.object(linux_vm.shutil, "which", return_value="/usr/bin/codex"), \
                 patch.object(chat_runtime, "run", return_value=0) as run, \
                 patch.object(os, "execvpe", side_effect=AssertionError("Unexpected PTY launch")), \
                 self.assertRaises(SystemExit) as exited:
                exec(compile(runner, "vm-runner.py", "exec"), {})
        finally:
            os.chdir(previous)
        self.assertEqual(exited.exception.code, 0)
        self.assertFalse(launch.exists())
        command, environment, workspace = run.call_args.args
        self.assertEqual(workspace, str(projects))
        self.assertEqual(environment["WORKBENCH_GATEWAY_KEY"], LAUNCH["key"])
        self.assertIn("on-request", command)
        self.assertIn('model_reasoning_effort="high"', command)
        self.assertNotIn(LAUNCH["key"], repr(command))
