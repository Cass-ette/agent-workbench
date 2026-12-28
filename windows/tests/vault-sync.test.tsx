import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";

const mockInvoke = vi.fn();
vi.mock("@tauri-apps/api/core", () => ({
  invoke: (...args: unknown[]) => mockInvoke(...args),
  isTauri: () => true,
}));
vi.mock("@tauri-apps/plugin-opener", () => ({
  openUrl: vi.fn().mockResolvedValue(undefined),
}));

import { VaultSyncDialog } from "../src/VaultSyncDialog";

const disconnectedStatus = {
  connected: false,
  provider: "",
  github_login: "",
  gist_id: "",
  webdav_url: "",
  webdav_user: "",
  allow_insecure_lan: false,
  has_passphrase: false,
  last_synced_at: 0,
  last_sync_summary: "",
  local_profile_count: 2,
  local_route_count: 1,
};

const connectedStatus = {
  ...disconnectedStatus,
  connected: true,
  provider: "github_gist",
  github_login: "cassette",
  gist_id: "gist-99",
  has_passphrase: true,
  last_synced_at: 1798447200,
  last_sync_summary: "已完成双向合并同步：共 3 个调用配置",
  local_profile_count: 3,
  local_route_count: 1,
};

afterEach(() => {
  cleanup();
  mockInvoke.mockReset();
});

describe("VaultSyncDialog", () => {
  it("logs in via GitHub token, reads local gh shortcut, and triggers sync callback", async () => {
    mockInvoke.mockImplementation(async (cmd: string) => {
      if (cmd === "vault_sync_status") return disconnectedStatus;
      if (cmd === "vault_sync_read_gh_token") return "ghp_from_cli";
      if (cmd === "vault_sync_connect_github") {
        return { status: connectedStatus, message: "已完成双向合并同步：共 3 个调用配置" };
      }
      return null;
    });

    const onSynced = vi.fn();
    render(<VaultSyncDialog onClose={vi.fn()} onSynced={onSynced} />);

    await screen.findByText("GitHub 登录（推荐）");
    fireEvent.click(screen.getByRole("button", { name: /从本机 gh 读取/ }));

    await waitFor(() => {
      expect(screen.getByPlaceholderText(/ghp_/)).toHaveProperty("value", "ghp_from_cli");
    });

    fireEvent.change(screen.getByPlaceholderText(/请记住此口令/), {
      target: { value: "strong-pass-123" },
    });
    fireEvent.click(screen.getByRole("button", { name: "登录并同步" }));

    await waitFor(() => {
      expect(mockInvoke).toHaveBeenCalledWith("vault_sync_connect_github", {
        request: { token: "ghp_from_cli", passphrase: "strong-pass-123" },
      });
      expect(onSynced).toHaveBeenCalledWith(connectedStatus, "已完成双向合并同步：共 3 个调用配置");
      expect(screen.getByText(/@cassette · GitHub 私有 Gist/)).toBeTruthy();
    });
  });

  it("generates cross-device pairing QR code when connected", async () => {
    mockInvoke.mockImplementation(async (cmd: string) => {
      if (cmd === "vault_sync_status") return connectedStatus;
      if (cmd === "vault_sync_pairing_code") {
        return { code: "awb-sync://v1/eyJ2IjoxfQ", has_passphrase: true };
      }
      return null;
    });

    render(<VaultSyncDialog onClose={vi.fn()} onSynced={vi.fn()} />);
    await screen.findByText(/@cassette · GitHub 私有 Gist/);

    fireEvent.click(screen.getByRole("button", { name: "生成二维码" }));

    await waitFor(() => {
      expect(mockInvoke).toHaveBeenCalledWith("vault_sync_pairing_code", {
        includePassphrase: true,
      });
      expect(screen.getByText("awb-sync://v1/eyJ2IjoxfQ")).toBeTruthy();
      expect(screen.getByAltText("多端同步二维码")).toBeTruthy();
    });
  });

  it("applies a pasted pairing code cleanly", async () => {
    mockInvoke.mockImplementation(async (cmd: string) => {
      if (cmd === "vault_sync_status") return disconnectedStatus;
      if (cmd === "vault_sync_apply_pairing_code") {
        return { status: connectedStatus, message: "已完成双向合并同步" };
      }
      return null;
    });

    const onSynced = vi.fn();
    render(<VaultSyncDialog onClose={vi.fn()} onSynced={onSynced} />);
    await screen.findByText("粘贴同步码");
    fireEvent.click(screen.getByRole("tab", { name: "粘贴同步码" }));

    fireEvent.change(screen.getByPlaceholderText("awb-sync://v1/..."), {
      target: { value: "awb-sync://v1/abc123" },
    });
    fireEvent.click(screen.getByRole("button", { name: "接入并同步" }));

    await waitFor(() => {
      expect(mockInvoke).toHaveBeenCalledWith("vault_sync_apply_pairing_code", {
        code: "awb-sync://v1/abc123",
        passphrase: null,
      });
      expect(onSynced).toHaveBeenCalled();
    });
  });
});
