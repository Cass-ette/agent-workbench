import base64
import importlib.util
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
import sys
from types import SimpleNamespace
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.request import Request, urlopen

path = Path(__file__).resolve().parents[1] / "app/src/main/assets/termux_bridge.py"
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "backend"))
spec = importlib.util.spec_from_file_location("bridge", path)
B = importlib.util.module_from_spec(spec)
spec.loader.exec_module(B)


class BridgeTests(unittest.TestCase):
    def test_agy_debian_original_and_fork_use_the_correct_private_home(self):
        from contextlib import closing
        import sqlite3
        import uuid
        with tempfile.TemporaryDirectory() as temporary, patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
            root = Path(temporary).resolve()
            project = root / "projects/a"
            runtime = root / ".local/share/agent-workbench/runtime"
            runtime.mkdir(parents=True)
            (runtime / "debian_runner.py").touch()
            payload = dict(client="agy", model="models/test", key="unit-test-key", gateway="https://gateway.test",
                           profile_id="p", workspace=str(project), agy_protocol="genai", reasoning_effort="high")

            def launch(**overrides):
                args, env, _ = B.launch_spec({**payload, **overrides}, root)
                self.assertNotIn(payload["key"], repr((args, env)))
                (one_use,) = list((runtime.parent / "agy").glob("*/launch-*.json"))
                self.assertEqual(one_use.stat().st_mode & 0o777, 0o600)
                config = json.loads(one_use.read_text())
                one_use.unlink()
                return config

            first = launch()
            self.assertEqual(first["args"], ["agy", "--model", "test", "--effort", "high"])
            self.assertEqual(first["environment"]["AGY_LLM_GATEWAY_URL"], "https://gateway.test/v1beta")
            self.assertEqual(first["environment"]["AGY_LLM_GATEWAY_API_KEY"], payload["key"])
            data = Path(first["agent_home"]) / ".gemini/antigravity-cli"
            (data / "conversations").mkdir(parents=True)
            sid = str(uuid.uuid4())
            with closing(sqlite3.connect(data / "conversations" / (sid + ".db"))) as db, db:
                db.execute("CREATE TABLE trajectory_meta(cascade_id)")
                db.execute("INSERT INTO trajectory_meta VALUES (?)", (sid,))
            with closing(sqlite3.connect(data / "conversation_summaries.db")) as db, db:
                db.execute("CREATE TABLE conversation_summaries(conversation_id,title,preview,workspace_uris,last_modified_time,status,not_fully_idle)")
                db.execute("INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?)",
                           (sid, "original", "", json.dumps([project.as_uri()]), "2026-01-01", "CASCADE_RUN_STATUS_IDLE", 0))
            (row,) = B.agy_rows(root, str(project))
            self.assertEqual(B.agy_rows(root, str(root / "other")), [])
            selected = dict(mode="resume", history_id=sid, history_ref=row["history_ref"])
            original = launch(**selected, history_action="original", agy_protocol="openai")
            self.assertEqual(original["agent_home"], first["agent_home"])
            self.assertEqual(original["args"][-2:], ["--conversation", sid])
            self.assertEqual(original["environment"]["AGY_LLM_GATEWAY_WIRE_PROTOCOL"], "genai")
            with self.assertRaises(B.HistoryUnavailable):
                launch(**selected, history_action="original", key="another-key")
            fork = launch(**selected, history_action="fork", agy_protocol="openai")
            branch_id = fork["args"][-1]
            self.assertNotEqual(branch_id, sid)
            self.assertNotEqual(fork["agent_home"], first["agent_home"])
            branch = Path(fork["agent_home"]) / ".gemini/antigravity-cli/conversations" / (branch_id + ".db")
            with closing(sqlite3.connect(branch)) as db:
                self.assertEqual(db.execute("SELECT cascade_id FROM trajectory_meta").fetchone(), (branch_id,))

    def test_effort_override_preserves_home_and_model_and_drops_forced_thinking_env(self):
        for client in ("codex", "claude"):
            with self.subTest(client=client), tempfile.TemporaryDirectory() as home, \
                    patch.dict(os.environ, {"MAX_THINKING_TOKENS":"0", "CLAUDE_CODE_EFFORT_LEVEL":"low"}), \
                    patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
                payload = dict(client=client, model="glm-5.3", key="dummy", gateway="https://gateway.test", reasoning_effort="high")
                first_args, first_env, _ = B.launch_spec(payload, home)
                next_args, next_env, _ = B.launch_spec({**payload, "reasoning_effort":"low"}, home)
                home_var = "CODEX_HOME" if client == "codex" else "CLAUDE_CONFIG_DIR"
                self.assertEqual(first_env[home_var], next_env[home_var])
                launch = {"args": shlex.split(first_args[-1].split("; result=$?;", 1)[0]), "environment": first_env}
                self.assertIn('model_reasoning_effort="high"' if client == "codex" else "--effort", launch["args"])
                self.assertEqual(launch["args"][launch["args"].index("--model") + 1], "glm-5.3")
                for name in ("MAX_THINKING_TOKENS", "CLAUDE_CODE_EFFORT_LEVEL"):
                    self.assertNotIn(name, first_env)
                    self.assertNotIn(name, launch["environment"])
                with self.assertRaises(ValueError):
                    B.launch_spec({**payload, "reasoning_effort":"high\n/model bad"}, home)

    def test_history_restore_resumes_matching_config_and_forks_changed_model(self):
        session_id = "01a1ec86-bf14-70f2-8144-874b179beb72"
        for client in ("codex", "claude"):
            with self.subTest(client=client), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                workspace = root / "projects/example"
                workspace.mkdir(parents=True)
                source_home = root / ".local/share/agent-workbench" / client / "source-scope"
                source_home.mkdir(parents=True)
                (source_home / "workbench-profile.json").write_text(json.dumps({
                    "profile_id": "profile-one", "gateway": "https://gateway.test", "model": "model-a",
                    "key_fingerprint": B.hashlib.sha256(b"test-private-key").hexdigest(),
                }))
                if client == "codex":
                    history_file = source_home / "sessions/2026/11/21" / f"rollout-test-{session_id}.jsonl"
                    history_file.parent.mkdir(parents=True)
                    rows = [
                        {"type": "session_meta", "payload": {"id": session_id, "cwd": str(workspace)}},
                        {"type": "turn_context", "payload": {"model": "model-a"}},
                        {"type": "response_item", "payload": {"role": "user", "content": "continue this"}},
                    ]
                else:
                    history_file = source_home / "projects/project" / f"{session_id}.jsonl"
                    history_file.parent.mkdir(parents=True)
                    rows = [
                        {"type": "user", "sessionId": session_id, "cwd": str(workspace),
                         "message": {"content": "continue this"}},
                        {"type": "assistant", "sessionId": session_id,
                         "message": {"model": "model-a"}},
                    ]
                history_file.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
                history, codex_roots, claude_roots = B.history_context(root)
                (source,) = history.scan_history(codex_roots, claude_roots)
                base = dict(client=client, mode="resume", profile_id="profile-one", model="model-a",
                            key="test-private-key", gateway="https://gateway.test", workspace=str(workspace),
                            history_ref=source["history_ref"], history_id=session_id)
                with patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
                    args, env, _ = B.launch_spec(base, root)
                    self.assertEqual(Path(env["CODEX_HOME"] if client == "codex" else env["CLAUDE_CONFIG_DIR"]), source_home)
                    self.assertIn(("codex resume " if client == "codex" else "--resume ") + session_id, args[-1])
                    self.assertNotIn("fork " + session_id, args[-1])
                    self.assertNotIn("--fork-session", args[-1])
                    B.launch_spec(base, root)
                    self.assertEqual(list(source_home.parent.glob("branch-*")), [])
                    _, original_env, _ = B.launch_spec({**base, "history_action": "original"}, root)
                    home_var = "CODEX_HOME" if client == "codex" else "CLAUDE_CONFIG_DIR"
                    self.assertEqual(Path(original_env[home_var]), source_home)
                    with self.assertRaises(B.HistoryUnavailable):
                        B.launch_spec({**base, "key": "replacement-key", "history_action": "original"}, root)
                    self.assertEqual(list(source_home.parent.glob("branch-*")), [])
                    _, branch_env, _ = B.launch_spec({**base, "history_action": "fork"}, root)
                    self.assertNotEqual(Path(branch_env[home_var]), source_home)

                    changed_args, changed_env, _ = B.launch_spec({**base, "model": "model-b"}, root)
                changed_home = Path(changed_env["CODEX_HOME"] if client == "codex" else changed_env["CLAUDE_CONFIG_DIR"])
                self.assertNotEqual(changed_home, source_home)
                if client == "codex":
                    self.assertIn("codex fork " + session_id, changed_args[-1])
                else:
                    self.assertIn("--resume " + session_id + " --fork-session", changed_args[-1])
                with patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
                    for change in ({"profile_id": "profile-two"}, {"key": "replacement-key"}):
                        next_args, next_env, _ = B.launch_spec({**base, **change}, root)
                        self.assertNotEqual(Path(next_env["CODEX_HOME"] if client == "codex" else next_env["CLAUDE_CONFIG_DIR"]), source_home)
                self.assertTrue(history_file.exists())

    def test_history_resume_rejects_a_different_project_directory(self):
        with tempfile.TemporaryDirectory() as home:
            source_workspace = Path(home) / "project-a"
            payload = dict(client="codex", mode="resume", profile_id="profile", model="model",
                           key="private", gateway="https://gateway.test", workspace="~/project-b",
                           history_ref="history-ref", history_id="session-id")
            fake_history = SimpleNamespace(resolve_history=lambda *args: {
                "id": "session-id", "workspace": str(source_workspace), "client": "codex",
            })
            with patch.object(B, "history_context", return_value=(fake_history, [], [])):
                with self.assertRaisesRegex(B.HistoryUnavailable, "所属的项目目录"):
                    B.launch_spec(payload, home)

    def test_old_bridge_launch_keeps_its_runner_after_new_bundle_is_installed(self):
        with tempfile.TemporaryDirectory() as home:
            root = Path(home) / ".local/share/agent-workbench/runtime"
            old = root / "releases/old"
            newer = root / "releases/new"
            for bundle in (old, newer):
                bundle.mkdir(parents=True)
                (bundle / "debian_runner.py").touch()
            payload = dict(client="codex", model="test", key="dummy", gateway="https://gateway.test")
            with patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
                args, env, _ = B.launch_spec(payload, home, bundle=old)
            self.assertIn(str(old / "debian_runner.py"), args[-1])
            self.assertNotIn(str(newer), args[-1])
            self.assertNotIn("WORKBENCH_GATEWAY_KEY", env)

    def test_vm_launch_uses_one_time_private_payload_without_key_in_process_args(self):
        with tempfile.TemporaryDirectory() as home:
            class InstalledVM:
                def __init__(self, root): pass
                def status(self): return {"installed": True}

            payload = dict(client="codex", mode="new", profile_id="vm-profile", model="test-model",
                           key="private-vm-key", gateway="https://gateway.test",
                           workspace="~/projects/vm-project", environment="vm", permission_mode="dangerous")
            with patch.dict(B.sys.modules, {"linux_vm": SimpleNamespace(LinuxVM=InstalledVM)}), \
                 patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
                args, env, workspace = B.launch_spec(payload, home)
            self.assertNotIn(payload["key"], repr(args))
            self.assertNotIn(payload["key"], repr(env))
            self.assertTrue(workspace.endswith("projects/vm-project"))
            launch_file = next((Path(home) / ".local/share/agent-workbench").glob("vm-launch-*.json"))
            self.assertEqual(launch_file.stat().st_mode & 0o777, 0o600)
            launch = json.loads(launch_file.read_text())
            self.assertEqual(launch["key"], payload["key"])
            self.assertEqual(launch["permission_mode"], "dangerous")
            self.assertEqual(launch["workspace"], str(Path(workspace).resolve()))
            self.assertIn("linux_vm.py", args[-1])
            self.assertIn("; unset", args[-1])

    def test_custom_api_prefix_is_used_by_both_clients(self):
        with tempfile.TemporaryDirectory() as home, patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
            for path in ("", "/proxy/v1", "/api/paas/v4", "/tenant/anthropic"):
                gateway = "https://gateway.test" + path
                payload = dict(mode="new", profile_id="manual", model="manual-model", key="dummy", gateway=gateway)
                _, codex, _ = B.launch_spec({**payload, "client": "codex"}, home)
                config = (Path(codex["CODEX_HOME"]) / "config.toml").read_text()
                self.assertIn('base_url = ' + json.dumps(gateway if path else gateway + "/v1"), config)
                _, claude, _ = B.launch_spec({**payload, "client": "claude"}, home)
                self.assertEqual(claude["ANTHROPIC_BASE_URL"], gateway[:-3] if path.endswith("/v1") else gateway)

    def test_key_is_only_in_child_environment_and_configs_are_isolated(self):
        with tempfile.TemporaryDirectory() as home:
            payload = dict(client="codex", mode="new", profile_id="one", model="model; echo wrong", key="test-private-value",
                           gateway="https://gateway.test", workspace="~/project with space")
            with patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
                args, env, workspace = B.launch_spec(payload, home)
                _, other, _ = B.launch_spec({**payload, "profile_id": "two"}, home)
            self.assertNotIn(payload["key"], json.dumps(args))
            self.assertEqual(env["WORKBENCH_GATEWAY_KEY"], payload["key"])
            self.assertNotEqual(env["CODEX_HOME"], other["CODEX_HOME"])
            config = Path(env["CODEX_HOME"]) / "config.toml"
            self.assertNotIn(payload["key"], config.read_text())
            self.assertEqual(config.stat().st_mode & 0o777, 0o600)
            self.assertIn("'model; echo wrong'", args[-1])
            self.assertTrue(workspace.endswith("project with space"))

    def test_new_continue_resume_are_distinct(self):
        with tempfile.TemporaryDirectory() as home, patch.object(B.shutil, "which", side_effect=lambda n, **kw: "/bin/" + n):
            payload = dict(client="codex", profile_id="test", model="test", key="dummy", gateway="https://a.test")
            commands = [B.launch_spec({**payload, "mode": mode}, home)[0][-1] for mode in ("new", "continue", "resume")]
            self.assertNotIn(" resume ", commands[0])
            self.assertIn("resume --last", commands[1])
            self.assertIn(" resume ", commands[2])
            self.assertNotIn("--last", commands[2])

    def test_missing_host_cli_uses_debian_without_putting_key_in_argv(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {
            "HTTPS_PROXY": "http://127.0.0.1:7890", "NO_PROXY": "build.test",
            "no_proxy": "build.test,.internal.test",
        }):
            runtime = Path(home) / ".local/share/agent-workbench/runtime"
            runtime.mkdir(parents=True)
            (runtime / "debian_runner.py").touch()
            payload = dict(client="claude", mode="new", profile_id="debian", model="model-name",
                           key="test-private-value", gateway="https://gateway.test", workspace="~/project")
            def which(name, **_):
                if name == "claude": return None
                if name == "proot-distro": return "/usr/bin/proot-distro"
                return "/bin/" + name
            with patch.object(B.shutil, "which", side_effect=which):
                args, env, workspace = B.launch_spec(payload, home)
            command = json.dumps(args)
            self.assertEqual(args[:3], ["/bin/bash", "--noprofile", "--norc"])
            self.assertIn("/usr/bin/proot-distro login debian", args[-1])
            self.assertIn("--user workbench", args[-1])
            self.assertNotIn("--shared-home", args[-1])
            self.assertNotIn(payload["key"], command)
            self.assertNotIn(payload["key"], json.dumps(env))
            secret = next(Path(home).rglob("launch-*.json"))
            self.assertEqual(secret.stat().st_mode & 0o777, 0o600)
            launch = json.loads(secret.read_text())
            self.assertEqual(launch["environment"]["ANTHROPIC_API_KEY"], payload["key"])
            self.assertEqual(launch["environment"]["HTTPS_PROXY"], "http://127.0.0.1:7890")
            self.assertEqual(launch["environment"]["NO_PROXY"], "127.0.0.1,localhost,::1,build.test,.internal.test")
            self.assertEqual(launch["environment"]["NO_PROXY"], launch["environment"]["no_proxy"])
            self.assertEqual(launch["workspace"], str(Path(home) / "project"))
            self.assertIn(str(Path(home)), args[-1])
            self.assertNotIn("ANTHROPIC_AUTH_TOKEN", launch["environment"])
            self.assertIn("--bare", launch["args"])
            self.assertIn(str(Path(home) / "project"), launch["args"])
            for name in ("ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL"):
                self.assertEqual(launch["environment"][name], payload["model"])

    def test_claude_settings_survive_restart_and_other_provider_auth_is_removed(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {"CLAUDE_CODE_OAUTH_TOKEN": "other-login", "CLAUDE_CODE_USE_VERTEX": "1"}), \
             patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
            payload = dict(client="claude", model="test", key="test-key", gateway="https://gateway.test")
            _, env, _ = B.launch_spec(payload, home)
            settings = Path(env["CLAUDE_CONFIG_DIR"]) / "settings.json"
            settings.write_text('{"theme":"dark"}\n')
            args, next_env, _ = B.launch_spec(payload, home)
            self.assertEqual(json.loads(settings.read_text()), {"theme": "dark"})
            self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", next_env)
            self.assertNotIn("CLAUDE_CODE_USE_VERTEX", next_env)
            self.assertNotIn(payload["key"], json.dumps(args))

    def test_codex_sandbox_compatibility_requires_explicit_choice_and_keeps_approvals(self):
        with tempfile.TemporaryDirectory() as home, patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
            runtime = Path(home) / ".local/share/agent-workbench/runtime"
            runtime.mkdir(parents=True)
            (runtime / "debian_runner.py").touch()
            payload = dict(client="codex", model="test", key="dummy", gateway="https://gateway.test")
            B.launch_spec(payload, home)
            first = next(Path(home).rglob("launch-*.json"))
            self.assertNotIn("danger-full-access", json.loads(first.read_text())["args"])
            first.unlink()
            B.launch_spec({**payload, "codex_compatibility": True}, home)
            command = json.loads(next(Path(home).rglob("launch-*.json")).read_text())["args"]
            self.assertIn("danger-full-access", command)
            self.assertEqual(command[command.index("--ask-for-approval") + 1], "on-request")
            self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", command)

    def test_permissions_apply_to_both_clients_without_putting_secrets_in_args(self):
        for client in ("codex", "claude"):
            for mode in ("restricted", "standard", "full"):
                with self.subTest(client=client, mode=mode), tempfile.TemporaryDirectory() as home, \
                        patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/bin/" + name):
                    args, _, _ = B.launch_spec(dict(client=client, model="test", key="private-key",
                        gateway="https://gateway.test", permission_mode=mode), home)
                    script = args[-1]
                    self.assertNotIn("private-key", script)
                    if client == "codex":
                        self.assertIn("--ask-for-approval on-request", script)
                        self.assertIn("--sandbox " + ("danger-full-access" if mode == "full" else "workspace-write"), script)
                        self.assertIn("sandbox_workspace_write.network_access=" + ("false" if mode == "restricted" else "true"), script)
                    else:
                        self.assertIn("--permission-mode " + ("bypassPermissions" if mode == "full" else "default"), script)
        with self.assertRaises(ValueError):
            B.agent_permission_args("codex", "invalid")

    def test_ssh_uses_argv_and_never_receives_gateway_credentials(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {"HOME": home, "WORKBENCH_GATEWAY_KEY": "do-not-forward"}), \
             patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
            args, env, workspace = B.launch_spec({
                "client": "ssh", "ssh": {"host": "laptop", "user": "ASUS", "port": 22},
                "key": "phone-gateway-key", "gateway": "https://gateway.test",
            }, home)
            self.assertEqual(args[0], "/usr/bin/bash")
            self.assertIn("ssh", args[-1])
            self.assertIn("StrictHostKeyChecking=ask", args[-1])
            self.assertIn("-l ASUS laptop", args[-1])
            self.assertNotIn("do-not-forward", str(env))
            self.assertNotIn("phone-gateway-key", str(env))
            self.assertEqual(workspace, home)

    def test_jump_uses_independent_trust_for_two_hosts_and_no_tcp_listener(self):
        route = "8ee70182-b726-4a45-864c-b7797bacb421"
        target = dict(host="127.0.0.1", port=22, platform="macos", user="user", jump="lab",
                      id="01a1ec86-bf14-70f2-8144-874b179beb72", route=route,
                      host_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "A" * 43)
        with tempfile.TemporaryDirectory() as home:
            args = shlex.split(B.paired_ssh_arguments("/usr/bin/ssh", Path(home), {}, target,
                                                      target["host"], "user", 22, "helper"))
            self.assertIn("StrictHostKeyChecking=yes", args)
            self.assertEqual(args[-2:], ["127.0.0.1", "helper"])
            proxy = shlex.split(next(arg for arg in args if arg.startswith("ProxyCommand=")).split("=", 1)[1])
            self.assertIn("StrictHostKeyChecking=yes", proxy)
            self.assertIn("BatchMode=yes", proxy)
            self.assertEqual(proxy[-4:], ["lab", "nc", "-U", f"/tmp/awb-{route}.sock"])
            self.assertNotIn(target["host_key"], " ".join(proxy))
            self.assertEqual(next(Path(home).rglob("known_hosts")).read_text(), "127.0.0.1 " + target["host_key"] + "\n")
            for change in [dict(jump="-o"), dict(jump="lab;id"), dict(route="../other"), dict(route=""),
                           dict(host="localhost"), dict(platform=""), dict(port=2222)]:
                with self.assertRaises(ValueError):
                    B.jump_proxy("ssh", {**target, **change})

    def test_server_launch_is_a_fixed_command_in_a_quoted_directory(self):
        with tempfile.TemporaryDirectory() as home, patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
            target = dict(host="lab", config_port=True, port=22)
            payload = dict(client="ssh", ssh=target, ssh_agent="codex", ssh_project="~/a'b $(echo hello)")
            args, _, _ = B.launch_spec(payload, home)
            self.assertEqual(args[0], "/usr/bin/ssh")
            self.assertNotIn("-p", args)
            self.assertEqual(args[-2], "lab")
            self.assertEqual(shlex.split(args[-1]), ["cd", "./a'b $(echo hello)", "&&", "exec", "codex"])
            for change in [dict(ssh_project="-"), dict(ssh_project="/a\npwd"), dict(ssh_agent="claude;id"),
                           dict(ssh={**target, "platform": "windows"})]:
                with self.assertRaises(ValueError):
                    B.launch_spec({**payload, **change}, home)

    @unittest.skipUnless(shutil.which("ssh-keygen"), "OpenSSH needed for the pairing test")
    def test_ssh_pairing_pins_host_and_remembers_only_after_key_authentication(self):
        with tempfile.TemporaryDirectory() as home:
            root = Path(home)
            host_identity = root / "host_identity"
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host_identity)], check=True)
            host_key = " ".join(host_identity.with_suffix(".pub").read_text().split()[:2])
            session_id = "01a1ec86-bf14-70f2-8144-874b179beb72"
            target = {"id": session_id, "platform": "macos", "host_key": host_key, "remember": True}
            computer = root / "computer"
            authorized = computer / ".ssh/authorized_keys"
            authorized.parent.mkdir(parents=True)
            authorized.write_text("existing line without newline")
            authorized.chmod(0o640)
            fake_ssh = root / "ssh"
            fake_ssh.write_text("""#!/bin/sh
for value do
    last=$value
    case "$value" in
        BatchMode=yes) batch=yes ;;
        PubkeyAuthentication=no) password=yes ;;
    esac
done
if [ "$batch" = yes ]; then
    grep -q AgentWorkbench-Android "$HOME/.ssh/authorized_keys" && [ "$REJECT_KEY" != yes ]
elif [ "$password" = yes ]; then
    printf 'PASSWORD'
elif [ "$last" = laptop ]; then
    printf 'INTERACTIVE'
else
    /bin/sh -c "$last"
fi
""")
            fake_ssh.chmod(0o700)
            env = {**os.environ, "HOME": str(computer)}
            script = B.paired_ssh_arguments(str(fake_ssh), root, env, target, "laptop", "user", 2222)
            pairing = root / ".local/share/agent-workbench/ssh" / session_id
            self.assertEqual((pairing / "known_hosts").read_text(), f"[laptop]:2222 {host_key}\n")
            self.assertEqual((pairing / "id_ed25519").stat().st_mode & 0o777, 0o600)
            self.assertIn("StrictHostKeyChecking=yes", shlex.split(script))
            rejected = subprocess.run(["/bin/sh", "-c", script], env={**env, "REJECT_KEY": "yes"},
                                      input="\n", capture_output=True, text=True, check=True)
            self.assertIn("PASSWORD", rejected.stdout)
            self.assertFalse((pairing / "paired").exists())
            installed = subprocess.run(["/bin/sh", "-c", script], env=env, capture_output=True, text=True, check=True)
            self.assertIn("INTERACTIVE", installed.stdout)
            self.assertTrue((pairing / "paired").exists())
            lines = authorized.read_text().splitlines()
            self.assertEqual(lines[0], "existing line without newline")
            self.assertEqual(sum(line.endswith("AgentWorkbench-Android-" + session_id) for line in lines), 1)
            self.assertEqual(authorized.stat().st_mode & 0o777, 0o640)
            repeat = B.paired_ssh_arguments(str(fake_ssh), root, env, target, "laptop", "user", 2222)
            self.assertNotIn("AuthorizedKeys", repeat)
            self.assertNotIn("BatchMode=yes", repeat)

    def test_debian_shell_uses_same_user_and_workspace_mount_as_agent(self):
        with tempfile.TemporaryDirectory() as home, patch.object(B.shutil, "which", side_effect=lambda name, **kw: "/usr/bin/" + name):
            args, env, workspace = B.launch_spec({
                "client": "debian-shell", "workspace": "~/projects/example",
            }, home)
            self.assertEqual(args[:3], ["/usr/bin/bash", "--noprofile", "--norc"])
            self.assertIn("proot-distro login debian --user workbench", args[-1])
            self.assertIn("--bind " + home + ":" + home, args[-1])
            self.assertIn("--work-dir " + home + "/projects/example", args[-1])
            self.assertEqual(workspace, home + "/projects/example")
            self.assertNotIn("WORKBENCH_GATEWAY_KEY", env)

    def test_ssh_rejects_command_injection_hosts_and_users(self):
        with tempfile.TemporaryDirectory() as home, patch.object(B.shutil, "which", return_value="/usr/bin/ssh"):
            for target in (
                {"host": "laptop; touch /tmp/pwned"},
                {"host": "laptop", "user": "user && whoami"},
                {"host": "laptop", "port": 0},
            ):
                with self.assertRaises(ValueError):
                    B.launch_spec({"client": "ssh", "ssh": target}, home)

    def test_loopback_and_auth_are_required(self):
        with self.assertRaises(ValueError): B.BridgeServer(("0.0.0.0", 0), "a" * 64)
        server = B.BridgeServer(("127.0.0.1", 0), "a" * 64)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = "http://127.0.0.1:" + str(server.server_port)
        try:
            with self.assertRaises(HTTPError) as error: urlopen(url + "/health", timeout=2)
            self.assertEqual(error.exception.code, 401)
            request = Request(url + "/health", headers={"Authorization": "Bearer " + "a" * 64})
            with urlopen(request, timeout=2) as response:
                self.assertEqual(json.load(response)["service"], "agent-workbench-termux")
        finally:
            server.shutdown(); server.server_close()

    def test_history_archive_http_round_trip_preserves_source(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(B.Path, "home", return_value=Path(temporary)):
            root = Path(temporary)
            session_id = "01a1ec86-bf14-70f2-8144-874b179beb72"
            path = root / ".local/share/agent-workbench/codex/profile/sessions" / f"rollout-test-{session_id}.jsonl"
            path.parent.mkdir(parents=True)
            path.write_text("\n".join(map(json.dumps, [
                {"type":"session_meta", "payload":{"id":session_id, "cwd":"/work/project"}},
                {"type":"response_item", "payload":{"role":"user", "content":"Archive this"}},
            ])))
            original = path.read_bytes(), path.stat().st_mtime_ns
            server = B.BridgeServer(("127.0.0.1", 0), "a" * 64)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            base = "http://127.0.0.1:" + str(server.server_port)
            def call(route, payload=None):
                request = Request(base + route, data=json.dumps(payload).encode() if payload is not None else None,
                                  headers={"Authorization":"Bearer " + "a" * 64, "Content-Type":"application/json"})
                with urlopen(request, timeout=3) as response:
                    return json.load(response)
            try:
                row = call("/history?scope=all")["sessions"][0]
                payload = {"history_ref":row["history_ref"], "history_id":session_id, "client":"codex", "archived":True}
                self.assertTrue(call("/history/archive", payload)["archived"])
                self.assertEqual(call("/history?scope=all")["sessions"], [])
                self.assertTrue(call("/history?scope=all&archive=all")["sessions"][0]["archived"])
                payload["archived"] = False
                self.assertFalse(call("/history/archive", payload)["archived"])
                self.assertEqual(call("/history?scope=all")["sessions"][0]["history_ref"], row["history_ref"])
                def project(action, **fields):
                    return call("/history/project", {"action": action, **fields})

                parent = project("create", name="Research")["project"]["id"]
                child = project("create", name="Experiment", parent_id=parent)["project"]["id"]
                project("assign", history_ref=row["history_ref"], project_id=child)
                project("archive", project_id=child, archived=True)
                project("archive", project_id=parent, archived=True)
                self.assertEqual(call("/history/projects")["projects"], [])
                projects = {p["id"]: p for p in call("/history/projects?archive=all")["projects"]}
                self.assertTrue(projects[child]["parent_archived"])
                self.assertEqual(call("/history?scope=all")["sessions"][0]["project_id"], child)
                project("archive", project_id=parent, archived=False)
                self.assertEqual([p["id"] for p in call("/history/projects")["projects"]], [parent])
                project("delete", project_id=child)
                unclassified = call("/history?scope=all")["sessions"][0]
                self.assertFalse(unclassified.get("project_id"))
                self.assertEqual(unclassified["history_ref"], row["history_ref"])
                self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original)
            finally:
                server.shutdown(); server.server_close()

    def test_closing_remote_login_removes_its_connection_and_stops_ssh(self):
        target_id, session_id = "12345678-1234-5678-1234-567812345678", "a" * 32
        server = B.BridgeServer(("127.0.0.1", 0), "a" * 64)
        connection = SimpleNamespace(id=session_id, owner=target_id, exit_code=None,
                                     stop=lambda: setattr(connection, "stopped", True), stopped=False)
        server.remotes[target_id] = connection
        server.sessions[session_id] = connection
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = "http://127.0.0.1:" + str(server.server_port)
        headers = {"Authorization": "Bearer " + "a" * 64}
        try:
            request = Request(url + "/sessions/" + session_id, method="DELETE", headers=headers)
            with urlopen(request, timeout=2) as response:
                self.assertTrue(json.load(response)["stopping"])
            self.assertTrue(connection.stopped)
            self.assertNotIn(target_id, server.remotes)
            self.assertNotIn(session_id, server.sessions)
            request = Request(url + "/remote/" + target_id, headers=headers)
            with urlopen(request, timeout=2) as response:
                status = json.load(response)
            self.assertFalse(status["connected"])
            self.assertEqual(status["login_id"], "")
        finally:
            server.shutdown(); server.server_close()

    def test_usage_endpoint_returns_tokens_without_session_text(self):
        with tempfile.TemporaryDirectory() as home:
            log = Path(home) / ".local/share/agent-workbench/claude/profile/projects/session.jsonl"
            log.parent.mkdir(parents=True)
            rows = [
                {"type": "assistant", "message": {"id": "a1", "usage": {
                    "input_tokens": 100, "output_tokens": 25,
                    "cache_read_input_tokens": 10, "cache_creation_input_tokens": 5}},
                 "secret_prompt": "must not leave the bridge"},
                {"type": "result", "total_cost_usd": 0.0125},
            ]
            log.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
            result = B.usage_snapshot(home)
            self.assertEqual(result["input_tokens"], 115)
            self.assertEqual(result["output_tokens"], 25)
            self.assertEqual(result["requests"], 1)
            self.assertIsNone(result["estimated_cost"])
            self.assertEqual(result["pricing_status"], "unavailable")
            self.assertEqual(result["sessions"][0]["timeline"][0]["date"], "")
            self.assertNotIn("secret_prompt", json.dumps(result))

    def test_real_pty_echoes_and_interrupt_returns_to_shell(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, {"HOME": home}):
            session = B.Session(dict(client="shell", workspace=home))
            try:
                os.write(session.fd, b"printf 'PTY_OK\\n'\n")
                limit = time.time() + 4
                while time.time() < limit and b"PTY_OK" not in base64.b64decode(session.snapshot(0)["data"]): time.sleep(0.05)
                self.assertIn(b"PTY_OK", base64.b64decode(session.snapshot(0)["data"]))
                os.write(session.fd, b"\x03")
                time.sleep(0.1)
                self.assertIsNone(session.exit_code)
            finally:
                session.stop()


if __name__ == "__main__": unittest.main()
