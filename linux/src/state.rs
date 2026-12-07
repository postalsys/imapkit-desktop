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

/// The app's preferences, kept by the sidecar apart from the settings (`setPreferences`, `hello`)
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Preferences {
    pub appearance: Appearance,
    pub messages_as_sent: bool,
}

impl Preferences {
    /// Reads `{ appearance, messagesAsSent }`; what is missing or unknown keeps its default
    pub fn from_value(value: &Value) -> Preferences {
        Preferences {
            appearance: value
                .get("appearance")
                .and_then(Value::as_str)
                .and_then(Appearance::parse)
                .unwrap_or_default(),
            messages_as_sent: value.get("messagesAsSent").and_then(Value::as_bool).unwrap_or(false),
        }
    }

    /// A preference's value as the command table writes it (`check_value`): the string, or true and false
    pub fn text(&self, preference: &str) -> Option<String> {
        match preference {
            "appearance" => Some(self.appearance.as_str().to_string()),
            "messagesAsSent" => Some(self.messages_as_sent.to_string()),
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
    pub preferences: Preferences,
    pub version: String,
    pub counts: Counts,
}

impl AppState {
    /// The reply of `hello`
    pub fn hello(&mut self, hello: &Value) {
        self.version = hello.get("version").and_then(Value::as_str).unwrap_or("").to_string();
        self.preferences = Preferences::from_value(hello.get("preferences").unwrap_or(&Value::Null));
        self.counts = Counts::from_value(hello.get("counts").unwrap_or(&Value::Null));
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
    }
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
                messages_as_sent: true
            }
        );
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
