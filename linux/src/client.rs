//! Client (docs/design.md): the plaintext client, like telnet or openssl s_client. The connection line (preset, host,
//! port, TLS, Connect or Disconnect), the state line, the session (typed lines in the accent color after C:, the
//! server's after S:, the client's own notes quieter, errors after ! in red, so color is not the only sign) and the
//! command line with Send; Up and Down recall earlier lines. The sidecar connects (clientConnect, clientSend,
//! clientDisconnect) and sends the client events, which the app keeps in [`ClientStore`] while other sections show.

use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, glib};
use serde_json::{Value, json};

use crate::app::App;
use crate::generated::words;
use crate::sections::icon_button;
use crate::window::SectionView;

/// A line of the session: its kind (sent, data, info or error) and text
#[derive(Clone, Debug, PartialEq)]
pub struct ClientLine {
    pub kind: String,
    pub text: String,
}

impl ClientLine {
    /// What goes before the line: C: for sent, S: for data, ! for an error
    pub fn marker(&self) -> &'static str {
        match self.kind.as_str() {
            "sent" => "C: ",
            "data" => "S: ",
            "error" => "!  ",
            _ => "   ",
        }
    }
}

/// The lines of a chunk of the client: CRLF or LF ends a line, the last one may be cut short by the network
pub fn chunk_lines(text: &str) -> Vec<String> {
    let text = text.replace("\r\n", "\n");
    let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
    if text.ends_with('\n') {
        lines.pop();
    }
    lines
}

/// How far a wrapped note line goes in, in characters: its leading spaces, and "Label: " when the note starts with
/// one ("Verification error: ", "Names: "), so it goes on under the value
pub fn note_lead(text: &str) -> usize {
    let spaces = text.len() - text.trim_start_matches(' ').len();
    let rest = &text[spaces..];
    let label = rest
        .find(": ")
        .filter(|at| *at < 40)
        .map_or(0, |at| rest[..at + 2].chars().count());
    spaces + label
}

/// The state line of a `state` event
pub fn state_text(state: &Value) -> String {
    let flag = |key: &str| state.get(key).and_then(Value::as_bool).unwrap_or(false);
    let host = state.get("host").and_then(Value::as_str).unwrap_or("");
    let port = state.get("port").map(crate::forms::shown).unwrap_or_default();
    let target = format!("{host}:{port}");
    if flag("connected") {
        format!(
            "Connected to {target}{}",
            if flag("secure") { " with TLS" } else { ", plaintext" }
        )
    } else if flag("connecting") {
        format!("Connecting to {target}\u{2026}")
    } else {
        "Not connected".to_string()
    }
}

/// The lines typed before, for Up and Down
#[derive(Default)]
pub struct History {
    lines: Vec<String>,
    index: usize,
}

impl History {
    /// A line sent: kept once, and the next Up starts from it
    pub fn push(&mut self, line: &str) {
        if self.lines.last().map(String::as_str) != Some(line) {
            self.lines.push(line.to_string());
        }
        self.index = self.lines.len();
    }

    /// The line before, None at the first
    pub fn up(&mut self) -> Option<String> {
        if self.index == 0 {
            return None;
        }
        self.index -= 1;
        self.lines.get(self.index).cloned()
    }

    /// The line after, empty past the last
    pub fn down(&mut self) -> Option<String> {
        if self.index >= self.lines.len() {
            return None;
        }
        self.index += 1;
        Some(self.lines.get(self.index).cloned().unwrap_or_default())
    }
}

/// The session, the connection's state and the history, kept by the app while other sections show
#[derive(Default)]
pub struct ClientStore {
    pub lines: RefCell<Vec<ClientLine>>,
    pub state: RefCell<Value>,
    pub history: RefCell<History>,
    on_change: RefCell<Option<Rc<dyn Fn()>>>,
}

impl ClientStore {
    pub fn connected(&self) -> bool {
        self.state
            .borrow()
            .get("connected")
            .and_then(Value::as_bool)
            .unwrap_or(false)
    }

    /// A client event of the sidecar
    pub fn event(&self, data: &Value) {
        let kind = data.get("type").and_then(Value::as_str).unwrap_or("");
        if kind == "state" {
            self.state.replace(data.clone());
        } else {
            let text = data.get("text").and_then(Value::as_str).unwrap_or("");
            self.add(kind, &chunk_lines(text));
            return;
        }
        self.changed();
    }

    pub fn add(&self, kind: &str, lines: &[String]) {
        self.lines.borrow_mut().extend(lines.iter().map(|text| ClientLine {
            kind: kind.to_string(),
            text: text.clone(),
        }));
        self.changed();
    }

    pub fn clear(&self) {
        self.lines.borrow_mut().clear();
        self.changed();
    }

    /// The session as text, a marker before each line
    pub fn text(&self) -> String {
        self.lines
            .borrow()
            .iter()
            .map(|line| format!("{}{}", line.marker(), line.text))
            .collect::<Vec<_>>()
            .join("\n")
    }

    pub fn on_change(&self, handler: Option<Rc<dyn Fn()>>) {
        self.on_change.replace(handler);
    }

    fn changed(&self) {
        let handler = self.on_change.borrow().clone();
        if let Some(handler) = handler {
            handler();
        }
    }
}

pub struct ClientView {
    app: Weak<App>,
    root: gtk::Box,
    preset: gtk::DropDown,
    host: gtk::Entry,
    port: gtk::Entry,
    tls: gtk::CheckButton,
    pub connect: gtk::Button,
    pub state: gtk::Label,
    pub session: gtk::TextView,
    pub command: gtk::Entry,
    pub send: gtk::Button,
    presets: RefCell<Vec<Value>>,
    /// how many lines of the store the session shows
    shown: Cell<usize>,
    /// set while the session shows the line that says how to start instead
    placeholder: Cell<bool>,
}

impl ClientView {
    pub fn new(app: &Rc<App>) -> Rc<ClientView> {
        let preset = gtk::DropDown::builder().valign(gtk::Align::Center).build();
        preset.update_property(&[gtk::accessible::Property::Label("Preset")]);
        let host = gtk::Entry::builder()
            .text("127.0.0.1")
            .placeholder_text("Host")
            .width_chars(14)
            .build();
        host.update_property(&[gtk::accessible::Property::Label("Host")]);
        let port = gtk::Entry::builder()
            .placeholder_text("Port")
            .width_chars(6)
            .max_width_chars(6)
            .input_purpose(gtk::InputPurpose::Digits)
            .build();
        port.update_property(&[gtk::accessible::Property::Label("Port")]);
        let tls = gtk::CheckButton::with_label(words::CLIENT_TLS);
        let connect = gtk::Button::builder()
            .label("Connect")
            .css_classes(["suggested-action"])
            .build();
        let line = adw::WrapBox::builder().child_spacing(6).line_spacing(6).build();
        line.append(&preset);
        line.append(&host);
        line.append(&port);
        line.append(&tls);
        line.append(&connect);

        let state = gtk::Label::builder()
            .label("Not connected")
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["dim-label"])
            .build();
        let save = icon_button("document-save-symbolic", "Save the session\u{2026}", "");
        let clear = icon_button("edit-clear-all-symbolic", "Clear the session", "");
        let state_line = gtk::Box::builder().spacing(4).build();
        state_line.append(&state);
        state_line.append(&save);
        state_line.append(&clear);

        let session = gtk::TextView::builder()
            .editable(false)
            .cursor_visible(false)
            .monospace(true)
            .wrap_mode(gtk::WrapMode::WordChar)
            .top_margin(8)
            .bottom_margin(8)
            .left_margin(10)
            .right_margin(10)
            .build();
        session.update_property(&[gtk::accessible::Property::Label("Session")]);
        let scroll = gtk::ScrolledWindow::builder()
            .child(&session)
            .vexpand(true)
            .css_classes(["card"])
            .build();
        scroll.set_overflow(gtk::Overflow::Hidden);

        let command = gtk::Entry::builder()
            .placeholder_text("Type an IMAP or SMTP command")
            .hexpand(true)
            .css_classes(["monospace"])
            .build();
        command.update_property(&[gtk::accessible::Property::Label("Command")]);
        let send = gtk::Button::builder().label("Send").build();
        let bottom = gtk::Box::builder().spacing(6).build();
        bottom.append(&command);
        bottom.append(&send);

        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .margin_top(12)
            .margin_bottom(12)
            .margin_start(12)
            .margin_end(12)
            .build();
        root.append(&line);
        root.append(&state_line);
        root.append(&scroll);
        root.append(&bottom);

        let view = Rc::new(ClientView {
            app: Rc::downgrade(app),
            root,
            preset,
            host,
            port,
            tls,
            connect,
            state,
            session,
            command,
            send,
            presets: RefCell::default(),
            shown: Cell::new(0),
            placeholder: Cell::new(false),
        });
        view.wire(app, &save, &clear);
        view.refresh();
        view
    }

    fn wire(self: &Rc<Self>, app: &Rc<App>, save: &gtk::Button, clear: &gtk::Button) {
        let weak = Rc::downgrade(self);
        app.client.on_change(Some(Rc::new(move || {
            if let Some(view) = weak.upgrade() {
                view.refresh();
            }
        })));
        if let Some(sidecar) = app.sidecar() {
            let weak = Rc::downgrade(self);
            sidecar.send("clientPresets", json!({}), move |reply| {
                if let (Some(view), Ok(Value::Array(presets))) = (weak.upgrade(), reply) {
                    let mut names: Vec<String> = presets
                        .iter()
                        .map(|preset| preset.get("name").and_then(Value::as_str).unwrap_or("").to_string())
                        .collect();
                    names.push("Other server".to_string());
                    let names: Vec<&str> = names.iter().map(String::as_str).collect();
                    view.presets.replace(presets);
                    view.preset.set_model(Some(&gtk::StringList::new(&names)));
                    view.preset.set_selected(0);
                    view.apply_preset();
                }
            });
        }
        let weak = Rc::downgrade(self);
        self.preset.connect_selected_notify(move |_| {
            if let Some(view) = weak.upgrade() {
                view.apply_preset();
            }
        });
        let on = |button: &gtk::Button, act: fn(&Rc<ClientView>)| {
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |_| {
                if let Some(view) = weak.upgrade() {
                    act(&view);
                }
            });
        };
        on(&self.connect, |view| view.toggle_connection());
        on(&self.send, |view| view.send_line());
        on(save, |view| view.save());
        on(clear, |view| {
            if let Some(app) = view.app.upgrade() {
                app.client.clear();
            }
        });
        let weak = Rc::downgrade(self);
        self.command.connect_activate(move |_| {
            if let Some(view) = weak.upgrade() {
                view.send_line();
            }
        });
        // Up and Down recall earlier lines
        let keys = gtk::EventControllerKey::new();
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, _| {
            let Some(view) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            let Some(app) = view.app.upgrade() else {
                return glib::Propagation::Proceed;
            };
            let recalled = match key {
                gdk::Key::Up => app.client.history.borrow_mut().up(),
                gdk::Key::Down => app.client.history.borrow_mut().down(),
                _ => return glib::Propagation::Proceed,
            };
            if let Some(line) = recalled {
                view.command.set_text(&line);
                view.command.set_position(-1);
            }
            glib::Propagation::Stop
        });
        self.command.add_controller(keys);
    }

    fn apply_preset(&self) {
        let presets = self.presets.borrow();
        let Some(preset) = presets.get(self.preset.selected() as usize) else {
            return;
        };
        self.host
            .set_text(preset.get("host").and_then(Value::as_str).unwrap_or(""));
        self.port
            .set_text(&preset.get("port").map(crate::forms::shown).unwrap_or_default());
        self.tls
            .set_active(preset.get("tls").and_then(Value::as_bool).unwrap_or(false));
    }

    fn toggle_connection(&self) {
        let Some(app) = self.app.upgrade() else { return };
        let Some(sidecar) = app.sidecar().cloned() else { return };
        if app.client.connected() {
            app.request("clientDisconnect", json!({}), "Could not disconnect");
            return;
        }
        let host = self.host.text().trim().to_string();
        let port = crate::state::parse_number(&self.port.text(), 1, 65535);
        let (false, Some(port)) = (host.is_empty(), port) else {
            app.client
                .add("info", &["Enter a host and a port from 1 to 65535.".to_string()]);
            return;
        };
        let weak = Rc::downgrade(&app);
        sidecar.send(
            "clientConnect",
            json!({ "host": host, "port": port, "tls": self.tls.is_active() }),
            move |reply| {
                if let (Some(app), Err(error)) = (weak.upgrade(), reply) {
                    app.client.add("error", &[error.message]);
                }
            },
        );
    }

    fn send_line(&self) {
        let Some(app) = self.app.upgrade() else { return };
        let line = self.command.text().to_string();
        if !app.client.connected() || line.is_empty() {
            return;
        }
        if let Some(sidecar) = app.sidecar() {
            let weak = Rc::downgrade(&app);
            sidecar.send("clientSend", json!({ "data": line }), move |reply| {
                if let (Some(app), Err(error)) = (weak.upgrade(), reply) {
                    app.client.add("error", &[error.message]);
                }
            });
        }
        app.client.history.borrow_mut().push(&line);
        self.command.set_text("");
    }

    fn save(&self) {
        if let Some(app) = self.app.upgrade() {
            let text = app.client.text();
            app.save_text(
                "Save the session",
                "client-session.txt",
                text,
                "Could not save the session",
            );
        }
    }

    /// Shows the store: the state, the controls for it, and the session's new lines (all of them after a Clear)
    fn refresh(&self) {
        let Some(app) = self.app.upgrade() else { return };
        let connected = app.client.connected();
        let state = app.client.state.borrow().clone();
        self.state.set_label(&state_text(&state));
        self.connect.set_label(if connected { "Disconnect" } else { "Connect" });
        if connected {
            self.connect.remove_css_class("suggested-action");
        } else {
            self.connect.add_css_class("suggested-action");
        }
        for widget in [
            self.preset.upcast_ref::<gtk::Widget>(),
            self.host.upcast_ref(),
            self.port.upcast_ref(),
            self.tls.upcast_ref(),
        ] {
            widget.set_sensitive(!connected);
        }
        let was_connected = self.command.is_sensitive();
        self.command.set_sensitive(connected);
        self.send.set_sensitive(connected);
        if connected && !was_connected {
            self.command.grab_focus();
        }
        self.show_lines(&app.client.lines.borrow());
    }

    fn show_lines(&self, lines: &[ClientLine]) {
        let buffer = self.session.buffer();
        if lines.len() < self.shown.get() || (self.placeholder.get() && !lines.is_empty()) {
            buffer.set_text("");
            self.shown.set(0);
            self.placeholder.set(false);
        }
        self.ensure_tags();
        // an empty session says how to start one, in the quieter color
        if lines.is_empty() && !self.placeholder.replace(true) {
            let mut end = buffer.end_iter();
            buffer.insert_with_tags_by_name(&mut end, words::CLIENT_EMPTY, &["info"]);
        }
        if lines.len() == self.shown.get() {
            return;
        }
        let scroll = self.session.parent().and_downcast::<gtk::ScrolledWindow>();
        let at_end = scroll.as_ref().is_none_or(|scroll| {
            let adjustment = scroll.vadjustment();
            adjustment.value() + adjustment.page_size() >= adjustment.upper() - 20.0
        });
        let char_width = self.session.create_pango_layout(Some("C: ")).pixel_size().0 / 3;
        for line in &lines[self.shown.get()..] {
            let mut end = buffer.end_iter();
            // a line break between lines, none after the last, so the session does not scroll past its end
            if buffer.char_count() > 0 {
                buffer.insert(&mut end, "\n");
            }
            let kind = match line.kind.as_str() {
                "sent" | "data" | "error" => line.kind.as_str(),
                _ => "info",
            };
            // a wrapped line goes on under its text; a note's under its value, past its spaces and "Label: "
            let lead = line.marker().len() + if kind == "info" { note_lead(&line.text) } else { 0 };
            let hanging = self.hanging_tag(lead as i32 * char_width);
            buffer.insert_with_tags(&mut end, line.marker(), &[&hanging, &self.tag("marker")]);
            let mut end = buffer.end_iter();
            buffer.insert_with_tags(&mut end, &line.text, &[&hanging, &self.tag(kind)]);
        }
        self.shown.set(lines.len());
        if at_end {
            let mark = buffer.create_mark(None, &buffer.end_iter(), false);
            self.session.scroll_mark_onscreen(&mark);
            buffer.delete_mark(&mark);
        }
    }

    /// A tag of the session by its name
    fn tag(&self, name: &str) -> gtk::TextTag {
        let table = self.session.buffer().tag_table();
        table.lookup(name).unwrap_or_else(|| {
            let tag = gtk::TextTag::new(Some(name));
            table.add(&tag);
            tag
        })
    }

    /// The hanging indent of `width` pixels: Pango's negative indent keeps the first line at the margin and indents
    /// the rest
    fn hanging_tag(&self, width: i32) -> gtk::TextTag {
        let tag = self.tag(&format!("hanging-{width}"));
        tag.set_indent(-width);
        tag
    }

    /// The colors of the kinds in the look of the moment
    fn ensure_tags(&self) {
        let tag = |name: &str| self.tag(name);
        let dark = adw::StyleManager::default().is_dark();
        let quiet = if dark {
            gdk::RGBA::new(1.0, 1.0, 1.0, 0.5)
        } else {
            gdk::RGBA::new(0.0, 0.0, 0.0, 0.5)
        };
        tag("marker").set_foreground_rgba(Some(&quiet));
        tag("info").set_foreground_rgba(Some(&quiet));
        tag("sent").set_foreground(Some(if dark { "#78aeed" } else { "#1c71d8" }));
        tag("error").set_foreground(Some(if dark { "#ff7b63" } else { "#c01c28" }));
    }
}

impl SectionView for ClientView {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn refresh(&self) {}
}

impl Drop for ClientView {
    fn drop(&mut self) {
        if let Some(app) = self.app.upgrade() {
            app.client.on_change(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chunks_become_lines() {
        assert_eq!(chunk_lines("* OK ready\r\n"), ["* OK ready"]);
        assert_eq!(chunk_lines("a\r\nb\nc"), ["a", "b", "c"]);
        assert_eq!(chunk_lines("\r\n"), [""]);
        assert!(chunk_lines("").len() == 1);
    }

    #[test]
    fn notes_wrap_under_their_values() {
        assert_eq!(note_lead("    Names: DNS:localhost"), 11);
        assert_eq!(note_lead("    v:NotBefore: Oct  6"), 17);
        assert_eq!(note_lead("B6:B5:66:D1"), 0);
        assert_eq!(note_lead("   SHA-256:"), 3);
        assert_eq!(note_lead("Connecting to 127.0.0.1:1143..."), 0);
    }

    #[test]
    fn the_state_line() {
        assert_eq!(state_text(&Value::Null), "Not connected");
        assert_eq!(
            state_text(&json!({ "connecting": true, "host": "127.0.0.1", "port": 1143 })),
            "Connecting to 127.0.0.1:1143\u{2026}"
        );
        assert_eq!(
            state_text(&json!({ "connected": true, "secure": false, "host": "h", "port": 1 })),
            "Connected to h:1, plaintext"
        );
        assert_eq!(
            state_text(&json!({ "connected": true, "secure": true, "host": "h", "port": 1 })),
            "Connected to h:1 with TLS"
        );
    }

    #[test]
    fn up_and_down_recall_lines() {
        let mut history = History::default();
        assert_eq!(history.up(), None);
        history.push("a LOGIN x y");
        history.push("b SELECT INBOX");
        history.push("b SELECT INBOX");
        assert_eq!(history.up().as_deref(), Some("b SELECT INBOX"));
        assert_eq!(history.up().as_deref(), Some("a LOGIN x y"));
        assert_eq!(history.up(), None);
        assert_eq!(history.down().as_deref(), Some("b SELECT INBOX"));
        assert_eq!(history.down().as_deref(), Some(""));
        assert_eq!(history.down(), None);
    }

    #[test]
    fn the_store_keeps_the_session() {
        let store = ClientStore::default();
        store.event(&json!({ "type": "state", "connected": true, "host": "h", "port": 1 }));
        assert!(store.connected());
        store.event(&json!({ "type": "data", "text": "* OK ready\r\n* BYE\r\n" }));
        store.event(&json!({ "type": "sent", "text": "a LOGOUT" }));
        store.event(&json!({ "type": "error", "text": "closed" }));
        assert_eq!(store.text(), "S: * OK ready\nS: * BYE\nC: a LOGOUT\n!  closed");
        store.clear();
        assert!(store.lines.borrow().is_empty());
    }
}
