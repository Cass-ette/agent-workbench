# 三端更新与发布

公开版本采用 `主版本.次版本.修订号`。预发布在目标版本后附加阶段和序号，例如 `1.2.0-beta.2 < 1.2.0-beta.10 < 1.2.0-rc.1 < 1.2.0`。正式发布仍需维护者明确授权。

默认只检查正式版。勾选「接收测试版更新」后，新版客户端比较两个通道，为当前平台选取高于已安装版本的最新包。关闭选项后等待下一次更高的正式版。成功检查间隔为 24 小时，失败后为 30 分钟，用户可手动检查。固定清单不可用时回退到 GitHub Release。

用户查看说明后选择下载。下载前重新读取清单，确认包仍与所选版本相同。三端核对大小和 SHA-256；下载与检查不会自动关闭终端。

| 平台 | 安装与重启 |
| --- | --- |
| macOS | 等终端结束后点「安装并重启」。校验包身份、内置版本和代码签名，在原位置替换并保留旧包。安装目录不可写时可手动安装。 |
| Windows | 等终端结束后点「退出并安装」。校验 NSIS 包后交给安装程序继续。 |
| Android | 由系统确认覆盖安装。包名和签名必须相同，且 `versionCode` 更高。首个正式版沿用公开测试版的固定证书，关闭调试；清单兼容两个旧版查询标识，不改变证书校验。 |

覆盖安装保留用户数据目录中的配置、Key 和历史；不要为了更新卸载应用。Termux、Debian 和虚拟机继续使用 Android 运行环境向导。

## 桌面客户端安装和更新

新电脑只需下载工作台。首次使用点「安装客户端」，也可从「更新与客户端」进入。Mac 安装包自带用于工作台后端的 Python。Windows 使用系统 WebView2 和 tar.exe。按需勾选一项或多项，经确认后联网下载，安装过程无需 npm。三家客户端仍受上游许可、账号和地区可用性限制。使用时需自行登录或添加网关配置，特定项目工具可能还需 Git 等依赖。

- 打开页面或点「刷新状态」读取本机版本和工作台实际使用的路径。显示的目标版本来自随工作台发布的固定清单，可能落后于厂商最新版本。工作台升级不会自动安装或替换这些客户端。
- 已有系统安装时，工作台只展示版本和提示。Windows 的 cmd 和 PowerShell 启动脚本显示「版本未知」。系统版由原安装渠道维护。工作台不会改写系统 PATH 或删除其他副本。
- 本机缺少客户端时，工作台从 OpenAI、Anthropic 官方 npm 包或 Google 官方存储下载。核对 SHA-512、解压、检查程序能否启动和版本号，再切换工作台使用的路径。单项失败不影响其余项。Mac 保存在 `~/.config/agent-workbench/clients`，Windows 保存在 `%LOCALAPPDATA%\com.cassette.agentworkbench\clients`。
- 工作台管理的版本低于清单目标时，可勾选更新。工作台保留旧程序，新启动的工作台会话使用新版本。系统 CLI 模式继续使用系统配置和原有命令。厂商自带更新机制仍可能独立运行。
- 维护者更新 `scripts/pin-desktop-clients.py` 中的 Codex 和 Claude Code 版本，运行脚本从官方元数据刷新 `shared/desktop-clients.json`，同时读取 Google 当前发布的 AGY。核对各架构的来源、哈希和包布局，验证新会话、恢复和审批后随工作台发版。

## 自动测试版

推送到 `main` 或手动运行 **Tri-platform build** 会构建、测试三端。发布配置中的 BETA_TARGET 和 BETA_FIRST_RUN 确定目标版本和测试序号。开启下一轮测试时同时更新这两项。安装包另保留旧更新器可识别的数字字段。全部成功后先建草稿，上传三端安装包、`SHA256SUMS.txt`、`update.json`，最后公开 Release。Release 完整公开后才推进对应的 `update-feed/stable.json` 或 `preview.json`；稳定版另外推进兼容用的 `update.json`。发布脚本按通道保留另一通道文件，并拒绝低于当前通道现有版本或 Android build 的旧构建，避免并行工作流使更新清单倒退。

更新说明默认取 `docs/preview-notes.zh-CN.md`，可手动输入本批说明。版本从真实产物读取，清单由 `scripts/build-update-manifest.py` 生成，包含渠道、架构、版本、地址、大小、哈希；Android 额外记录版本代码和签名类型。

Android 测试包的签名必须固定。Actions secret `WORKBENCH_ANDROID_PREVIEW_KEYSTORE_BASE64` 存放既有开发签名密钥，CI 恢复后通过显式签名路径构建 debug APK，再比较 APK 证书与恢复的密钥证书，避免 runner 默认调试签名导致不能覆盖。密钥不可进入仓库、日志或发布附件。已有其他签名的安装只能使用同签名来源的包。

Windows 单独工作流也只发布可手动下载的测试版；三端应用内更新继续使用完整发布清单。

## 显式正式发布

只有获得维护者明确授权后，才手动运行 **Tri-platform build**，将 `channel` 设为 `stable` 并填写 `stable_version`（如 `1.0.0`）。必须从 `main` 分支运行，三端使用完全相同的版本号；Mac 构建号和 Android `versionCode` 仍按工作流序号递增。普通推送与未指定模式的运行继续发布测试版。

正式版会额外执行 Android release 单元测试、构建 release APK，并验证证书与现有固定证书相同、应用未开启调试。清单同时为旧 `development` 查询入口和新 `release` 查询入口提供同一个 APK；这只是旧客户端的迁移别名，不允许其他证书覆盖安装。

全部测试和构建通过后，使用 `workbench-v版本号` 标签创建草稿，上传三端安装包、哈希和清单，再公开为正式版并设为 Latest，最后更新固定清单。发布说明取 `docs/stable-notes.zh-CN.md`，也可在手动运行时指定。正式版不表示已经有 Apple 公证或 Windows 商业代码签名，具体限制必须在发布说明中写明。

## 平台定向测试

手动构建时，`preview_platform` 可选 all、desktop（Mac 与 Windows）或 macos。推送触发的构建也可在提交正文独立一行写 `Preview-Platform: desktop` 或 `Preview-Platform: macos`。未选中的平台沿用已公开测试包的版本、URL 和 SHA-256。发布作业重新校验这些附件，完整清单仍可供旧客户端读取。正式版始终构建全部平台。

清单的 `release_version` 是用户在新版工作台里看到的产品版本。`version` 是兼容旧更新器的安装包数字字段，Android 另有单调递增的 `versionCode`。旧包缺少产品版本时，客户端读取原版本与发布通道。旧版更新器在首次升级时可能只显示安装包数字版本，发布说明和新版应用内显示完整版本。
