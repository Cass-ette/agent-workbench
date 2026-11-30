## macOS

修复 Antigravity 选择按钮在 macOS 上显示为空白的问题。现在 Claude 和 Codex 右边显示彩色 Google G，悬停显示 Antigravity，点击即可切换。

点彩色 Google G →「工作台配置」，选择调用 Key、模型和项目目录，即可用自己的网关启动已安装的 agy。默认使用 OpenAI Chat Completions，在「选择模型」中可改用兼容 Bearer Key 的 Gemini GenerateContent 网关。支持指定启动思考强度。

「恢复会话」列出当前配置、网关协议、模型和项目目录下的会话，按原 ID 继续。「系统 CLI」仍可打开已有的系统 agy 会话。

本次更新面向 macOS。Windows 和 Android 的 Antigravity 适配进度见 [#47](https://github.com/Cass-ette/agent-workbench/issues/47)。
