//! What the window shows of the sidecar: the server's state and the line under it, the preferences and the counts in
//! the sidebar, all as the sidecar reports them. Its replies and events update it.

use std::collections::HashMap;

use serde_json::Value;

use crate::generated::words;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ServerState {
    #[default]
    Stopped,
    Starting,
    Running,
    Failed,
}

impl ServerState {
    /// The `state` of a status: starting, running, stopped or failed
    pub fn parse(state: &str) -> Option<ServerState> {
        match state {
            "starting" => Some(ServerState::Starting),
            "running" => Some(ServerState::Running),
            "stopped" => Some(ServerState::Stopped),
            "failed" => Some(ServerState::Failed),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            ServerState::Stopped => words::STATE_STOPPED,
            ServerState::Starting => words::STATE_STARTING,
            ServerState::Running => words::STATE_RUNNING,
            ServerState::Failed => words::STATE_FAILED,
        }
    }

    /// The style class of the dot in front of the state
    pub fn dot_class(self) -> &'static str {
        match self {
            ServerState::Stopped => "stopped",
            ServerState::Starting => "starting",
            ServerState::Running => "running",
            ServerState::Failed => "failed",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Appearance {
    #[default]
    System,
    Light,
    Dark,
}

impl Appearance {
    pub fn parse(value: &str) -> Option<Appearance> {
        match value {
            "system" => Some(Appearance::System),
            "light" => Some(Appearance::Light),
            "dark" => Some(Appearance::Dark),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Appearance::System => "system",
            Appearance::Light => "light",
            Appearance::Dark => "dark",
        }
    }
}

/// Where Messages shows the open message: right of the list, under it, or only in focus mode
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ReadingPane {
    #[default]
    Right,
    Bottom,
    Off,
}

impl ReadingPane {
    pub fn parse(value: &str) -> Option<ReadingPane> {
        match value {
            "right" => Some(ReadingPane::Right),
            "bottom" => Some(ReadingPane::Bottom),
            "off" => Some(ReadingPane::Off),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            ReadingPane::Right => "right",
            ReadingPane::Bottom => "bottom",
            ReadingPane::Off => "off",
        }
    }
}

/// The app's preferences, kept by the sidecar apart from the settings (`setPreferences`, `hello`)
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Preferences {
    pub appearance: Appearance,
    pub messages_as_sent: bool,
    pub reading_pane: ReadingPane,
    pub show_folders: bool,
}

impl Default for Preferences {
    fn default() -> Preferences {
        Preferences {
            appearance: Appearance::default(),
            messages_as_sent: false,
            reading_pane: ReadingPane::default(),
            show_folders: true,
        }
    }
}

impl Preferences {
    /// Reads `{ appearance, messagesAsSent, readingPane, showFolders }`; what is missing or unknown keeps its default
    pub fn from_value(value: &Value) -> Preferences {
        let text = |key: &str| value.get(key).and_then(Value::as_str);
        Preferences {
            appearance: text("appearance").and_then(Appearance::parse).unwrap_or_default(),
            messages_as_sent: value.get("messagesAsSent").and_then(Value::as_bool).unwrap_or(false),
            reading_pane: text("readingPane").and_then(ReadingPane::parse).unwrap_or_default(),
            show_folders: value.get("showFolders").and_then(Value::as_bool).unwrap_or(true),
        }
    }

    /// A preference's value as the command table writes it (`check_value`): the string, or true and false
    pub fn text(&self, preference: &str) -> Option<String> {
        match preference {
            "appearance" => Some(self.appearance.as_str().to_string()),
            "messagesAsSent" => Some(self.messages_as_sent.to_string()),
            "readingPane" => Some(self.reading_pane.as_str().to_string()),
            "showFolders" => Some(self.show_folders.to_string()),
            _ => None,
        }
    }
}

/// The counts of the sidebar by their names (`{ openSessions, outboxUnread }`), which the sections' `badge` names
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Counts(HashMap<String, u64>);

impl Counts {
    pub fn from_value(value: &Value) -> Counts {
        Counts(
            value
                .as_object()
                .map(|counts| {
                    counts
                        .iter()
                        .filter_map(|(name, count)| Some((name.clone(), count.as_u64()?)))
                        .collect()
                })
                .unwrap_or_default(),
        )
    }

    pub fn get(&self, name: &str) -> u64 {
        self.0.get(name).copied().unwrap_or(0)
    }
}

#[derive(Debug, Default)]
pub struct AppState {
    pub server: ServerState,
    /// The line under the state, as the sidecar says it
    pub detail: String,
    /// The last status of the sidecar, as it sent it
    pub status: Value,
    pub preferences: Preferences,
    pub version: String,
    pub counts: Counts,
    /// The saved settings, those the server runs with
    pub config: Value,
    /// The settings as the user changed them, applied with Restart (the restart bar)
    pub draft: Value,
    /// The default settings of the sidecar, for Restore defaults
    pub defaults: Value,
    /// The quirk presets of ImapKit, `[{ name, description }]`
    pub quirks: Vec<Value>,
}

impl AppState {
    /// The reply of `hello`
    pub fn hello(&mut self, hello: &Value) {
        self.version = hello.get("version").and_then(Value::as_str).unwrap_or("").to_string();
        self.preferences = Preferences::from_value(hello.get("preferences").unwrap_or(&Value::Null));
        self.counts = Counts::from_value(hello.get("counts").unwrap_or(&Value::Null));
        self.config = hello
            .get("config")
            .cloned()
            .unwrap_or_else(|| Value::Object(Default::default()));
        self.draft = self.config.clone();
        self.defaults = hello.get("defaults").cloned().unwrap_or(Value::Null);
        self.quirks = hello
            .get("quirks")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if let Some(status) = hello.get("status") {
            self.apply_status(status);
        }
    }

    /// A status reply or event: its `state` and `detail`
    pub fn apply_status(&mut self, status: &Value) {
        if let Some(state) = status.get("state").and_then(Value::as_str).and_then(ServerState::parse) {
            self.server = state;
        }
        if let Some(detail) = status.get("detail").and_then(Value::as_str) {
            self.detail = detail.to_string();
        }
        self.status = status.clone();
    }

    /// Whether the draft differs from the saved settings, the accounts aside: they change at once, never with a
    /// restart
    pub fn changed(&self) -> bool {
        let (Some(draft), Some(config)) = (self.draft.as_object(), self.config.as_object()) else {
            return self.draft != self.config;
        };
        draft
            .keys()
            .chain(config.keys())
            .filter(|key| !LIVE_SETTINGS.contains(&key.as_str()))
            .any(|key| draft.get(key) != config.get(key))
    }

    /// A setting of the draft by its dotted key path, None when it is missing or null
    pub fn value(&self, key: &str) -> Option<&Value> {
        value_at(&self.draft, key)
    }

    /// A list of the draft (users, smtp.rejectRecipients ...), empty when there is none
    pub fn items(&self, key: &str) -> Vec<Value> {
        self.value(key).and_then(Value::as_array).cloned().unwrap_or_default()
    }

    pub fn set(&mut self, key: &str, value: Value) {
        set_at(&mut self.draft, key, value);
    }
}

/// The settings a restart applies: all of them but the accounts (`users`, `defaultAccount`), which the sidecar changes
/// while the server runs; `start` without them keeps the current accounts
pub fn restart_settings(settings: &Value) -> Value {
    let mut settings = settings.clone();
    if let Some(object) = settings.as_object_mut() {
        for key in LIVE_SETTINGS {
            object.remove(*key);
        }
    }
    settings
}

/// The settings that change at once, never with a restart: the accounts
const LIVE_SETTINGS: &[&str] = &["users", "defaultAccount"];

/// The value at a dotted path, `limits.appendLimit`; None when it is missing or null
pub fn value_at<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    let found = path.split('.').try_fold(root, |value, part| value.get(part))?;
    (!found.is_null()).then_some(found)
}

/// Sets the value at a dotted path, making the levels on the way (null for no value)
pub fn set_at(root: &mut Value, path: &str, value: Value) {
    let mut current = root;
    let mut parts = path.split('.').peekable();
    while let Some(part) = parts.next() {
        if !current.is_object() {
            *current = Value::Object(Default::default());
        }
        let object = current.as_object_mut().expect("an object");
        if parts.peek().is_none() {
            object.insert(part.to_string(), value);
            return;
        }
        current = object.entry(part).or_insert(Value::Null);
    }
}

/// A whole number from min to max, None for anything else
pub fn parse_number(text: &str, min: i64, max: i64) -> Option<i64> {
    text.trim()
        .parse::<i64>()
        .ok()
        .filter(|value| (min..=max).contains(value))
}

/// The number after a section in the sidebar, nothing for zero
pub fn count_text(count: u64) -> Option<String> {
    (count > 0).then(|| count.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn preferences_are_read_with_defaults() {
        assert_eq!(
            Preferences::from_value(&json!({ "appearance": "dark", "messagesAsSent": true })),
            Preferences {
                appearance: Appearance::Dark,
                messages_as_sent: true,
                ..Preferences::default()
            }
        );
        let layout = Preferences::from_value(&json!({ "readingPane": "bottom", "showFolders": false }));
        assert_eq!((layout.reading_pane, layout.show_folders), (ReadingPane::Bottom, false));
        assert_eq!(layout.text("readingPane").as_deref(), Some("bottom"));
        assert!(Preferences::default().show_folders);
        assert_eq!(
            Preferences::from_value(&json!({ "appearance": "purple" })),
            Preferences::default()
        );
        assert_eq!(Preferences::from_value(&Value::Null), Preferences::default());
        let light = Preferences::from_value(&json!({ "appearance": "light" }));
        assert_eq!(light.text("appearance").as_deref(), Some("light"));
        assert_eq!(light.text("messagesAsSent").as_deref(), Some("false"));
        assert_eq!(light.text("other"), None);
        for appearance in [Appearance::System, Appearance::Light, Appearance::Dark] {
            assert_eq!(Appearance::parse(appearance.as_str()), Some(appearance));
        }
    }

    #[test]
    fn the_state_and_its_line_come_from_the_sidecar() {
        let mut state = AppState::default();
        assert_eq!(state.server.label(), words::STATE_STOPPED);
        state.hello(&json!({
            "version": "0.5.0",
            "preferences": { "appearance": "light" },
            "counts": { "openSessions": 2, "outboxUnread": 1 },
            "status": { "state": "starting", "detail": "Not listening", "running": false }
        }));
        assert_eq!(state.version, "0.5.0");
        assert_eq!(state.preferences.appearance, Appearance::Light);
        assert_eq!(state.server, ServerState::Starting);
        assert_eq!(state.detail, "Not listening");
        assert_eq!(state.counts.get("openSessions"), 2);

        state.apply_status(&json!({ "state": "running", "detail": "IMAP 0.0.0.0:1143" }));
        assert_eq!(state.server.label(), words::STATE_RUNNING);
        assert_eq!(state.detail, "IMAP 0.0.0.0:1143");

        state.apply_status(&json!({ "state": "failed", "detail": "Port 1143 is in use" }));
        assert_eq!(state.server.label(), words::STATE_FAILED);
        assert_eq!(state.server.dot_class(), "failed");
        assert_eq!(state.detail, "Port 1143 is in use");

        // an unknown state changes nothing
        state.apply_status(&json!({ "state": "sleeping" }));
        assert_eq!(state.server, ServerState::Failed);
    }

    #[test]
    fn settings_by_their_key_paths() {
        let mut state = AppState::default();
        state.hello(&json!({ "config": { "imapPort": 1143, "limits": { "appendLimit": null } } }));
        assert!(!state.changed());
        assert_eq!(state.value("imapPort"), Some(&json!(1143)));
        assert_eq!(state.value("limits.appendLimit"), None);
        assert_eq!(state.value("missing.deeper"), None);
        state.set("limits.appendLimit", json!(1000));
        state.set("smtp.maxSize", json!(5));
        assert!(state.changed());
        assert_eq!(state.value("limits.appendLimit"), Some(&json!(1000)));
        assert_eq!(state.draft["smtp"], json!({ "maxSize": 5 }));
        assert!(state.items("users").is_empty());
        state.draft = state.config.clone();
        assert!(!state.changed());
        state.set("users", json!([{ "username": "a" }]));
        assert_eq!(state.items("users").len(), 1);
        // the accounts change at once, never with a restart
        assert!(!state.changed());
        state.set("defaultAccount", json!("a"));
        assert!(!state.changed());
        assert_eq!(
            restart_settings(&json!({ "users": [], "imapPort": 1 })),
            json!({ "imapPort": 1 })
        );
        assert_eq!(parse_number(" 25 ", 1, 65535), Some(25));
        assert_eq!(parse_number("0", 1, 65535), None);
        assert_eq!(parse_number("x", 1, 65535), None);
    }

    #[test]
    fn counts_by_their_names() {
        let counts = Counts::from_value(&json!({ "openSessions": 3, "outboxUnread": 0, "other": "x" }));
        assert_eq!(counts.get("openSessions"), 3);
        assert_eq!(counts.get("outboxUnread"), 0);
        assert_eq!(counts.get("other"), 0);
        assert_eq!(Counts::from_value(&Value::Null), Counts::default());
        assert_eq!(count_text(0), None);
        assert_eq!(count_text(3).as_deref(), Some("3"));
    }
}
