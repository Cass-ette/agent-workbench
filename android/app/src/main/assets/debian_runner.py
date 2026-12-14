"""Read a one-use private launch file inside Debian, then replace this process."""
import json
import os
from pathlib import Path
import shlex
import sys

from agy_client import GATEWAY_ENV

SENSITIVE = GATEWAY_ENV + ("WORKBENCH_GATEWAY_KEY", "CCH_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
             "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CODEX_HOME", "CLAUDE_CONFIG_DIR",
             "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
             "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_SMALL_FAST_MODEL",
             "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
             "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
             "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS", "DISABLE_AUTOUPDATER", "CLAUDE_CODE_SIMPLE")

def main():
    path = Path(sys.argv[1])
    try:
        data = json.loads(path.read_text())
    finally:
        path.unlink(missing_ok=True)
    env = {k: v for k, v in os.environ.items() if k not in SENSITIVE}
    env.update(data["environment"])
    if data["client"] == "agy":
        for name in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "GEMINI_API_KEY", "GOOGLE_API_KEY"):
            env.pop(name, None)
    env.update(TERM="xterm-256color", COLORTERM="truecolor")
    env["PATH"] = "/usr/local/bin:/usr/bin:/bin:" + env.get("PATH", "")
    os.chdir(data["workspace"])
    args = data["args"]
    tool_root = data.get("tools_root")
    if tool_root and (Path(tool_root) / "tools.json").exists():
        import tool_bridge
        client = data["client"]
        home = data["agent_home"]
        args += tool_bridge.apply_tools(tool_root, home, client)
    if data.get("chat") is True:
        if data["client"] != "codex":
            raise SystemExit("该客户端暂不支持图形对话")
        import chat_runtime
        return chat_runtime.run(args, env, data["workspace"])
    command = shlex.join(args)
    if data["client"] == "agy":
        command = "HOME=" + shlex.quote(data["agent_home"]) + " " + command
    seed = data.get("history_seed")
    cleanup = "; rm -f -- " + shlex.quote(seed) if seed else ""
    script = command + "; result=$?" + cleanup + "; printf '\\r\\n[Agent 已退出：%s；保留 Debian 终端]\\r\\n' \"$result\"; unset " + " ".join(SENSITIVE) + "; exec /bin/bash -l"
    os.execvpe("/bin/bash", ["/bin/bash", "--noprofile", "--norc", "-c", script], env)

if __name__ == "__main__":
    raise SystemExit(main())
