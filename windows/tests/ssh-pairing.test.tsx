import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { SSHConnection, sshPairing } from "../src/SSHConnection";

const invoke = vi.hoisted(() => vi.fn());
vi.mock("@tauri-apps/api/core", () => ({ invoke }));
vi.mock("@tauri-apps/plugin-opener", () => ({ openUrl: vi.fn() }));

const info = {
  name: "实验室电脑", user: "PC\\tester", addresses: ["192.168.1.2"], remember: false,
  host_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "A".repeat(43),
  fingerprint: "ea71707470cd6ffa736a71fa1702397763dc6e0a8a0230c4dfa36591e1b282bb",
};
const route = "8ee70182-b726-4a45-864c-b7797bacb421";

afterEach(() => { cleanup(); vi.restoreAllMocks(); invoke.mockReset(); });

it("binds and removes only the phone fingerprint shown in the local desktop dialog", async () => {
  const id = "0123456789abcdef0123";
  let phone: { candidate?: string; enrolled?: string } = { candidate: id };
  invoke.mockImplementation(async (name, args) => {
    if (name === "ssh_connection_info") return info;
    if (name === "load_app_state") return { config: { remote_enabled: true, remote_ssh_port: 22 } };
    if (name === "remote_control") {
      if (args.action === "phone-accept" && args.id === id) phone = { enrolled: id };
      if (args.action === "phone-remove" && args.id === id) phone = {};
      return { running: true, status: { phone, devices: [], pending: [], online: false } };
    }
  });
  render(<SSHConnection close={() => {}} />);
  await screen.findByDisplayValue("22");
  fireEvent.click(screen.getByText("浏览器 Remote Control"));
  await screen.findByText(id);
  expect(invoke).not.toHaveBeenCalledWith("remote_control", { action: "phone-accept", id });
  fireEvent.click(screen.getByText("绑定验证器"));
  fireEvent.click(await screen.findByText("解除绑定"));
  await waitFor(() => expect(screen.queryByText(id)).toBeNull());
  expect(invoke).toHaveBeenCalledWith("remote_control", { action: "phone-accept", id });
  expect(invoke).toHaveBeenCalledWith("remote_control", { action: "phone-remove", id });
});

it("uses only public pairing data and does not encode desktop aliases or secrets", () => {
  const fixture = { ...info, token: "never-transfer", alias: "desktop-only" };
  expect(sshPairing(fixture, "lab", "65536")).toBeUndefined();
  expect(sshPairing(fixture, "lab", "22", "bad-route")).toBeUndefined();
  for (const jump of [false, true]) {
    const result = sshPairing(fixture, info.addresses[0], "2222", jump ? route : undefined)!;
    const [prefix, encoded] = result.payload.split(":");
    expect(prefix).toBe(jump ? "workbench-jump-v1" : "workbench-ssh-v1");
    expect(JSON.parse(Buffer.from(encoded, "base64").toString())).toStrictEqual({
      name: info.name, host: jump ? "127.0.0.1" : info.addresses[0], port: jump ? 22 : 2222,
      user: info.user, host_key: info.host_key, platform: "windows", remember: false, ...(jump ? { route } : {}),
    });
    expect(result.image).toMatch(/^data:image\/gif;base64,/);
    expect(Buffer.from(result.image.split(",")[1], "base64").readUInt16LE(6)).toBe(result.size * 2);
    if (process.env.AWB_QR_FIXTURES) {
      writeFileSync(join(process.env.AWB_QR_FIXTURES, jump ? "win-jump.gif" : "win-lan.gif"),
        Buffer.from(result.image.split(",")[1], "base64"));
    }
  }
});

it("shows a live QR only after enabling SSH and hides it when the port or tunnel is invalid", async () => {
  let running = false;
  invoke.mockImplementation(async (name, args) => {
    if (name === "ssh_connection_info") return info;
    if (name === "load_app_state") return { config: { remote_enabled: false, remote_ssh_port: 2222 } };
    if (name === "ssh_bridge") {
      if (args.action === "start") running = true;
      if (args.action === "stop") running = false;
      return running ? { running, route, alias: "lab" } : { running };
    }
  });
  render(<SSHConnection close={() => {}} />);
  const qr = () => screen.queryByAltText("SSH 配对二维码");
  const port = await screen.findByDisplayValue("2222");
  expect(qr()).toBeNull();
  fireEvent.click(screen.getByRole("checkbox"));
  await screen.findByAltText("SSH 配对二维码");
  expect(qr()?.getAttribute("src")).toBe(sshPairing(info, info.addresses[0], "2222")!.image);
  expect(screen.getByText(info.fingerprint.slice(0, 16))).toBeTruthy();
  fireEvent.change(port, { target: { value: "0" } });
  expect(qr()).toBeNull();
  fireEvent.click(screen.getByText("SSH 中转"));
  expect(qr()).toBeNull();
  fireEvent.change(screen.getByPlaceholderText("如 lab"), { target: { value: "lab" } });
  fireEvent.click(screen.getByText("启动 SSH 中转"));
  await screen.findByAltText("SSH 配对二维码");
  expect(qr()?.getAttribute("src")).toBe(sshPairing(info, "", "", route)!.image);
  fireEvent.click(screen.getByText("停止中转"));
  await waitFor(() => expect(screen.queryByText("停止中转")).toBeNull());
  expect(qr()).toBeNull();
});
