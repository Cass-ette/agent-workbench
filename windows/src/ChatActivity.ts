export type ActivityKind = "read" | "edit" | "command" | "search" | "other";

export interface ClassifiedActivity {
  kind: ActivityKind;
  label: string;
  detail: string;
}

const COMMAND_RE = /^(运行|执行|命令|终端|run\b|exec\b|bash\b|sh\b|shell\b|cmd\b|command[:\s]|\$\s)/i;
const EDIT_RE = /^(编辑|修改|写入|创建|删除|更新|应用补丁|补丁|文件改动|edit\b|write\b|patch\b|apply[_\s-]?patch\b|create\b|delete\b|update\b|file\s+change)/i;
const READ_RE = /^(读取|查看|打开|阅读|read\b|view\b|open\b|inspect\b|cat\b)/i;
const SEARCH_RE = /^(搜索|查找|检索|联网|search\b|grep\b|rg\b|find\b|glob\b|web\b)/i;

export function classifyActivity(raw: string): ClassifiedActivity {
  const detail = raw.trim();
  if (COMMAND_RE.test(detail)) return { kind: "command", label: "命令", detail };
  if (EDIT_RE.test(detail)) return { kind: "edit", label: "编辑", detail };
  if (READ_RE.test(detail)) return { kind: "read", label: "读取", detail };
  if (SEARCH_RE.test(detail)) return { kind: "search", label: "搜索", detail };
  return { kind: "other", label: "操作", detail };
}

export function summarizeActivities(items: ClassifiedActivity[]): string {
  const counts: Record<ActivityKind, number> = { edit: 0, command: 0, read: 0, search: 0, other: 0 };
  for (const item of items) counts[item.kind] += 1;
  const parts: string[] = [];
  if (counts.edit) parts.push(`编辑 ${counts.edit}`);
  if (counts.command) parts.push(`命令 ${counts.command}`);
  if (counts.read) parts.push(`读取 ${counts.read}`);
  if (counts.search) parts.push(`搜索 ${counts.search}`);
  return parts.join(" · ");
}

export interface AtMention {
  start: number;
  end: number;
  query: string;
}

const BOUNDARY_CHARS = new Set([" ", "\t", "\n", "\r", "(", "[", "{", ",", ";", ":", "\"", "'"]);

export function extractAtMention(text: string, cursor: number): AtMention | null {
  const pos = Math.max(0, Math.min(cursor, text.length));
  let start = pos;
  while (start > 0) {
    const ch = text[start - 1];
    if (ch === "@") {
      const before = start >= 2 ? text[start - 2] : "";
      if (start === 1 || BOUNDARY_CHARS.has(before)) {
        const query = text.slice(start, pos);
        if (query.length <= 120 && !/\s/.test(query)) {
          return { start: start - 1, end: pos, query };
        }
      }
      return null;
    }
    if (/\s/.test(ch)) return null;
    start -= 1;
  }
  return null;
}

export function applyAtMention(text: string, mention: AtMention, filePath: string): { next: string; cursor: number } {
  const after = text.slice(mention.end);
  const pad = after.length > 0 && /^\s/.test(after) ? "" : " ";
  const inserted = `@${filePath}${pad}`;
  const next = text.slice(0, mention.start) + inserted + after;
  return { next, cursor: mention.start + inserted.length };
}
