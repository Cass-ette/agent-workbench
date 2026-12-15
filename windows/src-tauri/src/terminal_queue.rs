//! Standalone Codex TUIs consume a shared queue under CODEX_HOME. The helper
//! only appends one item. It never resumes a thread or writes shell input.
#![cfg_attr(not(windows), allow(dead_code))]
use crate::{AppState, TerminalHandle, history, remote::Replay};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read, Write},
    path::Path,
    sync::Arc,
};
use uuid::Uuid;

const UNCERTAIN: &str = "无法确认是否已排队，请先在原终端核对，避免重复发送。";
const UNAVAILABLE: &str = "无法连接 Codex 消息队列，请切回终端检查 CLI 版本。";

#[tauri::command]
pub(crate) async fn codex_queue_message(
    state: tauri::State<'_, AppState>,
    session_id: String,
    thread_id: String,
    input_id: String,
    text: String,
    attachments: Option<Vec<String>>,
) -> Result<Value, String> {
    let handle = state
        .terminals
        .lock()
        .map_err(|_| "终端状态不可用")?
        .get(&session_id)
        .cloned()
        .ok_or("终端已关闭，消息未发送。")?;
    let request = Submission {
        thread_id,
        input_id,
        text,
        attachments: attachments.unwrap_or_default(),
    };
    request.validate()?;
    tauri::async_runtime::spawn_blocking(move || submit(handle, request, None))
        .await
        .map_err(|_| UNCERTAIN)?
}

struct Remote {
    client: String,
    tab: String,
    revision: String,
}

impl Remote {
    fn binding(&self) -> (&str, &str) {
        (&self.tab, &self.revision)
    }
}

pub(super) fn remote_send(
    handle: Arc<TerminalHandle>,
    tab: &str,
    client: &str,
    payload: &Value,
    attachments: Vec<String>,
) -> Result<Value, String> {
    let revision = payload["revision"]
        .as_str()
        .ok_or("缺少对话版本，请刷新。")?;
    let thread_id = handle.conversation.remote_thread(tab, revision)?;
    let token = payload["input_id"].as_str().ok_or("未提供消息标识")?;
    let request = Submission {
        thread_id,
        input_id: Uuid::parse_str(token)
            .map_err(|_| "消息标识无效")?
            .to_string(),
        attachments,
        text: payload["text"].as_str().ok_or("消息内容无效")?.to_owned(),
    };
    request.validate()?;
    let sender = Remote {
        client: client.to_owned(),
        tab: tab.to_owned(),
        revision: revision.to_owned(),
    };
    submit(handle, request, Some(sender))?;
    Ok(json!({"session_id":tab,"input_id":token,"queued":true}))
}

// Check immediately before writing, after the helper handshake and fresh
// rollout verification. Losing the lease must cancel even a pending send.
fn authorize(
    replay: &mut Replay,
    controller: Option<&Remote>,
    input_id: &str,
) -> Result<(), String> {
    if let Some(remote) = controller {
        if !replay.require_control(&remote.client, Some(input_id))? {
            return Err("此消息已经提交，请刷新对话。".into());
        }
    } else if replay.has_remote_control() {
        return Err("移动端正在控制，请先在原终端收回控制。".into());
    }
    Ok(())
}

struct Submission {
    thread_id: String,
    input_id: String,
    text: String,
    attachments: Vec<String>,
}

impl Submission {
    fn validate(&self) -> Result<(), String> {
        for id in [&self.thread_id, &self.input_id] {
            if !Uuid::parse_str(id).is_ok_and(|v| v.to_string() == *id) {
                return Err("会话或消息标识无效。".into());
            }
        }
        if (self.text.trim().is_empty() && self.attachments.is_empty())
            || self.attachments.len() > crate::chat_attachments::LIMIT
            || self.text.contains('\0')
            || self.text.len() > 16_384
        {
            return Err("请检查消息内容，单次最多 16 KiB。".into());
        }
        Ok(())
    }
}

pub(super) fn check_phase(phase: &str) -> Result<(), String> {
    match phase {
        "completed" | "failed" | "working" => Ok(()),
        // queue/start requires the TUI's own server. A separate app-server
        // cannot start a paused item, so keep the draft and do not enqueue.
        "interrupted" => Err("本轮已中断，请在原终端继续，消息未发送。".into()),
        _ => Err("尚未确认终端状态，请在原终端检查。".into()),
    }
}

fn receive(reader: &mut impl BufRead, seq: u64) -> Option<Value> {
    for _ in 0..64 {
        let mut line = Vec::new();
        reader
            .by_ref()
            // Codex may echo the submitted image as a data URL in the ACK.
            .take(32 * 1024 * 1024)
            .read_until(b'\n', &mut line)
            .ok()?;
        if line.last() != Some(&b'\n') {
            return None;
        }
        let row: Value = serde_json::from_slice(&line).ok()?;
        if row["id"] == seq && row.get("method").is_none() {
            return Some(row);
        }
    }
    None
}

fn exchange(
    mut input: impl Write,
    output: impl Read,
    home: &Path,
    request: &Submission,
    verify: impl FnOnce() -> Result<(), String>,
) -> Result<Value, String> {
    let mut reader = BufReader::new(output);
    let mut write = |packet: Value| writeln!(input, "{packet}").and_then(|_| input.flush());
    write(json!({"id":1,"method":"initialize","params":{
        "clientInfo":{"name":"agent_workbench","version":"1.0"},
        "capabilities":{"experimentalApi":true}}}))
    .map_err(|_| UNAVAILABLE)?;
    let init = receive(&mut reader, 1).ok_or(UNAVAILABLE)?;
    let reported = init["result"]["codexHome"].as_str().ok_or(UNAVAILABLE)?;
    if !history::same_workspace(Path::new(reported), home) {
        return Err("Codex 会话目录不匹配，消息未发送。".into());
    }
    write(json!({"method":"initialized","params":{}})).map_err(|_| UNAVAILABLE)?;
    let (items, _) = crate::chat_attachments::prepare(&request.text, &request.attachments, true)?;
    verify()?;
    write(json!({"id":2,"method":"thread/queue/add","params":{
        "threadId":request.thread_id,"clientUserMessageId":request.input_id,
        "input":items}}))
    .map_err(|_| UNCERTAIN)?;
    let result = receive(&mut reader, 2).ok_or(UNCERTAIN)?;
    if result["error"].is_object() {
        return Err("Codex 未接受消息，请在终端检查或升级 CLI。".into());
    }
    let item = &result["result"]["queuedSubmission"];
    if item["clientUserMessageId"] != request.input_id
        || item["id"].as_str().is_none_or(str::is_empty)
    {
        return Err(UNCERTAIN.into());
    }
    Ok(json!({"thread_id":request.thread_id,"input_id":request.input_id}))
}

#[cfg(windows)]
fn submit(
    handle: Arc<TerminalHandle>,
    request: Submission,
    controller: Option<Remote>,
) -> Result<Value, String> {
    use crate::{chat, official, terminal_job::TerminalJob};
    use std::{sync::mpsc, thread, time::Duration};
    let _guard = handle
        .conversation
        .submitting
        .try_lock()
        .map_err(|_| "上一条消息正在发送，请勿重复操作。")?;
    let watch = handle
        .conversation
        .watch
        .get()
        .ok_or("未确认终端，消息未发送。")?;
    watch.verify(
        &handle,
        &request.thread_id,
        controller.as_ref().map(Remote::binding),
    )?;
    let context = official::Context::for_home(watch.home.clone())?;
    let mut job = TerminalJob::new().map_err(|_| UNAVAILABLE)?;
    let mut child = chat::command(
        &context,
        &watch.workspace,
        None,
        Vec::new(),
        job.gate_name(),
    )
    .and_then(|mut cmd| cmd.spawn())
    .map_err(|_| UNAVAILABLE)?;
    if job.attach(&child).is_err() {
        let _ = child.kill();
        let _ = child.wait();
        return Err(UNAVAILABLE.into());
    }
    let input = child.stdin.take();
    let output = child.stdout.take();
    let (tx, rx) = mpsc::sync_channel(1);
    let terminal = Arc::clone(&handle);
    let watch = watch.clone();
    thread::spawn(move || {
        if let (Some(input), Some(output)) = (input, output) {
            let result = exchange(input, output, &watch.home, &request, || {
                watch.verify(
                    &terminal,
                    &request.thread_id,
                    controller.as_ref().map(Remote::binding),
                )?;
                let mut replay = terminal.replay.lock().map_err(|_| "终端控制状态不可用")?;
                authorize(&mut replay, controller.as_ref(), &request.input_id)
            });
            let _ = tx.send(result);
        }
    });
    let result = rx
        .recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|_| Err(UNCERTAIN.into()));
    // Only this temporary helper belongs to the job, never the user's TUI.
    let _ = job.terminate_and_wait();
    let _ = child.wait();
    result
}

#[cfg(not(windows))]
fn submit(_: Arc<TerminalHandle>, _: Submission, _: Option<Remote>) -> Result<Value, String> {
    Err(UNAVAILABLE.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_lease_and_message_id_are_checked_before_queue_add() {
        let mut replay = Replay::opened();
        let controller = Remote {
            tab: "tab".into(),
            client: "phone".into(),
            revision: "v".into(),
        };
        let req = request();
        let home = std::env::temp_dir();
        let send = |replay: &mut Replay| {
            let mut sent = Vec::new();
            let result = exchange(
                &mut sent,
                responses(&home, &req.input_id).as_bytes(),
                &home,
                &req,
                || authorize(replay, Some(&controller), &req.input_id),
            );
            assert_eq!(
                result.is_ok(),
                String::from_utf8(sent)
                    .unwrap()
                    .contains("thread/queue/add")
            );
            result
        };
        assert!(send(&mut replay).is_err());
        replay.claim("phone");
        assert!(authorize(&mut replay, None, &req.input_id).is_err());
        replay.release();
        assert!(send(&mut replay).is_err());
        replay.claim("tablet");
        assert!(send(&mut replay).is_err());
        replay.claim("phone");
        assert!(send(&mut replay).is_ok());
        assert!(send(&mut replay).is_err());
    }

    fn request() -> Submission {
        Submission {
            attachments: Vec::new(),
            thread_id: Uuid::new_v4().to_string(),
            input_id: Uuid::new_v4().to_string(),
            text: "你好\n第二行".into(),
        }
    }
    fn responses(home: &Path, token: &str) -> String {
        let init = json!({"id":1,"result":{"codexHome":home}});
        let receipt = json!({"id":2,"result":{"queuedSubmission":{"clientUserMessageId":token,"id":"queued"}}});
        format!("{init}\n{{\"method\":\"notification\"}}\n{receipt}\n")
    }

    #[test]
    fn only_sends_once_to_verified_home_and_thread() {
        let req = request();
        req.validate().unwrap();
        let home = std::env::temp_dir();
        let mut sent = Vec::new();
        let result = exchange(
            &mut sent,
            responses(&home, &req.input_id).as_bytes(),
            &home,
            &req,
            || check_phase("completed"),
        )
        .unwrap();
        let rows: Vec<Value> = sent
            .as_slice()
            .lines()
            .map(|s| serde_json::from_str(&s.unwrap()).unwrap())
            .collect();
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[2]["method"], "thread/queue/add");
        assert_eq!(rows[2]["params"]["threadId"], req.thread_id);
        assert_eq!(rows[2]["params"]["input"][0]["text"], req.text);
        assert_eq!(result["input_id"], req.input_id);
        let mut uncertain = Vec::new();
        assert_eq!(
            exchange(
                &mut uncertain,
                responses(&home, "different").as_bytes(),
                &home,
                &req,
                || Ok(())
            )
            .unwrap_err(),
            UNCERTAIN
        );
        assert_eq!(uncertain.as_slice().lines().count(), 3);
    }

    #[test]
    fn image_receipt_over_one_megabyte_is_recognized_without_echoing_it() {
        let req = request();
        let home = std::env::temp_dir();
        let response = responses(&home, &req.input_id).replace(
            "\"id\":\"queued\"",
            &format!(
                r#""id":"queued","input":[{{"type":"image","url":"data:image/png;base64,{}"}}]"#,
                "a".repeat(1_100_000)
            ),
        );
        assert!(response.len() > 1_048_576);
        let receipt = exchange(Vec::new(), response.as_bytes(), &home, &req, || Ok(())).unwrap();
        assert_eq!(
            receipt,
            json!({"thread_id":req.thread_id, "input_id":req.input_id})
        );
    }

    #[test]
    fn paused_or_unverified_terminal_never_receives_text() {
        let mut req = request();
        let home = std::env::temp_dir();
        for (dir, phase) in [
            (home.clone(), "interrupted"),
            (home.clone(), "unknown"),
            (home.join("wrong-profile"), "completed"),
        ] {
            let mut sent = Vec::new();
            assert!(
                exchange(
                    &mut sent,
                    responses(&dir, &req.input_id).as_bytes(),
                    &home,
                    &req,
                    || check_phase(phase)
                )
                .is_err()
            );
            let output = String::from_utf8(sent).unwrap();
            assert!(!output.contains("queue/add"));
            assert!(!output.contains(&req.input_id));
        }
        req.text = "诗".repeat(5462);
        assert!(req.validate().is_err());
        req.text = "a\0b".into();
        assert!(req.validate().is_err());
    }
}
