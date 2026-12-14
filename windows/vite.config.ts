import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
// @ts-expect-error type error without @types/node package
import process from "node:process";
// @ts-expect-error type error without @types/node package
import { readFileSync } from "node:fs";
const host = process.env.TAURI_DEV_HOST;

// https://vite.dev/config/
export default defineConfig(() => ({
  plugins: [react(), {
    name: "offline-chat-assets",
    // Force the browser entry of the shared UMD bundles in dev, Vitest and production.
    transform(code, id) {
      if (/\/Resources\/ChatMarkdown\/vendor\/(katex|markdown-it)\.min\.js$/.test(id)) {
        return "(function(module, exports, define){\n" + code + "\n}).call(window); export {};";
      }
    },
    generateBundle() {
      for (const name of ["katex-LICENSE", "markdown-it-LICENSE"]) {
        const source = readFileSync(new URL("../Resources/ChatMarkdown/vendor/" + name, import.meta.url));
        this.emitFile({ type: "asset", fileName: "licenses/" + name + ".txt", source });
      }
    },
  }],

  // Vite options tailored for Tauri development and only applied in `tauri dev` or `tauri build`
  //
  // 1. prevent Vite from obscuring rust errors
  clearScreen: false,
  // 2. tauri expects a fixed port, fail if that port is not available
  server: {
    fs: { allow: [".", "../Resources/ChatMarkdown"] },
    port: 1420,
    strictPort: true,
    host: host || false,
    hmr: host
      ? {
          protocol: "ws",
          host,
          port: 1421,
        }
      : undefined,
    watch: {
      // 3. tell Vite to ignore watching `src-tauri`
      ignored: ["**/src-tauri/**"],
    },
  },
}));
