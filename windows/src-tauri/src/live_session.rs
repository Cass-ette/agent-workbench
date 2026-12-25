//! A verified projection of a single live Codex terminal. Paths and process
//! identities stay in the backend; callers only select an existing tab.
#![cfg_attr(not(windows), allow(dead_code))]
use crate::{AppState, TerminalHandle, history, transcript};
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock, Weak},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[derive(Clone, Serialize)]
pub(crate) struct Conversation {
    id: String,
    #[serde(flatten)]
    snapshot: transcript::Snapshot,
}

#[derive(Default)]
pub(crate) struct View {
    projection: Mutex<Option<(Conversation, Option<String>)>>,
    pub(super) watch: OnceLock<Watch>,
    pub(super) submitting: Mutex<()>,
    foreground: Mutex<Option<Instant>>,
}

impl Conversation {
    fn reply_since(&self, opened: SystemTime) -> Option<String> {
        let opened = opened
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64();
        self.snapshot
            .messages
            .iter()
            .rev()
            .find(|m| m.role == "assistant" && m.timestamp.is_some_and(|time| time >= opened))
            .map(|m| format!("{:x}", Sha256::digest(m.id.as_bytes())))
    }

    fn page(&self, tab: &str, if_revision: &str, controls: bool, reply: Option<&String>) -> Value {
        let snapshot = &self.snapshot;
        let mut remaining = 48 * 1024;
        let mut messages = Vec::new();
        for msg in snapshot.messages.iter().rev().take(64) {
            if msg.text.len() > remaining {
                break;
            }
            remaining -= msg.text.len();
            messages.push(json!({"role":msg.role, "text":msg.text}));
        }
        messages.reverse();
        let mut value = json!({
            "session_id":tab, "available":true, "phase":snapshot.phase,
            "can_send":controls && crate::terminal_queue::check_phase(&snapshot.phase).is_ok(),
            "truncated":messages.len()<snapshot.messages.len(), "messages":messages
        });
        if let Some(reply) = reply {
            value["reply_id"] = json!(reply);
        }
        // Bind even identical public pages to the exact private thread and last item.
        let bound = json!([self.id, snapshot.messages.last().map(|m| &m.id), value]);
        let revision = format!("{:x}", Sha256::digest(bound.to_string().as_bytes()));
        if revision == if_revision {
            if let Some(fields) = value.as_object_mut() {
                fields.remove("messages");
            }
            value["unchanged"] = json!(true);
        }
        value["revision"] = json!(revision);
        value
    }

    fn require_revision(
        &self,
        tab: &str,
        revision: &str,
        reply: Option<&String>,
    ) -> Result<(), String> {
        let page = self.page(tab, "", true, reply);
        if page["can_send"] != true || page["revision"] != revision {
            return Err("电脑对话已更新或暂停，请刷新核对后再发送。".into());
        }
        Ok(())
    }
}

impl View {
    pub(super) fn bookmark_thread(&self) -> Option<String> {
        let projection = self.projection.try_lock().ok()?;
        projection.as_ref().map(|(conversation, _)| conversation.id.clone())
    }

    pub(super) fn remote(
        &self,
        tab: &str,
        if_revision: &str,
        controls: bool,
    ) -> Result<Value, String> {
        *self.foreground.lock().map_err(|_| "对话状态不可用")? = Some(Instant::now());
        let guard = self.projection.lock().map_err(|_| "对话状态不可用")?;
        let Some((conversation, reply)) = guard.as_ref() else {
            return Ok(json!({"session_id":tab, "available":false}));
        };
        Ok(conversation.page(tab, if_revision, controls, reply.as_ref()))
    }

    pub(super) fn remote_thread(&self, tab: &str, revision: &str) -> Result<String, String> {
        let guard = self.projection.lock().map_err(|_| "对话状态不可用")?;
        let (conversation, reply) = guard.as_ref().ok_or("尚未确认当前会话")?;
        conversation.require_revision(tab, revision, reply.as_ref())?;
        Ok(conversation.id.clone())
    }

    pub fn annotate(&self, row: &mut Value) {
        if row["running"] != true {
            return;
        }
        let Ok(guard) = self.projection.lock() else {
            return;
        };
        let Some((conversation, reply)) = guard.as_ref() else {
            return;
        };
        row["phase"] = json!(conversation.snapshot.phase);
        if let Some(id) = reply {
            row["reply_id"] = json!(id);
        }
        if let Some(time) = conversation.snapshot.last_activity {
            row["last_activity"] =
                json!(time.max(row["last_activity"].as_f64().unwrap_or_default()));
        }
    }

    fn publish(&self, conversation: Option<Conversation>, opened: SystemTime) {
        let next = conversation.map(|c| {
            let reply = c.reply_since(opened);
            (c, reply)
        });
        if let Ok(mut view) = self.projection.lock() {
            *view = next;
        }
    }
}

#[tauri::command]
pub(crate) fn codex_transcript(
    session_id: String,
    state: tauri::State<'_, AppState>,
) -> Option<Conversation> {
    let handle = state.terminals.lock().ok()?.get(&session_id)?.clone();
    *handle.conversation.foreground.lock().ok()? = Some(Instant::now());
    let view = handle.conversation.projection.lock().ok()?;
    view.as_ref().map(|(conversation, _)| conversation.clone())
}

pub(crate) fn system_home() -> Option<PathBuf> {
    std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| std::env::var_os("USERPROFILE").map(|home| PathBuf::from(home).join(".codex")))
}

#[derive(Clone)]
pub(crate) struct Watch {
    pub(super) home: PathBuf,
    pub(super) workspace: PathBuf,
    source: Option<String>,
    fork: bool,
    opened: SystemTime,
}

fn plain(path: &Path) -> Option<fs::Metadata> {
    let meta = fs::symlink_metadata(path).ok()?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 {
            return None;
        } // Includes directory junctions.
    }
    (!meta.is_symlink()).then_some(meta)
}

impl Watch {
    pub(super) fn original_id(&self) -> Option<&str> {
        if self.fork { None } else { self.source.as_deref() }
    }

    #[cfg(windows)]
    pub(super) fn current_id(&self, handle: &TerminalHandle) -> Option<String> {
        let identity = || handle.job.try_lock().ok()?.codex_identity();
        let owner = identity()?;
        let current = self.read(&mut transcript::Reader::default(), |path| opened_by(path, owner))?;
        (identity() == Some(owner)).then_some(current.id)
    }

    #[cfg(not(windows))]
    pub(super) fn current_id(&self, _: &TerminalHandle) -> Option<String> { None }

    pub fn new(home: PathBuf, workspace: PathBuf, source: Option<&str>, fork: bool) -> Self {
        Self {
            home,
            workspace,
            source: source.map(str::to_owned),
            fork,
            opened: SystemTime::now(),
        }
    }

    pub fn start(self, terminal: Weak<TerminalHandle>) {
        #[cfg(windows)]
        {
            let Some(handle) = terminal.upgrade() else {
                return;
            };
            let _ = handle.conversation.watch.set(self.clone());
            drop(handle);
            // Never hold the job or terminal registry lock during filesystem I/O.
            let _ = std::thread::Builder::new()
                .name("codex-view".into())
                .spawn(move || {
                    let mut reader = transcript::Reader::default();
                    while let Some(handle) = terminal.upgrade() {
                        let identity = || handle.job.try_lock().ok()?.codex_identity();
                        let value = identity().and_then(|process| {
                            let result = self.read(&mut reader, |path| opened_by(path, process))?;
                            (identity() == Some(process)).then_some(result)
                        });
                        if value.is_none() {
                            reader = transcript::Reader::default();
                        }
                        handle.conversation.publish(value, self.opened);
                        drop(handle);
                        // Only shorten the polling interval while the transcript is visible.
                        for _ in 0..5 {
                            std::thread::sleep(Duration::from_millis(600));
                            let Some(handle) = terminal.upgrade() else {
                                return;
                            };
                            if handle.conversation.foreground.lock().is_ok_and(|v| {
                                v.is_some_and(|t| t.elapsed() < Duration::from_secs(2))
                            }) {
                                break;
                            }
                        }
                    }
                });
        }
        #[cfg(not(windows))]
        let _ = terminal;
    }

    #[cfg(windows)]
    pub(super) fn verify(
        &self,
        handle: &TerminalHandle,
        thread_id: &str,
        remote: Option<(&str, &str)>,
    ) -> Result<(), String> {
        let identity = || handle.job.try_lock().ok()?.codex_identity();
        let owner = identity().ok_or("未确认原终端进程，消息未发送。")?;
        let current = self
            .read(&mut transcript::Reader::default(), |path| {
                opened_by(path, owner)
            })
            .filter(|row| row.id == thread_id && identity() == Some(owner))
            .ok_or("原终端已切换会话或无法确认，消息未发送。")?;
        crate::terminal_queue::check_phase(&current.snapshot.phase)?;
        if let Some((tab, revision)) = remote {
            current.require_revision(tab, revision, current.reply_since(self.opened).as_ref())?;
        }
        Ok(())
    }

    fn candidates(
        &self,
        root: &Path,
        depth: usize,
        candidates: &mut Vec<(PathBuf, String)>,
    ) -> Option<()> {
        let entries = fs::read_dir(root).ok()?;
        for entry in entries {
            let path = entry.ok()?.path();
            let Some(meta) = plain(&path) else { continue };
            if meta.is_dir() && depth > 0 {
                self.candidates(&path, depth - 1, candidates)?;
                continue;
            }
            if !meta.is_file() || path.extension().is_none_or(|ext| ext != "jsonl") {
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if !stem.starts_with("rollout-") {
                continue;
            }
            let Some(id) = stem.get(stem.len().saturating_sub(36)..) else {
                continue;
            };
            if !uuid::Uuid::parse_str(id).is_ok_and(|value| value.to_string() == id) {
                continue;
            }
            if let Some(source) = &self.source {
                if (source == id) == self.fork {
                    continue;
                }
            }
            // Creation time only bounds the search for new sessions. It never
            // associates a tab with a file; that always requires the OS owner.
            if self.new_only()
                && meta.created().is_ok_and(|created| {
                    self.opened
                        .duration_since(created)
                        .is_ok_and(|age| age > Duration::from_secs(2))
                })
            {
                continue;
            }
            if history::branch_usage_context(&self.home, &path).0 {
                continue;
            }
            if candidates.len() == 32 {
                return None;
            }
            candidates.push((path.clone(), id.to_owned()));
        }
        Some(())
    }

    fn new_only(&self) -> bool {
        self.fork || self.source.is_none()
    }

    fn read(
        &self,
        reader: &mut transcript::Reader,
        mut owns: impl FnMut(&Path) -> Option<bool>,
    ) -> Option<Conversation> {
        let root = self.home.join("sessions");
        if !plain(&self.home)?.is_dir() || !plain(&root)?.is_dir() {
            return None;
        }
        let mut candidates = Vec::new();
        self.candidates(&root, 3, &mut candidates)?;
        let mut owned = None;
        for (path, id) in candidates {
            if !owns(&path)? {
                continue;
            }
            if owned.is_some() {
                return None;
            }
            owned = Some((path, id));
        }
        let (path, id) = owned?;
        let (header_id, cwd) = transcript::metadata(&path)?;
        if header_id != id || !history::same_workspace(&cwd, &self.workspace) {
            return None;
        }
        let snapshot = reader.read(&path, &id).ok()?;
        Some(Conversation { id, snapshot })
    }
}

/// Restart Manager reports the open file's users with both PID and process
/// creation time. Only query the specific local rollout, never restart a process.
#[cfg(windows)]
fn opened_by(path: &Path, identity: (u32, u32, u32)) -> Option<bool> {
    use std::{os::windows::ffi::OsStrExt, ptr};
    use windows_sys::Win32::System::RestartManager::{
        CCH_RM_SESSION_KEY, RM_PROCESS_INFO, RmEndSession, RmGetList, RmRegisterResources,
        RmStartSession,
    };
    struct Registration(u32);
    impl Drop for Registration {
        fn drop(&mut self) {
            unsafe {
                RmEndSession(self.0);
            }
        }
    }
    let mut key = [0u16; CCH_RM_SESSION_KEY as usize + 1];
    let mut handle = 0;
    if unsafe { RmStartSession(&mut handle, 0, key.as_mut_ptr()) } != 0 {
        return None;
    }
    let registration = Registration(handle);
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
    let files = [wide.as_ptr()];
    if unsafe {
        RmRegisterResources(
            registration.0,
            1,
            files.as_ptr(),
            0,
            ptr::null(),
            0,
            ptr::null(),
        )
    } != 0
    {
        return None;
    }
    let mut rows = vec![RM_PROCESS_INFO::default(); 16];
    let (mut needed, mut count, mut reasons) = (0, rows.len() as u32, 0);
    if unsafe {
        RmGetList(
            registration.0,
            &mut needed,
            &mut count,
            rows.as_mut_ptr(),
            &mut reasons,
        )
    } != 0
    {
        return None;
    }
    Some(rows.get(..count as usize)?.iter().any(|row| {
        let t = row.Process.ProcessStartTime;
        (row.Process.dwProcessId, t.dwHighDateTime, t.dwLowDateTime) == identity
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use uuid::Uuid;

    struct Fixture(PathBuf);
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    impl Fixture {
        fn new() -> Self {
            let root = std::env::temp_dir().join(Uuid::new_v4().to_string());
            fs::create_dir_all(root.join("sessions/2026/12/12")).unwrap();
            Self(root)
        }
        fn watch(&self, source: Option<&str>, fork: bool) -> Watch {
            Watch::new(self.0.clone(), self.0.clone(), source, fork)
        }
        fn rollout(&self, text: &str) -> (PathBuf, String) {
            let id = Uuid::new_v4().to_string();
            let path = self
                .0
                .join("sessions/2026/12/12")
                .join(format!("rollout-test-{id}.jsonl"));
            let mut file = fs::File::create(&path).unwrap();
            writeln!(
                file,
                "{}",
                json!({"type":"session_meta","payload":{"id":id,"cwd":self.0}})
            )
            .unwrap();
            writeln!(
                file,
                "{}",
                json!({"type":"event_msg","timestamp":"2025-01-01T00:00:00Z",
                "payload":{"type":"agent_message","message":text}})
            )
            .unwrap();
            (path, id)
        }
    }

    #[test]
    fn remote_conversation_is_bounded_and_revision_belongs_to_one_tab() {
        let view = View::default();
        assert_eq!(
            view.remote("one", "", false).unwrap(),
            json!({"session_id":"one","available":false})
        );
        let mut conversation = Conversation {
            id: "private-rollout".into(),
            snapshot: transcript::Snapshot::default(),
        };
        for i in 0..80 {
            conversation.snapshot.messages.push(transcript::Message {
                id: format!("private-rollout:{i}"),
                role: "assistant".into(),
                text: i.to_string(),
                timestamp: Some(10.0),
            });
        }
        view.publish(Some(conversation.clone()), UNIX_EPOCH);
        let page = view.remote("one", "", false).unwrap();
        let revision = page["revision"].as_str().unwrap();
        assert_eq!(page["messages"].as_array().unwrap().len(), 64);
        assert_eq!(page["messages"][0], json!({"role":"assistant","text":"16"}));
        assert_eq!(page["messages"][63]["text"], "79");
        assert_eq!(page["truncated"], true);
        assert!(!page.to_string().contains("private-rollout"));
        let mut row = json!({"running":true});
        view.annotate(&mut row);
        assert_eq!(row["reply_id"], page["reply_id"]);
        assert!(row.get("thread_id").is_none());
        assert_eq!(view.bookmark_thread().as_deref(), Some("private-rollout"));
        let unchanged = view.remote("one", revision, false).unwrap();
        assert_eq!(unchanged["unchanged"], true);
        assert!(unchanged.get("messages").is_none());
        assert_ne!(
            view.remote("two", revision, false).unwrap()["revision"],
            revision
        );
        conversation.snapshot.phase = "completed".into();
        view.publish(Some(conversation.clone()), UNIX_EPOCH);
        assert_ne!(
            view.remote("one", revision, false).unwrap()["revision"],
            revision
        );
        for msg in &mut conversation.snapshot.messages {
            msg.text = "中文".repeat(2_500);
        }
        view.publish(Some(conversation), UNIX_EPOCH);
        assert_eq!(
            view.remote("one", revision, false).unwrap()["messages"]
                .as_array()
                .unwrap()
                .len(),
            3
        );
        view.publish(None, UNIX_EPOCH);
        assert_eq!(
            view.remote("one", revision, false).unwrap()["available"],
            false
        );
    }

    #[test]
    fn remote_sender_requires_the_current_thread_message_lease_and_phase() {
        let view = View::default();
        let mut conversation = Conversation {
            id: "private-one".into(),
            snapshot: transcript::Snapshot {
                phase: "completed".into(),
                messages: vec![transcript::Message {
                    id: "private-message".into(),
                    role: "user".into(),
                    text: "same".into(),
                    timestamp: None,
                }],
                ..Default::default()
            },
        };
        view.publish(Some(conversation.clone()), UNIX_EPOCH);
        let revision = view.remote("tab", "", true).unwrap()["revision"]
            .as_str()
            .unwrap()
            .to_string();
        assert_eq!(view.remote_thread("tab", &revision).unwrap(), "private-one");
        let read_only = view.remote("tab", &revision, false).unwrap();
        assert_eq!(read_only["can_send"], false);
        assert!(!read_only.to_string().contains("private"));
        assert!(
            view.remote_thread("tab", read_only["revision"].as_str().unwrap())
                .is_err()
        );
        assert!(view.remote_thread("another", &revision).is_err());
        conversation.id = "private-two".into();
        view.publish(Some(conversation.clone()), UNIX_EPOCH);
        assert!(view.remote_thread("tab", &revision).is_err());
        conversation.id = "private-one".into();
        conversation.snapshot.messages[0].id = "private-later".into();
        view.publish(Some(conversation.clone()), UNIX_EPOCH);
        assert!(view.remote_thread("tab", &revision).is_err());
        conversation.snapshot.phase = "interrupted".into();
        view.publish(Some(conversation), UNIX_EPOCH);
        let paused = view.remote("tab", "", true).unwrap();
        assert_eq!(paused["can_send"], false);
        assert!(
            view.remote_thread("tab", paused["revision"].as_str().unwrap())
                .is_err()
        );
    }

    #[test]
    fn same_directory_never_selects_by_age_or_name() {
        let fixture = Fixture::new();
        let watch = fixture.watch(None, false);
        let (a, _) = fixture.rollout("first");
        let (b, _) = fixture.rollout("second");
        let mut reader = transcript::Reader::default();
        let first = watch.read(&mut reader, |path| Some(path == a)).unwrap();
        let second = watch.read(&mut reader, |path| Some(path == b)).unwrap();
        assert_eq!(first.snapshot.messages[0].text, "first");
        assert_eq!(second.snapshot.messages[0].text, "second");
        assert!(watch.read(&mut reader, |_| Some(true)).is_none());
        assert!(watch.read(&mut reader, |_| Some(false)).is_none());
        assert!(watch.read(&mut reader, |_| None).is_none());
        let other = Fixture::new();
        let wrong_cwd = Watch::new(fixture.0.clone(), other.0.clone(), None, false);
        assert!(wrong_cwd.read(&mut reader, |p| Some(p == a)).is_none());
    }

    #[test]
    fn resume_and_fork_do_not_share_source_or_unread() {
        let fixture = Fixture::new();
        let (original, id) = fixture.rollout("old reply");
        let resume = fixture.watch(Some(&id), false);
        let branch = fixture.watch(Some(&id), true);
        let (copy, copy_id) = fixture.rollout("other");
        let mut reader = transcript::Reader::default();
        assert!(resume.read(&mut reader, |p| Some(p == copy)).is_none());
        assert!(branch.read(&mut reader, |p| Some(p == original)).is_none());
        assert_eq!(
            branch.read(&mut reader, |p| Some(p == copy)).unwrap().id,
            copy_id
        );
        let view = View::default();
        let mut row = json!({"running":true});
        view.publish(
            resume.read(&mut reader, |p| Some(p == original)),
            resume.opened,
        );
        view.annotate(&mut row);
        assert!(row.get("reply_id").is_none());
        let mut file = fs::OpenOptions::new().append(true).open(&original).unwrap();
        writeln!(
            file,
            "{}",
            json!({"type":"event_msg","timestamp":"2099-01-01T00:00:00Z",
            "payload":{"type":"agent_message","message":"new reply"}})
        )
        .unwrap();
        view.publish(
            resume.read(&mut reader, |p| Some(p == original)),
            resume.opened,
        );
        view.annotate(&mut row);
        assert!(row["reply_id"].is_string());
        assert!(!row.to_string().contains("new reply"));
        assert!(!row.to_string().contains("rollout-"));
        fs::copy(&copy, &original).unwrap();
        assert!(resume.read(&mut reader, |p| Some(p == original)).is_none());
    }

    #[cfg(windows)]
    #[test]
    fn hold_fixture() {
        let Some(file) = std::env::var_os("AW_TEST_FIXTURE_ROLLOUT") else {
            return;
        };
        if let Some(started) = std::env::var_os("AW_TEST_FIXTURE_STARTED") {
            fs::write(started, std::process::id().to_string()).unwrap();
        }
        let _writer = fs::OpenOptions::new().append(true).open(file).unwrap();
        eprintln!("fixture rollout is open");
        if let Some(ready) = std::env::var_os("AW_TEST_FIXTURE_READY") {
            fs::write(ready, std::process::id().to_string()).unwrap();
        }
        std::thread::sleep(Duration::from_secs(90));
    }

    #[cfg(windows)]
    #[test]
    fn windows_conpty_powershell_publishes_only_its_live_rollout() {
        use std::{io::Read, sync::Arc, thread, time::Instant};

        // Bound the entire exercise, including synchronous ClosePseudoConsole.
        let task = thread::spawn(|| {
            let fixture = Fixture::new();
            let executable = fixture.0.join("test cli").join("codex.exe");
            fs::create_dir(executable.parent().unwrap()).unwrap();
            fs::copy(std::env::current_exe().unwrap(), &executable).unwrap();
            let watch = fixture.watch(None, false);
            let (file, expected) = fixture.rollout("当前会话");
            let _decoy = fixture.rollout("同一项目的其他会话");
            let ready = fixture.0.join("opened.ready");
            let mut shell = portable_pty::CommandBuilder::new("powershell.exe");
            shell.cwd(&fixture.0);
            shell.env("AW_TEST_FIXTURE_ROLLOUT", &file);
            shell.env("AW_TEST_FIXTURE_READY", &ready);
            let command = format!(
                "& {} '--exact' 'live_session::tests::hold_fixture' '--nocapture'",
                crate::quote_powershell(&executable.to_string_lossy())
            );
            let (handle, reader, mut child) =
                crate::spawn_terminal(shell, &command, false, false).unwrap();
            let terminal = Arc::new(handle);
            let responder = Arc::clone(&terminal);
            let output = thread::spawn(move || {
                let mut reader = crate::conpty::after_startup(reader, &responder.writer);
                let mut output = Vec::new();
                let mut buffer = [0u8; 4096];
                // Continue draining while ConPTY closes. Retain only bounded diagnostics.
                while let Ok(n) = reader.read(&mut buffer) {
                    if n == 0 {
                        break;
                    }
                    let keep = n.min(8192 - output.len());
                    output.extend_from_slice(&buffer[..keep]);
                }
                output
            });
            watch.start(Arc::downgrade(&terminal));
            let deadline = Instant::now() + Duration::from_secs(25);
            let mut observed = None;
            while Instant::now() < deadline && child.try_wait().unwrap().is_none() {
                if let Some((conversation, _)) =
                    terminal.conversation.projection.lock().unwrap().as_ref()
                {
                    observed = Some((
                        conversation.id.clone(),
                        conversation
                            .snapshot
                            .messages
                            .first()
                            .map(|m| m.text.clone()),
                    ));
                    break;
                }
                thread::sleep(Duration::from_millis(100));
            }

            // TerminateJobObject itself sets a nonzero exit status. Only report
            // an early exit if the shell actually quit before teardown.
            let early_exit = child.try_wait().unwrap().map(|s| s.exit_code());
            let identity = terminal.job.lock().unwrap().codex_identity();
            terminal.stop().unwrap();
            child.wait().unwrap();
            terminal.close_pty();
            let output = output.join().unwrap();
            assert_eq!(
                observed,
                Some((expected, Some("当前会话".to_owned()))),
                "early_exit={early_exit:?}, ready={:?}, owner={identity:?}, output={:?}",
                fs::read_to_string(ready),
                String::from_utf8_lossy(&output),
            );
            assert!(terminal.job.lock().unwrap().codex_identity().is_none());
        });
        let deadline = Instant::now() + Duration::from_secs(45);
        while !task.is_finished() {
            assert!(
                Instant::now() < deadline,
                "ConPTY startup or cleanup timed out"
            );
            thread::sleep(Duration::from_millis(100));
        }
        task.join().unwrap();
    }

    #[cfg(windows)]
    #[test]
    fn windows_jobs_bind_only_their_own_rollout() {
        let fixture = Fixture::new();
        let executable = fixture.0.join("codex.exe");
        fs::copy(std::env::current_exe().unwrap(), &executable).unwrap();
        let watch = fixture.watch(None, false);
        let (first, a) = fixture.rollout("甲");
        let (second, b) = fixture.rollout("乙");
        let first_started = fixture.0.join("first.started");
        let second_started = fixture.0.join("second.started");
        let first_ready = fixture.0.join("first.ready");
        let second_ready = fixture.0.join("second.ready");
        let spawn = |file: &Path, started: &Path, ready: &Path| {
            let mut job = crate::terminal_job::TerminalJob::new().unwrap();
            let mut child = std::process::Command::new(&executable)
                .args(["hold_fixture", "--nocapture"])
                .current_dir(&fixture.0)
                .env("AW_TEST_FIXTURE_ROLLOUT", file)
                .env("AW_TEST_FIXTURE_STARTED", started)
                .env("AW_TEST_FIXTURE_READY", ready)
                .spawn()
                .unwrap();
            job.attach(&child).unwrap();
            (job, child)
        };
        let mut one = spawn(&first, &first_started, &first_ready);
        let mut two = spawn(&second, &second_started, &second_ready);
        let ready_deadline = std::time::Instant::now() + Duration::from_secs(20);
        while std::time::Instant::now() < ready_deadline
            && !(first_ready.exists() && second_ready.exists())
        {
            std::thread::sleep(Duration::from_millis(100));
        }

        let one_identity = one.0.codex_identity();
        let two_identity = two.0.codex_identity();
        let one_restart_manager = one_identity.map(|owner| opened_by(&first, owner));
        let two_restart_manager = two_identity.map(|owner| opened_by(&second, owner));
        let mut ids = Vec::new();
        for (handle, expected) in [(&one.0, &a), (&two.0, &b)] {
            let mut reader = transcript::Reader::default();
            let deadline = std::time::Instant::now() + Duration::from_secs(12);
            while std::time::Instant::now() < deadline {
                let identity = handle.codex_identity();
                if let Some(owner) = identity {
                    if let Some(result) = watch.read(&mut reader, |p| opened_by(p, owner)) {
                        ids.push((result.id, expected.clone()));
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        }
        one.0.terminate_and_wait().unwrap();
        let _ = one.1.wait();
        two.0.terminate_and_wait().unwrap();
        let _ = two.1.wait();
        assert_eq!(
            ids,
            vec![(a.clone(), a), (b.clone(), b)],
            "started={:?}/{:?}; ready={:?}/{:?}; job identities={:?}/{:?}; Restart Manager={:?}/{:?}; exit={:?}/{:?}",
            fs::read_to_string(first_started),
            fs::read_to_string(second_started),
            fs::read_to_string(first_ready),
            fs::read_to_string(second_ready),
            one_identity,
            two_identity,
            one_restart_manager,
            two_restart_manager,
            one.1.try_wait().unwrap().map(|status| status.code()),
            two.1.try_wait().unwrap().map(|status| status.code()),
        );
    }
}
