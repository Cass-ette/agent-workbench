#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="$PROJECT_DIR/build/Agent Workbench.app"
ARM64_BINARY="$PROJECT_DIR/.build/release/AgentWorkbench"
X86_SCRATCH="/tmp/cchp-manager-x86-build"
MACOS_DESIGNATED_REQUIREMENT='designated => identifier "com.cassette.agentworkbench"'

cd "$PROJECT_DIR"
swift build -c release
swift build --triple x86_64-apple-macosx14.0 -c release --scratch-path "$X86_SCRATCH"
ARM64_BIN_PATH="$(swift build -c release --show-bin-path)"
X86_64_BIN_PATH="$(swift build --triple x86_64-apple-macosx14.0 -c release --scratch-path "$X86_SCRATCH" --show-bin-path)"
ARM64_BINARY="$ARM64_BIN_PATH/AgentWorkbench"
X86_64_BINARY="$X86_64_BIN_PATH/AgentWorkbench"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources/backend"
lipo -create "$ARM64_BINARY" "$X86_64_BINARY" -output "$APP_PATH/Contents/MacOS/AgentWorkbench"
cp Resources/Info.plist "$APP_PATH/Contents/Info.plist"
python3 scripts/bundle-mac-python.py "$APP_PATH/Contents/Resources/Python"
cp scripts/run-python "$APP_PATH/Contents/Resources/Python/"
cp backend/desktop_clients.py shared/desktop-clients.json "$APP_PATH/Contents/Resources/backend/"
cp backend/agy_client.py backend/agy_history.py backend/workbench_backend.py backend/session_history.py backend/agent_reasoning.py "$APP_PATH/Contents/Resources/backend/"
cp backend/chat_runtime.py backend/codex_live.py backend/tool_bridge.py backend/screen_mcp.py "$APP_PATH/Contents/Resources/backend/"
cp backend/usage_records.py "$APP_PATH/Contents/Resources/backend/usage_records.py"
cp backend/gateway_billing.py "$APP_PATH/Contents/Resources/backend/gateway_billing.py"
cp backend/model_pricing.py backend/pricing_service.py backend/pricing_reference.json backend/deepseek_reference.json "$APP_PATH/Contents/Resources/backend/"
mkdir -p "$APP_PATH/Contents/Resources/Harness"
cp Resources/Harness/*.pdf Resources/Harness/LICENSE "$APP_PATH/Contents/Resources/Harness"
ditto Resources/ChatMarkdown "$APP_PATH/Contents/Resources/ChatMarkdown"
cp Resources/AppIcon.icns "$APP_PATH/Contents/Resources/AppIcon.icns"
cp shared/CATPPUCCIN-LICENSE "$APP_PATH/Contents/Resources/CATPPUCCIN-LICENSE"
chmod 755 "$APP_PATH/Contents/MacOS/AgentWorkbench"
# Keep the designated requirement stable across local ad-hoc builds. macOS
# TCC permissions otherwise follow the generated cdhash and appear to vanish
# after every update even when the bundle identifier is unchanged.
codesign --force --deep --sign - -r="$MACOS_DESIGNATED_REQUIREMENT" "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"
printf 'Built: %s\n' "$APP_PATH"
