## 工作台 2.0 测试版（Pre-release）· 极速换 API 注入上下文、终端↔图形秒切与通用 Git 审阅

- 本测试版（Pre-release）可下载安装，供三端实测验证；未授权前不作为正式版发布。
- **一键换 API 继续（上下文注入 / 分支）**：macOS 与 Windows 支持在运行中会话单行头或历史列表一键选择另一套 API 配置 / 模型，确认目标网关与模型后分支继续，原对话完整保留，且不改变侧栏当前默认配置。
- **终端 ↔ 图形对话秒切**：单行任务头提供「终端 | 对话」分段切换与快捷键（macOS `⌘⇧M` / Windows `Ctrl+Shift+M`），所有会话支持折叠/展开新任务配置栏；后台进入「待审批 / 失败 / 新回复」时发送系统原生通知。
- **通用右侧 Git Diff 抽屉与 Worktree 隔离**：任务头显示分支与未提交改动计数（`⌘⇧D` / `Ctrl+Shift+D`），跨 Claude / Codex / Antigravity 审阅 Diff、单文件撤销确认、创建与安全移除并行 Worktree。
- **全局命令面板与图形对话增强**：支持 `⌘K` / `Ctrl+K` 全局命令面板；图形对话支持结构化本轮操作时间线与 `@文件` 路径补全。
- **AI 自动会话标题优先与修复**：修复 macOS / Android 侧栏把 `# AGENTS.md instructions for ...` 截成 `for /Users/...` 作为标题的问题；三端优先读取 Codex（`session_index.jsonl` / `state_*.sqlite`）与 Claude（`custom-title` / `ai-title` / `summary`）原生 AI 概括标题，并同步到运行中与待恢复标签；用户手动重命名始终最高优先。
- **项目导航、多标签恢复、SSH 路径与 Android 体验**：常驻项目树、置顶与需处理筛选、安全标签恢复、无公网域名双路径 SSH 与手机审批验证、Android 窄屏/平板键盘避让与首屏精简。

升级保留配置、Key、历史和运行环境。建议等任务结束后覆盖升级。Mac 未经 Apple 公证，Windows 未做商业代码签名。
