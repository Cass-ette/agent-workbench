## macOS · Antigravity 的 Gemini 模型选择

修复了 Gemini 兼容网关返回带 `models/` 前缀的模型名时，agy 无法识别所选模型的问题。新建和恢复对话都会传入 CLI 可识别的模型 ID。已有对话仍可通过原配置原地续接。
