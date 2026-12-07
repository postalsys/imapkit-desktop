//! Connections (docs/design.md): the IMAP counters, the sessions (open ones first, closed ones grayed) and the
//! protocol log of the selected session or of all of them. The sessions and the log are kept by the app
//! ([`ConnectionsStore`]) while another section shows, so nothing is lost.

use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::app::App;
use crate::window::SectionView;

/// A session as the sidecar describes it (the session event)
#[derive(Clone, Debug, PartialEq)]
pub struct SessionInfo {
    pub id: String,
    pub kind: String,
    pub number: u64,
    pub user: Option<String>,
    pub state: String,
    pub mailbox: Option<String>,
    pub secure: bool,
    pub remote_address: Option<String>,
    /// the ISO date it started
    pub started: String,
    pub closed: bool,
}

impl SessionInfo {
    /// A session event over what was known of the session before
    pub fn from_event(data: &Value, previous: Option<&SessionInfo>) -> Option<SessionInfo> {
        let id = data.get("id")?.as_str()?.to_string();
        let text = |key: &str| data.get(key).and_then(Value::as_str).map(str::to_string);
        Some(SessionInfo {
            id,
            kind: text("kind")
                .or_else(|| previous.map(|p| p.kind.clone()))
                .unwrap_or_else(|| "imap".to_string()),
            number: data
                .get("number")
                .and_then(Value::as_u64)
                .or(previous.map(|p| p.number))
                .unwrap_or(0),
            user: text("user").or_else(|| previous.and_then(|p| p.user.clone())),
            state: text("state")
                .or_else(|| previous.map(|p| p.state.clone()))
                .unwrap_or_default(),
            mailbox: text("mailbox"),
            secure: data
                .get("secure")
                .and_then(Value::as_bool)
                .or(previous.map(|p| p.secure))
                .unwrap_or(false),
            remote_address: text("remoteAddress").or_else(|| previous.and_then(|p| p.remote_address.clone())),
            started: text("started")
                .or_else(|| previous.map(|p| p.started.clone()))
                .unwrap_or_default(),
            closed: data.get("type").and_then(Value::as_str) == Some("close"),
        })
    }

    pub fn title(&self) -> String {
        format!("{} {}", self.kind.to_uppercase(), self.number)
    }
}

/// A line of the protocol log
#[derive(Clone, Debug, PartialEq)]
pub struct LogLine {
    pub session: String,
    /// in (from the client), out (from the server) or ui (a change made in the app)
    pub direction: String,
    pub text: String,
    /// the ISO time it came
    pub time: String,
}

impl LogLine {
    /// C: before what the client sent, S: before what the server sent
    pub fn who(&self) -> &'static str {
        match self.direction.as_str() {
            "in" => "C:",
            "out" => "S:",
            _ => "  ",
        }
    }
}

/// The sessions and the protocol log, fed by the sidecar's session and trace events
#[derive(Default)]
pub struct ConnectionsStore {
    pub sessions: RefCell<Vec<SessionInfo>>,
    pub lines: RefCell<Vec<LogLine>>,
    /// grows with every change of the log, for a view to know it has to show it again
    pub generation: Cell<u64>,
    on_change: RefCell<Option<Rc<dyn Fn()>>>,
    scheduled: Cell<bool>,
}

/// At most this many lines, the oldest go first
const MAX_LINES: usize = 20_000;

impl ConnectionsStore {
    pub fn session(self: &Rc<Self>, data: &Value) {
        {
            let mut sessions = self.sessions.borrow_mut();
            let id = data.get("id").and_then(Value::as_str);
            let index = sessions.iter().position(|session| Some(session.id.as_str()) == id);
            let Some(info) = SessionInfo::from_event(data, index.map(|i| &sessions[i])) else {
                return;
            };
            match index {
                Some(index) => sessions[index] = info,
                None => sessions.push(info),
            }
        }
        self.changed();
    }

    pub fn trace(self: &Rc<Self>, data: &Value) {
        let text = |key: &str| data.get(key).and_then(Value::as_str);
        let (Some(id), Some(body)) = (text("id"), text("text")) else {
            return;
        };
        {
            let mut lines = self.lines.borrow_mut();
            for line in body.split(['\r', '\n']).filter(|line| !line.is_empty()) {
                lines.push(LogLine {
                    session: id.to_string(),
                    direction: text("direction").unwrap_or("out").to_string(),
                    text: line.to_string(),
                    time: text("time").unwrap_or("").to_string(),
                });
            }
            if lines.len() > MAX_LINES {
                let extra = lines.len() - MAX_LINES;
                lines.drain(..extra);
            }
        }
        self.generation.set(self.generation.get() + 1);
        self.changed();
    }

    pub fn clear_closed(self: &Rc<Self>) {
        self.sessions.borrow_mut().retain(|session| !session.closed);
        self.changed();
    }

    /// Clears the log of a session, or all of it
    pub fn clear_log(self: &Rc<Self>, session: Option<&str>) {
        self.lines
            .borrow_mut()
            .retain(|line| session.is_some_and(|session| line.session != session));
        self.generation.set(self.generation.get() + 1);
        self.changed();
    }

    /// The sessions as the list shows them: open ones first, then the closed ones, newest first in each
    pub fn ordered(&self) -> Vec<SessionInfo> {
        let sessions = self.sessions.borrow();
        let open = sessions.iter().rev().filter(|session| !session.closed);
        let closed = sessions.iter().rev().filter(|session| session.closed);
        open.chain(closed).cloned().collect()
    }

    /// The lines of a session (all for None) that have `filter` in them, any case
    pub fn shown_lines(&self, session: Option<&str>, filter: &str) -> Vec<LogLine> {
        let needle = filter.to_lowercase();
        self.lines
            .borrow()
            .iter()
            .filter(|line| session.is_none_or(|session| line.session == session))
            .filter(|line| needle.is_empty() || line.text.to_lowercase().contains(&needle))
            .cloned()
            .collect()
    }

    pub fn on_change(&self, handler: Option<Rc<dyn Fn()>>) {
        self.on_change.replace(handler);
    }

    /// Tells the view at most ten times a second, a busy client sends thousands of lines
    fn changed(self: &Rc<Self>) {
        if self.scheduled.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::timeout_add_local_once(Duration::from_millis(100), move || {
            let Some(store) = weak.upgrade() else { return };
            store.scheduled.set(false);
            let handler = store.on_change.borrow().clone();
            if let Some(handler) = handler {
                handler();
            }
        });
    }
}

/// The local time of an ISO date, `14:03:07.512` with `millis`, else as the locale writes a time
pub fn local_time(iso: &str, millis: bool) -> String {
    let Ok(time) = glib::DateTime::from_iso8601(iso, None).and_then(|time| time.to_local()) else {
        return String::new();
    };
    let format = if millis { "%H:%M:%S.%f" } else { "%X" };
    let text = time.format(format).map(|text| text.to_string()).unwrap_or_default();
    if millis {
        // %f has microseconds, a log line shows milliseconds
        text.get(..12).unwrap_or(&text).to_string()
    } else {
        text
    }
}

/// Log lines as text: with the time and C: or S: before each line, or the protocol data only
pub fn log_text(lines: &[LogLine], data_only: bool) -> String {
    lines
        .iter()
        .map(|line| {
            if data_only {
                line.text.clone()
            } else {
                format!("{} {} {}", local_time(&line.time, true), line.who(), line.text)
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// The columns of the sessions: their titles and what each shows of a session
/// What a column shows of a session
type ColumnText = fn(&SessionInfo) -> String;

const COLUMNS: &[(&str, ColumnText)] = &[
    ("Session", |s| s.title()),
    ("User", |s| s.user.clone().unwrap_or_default()),
    ("State", |s| {
        if s.closed {
            "Closed".to_string()
        } else {
            s.state.clone()
        }
    }),
    ("Mailbox", |s| s.mailbox.clone().unwrap_or_default()),
    ("TLS", |s| if s.secure { "TLS".to_string() } else { String::new() }),
    ("Address", |s| s.remote_address.clone().unwrap_or_default()),
    ("Started", |s| local_time(&s.started, false)),
];

pub struct ConnectionsView {
    app: Weak<App>,
    root: gtk::Box,
    pub counters: gtk::Label,
    model: gio::ListStore,
    pub selection: gtk::SingleSelection,
    pub log: gtk::TextView,
    filter: gtk::SearchEntry,
    selected_only: gtk::ToggleButton,
    disconnect: gtk::Button,
    inject: gtk::Button,
    shown_generation: Cell<u64>,
    /// set while the list is filled again, so the selection's signal does not show the log for each step
    reloading: Cell<bool>,
}

/// A flat icon button with its words as the tooltip and the name screen readers say
fn icon(name: &str, words: &str) -> gtk::Button {
    let button = gtk::Button::builder()
        .icon_name(name)
        .tooltip_text(words)
        .valign(gtk::Align::Center)
        .css_classes(["flat"])
        .build();
    button.update_property(&[gtk::accessible::Property::Label(words.trim_end_matches('\u{2026}'))]);
    button
}

/// An item of a popover menu
fn menu_item(label: &str) -> gtk::Button {
    let button = gtk::Button::builder().label(label).css_classes(["flat"]).build();
    if let Some(child) = button.child().and_downcast::<gtk::Label>() {
        child.set_xalign(0.0);
    }
    button
}

impl ConnectionsView {
    pub fn new(app: &Rc<App>) -> Rc<ConnectionsView> {
        let counters = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["dim-label", "numeric", "caption"])
            .build();
        counters.update_property(&[gtk::accessible::Property::Label("IMAP counters")]);
        let clear_closed = icon("edit-clear-all-symbolic", "Clear closed sessions");
        let inject = icon("mail-send-symbolic", "Send raw data\u{2026}");
        let disconnect = icon("network-offline-symbolic", "Disconnect");
        let session_bar = gtk::Box::builder().spacing(4).build();
        session_bar.append(&counters);
        session_bar.append(&clear_closed);
        session_bar.append(&inject);
        session_bar.append(&disconnect);

        let model = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::SingleSelection::builder()
            .model(&model)
            .autoselect(false)
            .can_unselect(true)
            .build();
        let table = gtk::ColumnView::builder()
            .model(&selection)
            .show_column_separators(false)
            .reorderable(false)
            .css_classes(["data-table"])
            .build();
        table.update_property(&[gtk::accessible::Property::Label("Sessions")]);
        for (index, (title, text)) in COLUMNS.iter().enumerate() {
            let text = *text;
            let factory = gtk::SignalListItemFactory::new();
            factory.connect_setup(|_, item| {
                let label = gtk::Label::builder()
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .build();
                item.downcast_ref::<gtk::ListItem>()
                    .expect("a list item")
                    .set_child(Some(&label));
            });
            factory.connect_bind(move |_, item| {
                let item = item.downcast_ref::<gtk::ListItem>().expect("a list item");
                let (Some(label), Some(object)) = (
                    item.child().and_downcast::<gtk::Label>(),
                    item.item().and_downcast::<glib::BoxedAnyObject>(),
                ) else {
                    return;
                };
                let session = object.borrow::<SessionInfo>();
                label.set_label(&text(&session));
                if session.closed {
                    label.add_css_class("dim-label");
                } else {
                    label.remove_css_class("dim-label");
                }
            });
            let column = gtk::ColumnViewColumn::builder()
                .title(*title)
                .factory(&factory)
                .resizable(true)
                .expand(index == 1 || index == 5)
                .build();
            table.append_column(&column);
        }
        let table_scroll = gtk::ScrolledWindow::builder()
            .child(&table)
            .vexpand(true)
            .min_content_height(140)
            .css_classes(["card"])
            .build();
        table_scroll.set_overflow(gtk::Overflow::Hidden);

        let selected_only = gtk::ToggleButton::with_label("Selected");
        selected_only.set_tooltip_text(Some("The log of the selected session"));
        let all = gtk::ToggleButton::with_label("All");
        all.set_tooltip_text(Some("The log of all sessions"));
        all.set_group(Some(&selected_only));
        all.set_active(true);
        let scope = gtk::Box::builder()
            .css_classes(["linked"])
            .valign(gtk::Align::Center)
            .build();
        scope.append(&selected_only);
        scope.append(&all);
        let filter = gtk::SearchEntry::builder()
            .placeholder_text("Filter")
            .width_chars(8)
            .hexpand(true)
            .build();
        let copy = icon("edit-copy-symbolic", crate::generated::words::COPY);
        let copy_data = menu_item("Copy data only");
        let save = menu_item("Save\u{2026}");
        let clear = menu_item("Clear the log");
        let items = gtk::Box::new(gtk::Orientation::Vertical, 0);
        items.append(&copy_data);
        items.append(&save);
        items.append(&clear);
        let popover = gtk::Popover::builder().child(&items).css_classes(["menu"]).build();
        for item in [&copy_data, &save, &clear] {
            let popover = popover.clone();
            item.connect_clicked(move |_| popover.popdown());
        }
        let more = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .tooltip_text("More")
            .popover(&popover)
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .build();
        let log_bar = gtk::Box::builder().spacing(4).build();
        log_bar.append(&scope);
        log_bar.append(&filter);
        log_bar.append(&copy);
        log_bar.append(&more);

        let log = gtk::TextView::builder()
            .editable(false)
            .cursor_visible(false)
            .monospace(true)
            .wrap_mode(gtk::WrapMode::WordChar)
            .top_margin(8)
            .bottom_margin(8)
            .left_margin(10)
            .right_margin(10)
            .css_classes(["protocol-log"])
            .build();
        log.update_property(&[gtk::accessible::Property::Label("Protocol log")]);
        let log_scroll = gtk::ScrolledWindow::builder()
            .child(&log)
            .vexpand(true)
            .css_classes(["card"])
            .build();
        log_scroll.set_overflow(gtk::Overflow::Hidden);

        let top = gtk::Box::new(gtk::Orientation::Vertical, 8);
        top.append(&session_bar);
        top.append(&table_scroll);
        top.set_margin_bottom(6);
        let bottom = gtk::Box::new(gtk::Orientation::Vertical, 8);
        bottom.append(&log_bar);
        bottom.append(&log_scroll);
        bottom.set_margin_top(6);
        let paned = gtk::Paned::builder()
            .orientation(gtk::Orientation::Vertical)
            .start_child(&top)
            .end_child(&bottom)
            .resize_start_child(false)
            .shrink_start_child(false)
            .shrink_end_child(false)
            .position(230)
            .wide_handle(false)
            .vexpand(true)
            .build();
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        root.set_margin_top(12);
        root.set_margin_bottom(12);
        root.set_margin_start(12);
        root.set_margin_end(12);
        root.append(&paned);

        let view = Rc::new(ConnectionsView {
            app: Rc::downgrade(app),
            root,
            counters,
            model,
            selection,
            log,
            filter,
            selected_only,
            disconnect,
            inject,
            shown_generation: Cell::new(u64::MAX),
            reloading: Cell::new(false),
        });
        view.connect(app, &clear_closed, &copy, &copy_data, &save, &clear);
        view.refresh();
        view.refresh_stats();
        let weak = Rc::downgrade(&view);
        glib::timeout_add_local(Duration::from_secs(2), move || match weak.upgrade() {
            Some(view) => {
                view.refresh_stats();
                glib::ControlFlow::Continue
            }
            None => glib::ControlFlow::Break,
        });
        view
    }

    fn connect(
        self: &Rc<Self>,
        app: &Rc<App>,
        clear_closed: &gtk::Button,
        copy: &gtk::Button,
        copy_data: &gtk::Button,
        save: &gtk::Button,
        clear: &gtk::Button,
    ) {
        let weak = Rc::downgrade(self);
        app.connections.on_change(Some(Rc::new(move || {
            if let Some(view) = weak.upgrade() {
                view.refresh();
                view.refresh_stats();
            }
        })));
        let on = |button: &gtk::Button, act: fn(&Rc<ConnectionsView>)| {
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |_| {
                if let Some(view) = weak.upgrade() {
                    act(&view);
                }
            });
        };
        on(clear_closed, |view| {
            if let Some(app) = view.app.upgrade() {
                app.connections.clear_closed();
            }
        });
        on(copy, |view| view.copy(false));
        on(copy_data, |view| view.copy(true));
        on(save, |view| view.save());
        on(clear, |view| {
            if let Some(app) = view.app.upgrade() {
                let session = view.log_session();
                app.connections.clear_log(session.as_deref());
            }
        });
        on(&self.disconnect, |view| view.disconnect_selected());
        on(&self.inject, |view| view.inject_raw());
        let weak = Rc::downgrade(self);
        self.selection.connect_selected_notify(move |_| {
            if let Some(view) = weak.upgrade()
                && !view.reloading.get()
            {
                view.update_buttons();
                view.show_log();
            }
        });
        let weak = Rc::downgrade(self);
        self.filter.connect_search_changed(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_log();
            }
        });
        let weak = Rc::downgrade(self);
        self.selected_only.connect_toggled(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_log();
            }
        });
    }

    pub fn selected(&self) -> Option<SessionInfo> {
        self.selection
            .selected_item()
            .and_downcast::<glib::BoxedAnyObject>()
            .map(|object| object.borrow::<SessionInfo>().clone())
    }

    /// The session whose log shows, None for all
    fn log_session(&self) -> Option<String> {
        if self.selected_only.is_active() {
            Some(self.selected().map(|session| session.id).unwrap_or_default())
        } else {
            None
        }
    }

    /// Shows the sessions again, keeping the selected one, and the log when it changed
    pub fn refresh(&self) {
        let Some(app) = self.app.upgrade() else { return };
        let selected = self.selected().map(|session| session.id);
        let sessions = app.connections.ordered();
        self.reloading.set(true);
        let items: Vec<glib::BoxedAnyObject> = sessions.iter().cloned().map(glib::BoxedAnyObject::new).collect();
        self.model.splice(0, self.model.n_items(), &items);
        let index = selected.and_then(|id| sessions.iter().position(|session| session.id == id));
        self.selection
            .set_selected(index.map_or(gtk::INVALID_LIST_POSITION, |index| index as u32));
        self.reloading.set(false);
        self.update_buttons();
        if app.connections.generation.get() != self.shown_generation.get() {
            self.show_log();
        }
    }

    fn update_buttons(&self) {
        let selected = self.selected();
        let open = selected.as_ref().is_some_and(|session| !session.closed);
        self.disconnect.set_sensitive(open);
        self.inject
            .set_sensitive(open && selected.is_some_and(|session| session.kind == "imap"));
    }

    fn refresh_stats(self: &Rc<Self>) {
        let Some(sidecar) = self.app.upgrade().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send("stats", json!({}), move |reply| {
            if let Some(view) = weak.upgrade() {
                let line = match reply {
                    Ok(stats) if stats.is_object() => crate::forms::stats_line(&stats),
                    _ => String::new(),
                };
                view.counters.set_label(&line);
            }
        });
    }

    fn shown_lines(&self) -> Vec<LogLine> {
        let Some(app) = self.app.upgrade() else {
            return Vec::new();
        };
        app.connections
            .shown_lines(self.log_session().as_deref(), &self.filter.text())
    }

    /// The log of the selected session or of all, the time and C: or S: quieter, the client's lines in the accent
    /// color; it keeps to the end when it was there
    fn show_log(&self) {
        let Some(app) = self.app.upgrade() else { return };
        self.shown_generation.set(app.connections.generation.get());
        let lines = self.shown_lines();
        let buffer = self.log.buffer();
        let table = buffer.tag_table();
        let tag = |name: &str| {
            table.lookup(name).unwrap_or_else(|| {
                let tag = gtk::TextTag::new(Some(name));
                table.add(&tag);
                tag
            })
        };
        let dark = adw::StyleManager::default().is_dark();
        tag("meta").set_foreground_rgba(Some(&if dark {
            gtk::gdk::RGBA::new(1.0, 1.0, 1.0, 0.45)
        } else {
            gtk::gdk::RGBA::new(0.0, 0.0, 0.0, 0.45)
        }));
        tag("in").set_foreground(Some(if dark { "#78aeed" } else { "#1c71d8" }));
        tag("ui").set_foreground_rgba(Some(&if dark {
            gtk::gdk::RGBA::new(1.0, 1.0, 1.0, 0.6)
        } else {
            gtk::gdk::RGBA::new(0.0, 0.0, 0.0, 0.6)
        }));
        let scroll = self.log.parent().and_downcast::<gtk::ScrolledWindow>();
        let at_end = scroll.as_ref().is_none_or(|scroll| {
            let adjustment = scroll.vadjustment();
            adjustment.value() + adjustment.page_size() >= adjustment.upper() - 20.0
        });
        buffer.set_text("");
        if lines.is_empty() {
            let mut end = buffer.end_iter();
            buffer.insert_with_tags_by_name(&mut end, "No traffic yet.", &["meta"]);
            return;
        }
        let all = !self.selected_only.is_active();
        let start = lines.len().saturating_sub(5000);
        for line in &lines[start..] {
            let mut end = buffer.end_iter();
            let session = if all {
                format!(" {:<8}", line.session)
            } else {
                String::new()
            };
            let prefix = format!("{}{session} {} ", local_time(&line.time, true), line.who());
            buffer.insert_with_tags_by_name(&mut end, &prefix, &["meta"]);
            let mut end = buffer.end_iter();
            let text = format!("{}\n", line.text);
            match line.direction.as_str() {
                "in" => buffer.insert_with_tags_by_name(&mut end, &text, &["in"]),
                "ui" => buffer.insert_with_tags_by_name(&mut end, &text, &["ui"]),
                _ => buffer.insert(&mut end, &text),
            }
        }
        if at_end {
            let mark = buffer.create_mark(None, &buffer.end_iter(), false);
            self.log.scroll_mark_onscreen(&mark);
            buffer.delete_mark(&mark);
        }
    }

    fn copy(&self, data_only: bool) {
        self.root
            .clipboard()
            .set_text(&log_text(&self.shown_lines(), data_only));
    }

    fn save(self: &Rc<Self>) {
        let Some(window) = self.root.root().and_downcast::<gtk::Window>() else {
            return;
        };
        let dialog = gtk::FileDialog::builder()
            .title("Save the protocol log")
            .initial_name("protocol-log.txt")
            .modal(true)
            .build();
        let text = log_text(&self.shown_lines(), false);
        let weak = self.app.clone();
        dialog.save(Some(&window), gio::Cancellable::NONE, move |file| {
            let Some(path) = file.ok().and_then(|file| file.path()) else {
                return;
            };
            if let (Err(error), Some(app)) = (std::fs::write(&path, text), weak.upgrade()) {
                app.alert("Could not save the log", Some(&error.to_string()));
            }
        });
    }

    fn disconnect_selected(&self) {
        let (Some(app), Some(session)) = (self.app.upgrade(), self.selected()) else {
            return;
        };
        if !session.closed {
            app.request("disconnect", json!({ "id": session.id }), "Could not disconnect");
        }
    }

    fn inject_raw(&self) {
        let (Some(app), Some(session)) = (self.app.upgrade(), self.selected()) else {
            return;
        };
        if session.closed {
            return;
        }
        let dialog = adw::AlertDialog::new(
            Some(&format!("Send raw data to {}", session.title())),
            Some("The line goes to the client as it is, the server adds CRLF."),
        );
        let entry = gtk::Entry::builder()
            .text("* OK [ALERT] Server maintenance in 5 minutes")
            .activates_default(true)
            .build();
        dialog.set_extra_child(Some(&entry));
        dialog.add_responses(&[("cancel", crate::generated::words::CANCEL), ("send", "Send")]);
        dialog.set_response_appearance("send", adw::ResponseAppearance::Suggested);
        dialog.set_default_response(Some("send"));
        dialog.set_close_response("cancel");
        let target = app.clone();
        dialog.connect_response(None, move |_, response| {
            if response == "send" {
                target.request(
                    "inject",
                    json!({ "id": session.id, "data": entry.text().as_str() }),
                    "Could not send the data",
                );
            }
        });
        dialog.present(Some(&app.main().window));
    }
}

impl SectionView for ConnectionsView {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn refresh(&self) {}
}

impl Drop for ConnectionsView {
    fn drop(&mut self) {
        if let Some(app) = self.app.upgrade() {
            app.connections.on_change(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sessions_keep_what_later_events_leave_out() {
        let open = json!({ "type": "open", "id": "imap-1", "number": 1, "kind": "imap", "state": "Not Authenticated",
            "remoteAddress": "127.0.0.1", "started": "2026-12-07T10:00:00.000Z", "secure": false });
        let first = SessionInfo::from_event(&open, None).unwrap();
        assert_eq!(first.title(), "IMAP 1");
        let login = json!({ "type": "login", "id": "imap-1", "user": "testuser", "state": "Authenticated" });
        let second = SessionInfo::from_event(&login, Some(&first)).unwrap();
        assert_eq!(second.user.as_deref(), Some("testuser"));
        assert_eq!(second.remote_address.as_deref(), Some("127.0.0.1"));
        assert_eq!(second.started, first.started);
        assert!(!second.closed);
        let close = SessionInfo::from_event(&json!({ "type": "close", "id": "imap-1" }), Some(&second)).unwrap();
        assert!(close.closed);
        assert_eq!(close.user.as_deref(), Some("testuser"));
        assert!(SessionInfo::from_event(&json!({ "type": "open" }), None).is_none());
    }

    #[test]
    fn the_store_orders_sessions_and_splits_lines() {
        let store = Rc::new(ConnectionsStore::default());
        for (id, kind) in [
            ("imap-1", "open"),
            ("imap-2", "open"),
            ("imap-3", "open"),
            ("imap-1", "close"),
        ] {
            store.session(&json!({ "type": kind, "id": id, "number": 1 }));
        }
        let ids: Vec<String> = store.ordered().into_iter().map(|session| session.id).collect();
        assert_eq!(ids, ["imap-3", "imap-2", "imap-1"]);
        store.clear_closed();
        assert_eq!(store.sessions.borrow().len(), 2);

        store.trace(&json!({ "id": "imap-2", "direction": "in", "text": "a LOGIN testuser testpass\r\n", "time": "" }));
        store.trace(&json!({ "id": "imap-3", "direction": "out", "text": "* OK ready\r\na OK done\r\n", "time": "" }));
        assert_eq!(store.lines.borrow().len(), 3);
        assert_eq!(store.generation.get(), 2);
        assert_eq!(store.shown_lines(Some("imap-3"), "").len(), 2);
        assert_eq!(store.shown_lines(None, "login").len(), 1);
        assert_eq!(
            log_text(&store.shown_lines(Some("imap-2"), ""), true),
            "a LOGIN testuser testpass"
        );
        assert!(log_text(&store.shown_lines(Some("imap-2"), ""), false).ends_with("C: a LOGIN testuser testpass"));
        store.clear_log(Some("imap-3"));
        assert_eq!(store.lines.borrow().len(), 1);
        store.clear_log(None);
        assert!(store.lines.borrow().is_empty());
    }
}
