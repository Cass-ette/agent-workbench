import { useEffect, useMemo, useState } from "react";
import type { KeyboardEvent, RefObject } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { FileText } from "lucide-react";
import { applyAtMention, extractAtMention } from "./ChatActivity";

export function useAtFileMention({
  workspace,
  draft,
  enabled,
  inputRef,
  onChange,
}: {
  workspace?: string;
  draft: string;
  enabled: boolean;
  inputRef: RefObject<HTMLTextAreaElement | null>;
  onChange: (next: string) => void;
}) {
  const [cursor, setCursor] = useState(0);
  const [items, setItems] = useState<string[]>([]);
  const [activeIndex, setActiveIndex] = useState(0);
  const [dismissedAt, setDismissedAt] = useState<number | null>(null);

  const mention = useMemo(() => {
    if (!enabled || !workspace) return null;
    return extractAtMention(draft, cursor);
  }, [enabled, workspace, draft, cursor]);

  const activeMention = mention && dismissedAt !== mention.start ? mention : null;

  useEffect(() => {
    if (!mention) setDismissedAt(null);
  }, [mention?.start]);

  useEffect(() => {
    if (!activeMention || !workspace || !isTauri()) {
      setItems([]);
      return;
    }
    let cancelled = false;
    const timer = window.setTimeout(() => {
      invoke<string[]>("git_list_files", { workspace, query: activeMention.query })
        .then(rows => {
          if (!cancelled) {
            setItems((rows ?? []).slice(0, 12));
            setActiveIndex(0);
          }
        })
        .catch(() => {
          if (!cancelled) setItems([]);
        });
    }, 90);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [workspace, activeMention?.query, activeMention?.start]);

  function selectFile(filePath: string) {
    if (!activeMention) return;
    const result = applyAtMention(draft, activeMention, filePath);
    onChange(result.next);
    setCursor(result.cursor);
    setItems([]);
    requestAnimationFrame(() => {
      const el = inputRef.current;
      if (el) {
        el.focus();
        el.setSelectionRange(result.cursor, result.cursor);
      }
    });
  }

  function syncCursor(el: HTMLTextAreaElement) {
    setCursor(el.selectionStart ?? el.value.length);
  }

  function handleKeyDown(event: KeyboardEvent<HTMLTextAreaElement>): boolean {
    if (!activeMention || !items.length) return false;
    if (event.key === "ArrowDown") {
      event.preventDefault();
      setActiveIndex(i => (i + 1) % items.length);
      return true;
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      setActiveIndex(i => (i - 1 + items.length) % items.length);
      return true;
    }
    if (event.key === "Escape") {
      event.preventDefault();
      setDismissedAt(activeMention.start);
      setItems([]);
      return true;
    }
    if ((event.key === "Tab" || (event.key === "Enter" && !event.shiftKey)) && !event.nativeEvent.isComposing) {
      event.preventDefault();
      const target = items[activeIndex] ?? items[0];
      if (target) selectFile(target);
      return true;
    }
    return false;
  }

  const popover = activeMention && items.length > 0 ? (
    <div className="chat-mention-popover" role="listbox" aria-label="引用项目文件">
      {items.map((path, index) => (
        <button
          type="button"
          key={path}
          role="option"
          aria-selected={index === activeIndex}
          className={`chat-mention-item ${index === activeIndex ? "active" : ""}`}
          onMouseDown={e => { e.preventDefault(); selectFile(path); }}
          onMouseEnter={() => setActiveIndex(index)}
        >
          <FileText size={13} />
          <span>{path}</span>
        </button>
      ))}
    </div>
  ) : null;

  return { syncCursor, handleKeyDown, popover };
}
