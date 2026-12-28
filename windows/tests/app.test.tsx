import { StrictMode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import App from "../src/App";
import { permissionStorageKey } from "../src/AgentPermissions";

const { invoke, onDragDropEvent, terminalPaste, terminalOptions, terminalDispose } = vi.hoisted(() => ({ invoke: vi.fn(), onDragDropEvent: vi.fn(), terminalPaste: vi.fn(), terminalOptions: [] as { theme?: { background?: string }; minimumContrastRatio?: number }[], terminalDispose: vi.fn() }));
const terminalInputs = vi.hoisted(() => new Set<(data: string) => void>());
const eventListeners = vi.hoisted(() => new Map<string, Set<(event: { payload: unknown }) => void>>());

vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true, invoke }));
vi.mock("@tauri-apps/api/event", () => ({
  listen: vi.fn(async (name: string, handler: (event: { payload: unknown }) => void) => {
    const handlers = eventListeners.get(name) ?? new Set();
    handlers.add(handler);
    eventListeners.set(name, handlers);
    return () => { handlers.delete(handler); };
  }),
}));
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
  eventListeners.clear();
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

describe("SSH 服务器", () => {
  it("只传服务器、目录和客户端，远端标签不提供本机对话操作", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    await openApp();
    invoke.mockResolvedValueOnce({ id: "ssh-test", title: "SSH · lab · codex", workspace: "lab:~/demo" });
    fireEvent.click(screen.getByRole("button", { name: "在 SSH 服务器运行" }));
    const dialog = within(screen.getByRole("dialog", { name: "在 SSH 服务器运行" }));
    fireEvent.change(dialog.getByLabelText("系统 SSH 别名"), { target: { value: "lab" } });
    fireEvent.change(dialog.getByLabelText("远端项目目录"), { target: { value: "~/demo" } });
    fireEvent.click(dialog.getByRole("button", { name: "Codex" }));
    fireEvent.click(dialog.getByRole("button", { name: "连接并启动" }));
    await screen.findByRole("tab", { name: /Codex · SSH · lab/ });
    expect(invoke).toHaveBeenCalledWith("start_ssh_terminal", { alias: "lab", project: "~/demo", client: "codex" });
    fireEvent.click(screen.getByRole("button", { name: "新建 SSH 会话" }));
    const next = within(screen.getByRole("dialog", { name: "在 SSH 服务器运行" }));
    expect(next.getByLabelText<HTMLInputElement>("系统 SSH 别名").value).toBe("lab");
    expect(next.getByLabelText<HTMLInputElement>("远端项目目录").value).toBe("~/demo");
    expect(invoke.mock.calls.filter(([cmd]) => cmd === "start_ssh_terminal")).toHaveLength(1);
    expect(invoke.mock.calls.some(([cmd]) => cmd === "start_terminal" || cmd === "start_global_terminal")).toBe(false);
    fireEvent.click(next.getByText("取消"));
    expect(screen.queryByRole("group", { name: "会话视图" })).toBeNull();
    expect(screen.queryByRole("button", { name: "复制接续命令" })).toBeNull();
  });
});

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
      const dialog = within(await screen.findByRole("dialog", { name: "本地对话历史" }));
      expect(await dialog.findByText("网关对话")).toBeTruthy();
      fireEvent.click(await dialog.findByText("独立官方对话"));
    } else {
      fireEvent.click(screen.getByRole("button", { name: "Codex" }));
      fireEvent.click(screen.getByRole("button", { name: "官方账号" }));
      await screen.findByText("ChatGPT 已登录");
      fireEvent.click(screen.getByRole("button", { name: mode === "continue" ? "继续最近" : "选择历史" }));
      if (mode === "resume") {
        const dialog = within(await screen.findByRole("dialog", { name: "本地对话历史" }));
        const entry = await dialog.findByText("独立官方对话");
        expect(dialog.queryByText("网关对话")).toBeNull();
        fireEvent.click(entry);
      }
    }
    await screen.findByRole("tab");
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toMatchObject({
      client: "codex", profile_id: "official-codex", model: "", session_mode: "resume",
      history_action: "original", history_ref: row.history_ref, history_id: row.id,
    });
  });
});

describe("工作会话配置", () => {
  it("点击未选中项目直接折叠而不切换当前目录，点击对话才切换终端，新建入口只准备目录", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: { request?: { workspace: string } }) => {
      if (cmd === "start_terminal") return { id: args.request!.workspace, title: "Terminal", workspace: args.request!.workspace };
      return normal(cmd, args);
    });
    await openApp();
    const directory = screen.getByLabelText<HTMLInputElement>("项目目录");
    const first = directory.value;
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await screen.findByRole("tab");
    fireEvent.change(directory, { target: { value: "D:/demo" } });
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));

    // Clicking an unselected folder collapses it directly without switching tab or directory
    const firstFolder = screen.getByTitle(first);
    expect(firstFolder.getAttribute("aria-expanded")).toBe("true");
    fireEvent.click(firstFolder);
    expect(firstFolder.getAttribute("aria-expanded")).toBe("false");
    expect(screen.getAllByRole("tab")[1].getAttribute("aria-selected")).toBe("true");
    expect(directory.value).toBe("D:/demo");

    // Clicking again expands it, then clicking its thread switches to tab 0
    fireEvent.click(firstFolder);
    expect(firstFolder.getAttribute("aria-expanded")).toBe("true");
    const firstGroup = firstFolder.closest(".project-group") as HTMLElement;
    fireEvent.click(within(firstGroup).getByRole("button", { name: /Claude Code/ }));
    expect(screen.getAllByRole("tab")[0].getAttribute("aria-selected")).toBe("true");
    expect(directory.value).toBe(first);

    fireEvent.click(screen.getByTitle("在 D:/demo 新建任务"));
    expect(directory.value).toBe("D:/demo");
    expect(invoke.mock.calls.filter(([cmd]) => cmd === "start_terminal")).toHaveLength(2);
  });

  it("系统 CLI 下选择已有调用配置时切回工作台", async () => {
    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "系统 CLI" }));
    fireEvent.click(screen.getByRole("button", { name: /^测试配置/ }));
    expect(screen.getByRole("button", { name: "工作台配置" }).getAttribute("aria-pressed")).toBe("true");
  });
  it("更换 Key 不保存未提交的网关或写入普通偏好", async () => {
    await openApp();
    fireEvent.click(screen.getByTitle("连接设置 测试配置"));
    fireEvent.change(screen.getByLabelText("调用 API 基础地址（可含路径）"), { target: { value: "https://changed.test" } });
    fireEvent.click(screen.getByText("更换 Key"));
    fireEvent.change(screen.getByLabelText(/^新调用 Key/), { target: { value: "fixture-replacement" } });
    fireEvent.click(screen.getByText("确认更换"));
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("replace_profile_key", {
      profileId: "fixture-profile", gateway: "http://127.0.0.1:8081", key: "fixture-replacement",
    }));
    expect(invoke.mock.calls.some(([cmd]) => cmd === "update_profile_connection")).toBe(false);
    expect(JSON.stringify(localStorage)).not.toContain("fixture-replacement");
  });

  it("上次标签仅在点击后按原目录与历史标识恢复", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const workspace = "C:/demo";
    localStorage.setItem("workspace.tabs.v1", JSON.stringify([{ workspace, client: "codex", ref: "saved" }]));
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: unknown) => {
      if (cmd === "list_all_history") return [{ id: "entry", client: "codex", history_ref: "saved", workspace, title: "demo", model: "test", profile_id: "fixture-profile" }];
      if (cmd === "start_terminal") return { id: "tab", workspace, title: "demo" };
      return normal(cmd, args);
    });
    await openApp();
    expect(invoke.mock.calls.some(([cmd]) => cmd === "start_terminal")).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: /恢复上次标签/ }));
    await screen.findByRole("tab", { selected: true });
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toMatchObject({ workspace, history_ref: "saved", history_action: "original" });
    expect(screen.queryByRole("button", { name: /恢复上次标签/ })).toBeNull();
  });

  it("同目录多标签各自保留身份与自定义名，重开后可乱序按原槽位恢复且不重复启动", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const workspace = "C:\\same-dir";
    const normal = invoke.getMockImplementation()!;
    let seq = 0;
    const historyRows = [
      { id: "claude-1", history_ref: "ref-c1", client: "claude", title: "首个提问正文不应写入书签", workspace, model: models[0], profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", updated_at: 10 },
      { id: "claude-2", history_ref: "ref-c2", client: "claude", title: "第二个 Claude 任务", workspace, model: models[0], profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", updated_at: 20 },
      { id: "codex-1", history_ref: "ref-x1", client: "codex", title: "Codex 同目录任务", workspace, model: models[0], profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", updated_at: 30 },
      { id: "sys-claude-1", history_ref: "ref-sys", client: "claude", title: "系统 CLI 任务", workspace, model: "系统配置", profile_id: "global", profile_name: "系统全局", scope: "global", updated_at: 40 },
    ];
    invoke.mockImplementation(async (cmd: string, args: { request?: { client: string; workspace: string; history_id?: string }; client?: string; workspace?: string }) => {
      if (cmd === "start_terminal") {
        const n = ++seq;
        const req = args.request!;
        const thread_id = req.history_id ?? (req.client === "claude" ? `claude-${n}` : undefined);
        return { id: `live-${n}`, title: "Terminal", workspace: req.workspace, thread_id };
      }
      if (cmd === "start_global_terminal") {
        const n = ++seq;
        return { id: `live-${n}`, title: "claude · 系统全局", workspace: args.workspace!, thread_id: "sys-claude-1" };
      }
      if (cmd === "terminal_activity") {
        return [{ id: "live-3", thread_id: "codex-1", running: true, remote_control: false }];
      }
      if (cmd === "list_all_history") return historyRows;
      return normal(cmd, args);
    });

    const firstMount = render(<StrictMode><App /></StrictMode>);
    await screen.findByText("430 个可用");
    fireEvent.change(screen.getByLabelText("项目目录"), { target: { value: workspace } });
    // 1) Claude #1, 2) Claude #2, 3) Codex #1, 4) System CLI Claude #1 in the same directory
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(1));
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(3));
    fireEvent.click(screen.getByRole("button", { name: "Claude Code" }));
    fireEvent.click(screen.getByRole("button", { name: "系统 CLI" }));
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(4));

    // Rename the first tab and verify Codex thread_id is observed via terminal_activity
    fireEvent.doubleClick(screen.getAllByRole("tab")[0]);
    const rename = screen.getByLabelText<HTMLInputElement>("标签名称");
    fireEvent.change(rename, { target: { value: "后端重构" } });
    fireEvent.keyDown(rename, { key: "Enter" });

    await waitFor(() => {
      const saved = JSON.parse(localStorage.getItem("workspace.tabs.v1") ?? "[]");
      expect(saved).toHaveLength(4);
      expect(saved.map((t: { thread?: string }) => t.thread)).toEqual(["claude-1", "claude-2", "codex-1", "sys-claude-1"]);
      expect(saved.map((t: { scope?: string }) => t.scope)).toEqual(["workbench", "workbench", "workbench", "global"]);
      expect(saved[0].customTitle).toBe("后端重构");
      expect(saved[3].selected).toBe(true);
    });
    expect(localStorage.getItem("workspace.tabs.v1")).not.toContain("首个提问正文不应写入书签");

    // Simulate app restart
    firstMount.unmount();
    invoke.mockClear();
    render(<StrictMode><App /></StrictMode>);
    await screen.findByText("就绪");
    expect(invoke.mock.calls.some(([cmd]) => cmd === "start_terminal" || cmd === "start_global_terminal")).toBe(false);

    const nav = within(screen.getByRole("navigation", { name: "项目导航" }));
    const pendingButtons = nav.getAllByRole("button", { name: /恢复上次标签/ });
    expect(pendingButtons).toHaveLength(4);
    expect(pendingButtons[0].textContent).toContain("后端重构");

    // Restore slot 3 (system CLI) first, then slot 0 (renamed workbench Claude) -> slot 0 stays before slot 3
    fireEvent.click(pendingButtons[3]);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(1));
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toMatchObject({
      workspace, client: "claude", history_ref: "ref-sys", history_id: "sys-claude-1", history_action: "original",
    });

    fireEvent.click(nav.getByRole("button", { name: /恢复上次标签 · 后端重构/ }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    const tabs = screen.getAllByRole("tab");
    expect(tabs[0].textContent).toContain("后端重构");
    expect(tabs[1].textContent).toContain("系统配置");
    expect(tabs[1].querySelector(".tab-label")?.getAttribute("title")).toContain("配置：系统 CLI");
    expect(nav.getAllByRole("button", { name: /恢复上次标签/ })).toHaveLength(2);

    // Clicking the already-running history entry in global history switches tabs instead of launching again
    const launchesBefore = invoke.mock.calls.filter(([cmd]) => cmd === "start_terminal").length;
    fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
    fireEvent.click(await screen.findByText("系统 CLI 任务"));
    await waitFor(() => expect(screen.getAllByRole("tab")[1].getAttribute("aria-selected")).toBe("true"));
    expect(invoke.mock.calls.filter(([cmd]) => cmd === "start_terminal")).toHaveLength(launchesBefore);
  });

  it("跨配置隔离且无法唯一确认原对话时不自动启动，允许在历史弹窗中手动选择接续", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const workspace = "C:\\isolated";
    localStorage.setItem("workspace.tabs.v1", JSON.stringify([
      { workspace, client: "claude", scope: "global", profileId: "global", thread: "dup-id", customTitle: "系统任务" },
      { workspace, client: "codex", scope: "workbench", profileId: "fixture-profile", thread: "missing-id", customTitle: "缺失任务" },
    ]));
    const rows = [
      { id: "dup-id", history_ref: "wb-ref", client: "claude", title: "工作台同名ID", workspace, model: "m", profile_id: "global", profile_name: "误名配置", scope: "workbench", updated_at: 1 },
      { id: "dup-id", history_ref: "sys-1", client: "claude", title: "系统副本1", workspace, model: "系统配置", profile_id: "global", profile_name: "系统全局", scope: "global", updated_at: 2 },
      { id: "dup-id", history_ref: "sys-2", client: "claude", title: "系统副本2", workspace, model: "系统配置", profile_id: "global", profile_name: "系统全局", scope: "global", updated_at: 3 },
      { id: "missing-id", history_ref: "arch-1", client: "codex", title: "已归档任务", workspace, model: "m", profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", archived: true, updated_at: 4 },
    ];
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: unknown) => {
      if (cmd === "list_all_history") return rows;
      if (cmd === "list_history_projects") return [];
      if (cmd === "start_terminal") return { id: "picked-tab", workspace, title: "系统副本2" };
      return normal(cmd, args);
    });
    await openApp();
    const nav = within(screen.getByRole("navigation", { name: "项目导航" }));

    // Archived target must not auto-start
    fireEvent.click(nav.getByRole("button", { name: /恢复上次标签 · 缺失任务/ }));
    const firstDialog = within(await screen.findByRole("dialog", { name: "本地对话历史" }));
    expect(firstDialog.getByText(/无法唯一确认原对话，请手动选择/)).toBeTruthy();
    expect(invoke.mock.calls.some(([cmd]) => cmd === "start_terminal")).toBe(false);
    fireEvent.click(firstDialog.getByRole("button", { name: "关闭" }));
    expect(nav.getByRole("button", { name: /恢复上次标签 · 缺失任务/ })).toBeTruthy();

    // Ambiguous target (2 matching global rows) must not guess; user manually picks "系统副本2"
    fireEvent.click(nav.getByRole("button", { name: /恢复上次标签 · 系统任务/ }));
    const secondDialog = within(await screen.findByRole("dialog", { name: "本地对话历史" }));
    expect(secondDialog.getByText(/无法唯一确认原对话，请手动选择/)).toBeTruthy();
    expect(invoke.mock.calls.some(([cmd]) => cmd === "start_terminal")).toBe(false);
    fireEvent.click(secondDialog.getByText("系统副本2"));
    await screen.findByRole("tab", { selected: true });
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toMatchObject({
      workspace, client: "claude", history_ref: "sys-2", history_id: "dup-id", history_action: "original",
    });
    expect(nav.queryByRole("button", { name: /恢复上次标签 · 系统任务/ })).toBeNull();
    expect(nav.getByRole("button", { name: /恢复上次标签 · 缺失任务/ })).toBeTruthy();
  });

  it("项目导航区分同名目录、支持分类搜索、置顶、Ctrl+K、需处理筛选，并保留损坏标签文件", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    localStorage.setItem("workspace.tabs.v1", "{corrupt-json");
    const left = "C:\\client-a\\web";
    const right = "C:\\client-b\\web";
    const rows = [
      { id: "h-left", history_ref: "ref-left", client: "codex", title: "甲方前端", workspace: left, model: "m", profile_id: "fixture-profile", profile_name: "测试配置", project_path: "研究 / 实验", scope: "workbench", updated_at: 10 },
      { id: "h-right", history_ref: "ref-right", client: "codex", title: "乙方前端", workspace: right, model: "m", profile_id: "fixture-profile", profile_name: "测试配置", project_path: "研究 / 实验", scope: "workbench", updated_at: 20 },
      { id: "h-arch", history_ref: "ref-arch", client: "codex", title: "归档实验", workspace: "C:\\archived-proj", model: "m", profile_id: "fixture-profile", profile_name: "测试配置", project_path: "研究 / 实验", archived: true, scope: "workbench", updated_at: 30 },
    ];
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: unknown) => {
      if (cmd === "list_all_history") return rows;
      if (cmd === "start_terminal") return { id: "tab-right", title: "Codex", workspace: right };
      if (cmd === "terminal_activity") return [{ id: "tab-right", thread_id: "h-right", running: true, phase: "awaiting_approval" }];
      return normal(cmd, args);
    });

    await openApp();
    // Corrupt workspace.tabs.v1 must not be overwritten before the user opens or clears tabs
    expect(localStorage.getItem("workspace.tabs.v1")).toBe("{corrupt-json");

    // Ctrl+K exits terminal fullscreen and opens the global command palette; Escape dismisses it
    fireEvent.click(screen.getByTitle("终端全屏"));
    expect(document.querySelector(".terminal-fullscreen")).toBeTruthy();
    fireEvent.keyDown(window, { key: "k", ctrlKey: true });
    expect(document.querySelector(".terminal-fullscreen")).toBeNull();
    const palette = await screen.findByRole("dialog", { name: "命令面板" });
    fireEvent.keyDown(palette, { key: "Escape" });
    expect(screen.queryByRole("dialog", { name: "命令面板" })).toBeNull();
    const search = screen.getByLabelText<HTMLInputElement>("搜索项目和会话");
    fireEvent.focus(search);
    fireEvent.change(search, { target: { value: "实验" } });

    const nav = within(screen.getByRole("navigation", { name: "项目导航" }));
    // Both same-basename projects appear separately with disambiguated parent names; archived row is hidden
    expect((await nav.findByTitle(left)).textContent).toContain("web · client-a");
    expect(nav.getByTitle(right).textContent).toContain("web · client-b");
    expect(nav.queryByTitle("C:\\archived-proj")).toBeNull();

    // Pin right project without starting any terminal
    fireEvent.click(nav.getByTitle(`置顶 ${right}`));
    expect(JSON.parse(localStorage.getItem("workspace.pinned.v1") ?? "[]")).toEqual([right]);
    expect(invoke.mock.calls.some(([cmd]) => cmd === "start_terminal")).toBe(false);

    // Open right history row -> becomes live tab; category search "实验" still finds the open tab
    fireEvent.click(nav.getByRole("button", { name: /^乙方前端/ }));
    await screen.findByRole("tab");
    await waitFor(() => expect(nav.getByRole("button", { name: /待审批/ })).toBeTruthy());
    expect(nav.queryAllByRole("button", { name: /乙方前端/ })).toHaveLength(1);

    // Filter to "需处理" -> only the awaiting_approval tab remains visible
    fireEvent.click(nav.getByRole("button", { name: /需处理 1/ }));
    expect(nav.queryByTitle(left)).toBeNull();
    expect(nav.getByTitle(right)).toBeTruthy();

    // Simulate terminal process exit -> marks ended, removes from workspace.tabs.v1, and allows re-opening from history
    fireEvent.click(nav.getByRole("button", { name: /需处理 1/ }));
    act(() => {
      for (const handler of eventListeners.get("terminal-exit") ?? []) {
        handler({ payload: { session_id: "tab-right", exit_code: 0 } });
      }
    });
    await waitFor(() => expect(nav.getByText("已结束")).toBeTruthy());
    expect(JSON.parse(localStorage.getItem("workspace.tabs.v1") ?? "[]")).toEqual([]);
    // Both the ended tab and the re-openable history entry for 乙方前端 are present
    expect(nav.getAllByRole("button", { name: /乙方前端/ }).length).toBeGreaterThanOrEqual(2);
  });

  it("换 API 继续一键将当前会话上下文分支到另一套配置与模型，不改变侧栏默认配置", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const workspace = "C:\\test-project";
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: { profileId?: string; request?: { profile_id?: string; model?: string; history_action?: string } }) => {
      if (cmd === "load_app_state") {
        const state = await normal(cmd, args);
        return {
          ...state,
          config: {
            ...state.config,
            profiles: [
              { id: "fixture-profile", name: "测试配置", gateway: "http://127.0.0.1:8081" },
              { id: "alt-profile", name: "备用中转", gateway: "https://alt.gateway.test/v1" },
            ],
          },
        };
      }
      if (cmd === "models_for_profile") {
        return args.profileId === "alt-profile" ? { models: ["alt-sonnet", "alt-opus"] } : { models };
      }
      if (cmd === "start_terminal") {
        const isFork = args.request?.history_action === "fork";
        return { id: isFork ? "forked-tab" : "orig-tab", title: "Claude", workspace, thread_id: isFork ? undefined : "orig-thread" };
      }
      if (cmd === "list_all_history") {
        return [{ id: "orig-thread", history_ref: "orig-ref", client: "claude", title: "原始需求分析", workspace, model: models[0], profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", updated_at: 100 }];
      }
      return normal(cmd, args);
    });

    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await screen.findByRole("tab");

    fireEvent.click(screen.getByRole("button", { name: "换 API 继续" }));
    const dialog = within(await screen.findByRole("dialog", { name: "换 API 继续" }));
    expect(dialog.getByText("原始需求分析")).toBeTruthy();
    // Auto-selects the alternative profile ("备用中转") and loads its models
    await dialog.findByRole("option", { name: "alt-sonnet" });
    fireEvent.change(dialog.getByLabelText("选择目标模型"), { target: { value: "alt-opus" } });
    expect(dialog.getByText(/https:\/\/alt\.gateway\.test\/v1/)).toBeTruthy();

    fireEvent.click(dialog.getByRole("button", { name: "确认注入并启动分支" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    expect(screen.queryByRole("dialog", { name: "换 API 继续" })).toBeNull();

    const forkCall = invoke.mock.calls.filter(([cmd]) => cmd === "start_terminal").at(-1)?.[1].request;
    expect(forkCall).toMatchObject({
      profile_id: "alt-profile",
      client: "claude",
      model: "alt-opus",
      workspace,
      session_mode: "resume",
      history_ref: "orig-ref",
      history_id: "orig-thread",
      confirmed_gateway: "https://alt.gateway.test/v1",
      history_action: "fork",
    });
    // Sidebar's default profile remains untouched ("测试配置")
    expect(screen.getByText("新任务使用").parentElement?.textContent).toContain("测试配置");
  });

  it("Ctrl+Shift+M 秒切终端与图形对话，支持收起新任务配置栏并触发后台审批通知", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const notifications: { title: string; body?: string; onclick?: (() => void) | null }[] = [];
    class MockNotification {
      static permission = "granted";
      onclick: (() => void) | null = null;
      constructor(title: string, options?: { body?: string }) {
        const record = { title, body: options?.body, onclick: null as (() => void) | null };
        notifications.push(record);
        Object.defineProperty(this, "onclick", {
          get: () => record.onclick,
          set: (fn) => { record.onclick = fn; },
        });
      }
    }
    vi.stubGlobal("Notification", MockNotification);

    const normal = invoke.getMockImplementation()!;
    let seq = 0;
    invoke.mockImplementation(async (cmd: string, args: unknown) => {
      if (cmd === "start_terminal") return { id: `codex-${++seq}`, title: "Codex", workspace: "C:\\test-project" };
      if (cmd === "terminal_activity") return [
        { id: "codex-1", running: true, phase: "awaiting_approval" },
        { id: "codex-2", running: true, phase: "working" },
      ];
      if (cmd === "codex_transcript") return null;
      return normal(cmd, args);
    });

    await openApp();
    fireEvent.click(screen.getByRole("button", { name: "Codex" }));
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(1));

    // Toggle Terminal <-> Conversation with Ctrl+Shift+M
    const viewGroup = within(screen.getByRole("group", { name: "会话视图" }));
    expect(viewGroup.getByRole("button", { name: "终端" }).getAttribute("aria-pressed")).toBe("true");
    fireEvent.keyDown(window, { key: "m", ctrlKey: true, shiftKey: true });
    expect(viewGroup.getByRole("button", { name: "对话" }).getAttribute("aria-pressed")).toBe("true");
    fireEvent.keyDown(window, { key: "m", ctrlKey: true, shiftKey: true });
    expect(viewGroup.getByRole("button", { name: "终端" }).getAttribute("aria-pressed")).toBe("true");

    // Collapse & expand setup bar in one click
    fireEvent.click(screen.getByRole("button", { name: "收起配置" }));
    expect(screen.queryByRole("heading", { name: "启动工作会话" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "新任务设置" }));
    expect(screen.getByRole("heading", { name: "启动工作会话" })).toBeTruthy();

    // Open a 2nd tab so codex-1 (awaiting_approval) moves to background and notifies
    fireEvent.click(screen.getByRole("button", { name: "启动" }));
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    await waitFor(() => expect(notifications.some(n => n.title === "Agent 等待审批")).toBe(true));

    // Clicking the notification switches back to codex-1
    act(() => { notifications.find(n => n.title === "Agent 等待审批")?.onclick?.(); });
    expect(screen.getAllByRole("tab")[0].getAttribute("aria-selected")).toBe("true");
  });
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
    expect(screen.getByText("原线程回复").closest(".chat-pane")?.hasAttribute("hidden")).toBe(true);
    fireEvent.click(screen.getByRole("button", { name: "对话", exact: true }));
    expect(screen.getByText("原线程回复").closest(".chat-pane")?.hasAttribute("hidden")).toBe(false);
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
    await waitFor(() => {
      const tabs = screen.getAllByRole("tab");
      expect(tabs).toHaveLength(2);
      expect(tabs[1].getAttribute("aria-selected")).toBe("true");
    });
    await act(async () => {});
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
      const dialog = await screen.findByRole("dialog", { name: "本地对话历史" });
      fireEvent.click(await within(dialog).findByRole("button", { name: /^测试 Codex 历史/ }));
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

    fireEvent.click(screen.getByRole("button", { name: "创建分支" }));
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
    const dialog = within(await screen.findByRole("dialog", { name: "本地对话历史" }));
    fireEvent.click(await dialog.findByRole("button", { name: "归档对话：需要收起的对话" }));
    await waitFor(() => expect(screen.queryByText(row.title)).toBeNull());
    expect(invoke).toHaveBeenCalledWith("set_history_archived", { historyRef: row.history_ref, historyId: row.id, client: row.client, archived: true });
    fireEvent.click(dialog.getByRole("button", { name: "已归档", exact: true }));
    expect(await dialog.findByText(row.title)).toBeTruthy();
    fireEvent.click(dialog.getByRole("button", { name: "关闭", exact: true }));
    fireEvent.click(screen.getByRole("button", { name: "恢复最近对话" }));
    const dialog2 = within(await screen.findByRole("dialog", { name: "本地对话历史" }));
    await dialog2.findByText("暂无可恢复的本地对话。");
    fireEvent.click(dialog2.getByRole("button", { name: "已归档", exact: true }));
    fireEvent.click(await dialog2.findByRole("button", { name: "取消归档对话：需要收起的对话" }));
    await waitFor(() => expect(dialog2.queryByText(row.title)).toBeNull());
    fireEvent.click(dialog2.getByRole("button", { name: "未归档", exact: true }));
    expect(await dialog2.findByText(row.title)).toBeTruthy();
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
    fireEvent.click(screen.getByRole("button", { name: "继续最近" }));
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

  it("右侧变更抽屉展示 Git 分支、差异、单文件撤销与 Worktree 隔离创建/切换", async () => {
    vi.stubGlobal("confirm", vi.fn(() => true));
    let files = [
      { path: "src/auth.ts", status: "modified", staged: false, added: 2, removed: 1 },
      { path: "notes.md", status: "untracked", staged: false, added: 1, removed: 0 },
    ];
    let worktrees = [
      { path: "C:\\test-project", branch: "main", head: "abc1234", is_main: true, is_current: true, dirty: true },
    ];
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: Record<string, unknown>) => {
      if (cmd === "git_workspace_status") {
        return {
          is_repo: true,
          root: String(args.workspace),
          branch: String(args.workspace).includes("wt-fix") ? "wt/fix-auth" : "main",
          is_worktree: String(args.workspace).includes("wt-fix"),
          files,
          total_added: files.reduce((s, f) => s + f.added, 0),
          total_removed: files.reduce((s, f) => s + f.removed, 0),
          truncated: false,
        };
      }
      if (cmd === "git_file_diff") {
        return { path: String(args.path), diff: "@@ -1 +1 @@\n-old\n+new", truncated: false, binary: false };
      }
      if (cmd === "git_revert_file") {
        files = files.filter(f => f.path !== args.path);
        return undefined;
      }
      if (cmd === "git_list_worktrees") return worktrees;
      if (cmd === "git_create_worktree") {
        const created = { path: "C:\\wt-fix-auth", branch: `wt/${args.name}`, head: "abc1234", is_main: false, is_current: false, dirty: false };
        worktrees = [...worktrees, created];
        return created;
      }
      if (cmd === "git_remove_worktree") {
        worktrees = worktrees.filter(w => w.path !== args.targetPath);
        return undefined;
      }
      return normal(cmd, args);
    });

    await openApp();
    // Branch pill shows branch name and changed file count
    const branchBtn = await screen.findByRole("button", { name: /main.*2/ });
    fireEvent.click(branchBtn);

    const drawer = await screen.findByLabelText("变更审阅");
    expect(within(drawer).getByRole("option", { name: /src\/auth\.ts/ })).toBeTruthy();
    expect(await within(drawer).findByText("+new")).toBeTruthy();

    // Revert selected file with confirmation
    fireEvent.click(within(drawer).getByTitle("撤销该文件改动"));
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("git_revert_file", {
      workspace: "C:\\test-project",
      path: "src/auth.ts",
      untracked: false,
    }));
    await waitFor(() => expect(within(drawer).queryByRole("option", { name: /src\/auth\.ts/ })).toBeNull());

    // Switch to Worktree tab, create isolated worktree, verify workspace updates
    fireEvent.click(within(drawer).getByRole("tab", { name: /Worktree/ }));
    const wtInput = await within(drawer).findByLabelText("新建 Worktree 名称");
    fireEvent.change(wtInput, { target: { value: "fix-auth" } });
    fireEvent.click(within(drawer).getByRole("button", { name: /创建并切换/ }));
    await waitFor(() => expect(screen.getByLabelText<HTMLInputElement>("项目目录").value).toBe("C:\\wt-fix-auth"));

    // Remove the non-main worktree
    fireEvent.click(await within(drawer).findByTitle("移除 Worktree"));
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("git_remove_worktree", {
      workspace: "C:\\wt-fix-auth",
      targetPath: "C:\\wt-fix-auth",
    }));
  });

  it("全局 Ctrl+K 命令面板可检索并执行切换配置与打开变更抽屉", async () => {
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: { profileId?: string }) => {
      if (cmd === "load_app_state") {
        const state = await normal(cmd, args);
        return {
          ...state,
          config: {
            ...state.config,
            profiles: [
              { id: "fixture-profile", name: "测试配置", gateway: "http://127.0.0.1:8081" },
              { id: "alt-profile", name: "备用中转", gateway: "https://alt.gateway.test/v1" },
            ],
          },
        };
      }
      if (cmd === "models_for_profile") {
        return args.profileId === "alt-profile" ? { models: ["alt-model"] } : { models };
      }
      if (cmd === "git_workspace_status") {
        return { is_repo: true, root: "C:\\test-project", branch: "main", is_worktree: false, files: [], total_added: 0, total_removed: 0, truncated: false };
      }
      return normal(cmd, args);
    });

    await openApp();
    fireEvent.keyDown(window, { key: "k", ctrlKey: true });
    const palette = await screen.findByRole("dialog", { name: "命令面板" });
    const input = within(palette).getByLabelText("搜索命令、项目、会话或配置");

    // Filter to second profile and press Enter
    fireEvent.change(input, { target: { value: "备用中转" } });
    fireEvent.keyDown(palette, { key: "Enter" });
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "命令面板" })).toBeNull());
    await waitFor(() => expect(screen.getByText("https://alt.gateway.test/v1")).toBeTruthy());

    // Open again via Ctrl+K and trigger Diff drawer
    fireEvent.keyDown(window, { key: "k", ctrlKey: true });
    const palette2 = await screen.findByRole("dialog", { name: "命令面板" });
    const input2 = within(palette2).getByLabelText("搜索命令、项目、会话或配置");
    fireEvent.change(input2, { target: { value: "变更审阅" } });
    fireEvent.keyDown(palette2, { key: "Enter" });
    expect(await screen.findByLabelText("变更审阅")).toBeTruthy();
  });

  it("侧栏将分支对话收拢在源对话下显示路由，并在会话标题栏提供源对话跳转芯片", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const workspace = "C:\\test-project";
    const parentRow = {
      id: "parent-id", history_ref: "parent-ref", client: "codex", title: "重构权限模型",
      workspace, model: "gpt-5.4", profile_id: "fixture-profile", profile_name: "主力中转",
      scope: "workbench", updated_at: 1_700_000_000,
    };
    const childRow = {
      id: "child-id", history_ref: "child-ref", client: "codex", title: "换备用 API 续写测试",
      workspace, model: "gpt-5.4-mini", profile_id: "alt-profile", profile_name: "备用 API",
      scope: "workbench", updated_at: 1_700_000_120,
      fork_source_ref: "parent-ref", fork_source_id: "parent-id",
      fork_source_title: "重构权限模型", fork_source_profile: "主力中转", fork_source_model: "gpt-5.4",
    };
    let seq = 0;
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: { request?: { history_ref?: string; history_id?: string } }) => {
      if (cmd === "list_all_history") return [childRow, parentRow];
      if (cmd === "start_terminal") {
        const ref = args.request?.history_ref;
        const id = args.request?.history_id;
        return { id: `tab-${++seq}`, title: ref === "child-ref" ? childRow.title : parentRow.title, workspace, history_ref: ref, thread_id: id };
      }
      return normal(cmd, args);
    });

    await openApp();
    const nav = within(screen.getByRole("navigation", { name: "项目导航" }));
    expect(await nav.findByText("重构权限模型")).toBeTruthy();
    expect(await nav.findByText("主力中转 → 备用 API")).toBeTruthy();

    // Child branch is nested directly under parent in the sidebar tree
    const titles = Array.from(document.querySelectorAll(".workspace-nav .thread-title")).map(el => el.textContent);
    expect(titles.indexOf("重构权限模型")).toBeGreaterThanOrEqual(0);
    expect(titles.indexOf("换备用 API 续写测试")).toBe(titles.indexOf("重构权限模型") + 1);

    // Open the forked branch -> header displays clickable origin chip pointing to parent
    fireEvent.click(nav.getByText("换备用 API 续写测试"));
    const originChip = await screen.findByTitle(/点击跳转到源对话/);
    expect(originChip.className).toContain("fork-origin-chip");
    expect(originChip.textContent).toContain("重构权限模型");

    // Clicking the origin chip jumps directly to the parent thread
    fireEvent.click(originChip);
    await waitFor(() => expect(screen.getAllByRole("tab")).toHaveLength(2));
    expect(screen.getAllByRole("tab")[1].getAttribute("aria-selected")).toBe("true");
  });

  it("侧栏支持隐藏与恢复项目、拖动排序项目，以及拖动对话归属到目标项目而不改写原恢复目录", async () => {
    vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
    const alpha = "C:\\work\\alpha";
    const beta = "C:\\work\\beta";
    const rows = [
      { id: "t-a", history_ref: "ref-a", client: "codex", title: "Alpha 对话", workspace: alpha, model: "m", profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", updated_at: 20 },
      { id: "t-b", history_ref: "ref-b", client: "codex", title: "Beta 对话", workspace: beta, model: "m", profile_id: "fixture-profile", profile_name: "测试配置", scope: "workbench", updated_at: 10 },
    ];
    const normal = invoke.getMockImplementation()!;
    invoke.mockImplementation(async (cmd: string, args: unknown) => {
      if (cmd === "list_all_history") return rows;
      if (cmd === "start_terminal") return { id: "tab-resumed", title: "Beta 对话", workspace: beta, history_ref: "ref-b", thread_id: "t-b" };
      return normal(cmd, args);
    });

    await openApp();
    const nav = within(screen.getByRole("navigation", { name: "项目导航" }));
    expect(await nav.findByText("Alpha 对话")).toBeTruthy();
    expect(await nav.findByText("Beta 对话")).toBeTruthy();

    // 1) Drag Beta thread onto Alpha project -> Beta thread moves under Alpha group
    const betaThreadRow = nav.getByText("Beta 对话").closest(".thread-row")!;
    const alphaGroup = nav.getByTitle(alpha).closest(".project-group")!;
    fireEvent.dragStart(betaThreadRow);
    fireEvent.dragOver(alphaGroup);
    fireEvent.drop(alphaGroup);

    await waitFor(() => {
      expect(within(alphaGroup as HTMLElement).getByText("Beta 对话")).toBeTruthy();
    });

    // Opening the moved thread still resumes using its original workspace (beta)
    fireEvent.click(within(alphaGroup as HTMLElement).getByText("Beta 对话"));
    await screen.findByRole("tab", { selected: true });
    expect(invoke.mock.calls.find(([cmd]) => cmd === "start_terminal")?.[1].request).toMatchObject({
      workspace: beta,
      history_ref: "ref-b",
      history_action: "original",
    });

    // 2) Drag project alpha onto beta -> order changes and persists in projectOrder
    const beforeTitles = Array.from(document.querySelectorAll(".workspace-nav .project-group .workspace-choice")).map(el => el.getAttribute("title"));
    const first = beforeTitles.indexOf(beta) < beforeTitles.indexOf(alpha) ? beta : alpha;
    const second = first === beta ? alpha : beta;
    const secondActions = nav.getByTitle(second).closest(".project-actions")!;
    const firstGroup = nav.getByTitle(first).closest(".project-group")!;
    fireEvent.dragStart(secondActions);
    fireEvent.dragOver(firstGroup);
    fireEvent.drop(firstGroup);
    await waitFor(() => {
      const titles = Array.from(document.querySelectorAll(".workspace-nav .project-group .workspace-choice")).map(el => el.getAttribute("title"));
      expect(titles.indexOf(second)).toBeLessThan(titles.indexOf(first));
    });

    // 3) Hide project beta -> removed from main list, restorable from 已隐藏 1 个项目
    fireEvent.click(nav.getByTitle(`从侧栏隐藏项目 ${beta}`));
    await waitFor(() => expect(nav.queryByTitle(beta)).toBeNull());
    fireEvent.click(nav.getByRole("button", { name: /已隐藏 1 个项目/ }));
    fireEvent.click(nav.getByTitle(`恢复显示 ${beta}`));
    await waitFor(() => expect(nav.getByTitle(beta)).toBeTruthy());
  });
});
