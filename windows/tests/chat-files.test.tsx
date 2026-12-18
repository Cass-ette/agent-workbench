import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { ChatPane } from "../src/ChatPane";
import { dropInChat } from "../src/ChatAttachments";
import { ConversationPane } from "../src/SessionActivity";

const { invoke, pick } = vi.hoisted(() => ({ invoke: vi.fn(), pick: vi.fn() }));
vi.mock("@tauri-apps/api/core", () => ({ invoke }));
vi.mock("@tauri-apps/plugin-dialog", () => ({ open: pick }));
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  invoke.mockReset();
  pick.mockReset();
});
const props = { sessionId: "tab", active: true, running: true, model: "Codex", project: "one" };
const snapshot = { session_id: "tab", thread_id: "thread", phase: "idle", revision: "1", messages: [], activities: [] };
const send = () => screen.getByLabelText<HTMLButtonElement>("发送消息");

it("图形对话支持选择、移除、去重、仅附件发送，失败时保留草稿", async () => {
  const path = "C:\\资料\\论文.pdf";
  pick.mockResolvedValue([path, path]);
  invoke.mockImplementation(async (op, args) => {
    if (op === "chat_attachment_preview") return null;
    if (args.request.action === "state") return snapshot;
    throw new Error();
  });
  render(<ChatPane {...props} />);
  fireEvent.click(screen.getByLabelText("添加图片或文件"));
  fireEvent.click(await screen.findByLabelText("移除 论文.pdf"));
  expect(send().disabled).toBe(true);
  expect(dropInChat("other", [path])).toBe(false);
  await act(async () => { expect(dropInChat("tab", [path])).toBe(true); });
  expect(screen.getAllByText("文件路径")).toHaveLength(1);
  expect(send().disabled).toBe(false);
  fireEvent.click(send());
  await screen.findByRole("alert");
  expect(screen.getByLabelText("移除 论文.pdf")).toBeTruthy();
  expect(invoke).toHaveBeenCalledWith("chat_action", {sessionId:"tab", request:{
    action:"send", text:"", input_id:expect.any(String), attachments:[path],
  }});
  expect(invoke.mock.calls.some(([name]) => name === "write_terminal")).toBe(false);
});

it("切换标签期间完成的拖入不进入任何草稿", async () => {
  let finish!: (v: null) => void;
  invoke.mockImplementation(async op => op === "chat_action" ? snapshot : new Promise(resolve => { finish = resolve; }));
  const app = render(<ChatPane {...props} />);
  await act(async () => { dropInChat("tab", ["D:\\file.pdf"]); });
  app.rerender(<ChatPane {...props} active={false} />);
  await act(async () => finish(null));
  app.rerender(<ChatPane {...props} />);
  expect(screen.queryByLabelText("待发送附件")).toBeNull();
});

it("中断后展开终端处理再收起，原线程附件只在明确发送时入队一次", async () => {
  const path = "C:\\资料\\检测表.csv";
  let phase = "interrupted";
  invoke.mockImplementation(async (command, args) => {
    if (command === "codex_transcript") return { id: "thread", phase, messages: [] };
    if (command === "chat_attachment_preview") return null;
    return { thread_id: "thread", input_id: args.inputId };
  });
  const options = { ...props, remoteControl: false, back: vi.fn(), toggleTerminal: vi.fn() };
  const app = render(<ConversationPane {...options} />);
  await screen.findByLabelText("对话输入框");
  await act(async () => { dropInChat("tab", [path]); });
  expect(send().disabled).toBe(true);
  app.rerender(<ConversationPane {...options} inlineTerminal />);
  expect(dropInChat("tab", [path])).toBe(false);
  expect(screen.queryByLabelText("发送消息")).toBeNull();
  phase = "completed";
  app.rerender(<ConversationPane {...options} />);
  await screen.findByText(/Enter 发送/);
  expect(screen.getByLabelText("移除 检测表.csv")).toBeTruthy();
  expect(invoke.mock.calls.some(([cmd]) => cmd === "codex_queue_message" || cmd === "write_terminal")).toBe(false);
  fireEvent.click(send());
  await screen.findByText(/已排队/);
  expect(invoke.mock.calls.filter(([cmd]) => cmd === "codex_queue_message")).toEqual([[
    "codex_queue_message", { sessionId: "tab", threadId: "thread", inputId: expect.any(String), text: "", attachments: [path] }
  ]]);
});

it("粘贴截图显示图片预览，按原线程入队，原文粘贴不拦截", async () => {
  vi.stubGlobal("Image", class { naturalWidth = 20; naturalHeight = 10; async decode() {} });
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue({drawImage: vi.fn()} as any);
  vi.spyOn(HTMLCanvasElement.prototype, "toDataURL").mockReturnValue("data:image/png;base64,AA==");
  const path = "D:\\clip.png";
  invoke.mockImplementation(async (op,args) => {
    if (op === "codex_transcript") return { id:"thread",phase:"completed",messages:[] };
    if (op === "stage_clipboard_image") return path;
    if (op === "chat_attachment_preview") return "data:image/png;base64,AA==";
    return {thread_id:"thread",input_id:args.inputId};
  });
  render(<ConversationPane {...props} remoteControl={false} back={vi.fn()} />);
  const field = await screen.findByLabelText("对话输入框");
  expect(fireEvent.paste(field,{clipboardData:{files:[],items:[]}})).toBe(true);
  const file = {type:"image/png",size:1,arrayBuffer:async()=>new Uint8Array([123]).buffer};
  expect(fireEvent.paste(field,{clipboardData:{files:[file]}})).toBe(false);
  await screen.findByText("图片输入");
  expect(screen.getByLabelText("待发送附件").querySelector("img")).toBeTruthy();
  fireEvent.click(send());
  await screen.findByText("📷 clip.png");
  expect(screen.queryByLabelText("待发送附件")).toBeNull();
  expect(invoke).toHaveBeenCalledWith("codex_queue_message", { sessionId:"tab", threadId:"thread",
    inputId:expect.any(String), text:"", attachments:[path] });
});

it("图形对话处理中可排队，或停止当前轮后发送", async () => {
  const busy = { ...snapshot, phase: "working", turn_id: "turn-one", messages: [{ role: "assistant", text: "处理中" }] };
  let current = busy;
  invoke.mockImplementation(async (_command, args) => {
    const request = args.request;
    if (request.action === "state") return current;
    if (request.action === "stop") return current = { ...busy, phase: "interrupted", revision: "2", turn_id: "" };
    if (request.action === "send") return current = { ...busy, turn_id: "turn-two", revision: "3", ...{ last_input_id: request.input_id } };
    throw new Error("不支持的操作");
  });
  render(<ChatPane {...props} />);
  await screen.findByText("处理中");
  fireEvent.change(screen.getByLabelText("对话输入框"), { target: { value: "补充要求" } });
  fireEvent.click(screen.getByLabelText("排队发送"));
  expect(screen.getByText("排队中 · 1/10")).toBeTruthy();
  expect(invoke.mock.calls.some(([, args]) => args?.request?.action === "send")).toBe(false);
  fireEvent.change(screen.getByLabelText("对话输入框"), { target: { value: "立即改方向" } });
  fireEvent.click(screen.getByText("停止并发送"));
  await screen.findByText("排队中 · 1/10");
  expect(invoke.mock.calls.filter(([,args]) => args.request.action === "send").map(([,args]) => args.request.text)).toEqual(["立即改方向"]);
  expect(screen.getByText("补充要求")).toBeTruthy();
  expect(screen.queryByText("停止并发送")).toBeNull();
  expect(invoke).toHaveBeenCalledWith("chat_action", { sessionId: "tab", request: { action: "stop", turn_id: "turn-one" } });
});
