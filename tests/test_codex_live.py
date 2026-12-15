import base64
import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import codex_live as live


class LiveCodexTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.home = self.root / "codex" / "isolated"
        self.home.mkdir(parents=True)
        self.env = dict(CODEX_HOME=str(self.home))
        self.args = ["--no-daemon", "--model", "test", "--sandbox", "workspace-write",
                     "--ask-for-approval", "on-request", "-c", "sandbox_workspace_write.network_access=false"]

    def run_tui(self, action, peer=100):
        server, tui = Mock(pid=100), Mock(pid=101)
        path = live.address(self.root, live.os.getpid())
        listener = self.home / "app-server-control/app-server-control.sock" if action else path

        def spawn_child(cmd, **_):
            if cmd[1] == "app-server":
                listener.touch()
                return server
            return tui

        server.terminate.side_effect = lambda: listener.unlink(missing_ok=True)
        server.poll.return_value = None
        tui.poll.return_value = tui.wait.return_value = 5
        with patch.object(live.sys, "platform", "darwin"), patch.object(live.os, "isatty", return_value=True), \
                patch.object(live.subprocess, "check_output", return_value=b"--remote unix://"), \
                patch.object(live.subprocess, "Popen", side_effect=spawn_child) as spawn, \
                patch.object(Path, "is_socket", return_value=True), patch.object(live, "_peer", return_value=peer):
            if action:
                (self.home / "app-server-control").mkdir(exist_ok=True)
            status = live.launch(self.root, [sys.executable, *action, *self.args], self.env, self.root)
            self.assertFalse(live.address(self.root, live.os.getpid()).is_symlink())
            if spawn.called:
                server.terminate.assert_called_once()
            return status, [call.args[0] for call in spawn.call_args_list]

    def test_launch_preserves_profile_and_never_replays_a_failed_tui(self):
        for action in ([], ["resume", "original"], ["fork", "source"]):
            status, (server, tui) = self.run_tui(action)
            self.assertEqual(status, 5)
            url = "unix://" if action else "unix://" + str(live.address(self.root, live.os.getpid()))
            self.assertEqual(server[1:], ["app-server", "--listen", url, *self.args[-2:]])
            self.assertEqual(tui[1:], ["--remote", url, *action, *self.args[1:]])

    def test_never_takes_over_an_existing_listener_or_a_different_pid(self):
        self.assertEqual(len(self.run_tui([], peer=109)[1]), 1)
        busy = self.home / "app-server-control/app-server-control.sock"
        busy.parent.mkdir()
        busy.write_text("existing")
        self.assertEqual(self.run_tui(["resume", "original"]), (None, []))
        self.assertEqual(busy.read_text(), "existing")
        self.env["CODEX_HOME"] = str(self.root / ".codex")
        self.assertEqual(self.run_tui([]), (None, []))

    def test_local_transport_handles_ping_fragmentation_and_unicode(self):
        key = base64.b64encode(b"0" * 16)
        digest = hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()
        head = b"HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: " + base64.b64encode(digest) + b"\r\n\r\n"
        sock = Mock()
        stream = io.BytesIO(head + b'\x01\x05{"id"\x89\x01p\x80\x03:2}')
        with patch.object(live.os, "urandom", side_effect=lambda size: b"0" * size):
            channel = live.LocalQueue(sock, stream)
        self.assertEqual(channel.receive(), {"id": 2})
        self.assertEqual(sock.sendall.call_args.args[0][:2], b"\x8a\x81")
        for size in [1, 150, 16000]:
            payload = json.dumps({"text": "测" * size}).encode()
            channel.write(payload)
            frame = sock.sendall.call_args.args[0]
            self.assertEqual(frame[0], 0x81)
            self.assertTrue(frame[1] & 128)
            mask = frame[-len(payload)-4:-len(payload)]
            self.assertEqual(bytes(c ^ mask[i % 4] for i, c in enumerate(frame[-len(payload):])), payload)
        with self.assertRaises(EOFError):
            channel.receive()

    def test_interaction_hint_reads_metadata_only_and_checks_thread(self):
        target = dict(id="original", path=str(self.home / "sessions/rollout.jsonl"), endpoint=("test", 111))
        for tid, flag, expected in (("original", "waitingOnApproval", "awaitingApproval"),
                                    ("original", "waitingOnUserInput", "awaitingReply"),
                                    ("other", "waitingOnApproval", None)):
            packets = []
            def submit(endpoint, send, **kwargs):
                self.assertEqual(endpoint, target["endpoint"])
                replies = iter([dict(id=1, result=dict(codexHome=str(self.home))),
                                dict(id=2, result=dict(thread=dict(id=tid, status=dict(type="active", activeFlags=[flag]))))])
                return send(lambda data: packets.append(json.loads(data)), lambda: next(replies))
            with patch.object(live, "submit", side_effect=submit):
                self.assertEqual(live.interaction(target), expected)
            self.assertEqual([p["method"] for p in packets], ["initialize", "initialized", "thread/read"])
            self.assertEqual(packets[-1]["params"], dict(threadId="original", includeTurns=False))
