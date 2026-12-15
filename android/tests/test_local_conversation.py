import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "android/app/src/main/assets"), str(ROOT / "backend")]
import local_conversation as reader
import termux_bridge as bridge


def line(kind="event_msg", **fields):
    return json.dumps(dict(type=kind, payload=fields), ensure_ascii=False).encode() + b"\n"


class TerminalConversationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.proc = self.root / "proc"
        self.workspace = self.root / "project"
        self.workspace.mkdir()
        self.home = self.root / "codex/profile"
        self.session = SimpleNamespace(id=uuid.uuid4().hex, pid=11, exit_code=None,
                                       conversation=dict(workspace=self.workspace, home=self.home))
        self.first = self.rollout("First")
        self.other = self.rollout("Other")
        self.fd(12, 4, self.first)
        self.fd(21, 5, self.other)
        for setting in (patch.object(reader, "PROC", self.proc),
                        patch.object(reader.os, "getsid", side_effect=lambda p: 11 if p < 20 else 20)):
            setting.start()
            self.addCleanup(setting.stop)

    def rollout(self, label):
        thread = str(uuid.uuid4())
        path = self.home / "sessions/2026/12/15" / f"rollout-date-{thread}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(line("session_meta", id=thread, cwd=str(self.workspace), source="cli")
                         + line(type="user_message", message=label))
        return path

    def fd(self, pid, number, path, writable=True):
        process = self.proc / str(pid)
        for name in ("fd", "fdinfo"):
            (process / name).mkdir(parents=True, exist_ok=True)
        (process / "comm").write_text("codex\n")
        (process / "fd" / str(number)).symlink_to(path)
        (process / "fdinfo" / str(number)).write_text("flags:\t" + ("0102001" if writable else "0100000") + "\n")

    def test_tab_bound_to_one_writable_fd_and_same_workspace(self):
        self.fd(12, 7, self.other, writable=False)
        page = reader.snapshot(self.session)
        self.assertEqual(page["messages"], [{"role": "user", "text": "First"}])
        self.assertFalse(page["can_send"])
        self.assertNotIn(str(self.root), str(page))
        same = reader.snapshot(self.session, page["revision"])
        self.assertTrue(same["unchanged"])
        self.assertNotIn("messages", same)
        self.session.conversation["workspace"] = self.root
        self.assertFalse(reader.snapshot(self.session)["available"])
        self.session.conversation["workspace"] = self.workspace
        self.fd(12, 8, self.other)
        self.assertFalse(reader.snapshot(self.session)["available"])

    def test_preview_reads_one_complete_project_document_without_following_links(self):
        folder = self.workspace / "docs"
        folder.mkdir()
        path = folder / "草稿 + #1.md"
        text = "文" * (reader.DOCUMENT_LIMIT // 3) + "!"
        path.write_text(text)
        for target in (str(path), "docs/" + path.name, "./docs/" + path.name):
            self.assertEqual(reader.preview_document(self.workspace, target), dict(name=path.name, text=text))
        (self.root / "outside.md").write_text("outside")
        (folder / "child.md").symlink_to(path)
        (self.workspace / "alias").symlink_to(folder)
        (folder / "over.txt").write_text(text + "!")
        (folder / "invalid.txt").write_bytes(b"\xff")
        (folder / "binary.txt").write_bytes(b"ok\x00bad")
        for name in ("secret.md", "credentials.txt", "doc.exe", ".hidden.txt"):
            (folder / name).write_text("x")
        for target in ("docs/child.md", "alias/" + path.name, "../outside.md", str(self.root / "outside.md"),
                       "docs/over.txt", "docs/invalid.txt", "docs/binary.txt", "docs/secret.md", "docs/credentials.txt",
                       "docs/doc.exe", "docs/.hidden.txt", "//server/name.txt", "docs/bad\x00.md"):
            with self.subTest(target=target), self.assertRaises((OSError, ValueError)):
                reader.preview_document(self.workspace, target)
        os.link(path, folder / "second.md")
        with self.assertRaises(ValueError):
            reader.preview_document(self.workspace, "docs/second.md")

    def test_no_fallback_to_most_recent_file_on_exit_or_loss_of_ownership(self):
        with patch.object(reader, "_writer", side_effect=[reader._writer(11, self.home), None]):
            self.assertFalse(reader.snapshot(self.session)["available"])
        (self.proc / "12/fd/4").unlink()
        self.assertFalse(reader.snapshot(self.session)["available"])
        self.fd(12, 4, self.first)
        self.session.exit_code = 1
        self.assertFalse(reader.snapshot(self.session)["available"])

    def test_visible_markdown_tex_and_rollback(self):
        source = "## 公式\n\n|变量|说明|\n|---|---|\n|$n$|样本量|\n\n\\[\\frac{x}{y}\\]"
        with self.first.open("ab") as stream:
            stream.write(line(type="task_started", turn_id="a"))
            stream.write(line("response_item", role="user", content="<environment_context>private"))
            stream.write(line("response_item", role="developer", content="private"))
            stream.write(line(type="agent_message", channel="analysis", message="private"))
            stream.write(line(type="agent_message", hidden=True, message="private"))
            stream.write(line("response_item", type="function_call_output", role="assistant", content="private"))
            stream.write(line("response_item", role="assistant", content=[dict(type="output_text", text=source),
                dict(type="reasoning", text="private")]))
            stream.write(line(type="agent_message", message=source))
            stream.write(line(type="turn_aborted", turn_id="a"))
        page = reader.snapshot(self.session)
        self.assertEqual(page["phase"], "interrupted")
        self.assertEqual(page["messages"], [dict(role="user", text="First"), dict(role="assistant", text=source)])
        with self.first.open("ab") as stream:
            stream.write(line(type="thread_rolled_back", num_turns=1))
            stream.write(b'{"type":"event_msg","payload":"\xe5')
        self.assertEqual(reader.snapshot(self.session, page["revision"])["messages"], [])

    def test_bounded_projection_handles_multibyte_and_tail(self):
        with self.first.open("ab") as stream:
            stream.write(line(type="agent_message", message="a" * (reader.TAIL + 1)))
            stream.write(line(type="agent_message", message="数" * 8000) * 10)
        page = reader.snapshot(self.session)
        self.assertTrue(page["truncated"])
        self.assertTrue(page["messages"][-1]["text"].endswith("…"))
        self.assertLessEqual(sum(len(m["text"].encode()) for m in page["messages"]), 48 * 1024)

    def test_eligible_local_profile_uses_only_launchers_private_home(self):
        request = dict(client="codex", model="test", key="fixture", workspace=str(self.workspace),
                       gateway="https://gateway.test", conversation={"home": str(self.root)})
        with patch.object(bridge.shutil, "which", return_value="/bin/false"):
            for debian in (True, False):
                target = {}
                runtime = Path(bridge.__file__).parent if debian else self.root
                bridge.launch_spec(request, self.root, runtime, conversation=target)
                self.assertEqual(target["workspace"], self.workspace)
                self.assertEqual(target["home"].parent, self.root / ".local/share/agent-workbench/codex")
                self.assertNotIn("fixture", str(target))
            for client in ("shell", "claude"):
                target = {}
                bridge.launch_spec(dict(request, client=client), self.root, conversation=target)
                self.assertFalse(target)
