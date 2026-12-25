//! Safe, bounded Git inspection, single-file revert, worktree isolation, and
//! file listing for any local workspace (shared across Claude, Codex, and Agy).
use crate::agy::safe_path;
use serde::Serialize;
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
};
use tauri::Manager;

const MAX_FILES: usize = 200;
const MAX_DIFF_BYTES: usize = 256 * 1024;
const MAX_UNTRACKED_BYTES: usize = 64 * 1024;
const MAX_SEARCH_FILES: usize = 24;

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct GitFileChange {
    pub path: String,
    pub status: String,
    pub staged: bool,
    pub added: usize,
    pub removed: usize,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct GitStatusSnapshot {
    pub is_repo: bool,
    pub root: String,
    pub branch: String,
    pub is_worktree: bool,
    pub files: Vec<GitFileChange>,
    pub total_added: usize,
    pub total_removed: usize,
    pub truncated: bool,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct GitFileDiff {
    pub path: String,
    pub diff: String,
    pub truncated: bool,
    pub binary: bool,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct GitWorktree {
    pub path: String,
    pub branch: String,
    pub head: String,
    pub is_main: bool,
    pub is_current: bool,
    pub dirty: bool,
}

fn git_cmd(cwd: &Path, args: &[&str]) -> Result<std::process::Output, String> {
    let mut cmd = Command::new("git");
    cmd.current_dir(cwd)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("GIT_TERMINAL_PROMPT", "0");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd.output().map_err(|_| "未找到 Git，请确认本机已安装 Git。".to_string())
}

fn display_path(path: &Path) -> String {
    let text = path.display().to_string();
    #[cfg(windows)]
    if let Some(stripped) = text.strip_prefix(r"\\?\UNC\") {
        return format!(r"\\{stripped}");
    } else if let Some(stripped) = text.strip_prefix(r"\\?\") {
        return stripped.to_string();
    }
    text
}

fn repo_root(workspace: &Path) -> Result<Option<PathBuf>, String> {
    if !workspace.is_dir() {
        return Ok(None);
    }
    let out = git_cmd(workspace, &["rev-parse", "--show-toplevel"])?;
    if !out.status.success() {
        return Ok(None);
    }
    let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if text.is_empty() {
        return Ok(None);
    }
    let root = PathBuf::from(text);
    Ok(Some(fs::canonicalize(&root).unwrap_or(root)))
}

fn validate_rel_path(rel: &str) -> Result<String, String> {
    if rel.is_empty() || rel.len() > 2048 || rel.contains('\0') || rel.contains('\\') || rel.starts_with('/') {
        return Err("文件路径无效".into());
    }
    let path = Path::new(rel);
    for comp in path.components() {
        match comp {
            Component::Normal(_) => {}
            _ => return Err("文件路径不能包含父级或根路径".into()),
        }
    }
    Ok(rel.to_string())
}

fn validate_worktree_name(name: &str) -> Result<String, String> {
    let trimmed = name.trim();
    if trimmed.is_empty()
        || trimmed.len() > 60
        || trimmed.starts_with('-')
        || trimmed.starts_with('/')
        || trimmed.ends_with('/')
        || trimmed.ends_with('.')
        || trimmed.contains("..")
        || trimmed.contains("//")
        || !trimmed.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | '/'))
    {
        return Err("Worktree 名称仅支持字母、数字、-、_、. 与 /（1-60 字符）。".into());
    }
    Ok(trimmed.to_string())
}

fn parse_numstat(bytes: &[u8], counts: &mut HashMap<String, (usize, usize)>) {
    for line in String::from_utf8_lossy(bytes).lines() {
        let mut parts = line.splitn(3, '\t');
        let (Some(a), Some(r), Some(path)) = (parts.next(), parts.next(), parts.next()) else { continue };
        let add = a.parse::<usize>().unwrap_or(0);
        let rem = r.parse::<usize>().unwrap_or(0);
        let entry = counts.entry(path.to_string()).or_default();
        entry.0 += add;
        entry.1 += rem;
    }
}

fn current_branch(root: &Path) -> String {
    if let Ok(out) = git_cmd(root, &["symbolic-ref", "--short", "HEAD"])
        && out.status.success()
    {
        let b = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if !b.is_empty() {
            return b;
        }
    }
    if let Ok(out) = git_cmd(root, &["rev-parse", "--short", "HEAD"])
        && out.status.success()
    {
        let sha = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if !sha.is_empty() {
            return format!("detached@{sha}");
        }
    }
    "HEAD".into()
}

pub fn status_for(workspace: &Path) -> Result<GitStatusSnapshot, String> {
    let Some(root) = repo_root(workspace)? else {
        return Ok(GitStatusSnapshot {
            is_repo: false,
            root: String::new(),
            branch: String::new(),
            is_worktree: false,
            files: Vec::new(),
            total_added: 0,
            total_removed: 0,
            truncated: false,
        });
    };
    let branch = current_branch(&root);
    let is_worktree = root.join(".git").is_file();

    let status_out = git_cmd(&root, &["status", "--porcelain=v1", "-z", "-uall"])?;
    if !status_out.status.success() {
        return Err("读取 Git 状态失败".into());
    }

    let mut counts: HashMap<String, (usize, usize)> = HashMap::new();
    if let Ok(out) = git_cmd(&root, &["diff", "--numstat", "--no-ext-diff"])
        && out.status.success()
    {
        parse_numstat(&out.stdout, &mut counts);
    }
    if let Ok(out) = git_cmd(&root, &["diff", "--cached", "--numstat", "--no-ext-diff"])
        && out.status.success()
    {
        parse_numstat(&out.stdout, &mut counts);
    }

    let mut files = Vec::new();
    let mut total_added = 0;
    let mut total_removed = 0;
    let mut truncated = false;

    let raw = status_out.stdout;
    let mut entries = raw.split(|&b| b == 0).peekable();
    while let Some(chunk) = entries.next() {
        if chunk.len() < 4 {
            continue;
        }
        let x = chunk[0] as char;
        let y = chunk[1] as char;
        let path = String::from_utf8_lossy(&chunk[3..]).to_string();
        // Renamed/copied records emit an extra NUL-terminated original path.
        if matches!(x, 'R' | 'C') || matches!(y, 'R' | 'C') {
            let _ = entries.next();
        }
        if path.is_empty() {
            continue;
        }
        let status = if x == '?' && y == '?' {
            "untracked"
        } else if x == 'U' || y == 'U' || (x == 'A' && y == 'A') || (x == 'D' && y == 'D') {
            "conflict"
        } else if x == 'R' || y == 'R' {
            "renamed"
        } else if x == 'A' || y == 'A' {
            "added"
        } else if x == 'D' || y == 'D' {
            "deleted"
        } else {
            "modified"
        };
        let staged = x != ' ' && x != '?';
        let (mut added, removed) = counts.get(&path).copied().unwrap_or((0, 0));
        if status == "untracked" {
            let full = root.join(&path);
            if safe_path(&root, &full)
                && let Ok(meta) = fs::symlink_metadata(&full)
                && meta.is_file()
                && meta.len() <= MAX_UNTRACKED_BYTES as u64
                && let Ok(bytes) = fs::read(&full)
                && !bytes.contains(&0)
            {
                added = String::from_utf8_lossy(&bytes).lines().count();
            }
        }
        total_added += added;
        total_removed += removed;
        if files.len() < MAX_FILES {
            files.push(GitFileChange {
                path,
                status: status.into(),
                staged,
                added,
                removed,
            });
        } else {
            truncated = true;
        }
    }

    Ok(GitStatusSnapshot {
        is_repo: true,
        root: display_path(&root),
        branch,
        is_worktree,
        files,
        total_added,
        total_removed,
        truncated,
    })
}

fn truncate_utf8(text: String, limit: usize) -> (String, bool) {
    if text.len() <= limit {
        return (text, false);
    }
    let mut end = limit;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (text[..end].to_string(), true)
}

pub fn file_diff_for(workspace: &Path, rel_path: &str) -> Result<GitFileDiff, String> {
    let rel = validate_rel_path(rel_path)?;
    let Some(root) = repo_root(workspace)? else {
        return Err("当前目录不是 Git 仓库".into());
    };
    let full = root.join(&rel);
    if !safe_path(&root, &full) {
        return Err("文件路径超出仓库范围或含符号链接".into());
    }

    let has_head = git_cmd(&root, &["rev-parse", "--verify", "HEAD"])
        .is_ok_and(|o| o.status.success());

    let diff_out = if has_head {
        git_cmd(&root, &["diff", "HEAD", "--no-ext-diff", "--no-color", "--", &rel])?
    } else {
        let cached = git_cmd(&root, &["diff", "--cached", "--no-ext-diff", "--no-color", "--", &rel])?;
        if cached.status.success() && !cached.stdout.is_empty() {
            cached
        } else {
            git_cmd(&root, &["diff", "--no-ext-diff", "--no-color", "--", &rel])?
        }
    };

    if diff_out.status.success() && !diff_out.stdout.is_empty() {
        let text = String::from_utf8_lossy(&diff_out.stdout).to_string();
        let binary = text.contains("Binary files ") && text.contains(" differ");
        let (diff, truncated) = truncate_utf8(text, MAX_DIFF_BYTES);
        return Ok(GitFileDiff { path: rel, diff, truncated, binary });
    }

    // Untracked file preview as synthetic unified diff.
    let meta = fs::symlink_metadata(&full).map_err(|_| "无法读取该文件")?;
    if !meta.is_file() {
        return Ok(GitFileDiff { path: rel, diff: String::new(), truncated: false, binary: false });
    }
    if meta.len() > MAX_UNTRACKED_BYTES as u64 {
        return Ok(GitFileDiff {
            path: rel,
            diff: String::new(),
            truncated: true,
            binary: false,
        });
    }
    let bytes = fs::read(&full).map_err(|_| "无法读取文件内容")?;
    if bytes.contains(&0) {
        return Ok(GitFileDiff { path: rel, diff: String::new(), truncated: false, binary: true });
    }
    let content = String::from_utf8_lossy(&bytes);
    let mut synthetic = format!("--- /dev/null\n+++ b/{rel}\n@@ -0,0 +1,{} @@\n", content.lines().count());
    for line in content.lines() {
        synthetic.push('+');
        synthetic.push_str(line);
        synthetic.push('\n');
    }
    let (diff, truncated) = truncate_utf8(synthetic, MAX_DIFF_BYTES);
    Ok(GitFileDiff { path: rel, diff, truncated, binary: false })
}

pub fn revert_file_in(workspace: &Path, rel_path: &str, untracked: bool) -> Result<(), String> {
    let rel = validate_rel_path(rel_path)?;
    let Some(root) = repo_root(workspace)? else {
        return Err("当前目录不是 Git 仓库".into());
    };
    let full = root.join(&rel);
    if !safe_path(&root, &full) {
        return Err("文件路径超出仓库范围或含符号链接".into());
    }
    if untracked {
        let meta = fs::symlink_metadata(&full).map_err(|_| "找不到未跟踪文件")?;
        if !meta.is_file() {
            return Err("仅支持删除普通未跟踪文件".into());
        }
        fs::remove_file(&full).map_err(|_| "删除未跟踪文件失败".to_string())?;
        return Ok(());
    }
    let has_head = git_cmd(&root, &["rev-parse", "--verify", "HEAD"])
        .is_ok_and(|o| o.status.success());
    let out = if has_head {
        git_cmd(&root, &["restore", "--source=HEAD", "--staged", "--worktree", "--", &rel])?
    } else {
        git_cmd(&root, &["rm", "--cached", "--", &rel])?
    };
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() { "撤销文件改动失败".into() } else { err });
    }
    Ok(())
}

pub fn list_worktrees_for(workspace: &Path) -> Result<Vec<GitWorktree>, String> {
    let Some(root) = repo_root(workspace)? else {
        return Ok(Vec::new());
    };
    let out = git_cmd(&root, &["worktree", "list", "--porcelain"])?;
    if !out.status.success() {
        return Err("读取 Git Worktree 列表失败".into());
    }
    let mut items = Vec::new();
    let mut path = String::new();
    let mut head = String::new();
    let mut branch = String::new();
    let mut is_first = true;

    let flush = |items: &mut Vec<GitWorktree>, path: &mut String, head: &mut String, branch: &mut String, is_first: &mut bool| {
        if path.is_empty() {
            return;
        }
        let wt_path = PathBuf::from(&*path);
        let canonical = fs::canonicalize(&wt_path).unwrap_or_else(|_| wt_path.clone());
        let is_current = canonical == root;
        let dirty = git_cmd(&canonical, &["status", "--porcelain"])
            .is_ok_and(|o| o.status.success() && !o.stdout.is_empty());
        let short_head = head.chars().take(7).collect::<String>();
        let display_branch = if branch.is_empty() {
            if short_head.is_empty() { "detached".into() } else { format!("detached@{short_head}") }
        } else {
            branch.clone()
        };
        items.push(GitWorktree {
            path: display_path(&canonical),
            branch: display_branch,
            head: short_head,
            is_main: *is_first,
            is_current,
            dirty,
        });
        *is_first = false;
        path.clear();
        head.clear();
        branch.clear();
    };

    for line in String::from_utf8_lossy(&out.stdout).lines() {
        if line.trim().is_empty() {
            flush(&mut items, &mut path, &mut head, &mut branch, &mut is_first);
        } else if let Some(rest) = line.strip_prefix("worktree ") {
            path = rest.trim().to_string();
        } else if let Some(rest) = line.strip_prefix("HEAD ") {
            head = rest.trim().to_string();
        } else if let Some(rest) = line.strip_prefix("branch ") {
            branch = rest.trim().strip_prefix("refs/heads/").unwrap_or(rest.trim()).to_string();
        }
    }
    flush(&mut items, &mut path, &mut head, &mut branch, &mut is_first);
    Ok(items)
}

pub fn create_worktree_in(base_dir: &Path, workspace: &Path, name: &str) -> Result<GitWorktree, String> {
    let clean = validate_worktree_name(name)?;
    let Some(root) = repo_root(workspace)? else {
        return Err("当前目录不是 Git 仓库，无法创建 Worktree。".into());
    };
    let repo_name = root.file_name().and_then(|s| s.to_str()).unwrap_or("repo");
    let slug = clean.replace('/', "-");
    fs::create_dir_all(base_dir).map_err(|_| "无法创建 Worktree 存储目录")?;
    let target = base_dir.join(format!("{repo_name}-{slug}"));
    if target.exists() {
        return Err("同名 Worktree 目录已存在，请换一个名称。".into());
    }
    let branch_name = format!("wt/{clean}");
    let target_str = target.to_string_lossy().to_string();
    let out = git_cmd(&root, &["worktree", "add", "-b", &branch_name, &target_str, "HEAD"])?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() { "创建 Git Worktree 失败".into() } else { err });
    }
    let canonical = fs::canonicalize(&target).unwrap_or(target);
    let head = git_cmd(&canonical, &["rev-parse", "--short", "HEAD"])
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default();
    Ok(GitWorktree {
        path: display_path(&canonical),
        branch: branch_name,
        head,
        is_main: false,
        is_current: false,
        dirty: false,
    })
}

pub fn remove_worktree_in(workspace: &Path, target_path: &str) -> Result<(), String> {
    let Some(root) = repo_root(workspace)? else {
        return Err("当前目录不是 Git 仓库".into());
    };
    let target = fs::canonicalize(Path::new(target_path)).map_err(|_| "找不到目标 Worktree 目录")?;
    let list = list_worktrees_for(&root)?;
    let entry = list
        .iter()
        .find(|w| fs::canonicalize(Path::new(&w.path)).is_ok_and(|p| p == target))
        .ok_or("目标目录不是当前仓库已注册的 Worktree")?;
    if entry.is_main {
        return Err("不能删除主仓库目录".into());
    }
    if entry.dirty {
        return Err("该 Worktree 仍有未提交改动，请先提交或回退后再移除。".into());
    }
    let target_str = display_path(&target);
    let out = git_cmd(&root, &["worktree", "remove", &target_str])?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() { "移除 Worktree 失败".into() } else { err });
    }
    Ok(())
}

pub fn list_files_for(workspace: &Path, query: &str) -> Result<Vec<String>, String> {
    if !workspace.is_dir() {
        return Ok(Vec::new());
    }
    let needle = query.trim().to_ascii_lowercase();
    if let Some(root) = repo_root(workspace)?
        && let Ok(out) = git_cmd(&root, &["ls-files", "--cached", "--others", "--exclude-standard", "-z"])
        && out.status.success()
    {
        let mut results = Vec::new();
        let mut seen = HashSet::new();
        for chunk in out.stdout.split(|&b| b == 0) {
            if chunk.is_empty() {
                continue;
            }
            let path = String::from_utf8_lossy(chunk).to_string();
            if !seen.insert(path.clone()) {
                continue;
            }
            if needle.is_empty() || path.to_ascii_lowercase().contains(&needle) {
                results.push(path);
                if results.len() >= MAX_SEARCH_FILES {
                    break;
                }
            }
        }
        return Ok(results);
    }

    // Non-git fallback: bounded shallow walk.
    let mut results = Vec::new();
    fn walk(base: &Path, dir: &Path, depth: u8, needle: &str, out: &mut Vec<String>) {
        if out.len() >= MAX_SEARCH_FILES || depth == 0 {
            return;
        }
        let Ok(entries) = fs::read_dir(dir) else { return };
        for entry in entries.flatten() {
            if out.len() >= MAX_SEARCH_FILES {
                return;
            }
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_symlink() {
                continue;
            }
            let name = entry.file_name();
            if matches!(name.to_str(), Some(".git" | "node_modules" | "target" | ".build" | "dist")) {
                continue;
            }
            let path = entry.path();
            if kind.is_dir() {
                walk(base, &path, depth - 1, needle, out);
            } else if kind.is_file()
                && let Ok(rel) = path.strip_prefix(base)
            {
                let text = rel.to_string_lossy().replace('\\', "/");
                if needle.is_empty() || text.to_ascii_lowercase().contains(needle) {
                    out.push(text);
                }
            }
        }
    }
    walk(workspace, workspace, 4, &needle, &mut results);
    Ok(results)
}

#[tauri::command]
pub async fn git_workspace_status(workspace: String) -> Result<GitStatusSnapshot, String> {
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || status_for(&dir))
        .await
        .map_err(|_| "读取 Git 状态失败".to_string())?
}

#[tauri::command]
pub async fn git_file_diff(workspace: String, path: String) -> Result<GitFileDiff, String> {
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || file_diff_for(&dir, &path))
        .await
        .map_err(|_| "读取文件 Diff 失败".to_string())?
}

#[tauri::command]
pub async fn git_revert_file(workspace: String, path: String, untracked: bool) -> Result<(), String> {
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || revert_file_in(&dir, &path, untracked))
        .await
        .map_err(|_| "撤销文件改动失败".to_string())?
}

#[tauri::command]
pub async fn git_list_worktrees(workspace: String) -> Result<Vec<GitWorktree>, String> {
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || list_worktrees_for(&dir))
        .await
        .map_err(|_| "读取 Worktree 列表失败".to_string())?
}

#[tauri::command]
pub async fn git_create_worktree(app: tauri::AppHandle, workspace: String, name: String) -> Result<GitWorktree, String> {
    let base = app.path().app_config_dir().map_err(|e| e.to_string())?.join("worktrees");
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || create_worktree_in(&base, &dir, &name))
        .await
        .map_err(|_| "创建 Worktree 失败".to_string())?
}

#[tauri::command]
pub async fn git_remove_worktree(workspace: String, target_path: String) -> Result<(), String> {
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || remove_worktree_in(&dir, &target_path))
        .await
        .map_err(|_| "移除 Worktree 失败".to_string())?
}

#[tauri::command]
pub async fn git_list_files(workspace: String, query: String) -> Result<Vec<String>, String> {
    let dir = PathBuf::from(workspace);
    tauri::async_runtime::spawn_blocking(move || list_files_for(&dir, &query))
        .await
        .map_err(|_| "搜索工作区文件失败".to_string())?
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    fn init_repo() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("workbench-git-{}", Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        assert!(git_cmd(&dir, &["init", "-b", "main"]).unwrap().status.success());
        assert!(git_cmd(&dir, &["config", "user.email", "test@workbench.local"]).unwrap().status.success());
        assert!(git_cmd(&dir, &["config", "user.name", "Workbench Test"]).unwrap().status.success());
        assert!(git_cmd(&dir, &["config", "core.autocrlf", "false"]).unwrap().status.success());
        fs::write(dir.join("hello.txt"), "line1\nline2\n").unwrap();
        assert!(git_cmd(&dir, &["add", "hello.txt"]).unwrap().status.success());
        assert!(git_cmd(&dir, &["commit", "-m", "initial"]).unwrap().status.success());
        dir
    }

    #[test]
    fn status_diff_revert_and_file_search_work_safely() {
        let repo = init_repo();
        fs::write(repo.join("hello.txt"), "line1\nchanged\nline3\n").unwrap();
        fs::write(repo.join("notes.md"), "# draft\nhello\n").unwrap();

        let status = status_for(&repo).unwrap();
        assert!(status.is_repo);
        assert_eq!(status.branch, "main");
        assert!(!status.is_worktree);
        assert_eq!(status.files.len(), 2);
        assert!(status.files.iter().any(|f| f.path == "hello.txt" && f.status == "modified" && f.added == 2 && f.removed == 1));
        assert!(status.files.iter().any(|f| f.path == "notes.md" && f.status == "untracked" && f.added == 2));

        let diff = file_diff_for(&repo, "hello.txt").unwrap();
        assert!(diff.diff.contains("-line2") && diff.diff.contains("+changed"));
        let untracked_diff = file_diff_for(&repo, "notes.md").unwrap();
        assert!(untracked_diff.diff.contains("+# draft"));

        // Path traversal is rejected before touching git or filesystem.
        assert!(file_diff_for(&repo, "../secret").is_err());
        assert!(revert_file_in(&repo, "../secret", false).is_err());

        // File search powers @file mentions.
        let found = list_files_for(&repo, "not").unwrap();
        assert_eq!(found, vec!["notes.md"]);

        // Revert both tracked and untracked files cleanly.
        revert_file_in(&repo, "hello.txt", false).unwrap();
        revert_file_in(&repo, "notes.md", true).unwrap();
        assert_eq!(fs::read_to_string(repo.join("hello.txt")).unwrap().replace("\r\n", "\n"), "line1\nline2\n");
        assert!(!repo.join("notes.md").exists());
        assert!(status_for(&repo).unwrap().files.is_empty());

        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn worktrees_create_detect_dirty_and_refuse_unsafe_removal() {
        let repo = init_repo();
        let wt_base = std::env::temp_dir().join(format!("workbench-wt-{}", Uuid::new_v4()));

        assert!(create_worktree_in(&wt_base, &repo, "../escape").is_err());
        assert!(create_worktree_in(&wt_base, &repo, "-flag").is_err());

        let wt = create_worktree_in(&wt_base, &repo, "feature-a").unwrap();
        assert_eq!(wt.branch, "wt/feature-a");
        assert!(!wt.is_main && !wt.dirty);

        let wt_status = status_for(Path::new(&wt.path)).unwrap();
        assert!(wt_status.is_worktree);
        assert_eq!(wt_status.branch, "wt/feature-a");

        // Dirty worktree refuses removal to prevent losing agent edits.
        fs::write(Path::new(&wt.path).join("hello.txt"), "agent edit\n").unwrap();
        assert!(remove_worktree_in(&repo, &wt.path).is_err());

        // Main worktree can never be removed.
        assert!(remove_worktree_in(&repo, &repo.to_string_lossy()).is_err());

        // After reverting, clean worktree removes cleanly.
        revert_file_in(Path::new(&wt.path), "hello.txt", false).unwrap();
        remove_worktree_in(&repo, &wt.path).unwrap();
        assert_eq!(list_worktrees_for(&repo).unwrap().len(), 1);

        let _ = fs::remove_dir_all(&repo);
        let _ = fs::remove_dir_all(&wt_base);
    }
}
