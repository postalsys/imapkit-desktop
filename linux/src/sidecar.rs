//! The sidecar: the bundled node running sidecar/src/index.js, spoken to with JSON lines over stdio
//! (docs/protocol.md). A thread reads its output and hands every line to the window thread through a channel, where
//! replies go to the callback of their request and events to the app.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib;
use serde_json::{Value, json};

/// An error answer of the sidecar, or the sidecar gone
#[derive(Clone, Debug, PartialEq)]
pub struct SidecarError {
    pub message: String,
    pub code: Option<String>,
}

impl SidecarError {
    pub fn new(message: impl Into<String>) -> SidecarError {
        SidecarError {
            message: message.into(),
            code: None,
        }
    }
}

impl std::fmt::Display for SidecarError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

pub type Reply = Result<Value, SidecarError>;
type Callback = Box<dyn FnOnce(Reply)>;
type EventHandler = Rc<dyn Fn(&str, &Value)>;
type ExitHandler = Rc<dyn Fn(Option<i32>)>;

/// Splits bytes into lines: what is complete comes out, the rest waits for more
#[derive(Default)]
pub struct LineBuffer {
    pending: Vec<u8>,
    /// How far `pending` is known to have no newline, so a long line is not searched again on every read
    scanned: usize,
}

impl LineBuffer {
    pub fn push(&mut self, data: &[u8]) -> Vec<String> {
        self.pending.extend_from_slice(data);
        let mut lines = Vec::new();
        let mut start = 0;
        while let Some(offset) = self.pending[self.scanned..].iter().position(|&byte| byte == b'\n') {
            let end = self.scanned + offset;
            let text = String::from_utf8_lossy(&self.pending[start..end]);
            let text = text.trim_end_matches('\r');
            if !text.is_empty() {
                lines.push(text.to_string());
            }
            start = end + 1;
            self.scanned = start;
        }
        // what was read is cut once per read
        self.pending.drain(..start);
        self.scanned = self.pending.len();
        lines
    }
}

/// A line of the sidecar: an event or the reply to a request
#[derive(Debug, PartialEq)]
pub enum Incoming {
    Event(String, Value),
    Reply(u64, Reply),
}

impl Incoming {
    /// Reads a line, None for one that is neither an event nor a reply
    pub fn parse(line: &str) -> Option<Incoming> {
        let mut message: Value = serde_json::from_str(line).ok()?;
        let message = message.as_object_mut()?;
        if let Some(Value::String(event)) = message.remove("event") {
            return Some(Incoming::Event(event, message.remove("data").unwrap_or(Value::Null)));
        }
        let id = message.get("id")?.as_u64()?;
        if let Some(mut error) = message.remove("error") {
            let text = |error: &mut Value, key: &str| match error.as_object_mut()?.remove(key)? {
                Value::String(text) => Some(text),
                _ => None,
            };
            return Some(Incoming::Reply(
                id,
                Err(SidecarError {
                    message: text(&mut error, "message").unwrap_or_else(|| "Error".to_string()),
                    code: text(&mut error, "code"),
                }),
            ));
        }
        Some(Incoming::Reply(id, Ok(message.remove("result").unwrap_or(Value::Null))))
    }
}

/// The requests waiting for their replies, by id
#[derive(Default)]
pub struct Requests {
    next: u64,
    pending: HashMap<u64, Callback>,
}

impl Requests {
    /// A new request: its line for the sidecar (with the newline), the callback kept for its reply
    pub fn add(&mut self, method: &str, params: Value, callback: Callback) -> String {
        self.next += 1;
        self.pending.insert(self.next, callback);
        let mut line = json!({ "id": self.next, "method": method, "params": params }).to_string();
        line.push('\n');
        line
    }

    /// The callback of a reply, once
    pub fn take(&mut self, id: u64) -> Option<Callback> {
        self.pending.remove(&id)
    }

    /// Every callback still waiting, for when the sidecar is gone
    pub fn drain(&mut self) -> Vec<Callback> {
        self.pending.drain().map(|(_, callback)| callback).collect()
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        self.pending.len()
    }
}

/// What the reader thread hands to the window thread
enum Received {
    Lines(Vec<String>),
    Ended,
}

struct Inner {
    child: RefCell<Child>,
    input: RefCell<Option<ChildStdin>>,
    requests: RefCell<Requests>,
    exited: Cell<bool>,
    on_event: RefCell<Option<EventHandler>>,
    on_exit: RefCell<Option<ExitHandler>>,
}

/// The running sidecar; clones are the same process
#[derive(Clone)]
pub struct Sidecar(Rc<Inner>);

impl Sidecar {
    /// Starts `node script --data-dir <data>`; its log (stderr) goes where the app's goes
    pub fn start(node: &Path, script: &Path, data_dir: &Path) -> std::io::Result<Sidecar> {
        let mut child = Command::new(node)
            .arg(script)
            .arg("--data-dir")
            .arg(data_dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()?;
        let input = child.stdin.take();
        let mut output = child.stdout.take().expect("the sidecar's output");
        let sidecar = Sidecar(Rc::new(Inner {
            child: RefCell::new(child),
            input: RefCell::new(input),
            requests: RefCell::default(),
            exited: Cell::new(false),
            on_event: RefCell::default(),
            on_exit: RefCell::default(),
        }));

        let (sender, receiver) = async_channel::unbounded();
        std::thread::spawn(move || {
            let mut lines = LineBuffer::default();
            let mut chunk = [0u8; 64 * 1024];
            loop {
                match output.read(&mut chunk) {
                    Ok(0) | Err(_) => break,
                    Ok(read) => {
                        let complete = lines.push(&chunk[..read]);
                        if !complete.is_empty() && sender.send_blocking(Received::Lines(complete)).is_err() {
                            return;
                        }
                    }
                }
            }
            let _ = sender.send_blocking(Received::Ended);
        });
        let weak = Rc::downgrade(&sidecar.0);
        glib::spawn_future_local(async move {
            while let Ok(received) = receiver.recv().await {
                let Some(inner) = weak.upgrade() else { return };
                let sidecar = Sidecar(inner);
                match received {
                    Received::Lines(lines) => {
                        for line in &lines {
                            sidecar.receive(line);
                        }
                    }
                    Received::Ended => {
                        sidecar.ended().await;
                        return;
                    }
                }
            }
        });
        Ok(sidecar)
    }

    /// Calls `handler` with every event of the sidecar
    pub fn on_event(&self, handler: impl Fn(&str, &Value) + 'static) {
        self.0.on_event.replace(Some(Rc::new(handler)));
    }

    /// Calls `handler` once the sidecar has ended, with its exit code
    pub fn on_exit(&self, handler: impl Fn(Option<i32>) + 'static) {
        self.0.on_exit.replace(Some(Rc::new(handler)));
    }

    pub fn exited(&self) -> bool {
        self.0.exited.get()
    }

    /// Calls a method, the reply goes to `reply` on the window thread
    pub fn send(&self, method: &str, params: Value, reply: impl FnOnce(Reply) + 'static) {
        if self.exited() {
            reply(Err(SidecarError::new("The sidecar is not running.")));
            return;
        }
        let line = self.0.requests.borrow_mut().add(method, params, Box::new(reply));
        let written = match self.0.input.borrow_mut().as_mut() {
            Some(input) => input.write_all(line.as_bytes()).and_then(|_| input.flush()),
            None => Err(std::io::ErrorKind::BrokenPipe.into()),
        };
        if written.is_err() {
            // the reply will not come: the callback of the request just added is the newest one
            let id = self.0.requests.borrow().next;
            if let Some(callback) = self.0.requests.borrow_mut().take(id) {
                callback(Err(SidecarError::new("The sidecar is not running.")));
            }
        }
    }

    /// Calls a method and waits for its reply
    pub async fn call(&self, method: &str, params: Value) -> Reply {
        let (sender, receiver) = async_channel::bounded(1);
        self.send(method, params, move |reply| {
            let _ = sender.try_send(reply);
        });
        receiver
            .recv()
            .await
            .unwrap_or_else(|_| Err(SidecarError::new("The sidecar is not running.")))
    }

    /// Ends the sidecar the way it expects: closing its input stops the servers and saves the mailboxes. Waits for
    /// it at most `timeout`, then kills it; true when it ended by itself
    pub async fn close(&self, timeout: Duration) -> bool {
        self.0.input.borrow_mut().take();
        let end = Instant::now() + timeout;
        loop {
            if let Ok(Some(_)) = self.0.child.borrow_mut().try_wait() {
                return true;
            }
            if Instant::now() > end {
                let mut child = self.0.child.borrow_mut();
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
            glib::timeout_future(Duration::from_millis(50)).await;
        }
    }

    fn receive(&self, line: &str) {
        match Incoming::parse(line) {
            Some(Incoming::Event(name, data)) => {
                let handler = self.0.on_event.borrow().clone();
                if let Some(handler) = handler {
                    handler(&name, &data);
                }
            }
            Some(Incoming::Reply(id, reply)) => {
                // taken out first: the callback may send a request of its own
                let callback = self.0.requests.borrow_mut().take(id);
                if let Some(callback) = callback {
                    callback(reply);
                }
            }
            None => {}
        }
    }

    /// The sidecar's output ended: the waiting requests fail, and the app hears its exit code once it has one
    async fn ended(&self) {
        self.0.exited.set(true);
        let waiting = self.0.requests.borrow_mut().drain();
        for callback in waiting {
            callback(Err(SidecarError::new("The sidecar ended.")));
        }
        let mut status = None;
        for _ in 0..100 {
            if let Ok(Some(exit)) = self.0.child.borrow_mut().try_wait() {
                status = Some(exit.code().unwrap_or(-1));
                break;
            }
            glib::timeout_future(Duration::from_millis(50)).await;
        }
        let handler = self.0.on_exit.borrow().clone();
        if let Some(handler) = handler {
            handler(status);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_come_out_whole() {
        let mut buffer = LineBuffer::default();
        assert!(buffer.push(b"{\"id\":1,").is_empty());
        assert_eq!(
            buffer.push(b"\"result\":2}\n{\"event\""),
            vec!["{\"id\":1,\"result\":2}"]
        );
        assert_eq!(
            buffer.push(b":\"log\"}\r\n\n{\"id\":2}\n"),
            vec!["{\"event\":\"log\"}", "{\"id\":2}"]
        );
        assert!(buffer.push(b"").is_empty());
        // a character split over two reads stays whole
        let text = "{\"text\":\"\u{e9}\"}\n".as_bytes();
        assert!(buffer.push(&text[..10]).is_empty());
        assert_eq!(buffer.push(&text[10..]), vec!["{\"text\":\"\u{e9}\"}"]);
        // a long line over many reads, then two lines in one
        for _ in 0..100 {
            assert!(buffer.push(b"xxxxxxxxxx").is_empty());
        }
        let lines = buffer.push(b"y\nz\nw");
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].len(), 1001);
        assert_eq!(lines[1], "z");
        assert_eq!(buffer.push(b"\n"), vec!["w"]);
    }

    #[test]
    fn events_and_replies_are_told_apart() {
        assert_eq!(
            Incoming::parse(r#"{"event":"status","data":{"running":true}}"#),
            Some(Incoming::Event("status".into(), json!({ "running": true })))
        );
        assert_eq!(
            Incoming::parse(r#"{"event":"ready"}"#),
            Some(Incoming::Event("ready".into(), Value::Null))
        );
        assert_eq!(
            Incoming::parse(r#"{"id":4,"result":{"a":1}}"#),
            Some(Incoming::Reply(4, Ok(json!({ "a": 1 }))))
        );
        assert_eq!(
            Incoming::parse(r#"{"id":5}"#),
            Some(Incoming::Reply(5, Ok(Value::Null)))
        );
        assert_eq!(
            Incoming::parse(r#"{"id":6,"error":{"message":"No such mailbox","code":"NONEXISTENT"}}"#),
            Some(Incoming::Reply(
                6,
                Err(SidecarError {
                    message: "No such mailbox".into(),
                    code: Some("NONEXISTENT".into())
                })
            ))
        );
        assert_eq!(Incoming::parse("not json"), None);
        assert_eq!(Incoming::parse(r#"{"id":"x"}"#), None);
        assert_eq!(Incoming::parse(r#"{"something":1}"#), None);
    }

    #[test]
    fn replies_find_their_requests() {
        let mut requests = Requests::default();
        let got: Rc<RefCell<Vec<(u32, Reply)>>> = Rc::default();
        let record = |n: u32| {
            let got = got.clone();
            Box::new(move |reply: Reply| got.borrow_mut().push((n, reply))) as Callback
        };
        let first = requests.add("hello", json!({}), record(1));
        let second = requests.add("start", json!({ "config": { "imapPort": 1143 } }), record(2));
        assert_eq!(first, "{\"id\":1,\"method\":\"hello\",\"params\":{}}\n");
        let parsed: Value = serde_json::from_str(second.trim_end()).unwrap();
        assert_eq!(parsed["id"], 2);
        assert_eq!(parsed["params"]["config"]["imapPort"], 1143);
        assert_eq!(requests.len(), 2);

        // the second answers first
        let Some(Incoming::Reply(id, reply)) = Incoming::parse(r#"{"id":2,"result":{"running":true}}"#) else {
            panic!("a reply");
        };
        requests.take(id).unwrap()(reply);
        assert!(requests.take(2).is_none(), "a reply is delivered once");
        let Some(Incoming::Reply(id, reply)) = Incoming::parse(r#"{"id":1,"error":{"message":"nope"}}"#) else {
            panic!("a reply");
        };
        requests.take(id).unwrap()(reply);
        assert_eq!(got.borrow()[0], (2, Ok(json!({ "running": true }))));
        assert_eq!(got.borrow()[1], (1, Err(SidecarError::new("nope"))));

        // what is left when the sidecar ends
        requests.add("stop", json!({}), record(3));
        assert_eq!(requests.drain().len(), 1);
        assert_eq!(requests.len(), 0);
    }
}
