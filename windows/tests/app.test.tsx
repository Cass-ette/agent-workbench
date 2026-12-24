import { StrictMode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import App from "../src/App";
import { permissionStorageKey } from "../src/AgentPermissions";

const { invoke, onDragDropEvent, terminalPaste, terminalOptions, terminalDispose } = vi.hoisted(() => ({ invoke: vi.fn(), onDragDropEvent: vi.fn(), terminalPaste: vi.fn(), terminalOptions: [] as { theme?: { background?: string }; minimumContrastRatio?: number }[], terminalDispose: vi.fn() }));
const terminalInputs = vi.hoisted(() => new Set<(data: string) => void>());

vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true, invoke }));
vi.mock("@tauri-apps/api/event", () => ({ listen: vi.fn(async () => () => undefined) }));
vi.mock("@tauri-apps/api/webview", () => ({ getCurrentWebview: () => ({ onDragDropEvent }) }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: vi.fn() }));
vi.mock("@xterm/xterm", () => ({
  Terminal: class {
    options: { theme?: { background?: string }; minimumContrastRatio?: number };
    constructor(options: { theme?: { background?: string }; minimumContrastRatio?: number }) { this.options = options; terminalOptions.push(this.options); }
    loadAddon() {}
    open() {}
    onData(input: (data: string) => void) {
      terminalInputs.add(input);
      return { dispose: () => terminalInputs.delete(input) };
    }
    writeln() {}
    paste(text: string) { terminalPaste(text); }
    dispose() { terminalDispose(); }
  },
}));
vi.mock("@xterm/addon-fit", () => ({ FitAddon: class {} }));

const models = Array.from({ length: 430 }, (_, index) => `test-model-${String(index + 1).padStart(3, "0")}`);

beforeEach(() => {
  window.localStorage.clear();
  window.localStorage.setItem(permissionStorageKey, JSON.stringify({ codex: "standard", claude: "standard" }));
  onDragDropEvent.mockReset().mockResolvedValue(() => undefined);
  terminalPaste.mockReset();
  terminalOptions.length = 0;
  terminalDispose.mockReset();
  invoke.mockReset();
  invoke.mockImplementation(async (command: string) => {
    if (command === "load_app_state") {
      return {
        config: {
          profiles: [{ id: "fixture-profile", name: "测试配置", gateway: "http://127.0.0.1:8081" }],
          selected_profile_id: "fixture-profile",
          client: "claude",
          model: models[0],
          workspace: "C:\\test-project",
        },
        config_path: "test-settings.json",
      };
    }
    if (command === "models_for_profile") return { models };
    if (command === "list_history" || command === "list_all_history") return [];
    return undefined;
  });
});

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

async function openApp() {
  render(<StrictMode><App /></StrictMode>);
  await screen.findByText("430 个可用");
  return screen.getByRole<HTMLSelectElement>("combobox", { name: "选择模型" });
}

describe("Codex 官方账号", () => {
  it("没有网关配置也可从添加入口登录，启动时隔离模型、密钥和系统 CLI", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: { action?: string }) => {
      if (command === "load_app_state") {
        const state = await normalInvoke(command, args);
        return { ...state, config: { ...state.config, profiles: [], selected_profile_id: "", model: "" } };
      }
      if (command === "official_codex_account") return args.action === "login" ? "signedIn" : "signedOut";
      if (command === "start_terminal") return { id: "official", title: "Codex", workspace: "C:\\test-project" };
      return normalInvoke(command, args);
    });
    render(<StrictMode><App /></StrictMode>);
    await screen.findByText("尚未配置");
    fireEvent.click(screen.getByTitle("添加调用配置"));
    fireEvent.click(screen.getByRole("button", { name: /使用 Codex 官方账号/ }));
    await screen.findByText("尚未登录 ChatGPT");
    const launch = screen.getByRole<HTMLButtonElement>("button", { name: "启动" });
    expect(launch.disabled).toBe(true);
    expect(invoke.mock.calls.filter(([cmd]) => cmd === "official_codex_account")).toEqual([
      ["official_codex_account", { action: "status" }],
    ]);
    fireEvent.click(screen.getByRole("button", { name: "登录 ChatGPT" }));
    await screen.findByText("ChatGPT 已登录");
    expect(launch.disabled).toBe(false);
    fireEvent.click(launch);
    await screen.findByRole("tab");
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toEqual({
      client: "codex", profile_id: "official-codex", model: "", session_mode: "new",
      permission_mode: "standard", reasoning_effort: "default", workspace: "C:\\test-project",
    });
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "退出登录" }).disabled).toBe(true);
    expect(invoke.mock.calls.some(([cmd]) => ["start_global_terminal", "models_for_profile", "add_profile"].includes(cmd))).toBe(false);
  });

  it("登录状态异常时不回退到旧网关，可重新检查并确认退出", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    let failed = true;
    invoke.mockImplementation(async (command: string, args: { action?: string }) => {
      if (command === "official_codex_account") {
        if (failed) throw "无法确认登录状态";
        return args.action === "logout" ? "signedOut" : "signedIn";
      }
      return normalInvoke(command, args);
    });
    window.localStorage.setItem("launchScope", "official");
    render(<StrictMode><App /></StrictMode>);
    await screen.findByText("无法确认登录状态");
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "启动" }).disabled).toBe(true);
    expect(screen.queryByLabelText("选择模型")).toBeNull();
    expect(invoke.mock.calls.some(([cmd]) => cmd === "models_for_profile")).toBe(false);
    failed = false;
    fireEvent.click(screen.getByText("检查登录状态"));
    await screen.findByText("ChatGPT 已登录");
    vi.stubGlobal("confirm", vi.fn().mockReturnValueOnce(false).mockReturnValueOnce(true));
    fireEvent.click(screen.getByText("退出登录"));
    expect(invoke).not.toHaveBeenCalledWith("official_codex_account", { action: "logout" });
    fireEvent.click(screen.getByText("退出登录"));
    await screen.findByText("尚未登录 ChatGPT");
    expect(invoke.mock.calls.some(([cmd]) => ["start_global_terminal", "start_terminal"].includes(cmd))).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: "Claude Code" }));
    await screen.findByText("430 个可用");
    expect(screen.queryByRole("button", { name: "官方账号" })).toBeNull();
    expect(screen.getByRole<HTMLSelectElement>("combobox", { name: "选择模型" }).value).toBe(models[0]);
  });

  it.each(["continue", "resume", "sidebar"])("官方对话通过 %s 按原配置恢复，不切换网关或创建分支", async (mode) => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    const row = { id: "id-1", history_ref: "ref-1", client: "codex", title: "独立官方对话",
      workspace: "C:\\test-project", model: "native-model", profile_id: "official-codex",
      profile_name: "Codex 官方账号", scope: "official", updated_at: 1 };
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "official_codex_account") return "signedIn";
      if (command === "list_history" || command === "list_all_history") return [
        { ...row, id: "other", history_ref: "ref-2", scope: "workbench", title: "网关对话", profile_id: "fixture-profile" },
        { ...row, id: "old", history_ref: "ref-3", archived: true }, row,
      ];
      if (command === "list_history_projects") return [];
      if (command === "start_terminal") return { id: "resumed", title: "Codex", workspace: row.workspace };
      return normalInvoke(command, args);
    });
    await openApp();
    if (mode === "sidebar") {
      fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
      expect(await screen.findByText("网关对话")).toBeTruthy();
    } else {
      fireEvent.click(screen.getByRole("button", { name: "Codex" }));
      fireEvent.click(screen.getByRole("button", { name: "官方账号" }));
      await screen.findByText("ChatGPT 已登录");
      fireEvent.change(screen.getByLabelText("会话"), { target: { value: mode } });
    }
    if (mode !== "continue") {
      const entry = await screen.findByText("独立官方对话");
      if (mode === "resume") expect(screen.queryByText("网关对话")).toBeNull();
      fireEvent.click(entry);
    }
    await screen.findByRole("tab");
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toMatchObject({
      client: "codex", profile_id: "official-codex", model: "", session_mode: "resume",
      history_action: "original", history_ref: row.history_ref, history_id: row.id,
    });
  });
});

describe("工作会话配置", () => {
  it("工具与插件跟随启动页选中的客户端，切换工具设置不改变启动选择", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) =>
      command === "tools_get" ? { config: "{}", screen: false, items: [] } : normalInvoke(command, args));
    await openApp();
    const agy = screen.getByRole("button", { name: "Antigravity" });
    fireEvent.click(agy);
    fireEvent.click(screen.getByRole("button", { name: "工具与插件" }));
    const dialog = within(screen.getByRole("dialog", { name: "工具与插件" }));
    await dialog.findByLabelText("MCP 服务 JSON");
    expect(invoke).toHaveBeenCalledWith("tools_get", { client: "agy" });
    expect(dialog.getByRole("button", { name: "Antigravity", pressed: true })).toBeTruthy();
    fireEvent.click(dialog.getByRole("button", { name: "Codex" }));
    await dialog.findByLabelText("MCP 服务 JSON");
    fireEvent.click(dialog.getByRole("button", { name: "关闭" }));
    expect(agy.getAttribute("aria-pressed")).toBe("true");
  });

  it("运行列表只切换当前标签，按实例显示活动、控制方和终端状态", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    let next = 0;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "start_terminal") {
        return { id: "tab-" + ++next, title: "Terminal", workspace: "C:\\test-project" };
      }
      if (command === "terminal_activity") return [
        { id: "tab-2", running: true, remote_control: false, last_activity: 1700000005 },
        { id: "tab-1", running: true, remote_control: true, last_activity: 1700000000 },
        { id: "tab-3", running: false, remote_control: true, last_activity: 1700000009 },
        { id: "old-tab", running: false, remote_control: false },
      ];
      return normalInvoke(command, args);
    });
    await openApp();
    const open = screen.getByRole("button", { name: "运行列表" });
    expect(open.hasAttribute("disabled")).toBe(true);
    for (let i = 1; i <= 3; i++) {
      fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
      await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(i));
    }
    // Tab markup can appear before StrictMode finishes mounting the xterm effects.
    await waitFor(() => expect(terminalInputs.size).toBe(3));
    const inputs = [...terminalInputs];
    const disposed = terminalDispose.mock.calls.length;
    fireEvent.click(open);
    const dialog = within(screen.getByRole("dialog", { name: "运行列表" }));
    const first = await dialog.findByRole("button", { name: /test-project.*Claude Code.*#tab-1.*移动端控制/ });
    expect(first.querySelector("time")?.dateTime).toBe("2023-11-14T22:13:20.000Z");
    expect(dialog.getByRole("button", { name: /#tab-2.*本机控制/ })).toBeTruthy();
    expect(dialog.getByRole("button", { name: /#tab-3.*终端已退出/ }).textContent).not.toContain("移动端控制");
    expect(dialog.queryByText(/old-tab|待审批|处理中|本轮结束/)).toBeNull();
    fireEvent.change(dialog.getByLabelText("搜索运行列表"), { target: { value: "tab-1" } });
    expect(dialog.queryByText(/tab-2/)).toBeNull();
    fireEvent.click(first);
    expect(screen.queryByRole("dialog", { name: "运行列表" })).toBeNull();
    expect(screen.getByRole("tab", { selected: true })).toBe(screen.getAllByRole("tab")[0]);
    expect([...terminalInputs]).toEqual(inputs);
    expect(terminalDispose.mock.calls.length).toBe(disposed);
    expect(invoke.mock.calls.filter(([command]) => command === "start_terminal")).toHaveLength(3);
    expect(invoke.mock.calls.filter(([command]) => ["write_terminal", "stop_terminal", "start_global_terminal"].includes(command))).toHaveLength(0);
  });
  it("运行列表无法同步时不猜测控制方，Esc 关闭", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "start_terminal") return { id: "tab", title: "Terminal", workspace: "C:\\project" };
      if (command === "terminal_activity") throw new Error("offline");
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    await screen.findByRole("tab");
    fireEvent.click(screen.getByRole("button", { name: "运行列表" }));
    const dialog = within(screen.getByRole("dialog", { name: "运行列表" }));
    expect(await dialog.findByText(/暂时无法同步/)).toBeTruthy();
    expect(dialog.getByText("输入方未知")).toBeTruthy();
    fireEvent.keyDown(dialog.getByLabelText("搜索运行列表"), { key: "Escape" });
    expect(screen.queryByRole("dialog", { name: "运行列表" })).toBeNull();
  });
  it("切换外观会立即更新终端配色，保留会话和进程", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => command === "start_terminal"
      ? { id: "theme-session", title: "主题验证", workspace: "C:\\project" } : normalInvoke(command, args));
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    await screen.findByRole("tab");
    await waitFor(() => expect(terminalOptions.at(-1)?.minimumContrastRatio).toBe(4.5));
    const disposed = terminalDispose.mock.calls.length;
    fireEvent.change(screen.getByRole("combobox", { name: "外观" }), { target: { value: "dark" } });
    expect(document.documentElement.dataset.theme).toBe("dark");
    expect(terminalOptions.at(-1)?.theme?.background).toBe("#1e1e2e");
    expect(terminalDispose.mock.calls.length).toBe(disposed);
    expect(invoke.mock.calls.filter(([command]) => command === "start_terminal")).toHaveLength(1);
    expect(localStorage.getItem("appearance.mode")).toBe("dark");
    fireEvent.change(screen.getByRole("combobox", { name: "外观" }), { target: { value: "light" } });
    expect(terminalOptions.at(-1)?.theme?.background).toBe("#eff1f5");
  });
  it("目录声明限制档位，旧选择不传给启动命令，已打开会话保留自己的档位", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normal = invoke.getMockImplementation()!;
    const legacyKey = JSON.stringify(["claude", "fixture-profile", models[0]]);
    localStorage.setItem("reasoning.preferences", JSON.stringify({ [legacyKey]: "medium" }));
    invoke.mockImplementation(async (cmd: string, args) => {
      if (cmd === "models_for_profile") return { models, effort_levels: { [models[0]]: ["low", "high", "max"], [models[1]]: [] } };
      if (cmd === "start_terminal") return { id: "limited", title: "Claude", workspace: "C:\\test-project" };
      return normal(cmd, args);
    });
    const select = await openApp();
    fireEvent.click(screen.getByText(/更多启动设置/));
    expect(screen.getByText(/旧选择 medium/)).toBeTruthy();
    expect(screen.getByRole("slider", { name: /启动默认思考强度/ }).getAttribute("max")).toBe("3");
    fireEvent.click(screen.getByRole("button", {name: "新建会话"}));
    await screen.findByRole("tab");
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request.reasoning_effort).toBe("default");
    fireEvent.change(select, { target: { value: models[1] } });
    expect(await screen.findByText(/暂无兼容档位/)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "思考强度", exact: true }));
    const dialog = within(screen.getByRole("dialog", { name: "当前会话思考强度" }));
    expect(dialog.queryByRole("button", { name: "medium" })).toBeNull();
    fireEvent.change(dialog.getByRole("slider"), {target: {value: "2"}});
    fireEvent.click(dialog.getByText("填入当前终端"));
    expect(terminalPaste).toHaveBeenCalledExactlyOnceWith("/effort high");
  });

  it("启动强度按模型保存，当前会话命令保持客户端并且不会自动发送", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if(command === "start_terminal") return { id: "effort-session", title: "Claude", workspace: "C:\\test-project" };
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByText(/更多启动设置/));
    fireEvent.change(screen.getByRole("slider", { name: /启动默认思考强度/ }), { target: { value: "3" } });
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    await screen.findByRole("tab");
    expect(invoke.mock.calls.find(([command]) => command === "start_terminal")?.[1].request)
      .toMatchObject({ reasoning_effort: "high", model: models[0], client: "claude" });
    fireEvent.click(screen.getByRole("button", { name: "Codex", exact: true }));
    expect((screen.getByRole("slider", { name: /启动默认思考强度/ }) as HTMLInputElement).value).toBe("0");
    fireEvent.click(screen.getByRole("button", { name: "思考强度", exact: true }));
    fireEvent.change(screen.getByRole("slider", { name: /选择思考强度/ }), { target: { value: "5" } });
    fireEvent.click(screen.getByRole("button", { name: "填入当前终端" }));
    expect(terminalPaste).toHaveBeenCalledExactlyOnceWith("/effort max");
    expect(invoke.mock.calls.filter(([command]) => command === "start_terminal")).toHaveLength(1);
    expect(invoke.mock.calls.filter(([command]) => command === "write_terminal")).toHaveLength(0);
    fireEvent.click(screen.getByRole("button", { name: "Claude Code", exact: true }));
    expect((screen.getByRole("slider", { name: /启动默认思考强度/ }) as HTMLInputElement).value).toBe("3");
  });

  it("Antigravity 使用图标入口并保存所选调用协议", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return { id: "agy-session", title: "Antigravity", workspace: "C:\\test-project" };
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Antigravity" }));
    fireEvent.click(screen.getByText(/更多启动设置/));
    fireEvent.change(screen.getByLabelText("调用协议"), { target: { value: "genai" } });
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    await screen.findByRole("tab");
    expect(invoke.mock.calls.find(([command]) => command === "start_terminal")?.[1].request)
      .toMatchObject({ client: "agy", agy_protocol: "genai", model: models[0] });
    expect(screen.getByRole("tab", { selected: true }).textContent).toContain("Antigravity");
  });

  it("图形对话按标签保留草稿，发送、审批和停止均绑定原会话", async () => {
    const normal = invoke.getMockImplementation()!;
    let n = 0;
    const state = { phase: "idle", revision: "0", messages: [] as any[], activities: [] as string[],
      diff: "", thread_id: "thread", turn_id: "", last_input_id: "", approval: undefined as any };
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return { id: "chat-" + ++n, title: "Codex", workspace: "C:\\work", chat: true };
      if (command === "terminal_activity") return [];
      if (command !== "chat_action") return normal(command, args);
      const { request, sessionId } = args;
      if (request.action === "send") Object.assign(state, {
        revision: "1", phase: "approval", turn_id: "turn", last_input_id: request.input_id,
        approval: { id: "request", command: "echo hello", reason: "检查输出" },
        messages: [{ role: "user", text: request.text }], activities: ["准备检查"],
      });
      if (request.action === "decision") Object.assign(state, {
        revision: "2", phase: "working", approval: undefined, diff: "+已写入",
        messages: [...state.messages, { role: "assistant", text: "**已收到**" }],
      });
      if (request.action === "stop") Object.assign(state, { revision: "3", phase: "interrupted", turn_id: "" });
      return { session_id: sessionId, ...state };
    });
    await openApp();
    expect(screen.queryByRole("button", { name: "图形对话" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "图形对话" }));
    const input = await screen.findByRole<HTMLTextAreaElement>("textbox", { name: "对话输入框" });
    await screen.findByText(/Enter 发送/);
    expect(invoke.mock.calls.find(([c]) => c === "start_terminal")?.[1].request)
      .toMatchObject({ client: "codex", chat: true, session_mode: "new", profile_id: "fixture-profile", model: models[0] });
    fireEvent.change(input, { target: { value: "中文\n草稿" } });
    fireEvent.keyDown(input, { key: "Enter", isComposing: true });
    fireEvent.keyDown(input, { key: "Enter", shiftKey: true });
    fireEvent.click(screen.getByRole("button", { name: "新建对话" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    const second = screen.getByRole<HTMLTextAreaElement>("textbox", { name: "对话输入框" });
    expect(second.value).toBe("");
    fireEvent.change(second, { target: { value: "甲".repeat(5462) } });
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "发送消息" }).disabled).toBe(true);
    fireEvent.click(screen.getAllByRole("tab")[0]);
    expect(input.value).toBe("中文\n草稿");
    fireEvent.keyDown(input, { key: "Enter" });
    await screen.findByText("echo hello");
    expect(input.value).toBe("");
    expect(screen.getByRole<HTMLButtonElement>("button", {name:"转到终端"}).disabled).toBe(true);
    fireEvent.click(screen.getByRole("button", { name: "仅允许这一次" }));
    await screen.findByText("已收到");
    expect(screen.getByText("本轮文件改动").closest("details")?.open).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: "停止本轮" }));
    await screen.findByText("已停止");
    expect(invoke.mock.calls.filter(([command, args]) => command === "chat_action" && args.request.action !== "state")).toEqual([
      ["chat_action", { sessionId: "chat-1", request: { action: "send", input_id: expect.any(String), text: "中文\n草稿" } }],
      ["chat_action", { sessionId: "chat-1", request: { action: "decision", request_id: "request", allow: true } }],
      ["chat_action", { sessionId: "chat-1", request: { action: "stop", turn_id: "turn" } }],
    ]);
    expect(terminalOptions).toHaveLength(0);
    expect(invoke.mock.calls.some(([c]) => ["write_terminal", "resize_terminal", "codex_transcript"].includes(c))).toBe(false);
  });

  it.each([true, false])("复制本机 PowerShell 命令只引用当前标签，不关闭会话 (图形 %s)", async chat => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { ...navigator, clipboard: { writeText } });
    const normal = invoke.getMockImplementation()!;
    const command = "Start-Process -FilePath 'workbench.exe' -ArgumentList '--resume-codex a b' -NoNewWindow -Wait";
    invoke.mockImplementation(async (name: string, args: any) => {
      if (name === "start_terminal") return { id: "tab1", title:"Codex", workspace:"C:\\work", chat };
      if (name === "terminal_activity") return [];
      if (name === "chat_action") return { session_id: "tab1", phase:"idle", messages:[], thread_id:"thread", revision:"2" };
      if (name === "codex_resume_command") return command;
      return normal(name, args);
    });
    await openApp();
    expect(screen.queryByLabelText("复制接续命令")).toBeNull();
    fireEvent.click(screen.getByRole("button", {name:"Codex"}));
    fireEvent.click(screen.getByRole("button", {name:chat?"图形对话":"新建会话"}));
    fireEvent.click(await screen.findByLabelText("复制接续命令"));
    await screen.findByText(/已复制 PowerShell 接续命令/);
    expect(invoke).toHaveBeenCalledWith("codex_resume_command", {sessionId:"tab1"});
    expect(writeText).toHaveBeenCalledWith(command);
    expect(invoke.mock.calls.some(([c]) => ["stop_terminal","write_terminal","resume_chat_in_terminal"].includes(c))).toBe(false);
  });

  it("转到终端要先处理草稿并确认，按原会话和版本接续同一标签", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    vi.stubGlobal("confirm", vi.fn().mockReturnValueOnce(false).mockReturnValueOnce(true));
    const normal = invoke.getMockImplementation()!;
    const info = { id: "chat", title: "Codex", workspace: "C:\\work", chat: true };
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return info;
      if (command === "terminal_activity") return [];
      if (command === "chat_action") return { session_id: "chat", thread_id: "t", revision: "13",
        phase: "idle", messages: [{role: "user", text: "测试原对话"}], activities: [] };
      if (command === "resume_chat_in_terminal") return { ...info, id: "pty", chat: false, history_ref: "ref" };
      if (command === "codex_transcript") return { id: "t", phase: "completed", messages: [{ id:"1", role:"user", text:"测试原对话" }] };
      return normal(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "图形对话" }));
    await screen.findByText("测试原对话");
    const trigger = screen.getByRole<HTMLButtonElement>("button", {name:"转到终端"});
    const input = screen.getByLabelText("对话输入框");
    fireEvent.change(input, {target:{value:"稍后发送"}});
    expect(trigger.disabled).toBe(true);
    fireEvent.change(input, {target:{value:""}});
    fireEvent.click(trigger);
    expect(invoke.mock.calls.some(([c]) => c === "resume_chat_in_terminal")).toBe(false);
    fireEvent.click(trigger);
    await screen.findByLabelText("终端输出");
    expect(screen.getAllByRole("tab")).toHaveLength(1);
    expect(invoke).toHaveBeenCalledWith("resume_chat_in_terminal", {sessionId:"chat", threadId:"t", revision:"13"});
    expect(invoke.mock.calls.filter(([c]) => c === "start_terminal")).toHaveLength(1);
    expect(invoke.mock.calls.some(([c]) => c === "stop_terminal")).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: "对话" }));
    await screen.findByText("测试原对话");
    expect(invoke).toHaveBeenCalledWith("codex_transcript", {sessionId:"pty"});
  });

  it("在对话中展开原终端可操作审批，收起后保留草稿并阻止隐藏终端输入", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return { id: "term-1", title:"Codex", workspace:"C:\\work" };
      if (command === "terminal_activity") return [];
      if (command === "codex_transcript") return { id:"t", phase:"working", messages:[{ id:"m", role:"user", text:"已有消息" }] };
      return normal(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    fireEvent.click(await screen.findByRole("button", { name: "对话" }));
    fireEvent.change(await screen.findByLabelText("对话输入框"), {target:{value:"待发送"}});
    expect(terminalInputs.size).toBe(1);
    const input = Array.from(terminalInputs)[0];
    input("hidden");
    fireEvent.click(screen.getByRole("button", { name: "终端交互" }));
    expect(screen.getByRole("region", { name: "原终端交互" })).toBeTruthy();
    expect(screen.getByText("已有消息")).toBeTruthy();
    expect(screen.queryByLabelText("对话输入框")).toBeNull();
    expect(invoke.mock.calls.some(([c]) => c === "write_terminal")).toBe(false);
    input("\u001b[B");
    input("\r");
    fireEvent.click(screen.getByRole("button", {name:"收起终端"}));
    input("hidden");
    expect(screen.getByLabelText<HTMLTextAreaElement>("对话输入框").value).toBe("待发送");
    expect(terminalInputs.has(input)).toBe(true);
    expect(invoke.mock.calls.filter(([c]) => ["write_terminal", "chat_action", "codex_queue_message"].includes(c)))
      .toEqual([
        ["write_terminal", {sessionId:"term-1",data:[27,91,66]}],
        ["write_terminal", {sessionId:"term-1",data:[13]}],
      ]);
  });

  it("图形对话遇到不确定的发送结果保留草稿，状态刷新不重试提交", async () => {
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return { id: "single", title: "Codex", workspace: "C:\\project", chat: true };
      if (command === "chat_action") {
        if (args.request.action === "send") throw "offline";
        return { session_id: "single", messages: [], thread_id: "thread", phase: "idle", turn_id: "", revision: "0" };
      }
      return normal(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "图形对话" }));
    await screen.findByText(/Enter 发送/);
    const editor = screen.getByRole<HTMLTextAreaElement>("textbox", { name: "对话输入框" });
    fireEvent.change(editor, { target: { value: "请保留草稿" } });
    fireEvent.click(screen.getByRole("button", { name: "发送消息" }));
    await screen.findByText(/未能确认操作结果/);
    expect(editor.value).toBe("请保留草稿");
    expect(invoke.mock.calls.filter(([c, a]) => c === "chat_action" && a.request.action === "send")).toHaveLength(1);
    fireEvent.click(screen.getByTitle("关闭会话标签"));
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("stop_terminal", { sessionId: "single" }));
  });

  it("Codex 在同一标签图形对话发送到原队列，隐藏终端不接收输入", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return { id: "codex-session", title: "Codex", workspace: "C:\\test-project" };
      if (command === "codex_transcript") return {
        id: "thread", phase: "completed",
        messages: [{ id: "m1", role: "assistant", text: "## 原线程回复\n\n$x^2$" }],
      };
      if (command === "codex_queue_message") return { thread_id: args.threadId, input_id: args.inputId };
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    await screen.findByRole("tab");
    fireEvent.click(screen.getByRole("button", { name: "对话", exact: true }));
    expect(await screen.findByRole("heading", { name: "原线程回复" })).toBeTruthy();
    expect(document.querySelector(".chat-markdown .katex")).toBeTruthy();
    const editor = screen.getByRole<HTMLTextAreaElement>("textbox", { name: "对话输入框" });
    fireEvent.change(editor, { target: { value: "继续" } });
    fireEvent.keyDown(editor, { key: "Enter", isComposing: true });
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    fireEvent.keyDown(editor, { key: "Enter" });
    await screen.findByText(/已排队 · 等待/);
    fireEvent.change(editor, { target: { value: "下一条" } });
    fireEvent.click(screen.getByRole("button", { name: "终端", exact: true }));
    expect(screen.queryByText("原线程回复")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "对话", exact: true }));
    const again = await screen.findByRole<HTMLTextAreaElement>("textbox", { name: "对话输入框" });
    expect(again.value).toBe("下一条");
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "发送消息" }).disabled).toBe(true);
    expect(invoke.mock.calls.filter(([cmd]) => ["write_terminal", "codex_queue_message"].includes(cmd))).toEqual([
      ["codex_queue_message", { sessionId: "codex-session", threadId: "thread", inputId: expect.any(String), text: "继续" }],
    ]);
  });

  it("运行列表把未读回复和明确的客户端状态列为待处理", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normalInvoke = invoke.getMockImplementation()!;
    let next = 0;
    invoke.mockImplementation(async (command: string, args: any) => {
      if (command === "start_terminal") return {
        id: "codex-" + ++next, title: "Codex", workspace: "C:\\test-project",
      };
      if (command === "terminal_activity") return [
        { id: "codex-1", running: true, phase: "completed", reply_id: "reply-1" },
        { id: "codex-2", running: true, phase: "working" },
      ];
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    const create = screen.getByRole("button", { name: "新建会话" });
    fireEvent.click(create);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(1));
    fireEvent.click(create);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    await waitFor(() => expect(screen.getAllByText("新回复").length).toBeGreaterThan(0));
    fireEvent.click(screen.getByRole("button", { name: "运行列表" }));
    const list = within(screen.getByRole("dialog", { name: "运行列表" }));
    expect(list.getByText("本轮结束")).toBeTruthy();
    expect(list.getByText("处理中")).toBeTruthy();
    fireEvent.click(list.getByLabelText(/需我处理/));
    expect(list.getByRole("button", { name: /test-project.*Codex.*新回复/ })).toBeTruthy();
    expect(list.queryByText("codex-2")).toBeNull();
  });

  it("首次设置可以取消，局部启动仍需明确选择权限", async () => {
    window.localStorage.removeItem(permissionStorageKey);
    await openApp();
    expect(await screen.findByRole("dialog", { name: "Agent 权限设置" })).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "取消" }));
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    expect(await screen.findByRole("dialog", { name: "Agent 权限设置" })).toBeTruthy();
    expect(invoke.mock.calls.some(([command]) => command === "start_terminal")).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: "保存权限设置" }));
    expect(JSON.parse(window.localStorage.getItem(permissionStorageKey)!)).toEqual({ codex: "standard", claude: "standard", agy: "standard" });
  });

  it("提高两客户端权限需要确认，取消不会保存", async () => {
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "权限设置" }));
    fireEvent.change(screen.getByLabelText("Codex 权限"), { target: { value: "full" } });
    const save = screen.getByRole<HTMLButtonElement>("button", { name: "保存权限设置" });
    expect(save.disabled).toBe(true);
    fireEvent.click(screen.getByLabelText(/我确认启用上述高权限/));
    expect(save.disabled).toBe(false);
    fireEvent.change(screen.getByLabelText("Claude 权限"), { target: { value: "full" } });
    expect(save.disabled).toBe(true);
    fireEvent.click(screen.getByRole("button", { name: "取消" }));
    expect(JSON.parse(window.localStorage.getItem(permissionStorageKey)!)).toEqual({ codex: "standard", claude: "standard" });
  });

  it("危险模式会明确保存跳过审批并关闭沙箱的权限", async () => {
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "权限设置" }));
    fireEvent.click(screen.getByLabelText("跳过命令审批并关闭沙箱限制"));
    fireEvent.click(screen.getByRole("button", { name: "保存权限设置" }));
    expect(JSON.parse(window.localStorage.getItem(permissionStorageKey)!)).toEqual({ codex: "dangerous", claude: "dangerous", agy: "dangerous" });
  });
  it("切回较早的对话时已注册的拖放回调立即使用新选中的终端", async () => {
    vi.stubGlobal("__TAURI_INTERNALS__", {});
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    let nextId = 0;
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "start_terminal") {
        return { id: String(++nextId), title: "Terminal", workspace: "C:\\test-project" };
      }
      return normalInvoke(command, args);
    });
    await openApp();
    const drop = onDragDropEvent.mock.lastCall?.[0];
    expect(drop).toBeTypeOf("function");

    const addTab = screen.getByRole("button", { name: "新建会话" });
    fireEvent.click(addTab);
    await screen.findByRole("tab", { selected: true });
    fireEvent.click(addTab);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    const [first, second] = screen.getAllByRole("tab");
    expect(second.getAttribute("aria-selected")).toBe("true");
    fireEvent.click(first);
    const path = "C:\\test-project\\file name.png";
    await act(async () => drop({ payload: { type: "drop", paths: [path] } }));
    expect(invoke.mock.calls.filter(([command]) => command === "write_terminal")).toEqual([
      ["write_terminal", { sessionId: "1", data: Array.from(new TextEncoder().encode(`'${path}' `)) }],
    ]);
    expect(onDragDropEvent).toHaveBeenCalledTimes(1);
  });

  it("标签可以拖动排序，关闭当前标签后切换到剩余会话", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    let nextId = 0;
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "start_terminal") {
        nextId += 1;
        return { id: String(nextId), title: "Terminal", workspace: `C:\\test-project\\folder-${nextId}` };
      }
      return normalInvoke(command, args);
    });
    await openApp();
    const add = screen.getByRole("button", { name: "新建会话" });
    for (let count = 1; count <= 3; count += 1) {
      fireEvent.click(add);
      await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(count));
    }

    const tabs = screen.getAllByRole("tab");
    const pointer = window.PointerEvent;
    window.PointerEvent = MouseEvent as typeof PointerEvent;
    const tabContainers = tabs.map(tab => tab.parentElement!);
    tabContainers.forEach((tab, index) => vi.spyOn(tab, "getBoundingClientRect").mockReturnValue({ left: index * 180, right: (index + 1) * 180, width: 180 } as DOMRect));
    try {
      fireEvent.pointerDown(tabContainers[0], { button: 0, clientX: 20, clientY: 10 });
      fireEvent.pointerMove(tabContainers[0], { clientX: 300, clientY: 10 });
      fireEvent.pointerUp(tabContainers[0], { clientX: 300, clientY: 10 });
    } finally { window.PointerEvent = pointer; }
    await waitFor(() => {
      const order = [...document.querySelectorAll(".terminal-tab .tab-label")].map((node) => node.textContent);
      expect(order[0]).toContain("folder-2");
      expect(order[1]).toContain("folder-1");
      expect(order[2]).toContain("folder-3");
    });

    const selected = screen.getByRole("tab", { selected: true });
    fireEvent.click(selected.parentElement!.querySelector(".tab-close")!);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    expect(screen.getByRole("tab", { selected: true }).textContent).toContain("folder-1");
  });

  it("侧栏历史跨目录打开全部会话", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "list_all_history") return [];
      return normalInvoke(command, args);
    });
    await openApp();

    fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
    await screen.findByRole("heading", { name: "恢复最近对话" });
    expect(invoke).toHaveBeenCalledWith("list_all_history");
  });

  it("截图粘贴在当前标签完成，保存期间切换标签则取消插入", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    let nextId = 0;
    let finish!: (path: string) => void;
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "start_terminal") return { id: String(++nextId), title: "Terminal", workspace: "C:\\test-project" };
      if (command === "stage_clipboard_image") return new Promise<string>((resolve) => { finish = resolve; });
      return normalInvoke(command, args);
    });
    await openApp();
    const add = screen.getByRole("button", { name: "新建会话" });
    fireEvent.click(add);
    await screen.findByRole("tab", { selected: true });
    fireEvent.click(add);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    const clipboardData = { items: [{ kind: "file", type: "image/png", getAsFile: () => ({
      type: "image/png", size: 4, arrayBuffer: async () => new Uint8Array([137, 80, 78, 71]).buffer,
    }) }] };
    const activeHost = document.querySelector(".terminal-pane.visible > div:last-child")!;
    fireEvent.paste(activeHost, { clipboardData });
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("stage_clipboard_image", { data: [137, 80, 78, 71] }));
    const [first, second] = screen.getAllByRole("tab");
    fireEvent.click(first);
    fireEvent.click(second);
    await act(async () => finish("C:\\old.png"));
    expect(terminalPaste).not.toHaveBeenCalled();
    fireEvent.paste(activeHost, { clipboardData });
    await waitFor(() => expect(invoke.mock.calls.filter(([command]) => command === "stage_clipboard_image")).toHaveLength(2));
    await act(async () => finish("C:\\new.png"));
    expect(terminalPaste).toHaveBeenCalledExactlyOnceWith("'C:\\new.png' ");
  });

  it("原对话仍在运行时切回已有标签，关闭后再启动同一条历史", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const row = {
      id: "8123cb5e-1984-435a-9803-976796d3075c",
      history_ref: "original-conversation",
      title: "测试 Codex 历史",
      workspace: "C:\\test-project",
      client: "codex",
      model: "test-model",
      profile_id: "fixture-profile",
      profile_name: "测试配置",
      updated_at: 1,
    };
    let finishStop!: () => void;
    const stopping = new Promise<void>((resolve) => { finishStop = resolve; });
    let launches = 0;
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "list_all_history") return [row];
      if (command === "start_terminal") return { id: String(++launches), title: row.title, workspace: row.workspace };
      if (command === "stop_terminal") return stopping;
      return normalInvoke(command, args);
    });
    await openApp();
    const restore = async () => {
      fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
      fireEvent.click(await screen.findByRole("button", { name: /^测试 Codex 历史/ }));
    };

    await restore();
    await screen.findByRole("tab", { selected: true });
    expect(invoke.mock.calls.find(([command]) => command === "start_terminal")?.[1].request.permission_mode).toBe("standard");
    fireEvent.click(screen.getByRole("button", { name: "新建会话" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    await restore();
    expect(screen.getByRole("tab", { selected: true }).textContent).toContain("Codex");
    expect(launches).toBe(2);

    fireEvent.click(screen.getByTitle("停止并关闭此终端"));
    await restore();
    await restore();
    expect(launches).toBe(2);
    expect(screen.getByTitle("正在关闭…")).toBeTruthy();
    await act(async () => finishStop());
    await waitFor(() => {
      expect(launches).toBe(3);
      expect(screen.getAllByRole("tab")).toHaveLength(2);
    });
    expect(screen.getByRole("tab", { selected: true }).textContent).toContain("Codex");
  });

  it("恢复选择器只请求当前项目并展示最近消息预览", async () => {
    const row = {
      id: "8123cb5e-1984-435a-9803-976796d3075c",
      history_ref: "source-ref",
      client: "claude",
      title: "会话标题",
      preview: "最后一条用户消息",
      workspace: "C:\\test-project",
      model: "test-model",
      profile_id: "fixture-profile",
      profile_name: "测试配置",
      updated_at: 1,
      scope: "workbench",
    };
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "list_history") return [row];
      return normalInvoke(command, args);
    });
    await openApp();

    fireEvent.change(screen.getByLabelText("会话"), { target: { value: "resume" } });
    await screen.findByText("最后一条用户消息");
    expect(invoke).toHaveBeenCalledWith("list_history", { workspace: "C:\\test-project" });
  });

  it("归档和取消归档持久化到后端，不触发对话启动", async () => {
    const row = { id: "session", history_ref: "archive-ref", client: "claude", title: "需要收起的对话",
      workspace: "C:\\test-project", model: "test-model", profile_id: "fixture-profile", profile_name: "测试配置", updated_at: 1 };
    let archived = false;
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: { archived?: boolean }) => {
      if(command === "list_all_history") return [{ ...row, archived }];
      if(command === "set_history_archived") { archived = Boolean(args.archived); return; }
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
    fireEvent.click(await screen.findByRole("button", { name: "归档对话：需要收起的对话" }));
    await waitFor(() => expect(screen.queryByText(row.title)).toBeNull());
    expect(invoke).toHaveBeenCalledWith("set_history_archived", { historyRef: row.history_ref, historyId: row.id, client: row.client, archived: true });
    fireEvent.click(screen.getByRole("button", { name: "已归档", exact: true }));
    expect(await screen.findByText(row.title)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "关闭", exact: true }));
    fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
    await screen.findByText("暂无可恢复的本地对话。");
    fireEvent.click(screen.getByRole("button", { name: "已归档", exact: true }));
    fireEvent.click(await screen.findByRole("button", { name: "取消归档对话：需要收起的对话" }));
    await waitFor(() => expect(screen.queryByText(row.title)).toBeNull());
    fireEvent.click(screen.getByRole("button", { name: "未归档", exact: true }));
    expect(await screen.findByText(row.title)).toBeTruthy();
    expect(invoke.mock.calls.some(([command]) => command === "start_terminal")).toBe(false);
  });

  it("项目恢复最近对话会跳过归档项", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const row = { id: "active-session", history_ref: "active-ref", client: "claude", title: "未归档的会话",
      workspace: "C:\\test-project", model: "test-model", profile_id: "fixture-profile", profile_name: "测试配置", updated_at: 1 };
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if(command === "list_history") return [{ ...row, id: "archived-session", history_ref: "archived-ref", archived: true }, row];
      if(command === "start_terminal") return { id: "resumed", title: row.title, workspace: row.workspace };
      return normalInvoke(command, args);
    });
    await openApp();
    fireEvent.change(screen.getByLabelText("会话"), { target: { value: "continue" } });
    await waitFor(() => expect(invoke.mock.calls.find(([command]) => command === "start_terminal")?.[1].request)
      .toMatchObject({ history_ref: row.history_ref, history_id: row.id, history_action: "original" }));
  });

  it("未添加工作台 Key 时，仍可用同一个启动按钮运行所选的系统客户端", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "load_app_state") {
        const state = await normalInvoke(command, args);
        return {
          ...state,
          config: { ...state.config, profiles: [], selected_profile_id: "", model: "" },
        };
      }
      if (command === "start_global_terminal") throw "测试：系统客户端不可用";
      return normalInvoke(command, args);
    });
    render(<StrictMode><App /></StrictMode>);

    await screen.findByText("尚未配置");
    const launch = screen.getByRole<HTMLButtonElement>("button", { name: "启动" });
    expect(launch.disabled).toBe(true);
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "系统 CLI" }));
    expect(screen.queryByRole("combobox", { name: "选择模型" })).toBeNull();

    await waitFor(() => expect(launch.disabled).toBe(false));
    fireEvent.click(launch);
    await screen.findByText("测试：系统客户端不可用");
    expect(invoke).toHaveBeenCalledWith("start_global_terminal", {
      client: "codex",
      workspace: "C:\\test-project",
    });
    expect(invoke.mock.calls.some(([command]) => command === "start_terminal")).toBe(false);
  });

  it("已有配置但模型列表读取失败时保留原模型，并可刷新重试", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    let reachable = false;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "models_for_profile" && !reachable) throw "连接网关失败";
      return normalInvoke(command, args);
    });
    render(<StrictMode><App /></StrictMode>);

    await screen.findByText("模型列表读取失败：连接网关失败");
    expect(screen.queryByRole("option", { name: "先添加调用配置" })).toBeNull();
    expect(screen.getByRole<HTMLSelectElement>("combobox", { name: "选择模型" }).value).toBe(models[0]);
    expect(screen.getAllByText("测试配置", { selector: "strong" }).length).toBeGreaterThan(0);

    reachable = true;
    fireEvent.click(screen.getByRole("button", { name: "刷新模型列表" }));
    await screen.findByText("430 个可用");
    expect(screen.queryByText("模型列表读取失败：连接网关失败")).toBeNull();
  });

  it("网关返回空列表时提示无模型，并保留已保存的模型", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) =>
      command === "models_for_profile" ? { models: [] } : normalInvoke(command, args));
    render(<StrictMode><App /></StrictMode>);

    await screen.findByText("网关未返回可用模型");
    expect(screen.queryByRole("option", { name: "先添加调用配置" })).toBeNull();
    expect(screen.getByRole<HTMLSelectElement>("combobox", { name: "选择模型" }).value).toBe(models[0]);
  });

  it("取消读取列表后保存配置不会再次自动请求模型目录", async () => {
    await openApp();
    fireEvent.click(screen.getByTitle("添加调用配置"));
    fireEvent.change(screen.getByLabelText("配置名称"), { target: { value: "Manual gateway" } });
    fireEvent.change(screen.getByLabelText("调用 API 基础地址（可含路径）"), { target: { value: "https://gateway.test/custom/v1" } });
    fireEvent.change(screen.getByLabelText("下游调用 Key"), { target: { value: "local-key" } });
    fireEvent.click(screen.getByLabelText("保存时读取模型列表"));
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "add_profile") return { profile: { id: "manual", name: "Manual gateway", gateway: "https://gateway.test/custom/v1" }, models: [], catalog_notice: "已跳过模型列表读取" };
      return normal(command, args);
    });
    const requests = invoke.mock.calls.filter(([command]) => command === "models_for_profile").length;
    fireEvent.click(screen.getByRole("button", { name: "保存配置" }));
    await screen.findAllByText("已跳过模型列表读取");
    expect(invoke).toHaveBeenCalledWith("add_profile", { request: { name: "Manual gateway", gateway: "https://gateway.test/custom/v1", key: "local-key", read_models: false, model_catalog_url: "" } });
    expect(invoke.mock.calls.filter(([command]) => command === "models_for_profile")).toHaveLength(requests);
    fireEvent.change(screen.getByLabelText("模型 ID（可手动填写）"), { target: { value: "manual-model" } });
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "新建会话" }).disabled).toBe(false);
  });

  it("连接设置可单独保存目录地址，保留 Key、手选模型并重新打开设置", async () => {
    await openApp();
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: { request?: { gateway: string; model_catalog_url: string } }) => {
      if(command === "update_profile_connection") return { profile: { id: "fixture-profile", name: "测试配置", gateway: args.request!.gateway, model_catalog_url: args.request!.model_catalog_url }, models: ["catalog-model"], catalog_notice: "" };
      return normal(command, args);
    });
    const requests = invoke.mock.calls.filter(([command]) => command === "models_for_profile").length;
    fireEvent.click(screen.getByTitle("连接设置 测试配置"));
    expect(screen.queryByLabelText("下游调用 Key")).toBeNull();
    expect((screen.getByLabelText("模型目录与调用共用地址") as HTMLInputElement).checked).toBe(true);
    fireEvent.change(screen.getByLabelText("调用 API 基础地址（可含路径）"), { target: { value: "https://gateway.test/api/v1" } });
    fireEvent.click(screen.getByLabelText("模型目录与调用共用地址"));
    fireEvent.change(screen.getByLabelText("模型目录完整 URL"), { target: { value: "https://gateway.test/api/paas/v4/models" } });
    fireEvent.click(screen.getByRole("button", { name: "保存配置" }));
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "连接设置" })).toBeNull());
    expect(invoke).toHaveBeenCalledWith("update_profile_connection", { request: { profile_id: "fixture-profile", gateway: "https://gateway.test/api/v1", model_catalog_url: "https://gateway.test/api/paas/v4/models", read_models: true } });
    expect(screen.getByLabelText<HTMLInputElement>("模型 ID（可手动填写）").value).toBe(models[0]);
    expect(invoke.mock.calls.filter(([command]) => command === "models_for_profile")).toHaveLength(requests);
    fireEvent.click(screen.getByTitle("连接设置 测试配置"));
    expect(screen.getByLabelText<HTMLInputElement>("模型目录完整 URL").value).toBe("https://gateway.test/api/paas/v4/models");
    fireEvent.click(screen.getByLabelText("模型目录与调用共用地址"));
    fireEvent.click(screen.getByRole("button", { name: "保存配置" }));
    await waitFor(() => expect(invoke).toHaveBeenLastCalledWith("update_profile_connection", { request: { profile_id: "fixture-profile", gateway: "https://gateway.test/api/v1", model_catalog_url: "", read_models: true } }));
  });

  it("兼容网关没有模型目录时可以手填，刷新不覆盖手填 ID", async () => {
    const normalInvoke = invoke.getMockImplementation()!;
    let available = false;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "models_for_profile") return { models: available ? models : [], catalog_notice: available ? "" : "网关未提供模型列表接口；Key 尚未验证" };
      return normalInvoke(command, args);
    });
    render(<StrictMode><App /></StrictMode>);
    await screen.findByText("网关未提供模型列表接口；Key 尚未验证");
    const manual = screen.getByLabelText<HTMLInputElement>("模型 ID（可手动填写）");
    fireEvent.change(manual, { target: { value: "unlisted-model" } });
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "新建会话" }).disabled).toBe(false);
    available = true;
    fireEvent.click(screen.getByRole("button", { name: "刷新模型列表" }));
    await screen.findByText("430 个可用");
    expect(manual.value).toBe("unlisted-model");
  });

  it("刷新失败时保留上次成功读取的列表与当前选择", async () => {
    const picker = await openApp();
    fireEvent.change(picker, { target: { value: models[10] } });
    const normalInvoke = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (command: string, args: unknown) => {
      if (command === "models_for_profile") throw "临时网络故障";
      return normalInvoke(command, args);
    });
    fireEvent.click(screen.getByRole("button", { name: "刷新模型列表" }));
    await screen.findByText("模型列表读取失败：临时网络故障");
    expect(picker.value).toBe(models[10]);
    expect(screen.getByText("430 个可用")).toBeTruthy();
    expect(picker.options.length).toBe(430);
  });

  it("连续切换模型后仍显示工作区，并保存最后所选模型", async () => {
    const picker = await openApp();
    fireEvent.change(picker, { target: { value: models[1] } });
    fireEvent.change(picker, { target: { value: models[2] } });

    expect(screen.getByRole("heading", { name: "启动工作会话" })).toBeTruthy();
    expect(picker.value).toBe(models[2]);
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("save_preferences", {
      request: { client: "claude", model: models[2], workspace: "C:\\test-project" },
    }));
  });

  it("编辑项目路径后仍显示工作区，并保存新路径", async () => {
    await openApp();
    fireEvent.change(screen.getByLabelText("项目目录"), { target: { value: "C:\\another-project" } });

    expect(screen.getByRole("heading", { name: "启动工作会话" })).toBeTruthy();
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("save_preferences", {
      request: { client: "claude", model: models[0], workspace: "C:\\another-project" },
    }));
  });

  it("搜索并选择列表后部的模型后，清空或改变搜索仍保留当前模型", async () => {
    const picker = await openApp();
    const search = screen.getByPlaceholderText("搜索模型");
    fireEvent.change(search, { target: { value: models[399] } });
    fireEvent.change(picker, { target: { value: models[399] } });
    fireEvent.change(search, { target: { value: "" } });
    expect(picker.value).toBe(models[399]);

    fireEvent.change(search, { target: { value: "no-matching-model" } });
    expect(picker.value).toBe(models[399]);
    expect(screen.getByRole("heading", { name: "启动工作会话" })).toBeTruthy();
  });
});
