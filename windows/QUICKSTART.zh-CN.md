# Windows 快速上手

首次打开会提示设置客户端权限。推荐 Codex「项目内写入，允许联网」、Claude「标准审批」和 Antigravity「原生审批」，之后可从侧栏「权限设置」更改。工作台权限设置不授予 Windows 管理员权限，系统 CLI 沿用原配置。详见[权限与工具能力](../docs/agent-permissions.zh-CN.md)。

打开侧栏「工具与插件」，选择 Claude、Codex 或 Antigravity，分别配置私有 MCP、导入技能或启用主屏幕读取。Claude 和 Antigravity 还可导入各自的本地插件。导入后默认停用，勾选所需组件、核对并保存，下次新建、恢复或创建分支时生效。「系统 CLI」保留原配置。详见[工具接入](../docs/tool-bridge.zh-CN.md)。

Agent 工作台把 Claude Code、Codex 和 Antigravity 放在同一窗口的独立终端标签页中。可以使用 API 网关、Codex 官方账号或系统 CLI，模型与可用额度取决于所选服务。

有可用的网关地址和调用 Key，就不需要在 Windows 上安装 Docker、CCHP 或本地模型。安装包约 2.5 MB；WebView2 和所选 CLI 的磁盘占用另计。

工作台主程序约 7 MB。以 Windows x64 的 npm 发行包为例，Claude Code 2.1.328 的平台包解包约 380 MB，Codex 0.170.0 约 519 MB。只装要用的一个即可；这些数值不含 Node.js、下载缓存、临时文件和会话记录，其他安装方式也可能不同。Windows 11 通常已有 WebView2；缺少时需要另留安装空间。

## 下载安装

1. 打开 [GitHub Releases](https://github.com/Cass-ette/agent-workbench/releases)，下载 `Agent-Workbench-Windows-x64-*-setup.exe`，在 Windows 10/11 x64 上运行安装。
2. 安装包需要 Microsoft WebView2；系统缺少它时，安装程序会联网安装。此版本未做商业代码签名，首次运行可能出现发布者确认，请核对下载来源及发布页提供的 SHA-256。
3. 提前安装准备使用的客户端，安装后重新打开工作台，让它读取更新后的 PATH：
   - [Claude Code 官方安装说明](https://code.claude.com/docs/en/setup)。
   - [Codex CLI 官方安装说明](https://developers.openai.com/codex/cli/)。
   - Antigravity 用户需安装 Google 的 Windows 版 CLI。将 `agy.exe`、`agy.cmd` 或 `agy.ps1` 所在目录加入 PATH，在 PowerShell 中确认能运行 `agy --version`。只使用其他客户端时无需安装。
4. 普通使用无需 Rust、Visual Studio 或源码构建。源码 ZIP 不能当作 Windows 安装包运行。

## 第一次启动任务

### 用 ChatGPT 登录 Codex

1. 安装 Codex CLI 后，选择 **Codex → 官方账号 → 登录 ChatGPT**。也可从左栏 `＋` 进入官方账号，无需填写网关或 API Key。
2. 在电脑浏览器中完成登录。关闭独立登录窗口可取消。回到工作台，看到「ChatGPT 已登录」后选择项目目录并启动。需要切换模型时在终端输入 `/model`。
3. 「恢复最近对话」和「选择历史对话」只查找本项目的官方账号对话，并沿用原会话。左栏「恢复最近对话」仍可跨目录、跨配置查找。

这台电脑上各项目共用一个工作台官方账号。Codex 将登录信息保存在工作台配置目录下的 `codex\official-codex`，与系统 CLI 和网关配置分开。登录、检查状态和退出都在电脑端进行。已配对的手机可在连接电脑后使用已登录的账号。退出前须结束官方账号会话，退出后本地历史仍保留。请勿分享此目录。

### 用 API 网关启动

1. 点击左栏 `＋` 添加调用配置，填写名称、自己的网关根地址和该网关签发的调用 Key。
2. 点击「保存配置」。勾选「保存时读取模型列表」后，工作台会查询模型目录，不会发起模型推理。
3. 选择客户端和「工作台配置」，再选模型和 Windows 本机项目文件夹。第一次使用选「新会话」。
4. 点击“启动”，在窗口内与 Agent 交互。每个终端可以选择不同的模型、客户端和项目。
5. 以后直接使用保存的调用配置；不必每次重新输入 Key。Ctrl+C 停止前台程序，关闭终端标签则结束该标签中的进程。

Claude 需要支持 Anthropic Messages 的网关，Codex 需要支持 OpenAI Responses 的网关。模型出现在列表中只代表 Key 可见，不保证它能驱动 Agent 工具。

如果平时已在 PowerShell 使用 `claude`、`codex` 或 `agy`，可以跳过添加调用配置。选好客户端和“系统”，选择项目目录，点击同一个“启动”按钮。客户端会沿用系统已有的登录和配置。

### Antigravity

选择 Antigravity 和「工作台配置」，按网关要求选择 OpenAI Chat Completions 或 Gemini GenerateContent，再选模型和目录。只有根地址会自动补上 `/v1` 或 `/v1beta`，自定义路径会保留。工作台按项目与调用配置隔离 AGY 数据。按原配置恢复时沿用原会话，主动从历史创建分支时才复制空闲对话并分配新 ID。连接新版 Windows 工作台的 Android 也可以使用电脑上的 AGY。

### 查看进行中的会话

打开「运行列表」查看项目、输入控制方和最近活动，勾选「需我处理」可定位有新回复的 Codex 标签。点击一行会切到原标签。

- 要直接发消息、查看操作和改动、审批或停止本轮，在「工作台配置」或「官方账号」中选择 Codex，再点「图形对话」新建会话。助手回复支持离线 Markdown、表格和 TeX 公式，可复制原文或代码。
- 在新建的图形对话里，至少完成一轮并处理完草稿、审批和移动端控制后，可在输入框下方选择「转到终端」。确认后，工作台会核对原会话、已保存的最近一轮和原调用配置，等图形进程退出后在同一标签用 Codex 终端恢复。若原 Key 或网关已变更，切换会取消。若终端启动失败，可从对话历史按原配置恢复。
- 已有 Codex 终端可随时切换「终端」和「对话」。在「对话」下方点「终端交互」即可展开原终端，按实际提示确认或拒绝、处理首次输入或继续已中断的轮次。收起终端后，原对话的草稿和附件仍保留。工作台核实会话后可以直接发送，Enter 发送，Shift + Enter 换行。
- 要在本机其他终端继续，请在已有消息的 Codex 标签上方点「复制接续命令」。等本轮结束、处理完草稿并关闭原标签后，在同一 Windows 用户的 PowerShell 里粘贴运行。命令通过已安装的工作台恢复已保存的历史，不包含 Key，也不会关闭原会话。原标签未退出或原配置无法核对时会停止接续。网关和官方账号默认使用「项目内写入，禁止联网」及按需审批，系统 CLI 沿用本机配置。外部终端退出后才能在工作台恢复同一条历史。
- 两种对话均可点击回形针、拖入文件或在输入框粘贴截图。发送前可查看缩略图、文件名并移除，添加后不会自动发送。PNG、JPEG、WebP 会作为图片交给 Codex，模型和网关需要支持图片。其他文件以路径引用，由 Agent 根据权限读取。每条消息最多 8 个附件，单文件和图片合计上限均为 20 MB。
- 「已排队」表示 Codex 已将消息存入原会话队列。独立终端取消息可能需要几秒。若仍未收到回执，请切回原终端核对，避免重复提交。工作台不会自动重发。
- Android 通过 SSH 接续时，选择「接续并控制」才能从对话页发送。仅查看、电脑已收回控制或会话已变化时，先刷新核对当前会话。

## 网关是自己的

工作台可以直连兼容的模型 API 或 HTTPS 网关，不依赖 CCHP，也不依赖作者的电脑。填写该服务的地址和它签发的调用 Key。使用 CCHP 时才填 CCHP 地址和它签发的下游 Key。仅提供 Chat Completions 的服务不能直接驱动 Claude Code 或 Codex；请确认它支持上述对应协议及模型列表。

`http://127.0.0.1:8081` 只是本机网关地址的示例，不是公共服务。若网关在另一台电脑，请填写可访问的 HTTPS 地址，或先建立 SSH 隧道再填 Windows 本机转发地址。停止隧道后连接也会停止。

仓库中的 `docs/cchp/setup.command` 是 macOS 部署脚本，不能直接在 Windows 双击使用。Windows 用户可以连接已有网关；自行部署网关需按网关自身的 Windows/Docker 文档操作。

## 配置与会话

- 调用 Key 保存在 Windows 凭据管理器中，普通配置文件不保存明文 Key。
- 普通配置、每把 Key 隔离的 Claude/Codex 会话位于 Windows 应用配置目录（通常为 `%APPDATA%\com.cassette.agentworkbench`）。
- 工作台不覆盖日常 `~/.claude`、`~/.codex` 配置；旧客户端会话不会自动迁入。
- 用量和金额展示有不同来源。按当前单价算出的金额是估算，实际扣款以网关账单为准；模型是否免费取决于你自己的 Key 和网关定价。

## 常见问题

| 现象 | 先检查什么 |
| --- | --- |
| `claude` 或 `codex` 无法识别 | 在新开的 PowerShell 中运行相应 `--version`；确认 CLI 已安装、PATH 生效，再重开工作台。 |
| 模型列表连接失败 | 检查网关地址、网关或 SSH 隧道是否运行；不要把别人的 `127.0.0.1` 当作远程地址。 |
| 401 / 403 | 在应用里核对当前网关的调用 Key、权限和有效期。 |
| 没有可选模型 | 先添加调用配置；已有配置时看具体错误并点刷新，不必反复重建。 |
| 选了模型但启动失败 | 检查该网关和模型是否支持所选客户端所需协议及工具。 |
| 旧对话找不到 | 工作台使用隔离会话，先确认调用配置与会话方式是否与创建时一致。 |

## 让 AI 帮忙理解或排查

可以把下面这段发给 AI：

> 请阅读公开仓库 https://github.com/Cass-ette/agent-workbench ，重点看 windows/QUICKSTART.zh-CN.md、windows/README.md、windows/src/App.tsx 和 windows/src-tauri/src/lib.rs。我在 Windows 使用已发布的安装包。请全程用简体中文，先检查 CLI 是否安装、PATH、网关可达性和所需 API 协议，再一步步指导我。不修改原有 Claude/Codex 配置，不索取或输出完整 API Key；密钥让我在应用里填写。连通性检查先用版本和模型列表，发起付费推理前告诉我。

源码入口：React 页面在 `windows/src/`；Rust 终端、凭据和隔离启动逻辑在 `windows/src-tauri/src/lib.rs`；本地 Token 读取在 `usage.rs`；公开价目与估算在 `pricing.rs`。Windows 客户端不依赖 macOS Python 后端；编译时使用仓库 `backend/` 中的参考价格 JSON 以及 `tests/fixtures/` 中的测试样本。
