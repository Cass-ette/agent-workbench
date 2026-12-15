# Claude & Codex Agent 工作台

首次启动可设置 Codex、Claude 和 Antigravity 的权限。macOS 和 Windows 的危险模式统一应用于三个客户端。关闭时可分别设置三者的常规权限。推荐 Codex「项目内写入，允许联网」、Claude「标准审批」和 Antigravity「原生审批」。

macOS 和 Windows 的「工具与插件」可为 Codex、Claude 和 Antigravity 分别配置私有 MCP、技能和主屏幕读取。Claude 和 Antigravity 还支持各自的本地插件。详见[权限与工具能力](docs/agent-permissions.zh-CN.md)和[工具接入说明](docs/tool-bridge.zh-CN.md)。

Mac / Windows 终端支持粘贴微信等截图工具复制的图片，保存为工作台私有 PNG 后交给当前对话，不自动提交。Mac 使用 ⌘V / Ctrl+V，Windows 使用 Ctrl+V；需要支持图片的模型和网关。详见[截图粘贴](docs/tool-bridge.zh-CN.md#微信等截图工具粘贴)。

Mac 模型列表读取失败时，会保留同一调用配置和网关上次的模型选择；点模型旁的刷新按钮可重试，点模型选择可查看具体错误。没有模型目录时可手动填写模型 ID；鉴权、网络等读取错误会明确显示，也可在添加时取消「保存时读取模型列表」，以未验证状态保存。已有终端继续使用启动时的配置。

Android 可通过 SSH 接续新版 Mac / Windows 工作台内的同一终端，使用电脑项目、配置和历史，或从手机传入文件/图片。电脑端在「手机连接」中启用；手机断开不结束电脑任务。工具与权限设置面板暂留在电脑端，实机验收边界见[手机接续电脑工作台](docs/remote-workbench.zh-CN.md)。

## 下载与上手

三端支持 Catppuccin 浅色、深色和跟随系统；切换不重启终端。Mac 项目标签可拖动排序或右键移动，详见[外观与项目标签](docs/appearance.zh-CN.md)。

从 [GitHub Releases](https://github.com/Cass-ette/agent-workbench/releases) 下载客户端。Windows、macOS 和 Android 的默认安装包都不带 CCHP 服务端、Docker 或本地模型。

| 平台 | 下载 | 另外需要什么 |
| --- | --- | --- |
| Windows 10/11 x64 | Windows x64 安装程序（`*-setup.exe`） | WebView2（缺少时联网补装）以及所用的 Claude Code、Codex 或 Antigravity CLI。 |
| macOS 14+（Apple Silicon / Intel） | macOS 通用 ZIP | Python 3 和所用的 CLI。 |
| Android 8+ | Android APK | Termux。用应用内的安装向导补齐 Debian 与 CLI。 |

支持应用内更新的版本可以在 macOS 左侧栏、Windows 窗口右上角或 Android 顶栏打开常驻的「检查更新」入口，发现新版时显示版本号。macOS 应用菜单也保留同一入口。查看更新说明后可以下载，等任务完成再安装。原地升级保留工作台配置、Key 和对话历史。也可以从发布页手动下载。发布流程见[三端更新与发布](docs/updates.zh-CN.md)。

**不用 CCHP 也能用。** 可以直连兼容的模型 API 或第三方网关，填写该服务的地址和它签发的调用 Key。支持自定义 API 前缀（例如 `/proxy/v1`、`/api/paas/v4`），不会重复拼接 `/v1`。裸域名仍默认使用 `/v1`；仅根路径 `/v1` 维持旧版的地址规范化，避免改变历史配置身份。模型列表可选：依次尝试 API 前缀下的 `/models`，未提供时再尝试 `/v1/models`；404/405/501 会提示手动填写 ID，401/403、网络和重定向错误仍显示。添加配置可取消读取列表，此时 Key 与模型尚未验证。启动不依赖模型目录或名单；实际鉴权、模型可用性和协议由 CLI 请求确认。Claude Code 需要 Anthropic Messages（`/v1/messages`），Codex 需要 OpenAI Responses（`/v1/responses`）。只提供 Chat Completions 的接口不能直接驱动这两个客户端。CCHP 专属的余额和账单功能需要网关提供对应接口；不影响普通模型调用。

**模型目录与调用地址可分开设置（三端）。** 默认勾选「模型目录与调用共用地址」，旧配置继续使用上述发现规则。服务商把目录和推理放在不同入口时，取消勾选并填写「模型目录完整 URL」（包含 `/models`，也支持服务商自己的目录路径）。这个地址只用于 GET 列表，使用同一把调用 Key；请填写可信服务商地址，远程需 HTTPS，重定向不会转发 Key。目录为空或不可用仍可手填模型 ID；目录列出了模型，也不表示该 Key 已有调用权限。

例如智谱的 Codex 调用地址为 `https://open.bigmodel.cn/api/v1`，独立模型目录为 `https://open.bigmodel.cn/api/paas/v4/models`。macOS 在左下网关编辑中修改，Windows 在配置旁的「连接设置」、Android 在配置卡片的「连接设置」修改；新增配置也有同样选项。重新勾选共用即可清除独立目录。修改保留配置 ID、Key、收藏与历史，后续启动使用新的调用地址，已运行的终端继续使用原配置。模型目录不会写入 CLI 推理路由，也不改变会话隔离身份；macOS 模型缓存同时区分目录来源。

**对话归档（三端）。** 历史窗口默认显示「未归档」，每条对话可「归档」或「取消归档」，切换到「已归档」后仍可搜索、按目录查找，以及按原配置恢复或从当前项目创建分支。「恢复最近对话」跳过已归档项。归档只写工作台自己的显示状态，不移动或删除原始日志，不改会话 ID、Key、模型与配置，不停止运行终端，也不影响用量统计。手机通过 SSH 浏览电脑历史时使用电脑端的归档状态；手机本地 Debian 历史单独保存。旧版电脑需要更新后才提供归档操作，完整虚拟机尚未开放的历史浏览能力不因此改变。

- [Windows 中文快速上手与排错](windows/QUICKSTART.zh-CN.md)
- [模型切换、思考强度滑条与会话内调整](docs/model-and-effort.zh-CN.md)
- [Windows 源码、开发与构建说明](windows/README.md)
- 本项目采用 [MIT 许可证](LICENSE)，第三方组件保留各自许可证。
- 每个人使用自己的配置和凭据；`127.0.0.1` 指使用者当前的电脑，不会自动连接作者的网关。
- [三端连接远程网关与迁移排错](docs/remote-gateway.zh-CN.md)：Mac、Windows、Android 均支持直接连接 HTTPS 网关。

## 运行边界与会话迁移

在 macOS 和 Windows 上，选择客户端和项目目录后，可按需要选择启动方式。

- **工作台配置**使用保存的网关、API Key 和模型。
- **官方账号**目前支持 Codex。安装 Codex CLI 后，选「Codex → 官方账号 → 登录 ChatGPT」，在电脑浏览器完成授权。回到工作台确认「ChatGPT 已登录」后启动，用 `/model` 查看账号可用的模型。各项目共用这台电脑上一个工作台专用的登录目录。登录失效时请重新登录，工作台不会自动切换到 API 计费。
- **系统 CLI**沿用普通终端里的 `claude`、`codex` 或 `agy` 和原有登录配置。

官方账号的登录信息由 Codex CLI 保存在独立的 `CODEX_HOME` 中，不要分享此目录。退出登录前需结束正在使用该账号的会话。退出后本地历史保留，换账号不会分隔原有的本地记录。官方账号下的「恢复最近对话」只找当前项目的官方 Codex 对话。左侧历史仍可跨项目、跨配置查找并按原配置恢复。

局部会话与全局会话都支持显式的双向交接设计：局部会话可以通过临时 branch、独立配置目录或 memory handoff fork 到全局入口；全局会话也可以由用户明确选择后 fork/import 到工作台自己的分支和配置目录。交接复制的是所需的会话上下文，源会话和源配置保持不变，不共享会造成 writer lock 冲突的目录。CLI 是否提供完整的历史 fork 能力仍以实际版本为准，无法 fork 时应降级为显式记忆交接，而不是直接写入另一侧的配置目录。

Android 默认没有 root，因此不定义手机系统级“全局部署”或“全局命令”。工作台只能在自己的应用范围、Termux 用户空间、Debian/虚拟机或用户明确连接的远程主机中运行。连接新版 Mac / Windows 工作台后，手机可显示电脑的「系统 CLI」入口；它使用电脑上的 CLI、配置、项目和历史，不会把手机变成全局环境。其他主机继续通过普通 SSH 操作。

局部跨模型中转当前依赖 CCHP，尚未轻量化。后续可以按类似 CCHP 的协议中转方式让局部 Claude/Codex 调用原本不适配的模型，但 Android 是否能稳定运行该中转层仍需按 ABI、后台策略、网络和资源占用逐项验证，当前不承诺 Android 支持，也不把这项能力作为安装前置条件。

## 查看运行中的会话

在 Mac 侧栏「本机会话」或 Windows 终端工具栏「运行列表」查看项目、客户端、终端状态、输入控制方与最近活动。点击一行回到原标签。

Android 通过[局域网接续电脑](docs/remote-workbench.zh-CN.md)后，在「电脑会话」里点「需我处理」查找新回复或失败的任务。点「只读查看」连接原会话。Codex 可切换图形对话和终端，Claude 和 Antigravity 直接查看原终端。要回复或审批时先「接管输入」。手机也可选择「Codex → 官方账号（电脑）」使用电脑已登录的账号，登录和退出均在电脑完成。

### 继续当前 Codex 终端对话

在 Mac 或 Windows 的 Codex 标签里点「对话」。工作台确认终端进程、项目目录和主会话后，可以在底部发送多行消息。点「终端交互」可在对话下方展开同一个终端，按真实提示用方向键、回车和 Esc 操作，允许、拒绝或回答问题。收起时会保留草稿和待发附件。切换视图保留原会话和上下文，不会调用模型。「新建图形对话」会另开一条独立会话。

- **已排队**表示 Codex 已接受消息，原终端尚未记录收到该条输入。忙时等本轮结束。Mac 新启动的工作台配置和官方账号终端优先使用同一个本地 Codex 服务，空闲时立即通知。Windows、Mac 系统 CLI 和未连接到原服务的终端使用兼容队列，可能需要约 10 秒。需要支持 `thread/queue/add` 的 CLI，已验证 0.177.4。
- **已中断**时，支持实时发送的 Mac 终端会先检查队首。没有待发消息时可直接发新消息。有待发消息时先展开核对，点「继续发送」只启动原来的第一条，保留新草稿。Windows 或连接不支持时，请切回原终端处理。若未确认发送结果，请先核对，避免重复发送。
- **Android 接续电脑**时先点「接管输入」。如果当前会话支持直接发送，底部会出现「发送」。只出现「填入终端」时，在终端核对草稿并按回车。详情见[接续电脑](docs/remote-workbench.zh-CN.md)。
- **Android 本地终端**在更新桥接后新开的 Debian 或 Termux Codex 标签里点「对话」。工作台确认当前终端唯一写入的会话记录后显示消息。用「填入终端」带回单行草稿，核对后按回车。系统限制读取进程信息时请使用原终端。完整 Linux VM 需要从「新建对话」进入图形模式。

### 在其他终端进入同一条对话

在电脑的 Codex 标签上方点「复制接续命令」，粘贴到同一台电脑、同一用户的终端。Mac 的历史列表里也可以复制。命令只引用本机启动程序和会话标识，不含密钥、消息或附件。请勿把它当作跨设备分享链接。

- **Mac 实时连接**。复制时提示保留原标签的会话，可以从系统终端、iTerm 或 VS Code 终端加入原服务。两边共用同一线程，建议一次只在一边输入和审批。退出外部终端不会结束原标签。关闭原标签会停止该服务，稍后可再次执行同一条命令恢复历史。
- **其他 Mac 会话和 Windows**。先完成本轮、处理草稿并关闭原标签，再执行命令。Windows 使用 PowerShell。占用状态或原配置无法确认时，工作台会停止接续。工作台网关和官方账号恢复时默认项目内写入、限制联网、按需审批，系统 CLI 沿用系统配置。
- **在工作台内切换**。独立图形对话完成一轮后，清空或发送草稿及附件，收回远程控制，点「转到终端」。Android 本地 Debian 点「终端」。确认后图形进程会退出，终端按原会话 ID 恢复已保存的历史，临时进程状态会结束。此后可随时切换「终端」和「对话」。手机不能把远程电脑或 Linux VM 的图形进程直接转换为本地终端。

### 在对话里发送图片和文件

在支持附件的 Codex 输入框中，点回形针或「＋」选择附件。电脑支持拖入文件、粘贴截图，发送前可检查缩略图和文件名，点移除可取消。PNG、JPEG、WebP 走图像输入，需要模型与网关支持视觉。其他文件按路径引用，能否读取取决于 Codex 所在主机和项目权限。手机接续电脑时会先把所选附件传到电脑。每条最多 8 个附件，单个附件与图片合计分别不超过 20 MiB。仅选择附件不会自动发送。

### 对话链接、Markdown 与 TeX

图形对话用暖色标题、粉红色重点和蓝色下划线区分信息。点网页链接时，由正在阅读的设备打开。比如在 Android 上查看电脑回复，网页就在手机上打开。网页里的 localhost 或 127.0.0.1 也指向手机。

点回复里的项目文件链接可只读预览 Markdown、TXT、RST 和 CSV 文档，支持当前项目内的相对路径与绝对路径。单个文件限 256 KiB，需为 UTF-8 普通文件。其他文件在桌面端可定位到所在文件夹，手机可复制路径。手机接续需电脑端也支持预览，详见[接续说明](docs/remote-workbench.zh-CN.md)。

Mac、Windows 和 Android 的 Codex 图形对话均支持标题、列表、引用、表格和代码块。行内公式用 `$…$` 或 `\(…\)`，独立公式用 `$$…$$` 或 `\[…\]`。内置 KaTeX 离线排版，无法解析的公式保留源码。回复旁的复制按钮可取回 Markdown 和 TeX 原文，代码块可单独复制。长回复可能截断，完整记录以原 CLI 为准。

### 新建图形对话（实验）

选择 **Codex** 和项目目录。Mac、Windows 选「工作台配置」或「官方账号」，Mac 点「新建图形对话」，Windows 点「图形对话」。Android 本地选择 Debian 或 Linux VM，也可以连接支持此功能的电脑，在「配置任务」里选「新会话 → 对话（实验）→ 新建对话」。本地使用自己的 API，电脑还可使用已登录的官方账号。

直接在底部发送多行消息，生成中可以停止本轮。命令和文件改动按需展开。Codex 发起的受支持审批可逐次同意或拒绝，沿用所选权限设置。手机接续已运行的图形对话时先「接管输入」，关闭手机上的远程标签不会结束电脑任务。

新图形对话通过 Codex CLI 的 `app-server` 运行，一个标签对应一条独立线程。工作台只保留近期消息的显示副本，长内容可能截断，历史由 CLI 保存。「终端」仍可用于 Claude、Antigravity、系统 CLI、恢复、分支、附件和交互式命令。

Windows 也可在客户端栏选择 Antigravity，使用系统 CLI 或工作台内独立的模型、网关与项目配置。详见 [Windows 快速上手](windows/QUICKSTART.zh-CN.md)。

## macOS

macOS 测试版支持使用本机已安装的 Antigravity CLI（实测 agy 1.5.20）。在任务配置栏点彩色 Google G，选择「工作台配置」，再选调用 Key、模型和项目目录。「选择模型」里可按配置选择 OpenAI Chat Completions 或 Gemini GenerateContent；两种网关都需支持 Bearer Key。模型也可手动填写。侧栏「恢复最近对话」跨目录查找，默认显示所选客户端，也可切到「全部客户端」。右侧会话菜单按当前客户端和目录恢复最近或选定的对话，沿用该对话的原配置。要改用其他 Key 或模型，先选择目标配置，在右侧选「从历史创建分支」，选择同目录下已空闲的原对话，确认后启动。agy 分支复制会话记录并获得独立 ID，两条对话共用项目文件。「系统 CLI」沿用终端里的 agy 配置。Android 的两种用法见下文，Windows 适配进度见 [#47](https://github.com/Cass-ette/agent-workbench/issues/47)。

**Android 本地运行**　在「运行环境」选择 Debian 或 Linux VM，勾选需要的客户端后点「安装 / 检查」。Antigravity 按需下载 Google 官方 Linux CLI，按设备架构和运行环境校验安装包。回到工作区，在同一个「客户端」菜单选 Antigravity，选择手机上的调用配置、模型、协议与项目目录。Debian 使用工作台的项目历史恢复和分支；VM 使用当前配置的最近对话或终端内选择。密钥保存在手机。

**Android 接续电脑**　在「执行位置」选择已配对的 SSH 电脑，点「连接电脑工作台」。连接支持 Antigravity 的 macOS 或 Windows 工作台后，可在同一客户端菜单选择 Antigravity。使用电脑的「工作台配置」或「系统 CLI」，也可从运行列表接回已有终端。客户端、项目、调用密钥、工具配置及会话记录均在电脑。平板只需已有的 Termux/SSH 桥接，可跳过本地 Debian、VM 和 AGY 安装。已有配对可继续使用，旧桌面版本请先更新。

macOS SwiftUI terminal-first Agent workbench for Claude Code, Codex CLI and Antigravity CLI. It keeps real coding sessions in independent embedded PTY tabs, while gateway and model settings stay in reusable task profiles. A private CCHP deployment is optional; each saved key profile can point at its own local or HTTPS gateway.

CCHP is one of many compatible gateways; a [reference Compose template](docs/cchp/README.md) lives under `docs/` for people who want to self-host it. It is not part of any client download.

## Features

- Save multiple gateway keys and their gateway URLs separately; remove custom key profiles from the sidebar when no longer needed. Removing a profile also deletes its local read-only billing token while preserving conversation history; the built-in free profile cannot be removed.
- Remember the selected profile, model, workspace, and session mode.
- After the first task starts, the setup area collapses into a compact task context bar so the running agents remain the focus; expand it only when creating the next task.
- Choose a recent or new working directory and start a new, continued, or resumed Claude session.
- Run the selected Claude or Codex process inside an interactive shell in the embedded SwiftTerm PTY. Ctrl+C stops the foreground Agent and returns to that tab's shell; closing the tab or using Stop ends the whole terminal process.
- Keep multiple independent PTY tabs running at once. Each captures its own client, key, model, workspace, session mode, and gateway.
- Share terminal font, palette, cursor, and scrollback settings across all PTY tabs through one editable `terminal.json` file in Application Support.
- Use the four-corner button in the terminal header to enter macOS full screen; the running PTY stays attached to the same agent process.
- Switch between Claude and Codex in one window. Codex gets a per-key isolated `CODEX_HOME`, provider config, and session history, so the regular `~/.codex` installation is not changed.
- **恢复最近对话（Mac / Windows）**：左侧可按最近时间或目录浏览本机的工作台和系统 CLI 历史。目录树只列出通往已有对话的目录。点击一条对话即在原项目用原配置打开。右侧同名入口只恢复当前项目、当前客户端的最新对话。原配置、Key 或项目目录无法使用时，应用会说明恢复失败。
- **从历史创建分支**：右侧列出当前项目的历史。选中来源，再选工作台配置和模型，确认后会创建独立会话，即使使用同一配置也会新建。原对话可以继续恢复。选择系统历史作为来源，可将上下文复制到工作台分支。确认界面会显示目标网关，启动后模型可能收取费用。Codex 目标需支持 Responses，Claude 目标需支持 Messages。
- **Android 历史**：Debian 可以浏览各项目的对话，也可以在当前项目恢复原对话或创建分支。Linux VM 使用虚拟机内当前配置的对话。SSH 使用远端 CLI 自己的历史。
- **手机连接（Mac / Windows）**：在桌面工作台复制连接码，在 Android「运行环境 → 添加电脑」粘贴。首次通过电脑账号登录，可由应用自动保存此手机的专用凭据。配对与换 Wi-Fi 后的自动找回仅支持两端所在的同一局域网；应用按已配对的 SSH 主机密钥验证电脑并更新地址，不提供公网中继或 Tailscale 接入。具体步骤见 [Android 连接电脑](android/README.md#连接电脑)。
- Keep all manager keys and Claude settings in the existing private local config directory.
- **用量小窗（三端）**：点击 macOS／Windows 状态栏用量摘要，或 Android 配置页的「查看用量与费用」。可组合筛选项目目录、配置档案、客户端、实际记录的模型、单个会话与 UTC 日期范围（全部、今天、近 7／30 天、自定义），查看输入／输出、缓存读写、推理 Token 和每日柱状图。项目按完整目录路径区分，默认只包含此目录；勾选「包含子目录」才合并后代目录。目录缺失显示「未关联项目」，配置身份不明确显示「未识别配置」，不按当前选中的 Key 猜测历史归属。
- **费用只取上游提供的信息**：日志明确保留上游 USD 金额时展示；只有上游明确单价时，按该次调用用量计算并标注。都没有则显示「费用未提供」，不套应用内参考单价、不把 CLI 的客户端估价当成上游实扣、不依赖管理 Token。费用缺失不是零；部分费用仅合计已知部分，零费用保留为零。标准 OpenAI／Anthropic usage 只保证各自定义的 Token 字段，不保证提供费用／单价；CLI 可能不保存服务商扩展字段，因此历史费用不能保证追溯。
- 扫描器按响应 ID 去重流式片段和会话副本；累计快照只计增量，恢复／分支继承记录不重复计费。同一会话的不同模型按各自记录分开筛选；没有记录模型时保持未知，无法归属到某次调用的累计差额不强归到末次模型或目录。缓存属于输入、推理属于输出，不重复叠加。缺时间戳记录只纳入「全部」，不强行归入某日。每台设备只读本机隔离日志，保存可重建的脱敏用量缓存，日志或配置变化后重新扫描；不输出对话正文、调用 Key 或 Key 指纹，不加入设备筛选。Android 本机统计不混入 SSH 电脑或未同步的 VM 日志。
- Read CCHP account balances, spendable credit, published group ratio, and quota rules using the selected profile's existing LLM key. Gateway metadata refreshes at most once per minute, or on manual refresh. Other compatible inference gateways can still be used when they do not expose this optional CCHP account API.
- Optionally connect a control-plane URL and a read-only management token for actual gateway billing. The panel shows today's UTC spend and the latest 20 requests in the last 24 hours, explicitly scoped to that management user's keys, not to one local session. Pending or absent prices remain unknown; exact decimal amounts and genuine zero charges are preserved. This is an advanced optional account-wide connection; it is not required to read current-Key public selling prices and is not a per-session receipt.

Adding a key sends it to the local Python backend over stdin. The backend queries only `GET /v1/models` and stores the key and profile data in `~/.config/agent-workbench/` with restrictive permissions; a pre-rename `~/.config/cchp-client/claude-test/` is moved there once on first launch. It does not send an inference request. Keys, runtime configuration, and conversation data are not part of this repository.

Launching Claude may incur local CCHP balance and upstream charges. Resuming a session requires confirmation because its history is sent to the selected key and upstream. The app does not edit the user's regular Claude or Codex configuration.

To enable billing details, click the status-bar balance, expand “账户级账单连接（高级，可选）”, choose “连接只读账户账单…”, and enter the CCHP **control-plane** URL (for the default local deployment, port 8080) and a read-only `cch_auth_live_…` management token. Port 8081 is the inference gateway. This connection makes GET requests only, stores its credential in a private mode-600 file under the local client config, and refuses HTTP redirects. A connection is bound to its original profile and gateway; changing the gateway disables that saved connection. “断开并删除本机凭据” removes the saved credential and its previous-version backup. No management token or billing record is included in the application bundle.

Claude requires an Anthropic Messages-compatible gateway. Codex requires an OpenAI Responses-compatible gateway. The manager accepts custom API base paths and optional model catalogs; a model ID can also be entered manually. Catalog availability does not prove protocol compatibility. Most gateways do not publish reliable tool-use or image capability metadata; model-list filters based on names are candidates only. Mark models you have verified as favorites for each key and client. Codex gets a `CODEX_HOME` isolated by profile, model, gateway, and workspace, and passes its key only to the child process. Its history is separate from the regular Codex desktop/TUI history.

## Build

Requirements: macOS 14+, Swift 6.2+, Python 3, and whichever CLI you intend to use (`~/.local/bin/claude` and/or `~/.local/bin/codex`). The build script produces a universal arm64/x86_64 application. The included Docker Compose template is one optional gateway deployment path.

For remote HTTPS metadata queries, the macOS app prefers Homebrew or Miniconda Python over the system Python, whose older LibreSSL may fail TLS negotiation even when a browser connects successfully. Set `WORKBENCH_PYTHON` in the app's launch environment to choose a specific Python executable. This affects only the app's metadata backend, not the configured gateway or the Agent CLI. Windows uses Rustls and Android uses the system HTTPS implementation; neither depends on macOS Python.

Run `./build-app.command`. The app bundle is written to `build/Agent Workbench.app`. Run `./package-friend.command` to create a client-only ZIP. This ad-hoc signed build is not notarized; broad distribution requires an Apple Developer ID signature and notarization.

The app includes the macOS SwiftTerm source at commit `282c3c3a932b55c129628876b70f37d993af1615` (tag `1.99.3`) under its MIT license. The local target omits SwiftTerm's unrelated cross-platform package dependencies, which otherwise make SwiftPM fetch their complete Git histories on macOS. License and provenance are in `Vendor/SwiftTerm/UPSTREAM.md`.

## Optional self-hosted gateway

Any gateway that speaks Anthropic Messages and OpenAI Responses works. To self-host CCHP, see [`docs/cchp/README.md`](docs/cchp/README.md); on a Mac with Docker Desktop running, `docs/cchp/setup.command` generates a fresh `.env`, avoids occupied host ports, starts the official CCHP containers, and opens the local control panel. The script generates a new `.env`, avoids occupied host ports, starts the official CCHP containers, and opens the local control panel. Add your own upstream provider keys in CCHP and create a downstream LLM key for the workbench. The workbench must receive a gateway-issued downstream key, never an upstream provider key. Existing compatible gateways can be configured directly without deploying CCHP.

The related project [ding113/claude-code-hub](https://github.com/ding113/claude-code-hub) is a separate MIT-licensed CC Hub implementation. It is not the CCHP Plus image used by the reference template. Its documented public endpoint is primarily OpenAI Chat Completions and it does not promise the Anthropic Messages plus OpenAI Responses translation that this manager currently relies on, so it should not be substituted without a protocol compatibility test.

## Android

Native Jetpack Compose implementation is under `android/`. It targets local Termux execution, profiles, model selection, embedded PTY tabs, touch scrolling, and local Token/费用 summaries when CLI logs provide usage data. Debian Shell shares the Agents' development environment; an optional Alpine Linux VM provides a separate Docker-capable environment when the device ABI and resources allow it; Termux Shell remains available for host maintenance. Wide tablets can show two independent terminals side by side. Full-screen applications with mouse tracking receive wheel events to scroll their own history; ordinary Shells retain local scrollback. Android Studio is not required when Android SDK/JDK 17 and Gradle are installed. Build with `cd android && ./gradlew :app:assembleDebug :app:testDebugUnitTest`. Model/account metadata and local usage are read-only; a task starts an actual CLI and can incur model usage charges. Termux and its CLI tools are user-installed; first-run Termux setup is explicit, never automatic. The Termux-to-app bridge binds only to loopback and requires a random local token. SSH to a computer remains available when local ABI, battery, memory, or background limits make local Agent execution unsuitable. Device-specific VM boot, SSH, and real gateway/model end-to-end validation remain outstanding; installing the APK does not imply those modes work on every device.

## 测试版与更新

日常构建发布到 [GitHub Releases](https://github.com/Cass-ette/agent-workbench/releases)，允许下载安装。正式版使用三段版本号（如 `1.2.0`），测试版带阶段和序号（如 `1.2.0-beta.1`）。默认接收正式版；勾选「接收测试版更新」后会同时比较两个通道。macOS、Windows、Android 优先读取固定更新清单，失败时回退 Release 清单。升级保留原用户目录中的配置、Key 和历史，安装由用户确认，不会在检查或下载时重启终端。

旧客户端若无法发现测试版，请先从发布页手动覆盖安装一次。Android 必须使用与现有安装同签名的包。详见 [三端更新与发布](docs/updates.zh-CN.md)。
