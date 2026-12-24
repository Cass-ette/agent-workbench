"""Explicit effort overrides; changing effort never changes a model or session identity."""
import json
import re

LEVELS = ("low", "medium", "high", "xhigh", "max")


def catalog_levels(row):
    """None means unknown. An explicit list can have no CLI-compatible values."""
    effort = row.get("effort")
    for values in (effort.get("supported_levels") if isinstance(effort, dict) else None,
                   row.get("supported_reasoning_efforts"), row.get("supportedReasoningEfforts"),
                   row.get("reasoning_efforts")):
        if isinstance(values, list):
            names = [v.get("effort", v.get("reasoningEffort")) if isinstance(v, dict) else v for v in values]
            return [level for level in LEVELS if level in names]
    return None


def normalize(value):
    if value in (None, "", "default"):
        return ""
    if not isinstance(value, str) or value not in LEVELS:
        raise ValueError("思考强度无效；请选择客户端默认或明确的档位。")
    return value


def arguments(client, value):
    effort = normalize(value)
    if client not in ("codex", "claude"):
        raise ValueError("此终端不是 Codex 或 Claude。")
    if not effort:
        return []
    return ["-c", "model_reasoning_effort=" + json.dumps(effort)] if client == "codex" else ["--effort", effort]


def config_line(value, existing=""):
    effort = normalize(value)
    if not effort:
        match = re.search(r'(?m)^model_reasoning_effort\s*=\s*("[^"\n]*")\s*$', existing)
        if match:
            try:
                saved = json.loads(match[1])
                effort = saved if saved and len(saved) <= 80 and not any(ord(char) < 32 for char in saved) else ""
            except (ValueError, TypeError):
                effort = ""
    return "model_reasoning_effort = " + json.dumps(effort) + "\n" if effort else ""
