//! What the window shows of the sidecar: the server's state, the preferences and the counts in the sidebar. The
//! sidecar's replies and events update it; the app tells the window after every change.

use serde_json::Value;

use crate::generated::words;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ServerState {
    NotStarted,
    Starting,
    Running,
    Stopped,
    Failed(String),
}

impl ServerState {
    /// The state of a `status` reply or event
    pub fn from_status(status: &Value) -> ServerState {
        if let Some(error) = status.get("error").and_then(Value::as_str) {
            return ServerState::Failed(error.to_string());
        }
        if status.get("running").and_then(Value::as_bool).unwrap_or(false) {
            ServerState::Running
        } else {
            ServerState::Stopped
        }
    }

    pub fn label(&self) -> &'static str {
        match self {
            ServerState::NotStarted | ServerState::Stopped => words::STATE_STOPPED,
            ServerState::Starting => words::STATE_STARTING,
            ServerState::Running => words::STATE_RUNNING,
            ServerState::Failed(_) => words::STATE_FAILED,
        }
    }

    /// The style class of the dot in front of the state
    pub fn dot_class(&self) -> &'static str {
        match self {
            ServerState::NotStarted | ServerState::Stopped => "stopped",
            ServerState::Starting => "starting",
            ServerState::Running => "running",
            ServerState::Failed(_) => "failed",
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

#[derive(Clone, Debug)]
pub struct AppState {
    pub server: ServerState,
    pub status: Value,
    pub preferences: Preferences,
    pub version: String,
    pub open_sessions: usize,
    pub outbox_unread: u64,
}

impl Default for AppState {
    fn default() -> AppState {
        AppState {
            server: ServerState::NotStarted,
            status: Value::Null,
            preferences: Preferences::default(),
            version: String::new(),
            open_sessions: 0,
            outbox_unread: 0,
        }
    }
}

impl AppState {
    /// The reply of `hello`
    pub fn hello(&mut self, hello: &Value) {
        self.version = hello.get("version").and_then(Value::as_str).unwrap_or("").to_string();
        self.preferences = Preferences::from_value(hello.get("preferences").unwrap_or(&Value::Null));
        if let Some(status) = hello.get("status") {
            self.apply_status(status);
        }
    }

    pub fn apply_status(&mut self, status: &Value) {
        self.server = ServerState::from_status(status);
        self.status = status.clone();
    }

    /// The line under the state, in every state so the block keeps its height: the error of a failed start, the
    /// IMAP address while it runs, Not listening otherwise
    pub fn detail(&self) -> String {
        match &self.server {
            ServerState::Failed(error) => error.clone(),
            ServerState::Running => match self.status.get("imapPort").and_then(Value::as_u64) {
                Some(port) => {
                    let host = self.status.get("host").and_then(Value::as_str).unwrap_or("127.0.0.1");
                    format!("IMAP {host}:{port}")
                }
                None => words::STATE_RUNNING.to_string(),
            },
            _ => words::STATE_NOT_LISTENING.to_string(),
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
    fn the_state_follows_the_status() {
        let mut state = AppState::default();
        assert_eq!(state.server.label(), words::STATE_STOPPED);
        assert_eq!(state.detail(), words::STATE_NOT_LISTENING);
        state.hello(&json!({
            "version": "0.5.0",
            "preferences": { "appearance": "light" },
            "status": { "running": true, "host": "0.0.0.0", "imapPort": 1143 }
        }));
        assert_eq!(state.version, "0.5.0");
        assert_eq!(state.preferences.appearance, Appearance::Light);
        assert_eq!(state.server, ServerState::Running);
        assert_eq!(state.server.label(), words::STATE_RUNNING);
        assert_eq!(state.detail(), "IMAP 0.0.0.0:1143");

        state.apply_status(&json!({ "running": false, "imapPort": 1143 }));
        assert_eq!(state.server, ServerState::Stopped);
        assert_eq!(state.detail(), words::STATE_NOT_LISTENING);

        state.apply_status(&json!({ "running": false, "error": "Port 1143 is in use" }));
        assert_eq!(state.server.label(), words::STATE_FAILED);
        assert_eq!(state.server.dot_class(), "failed");
        assert_eq!(state.detail(), "Port 1143 is in use");
    }

    #[test]
    fn counts_show_only_above_zero() {
        assert_eq!(count_text(0), None);
        assert_eq!(count_text(3).as_deref(), Some("3"));
    }
}
