//! The words and checks of the settings' lists, apart from their widgets: what an account, a rejected recipient, a
//! client or a script rule says in its row, and what is wrong with the values of an editor dialog.

use serde_json::{Map, Value};

use crate::generated::words;

/// The values of an editor dialog by their keys
pub type Values = Map<String, Value>;

fn text<'a>(values: &'a Values, key: &str) -> &'a str {
    values.get(key).and_then(Value::as_str).unwrap_or("")
}

/// What is wrong with an account's name while it is typed: None when it will do, Some(None) for an empty name (the
/// dialog's button waits for one), Some(reason) otherwise; `index` is the account edited, None for a new one
pub fn check_account_name(users: &[Value], index: Option<usize>, values: &Values) -> Option<Option<String>> {
    let name = text(values, "username").trim();
    if name.is_empty() {
        return Some(None);
    }
    if name.chars().any(char::is_whitespace) {
        return Some(Some("A user name has no spaces, like alice@example.com.".to_string()));
    }
    let taken = users
        .iter()
        .enumerate()
        .any(|(at, user)| Some(at) != index && user.get("username").and_then(Value::as_str) == Some(name));
    taken.then(|| Some(words::ACCOUNT_EXISTS.replace("{name}", name)))
}

/// What is wrong with an account, None when it will do; `index` is the account edited, None for a new one
pub fn check_account(users: &[Value], index: Option<usize>, values: &Values) -> Option<String> {
    if let Some(problem) = check_account_name(users, index, values) {
        return Some(problem.unwrap_or_else(|| "Enter a user name, like alice@example.com.".to_string()));
    }
    if text(values, "password").is_empty() {
        return Some("The account needs a password.".to_string());
    }
    None
}

/// What is wrong with a rejected recipient
pub fn check_rejected(values: &Values) -> Option<String> {
    if text(values, "address").is_empty() {
        return Some("Enter an address, * matches anything.".to_string());
    }
    match text(values, "code").trim().parse::<u32>() {
        Ok(code) if (400..=599).contains(&code) => None,
        _ => Some("The reply code is a 4xx or 5xx code.".to_string()),
    }
}

/// What is wrong with an OAuth client
pub fn check_client(clients: &[Value], index: Option<usize>, values: &Values) -> Option<String> {
    let id = text(values, "id");
    if id.is_empty() {
        return Some("Enter the client ID of your app.".to_string());
    }
    let taken = clients
        .iter()
        .enumerate()
        .any(|(at, client)| Some(at) != index && client.get("id").and_then(Value::as_str) == Some(id));
    taken.then(|| format!("There is already a client {id}."))
}

/// A value as a row shows it: strings as they are, other JSON as JSON
pub fn shown(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        other => other.to_string(),
    }
}

/// The two lines of a script rule's row: what it matches, and what it does
pub fn script_rule(rule: &Value) -> (String, String) {
    let on = rule.get("on").and_then(Value::as_str).unwrap_or("command");
    let matching = rule.get("match").map_or("everything".to_string(), shown);
    let mut effects: Vec<String> = rule
        .as_object()
        .map(|object| {
            object
                .iter()
                .filter(|(key, _)| *key != "on" && *key != "match")
                .map(|(key, value)| format!("{key} {}", shown(value)))
                .collect()
        })
        .unwrap_or_default();
    effects.sort();
    (format!("On {on} matching {matching}"), effects.join(", "))
}

/// "1 message", "2 messages"
pub fn plural(count: u64, word: &str) -> String {
    format!("{count} {word}{}", if count == 1 { "" } else { "s" })
}

/// A size in bytes as a person reads it: 512 bytes, 1.5 KB, 12 MB
pub fn size(bytes: u64) -> String {
    const UNITS: [&str; 4] = ["KB", "MB", "GB", "TB"];
    if bytes < 1024 {
        return plural(bytes, "byte");
    }
    let mut value = bytes as f64 / 1024.0;
    let mut unit = 0;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if value < 10.0 {
        format!("{value:.1} {}", UNITS[unit])
    } else {
        format!("{value:.0} {}", UNITS[unit])
    }
}

/// The IMAP counters as one line after "IMAP:": sessions, logins, commands with NO and BAD, the latency, the traffic
pub fn stats_line(stats: &Value) -> String {
    let number = |path: &[&str]| {
        path.iter()
            .try_fold(stats, |value, key| value.get(key))
            .and_then(Value::as_u64)
            .unwrap_or(0)
    };
    let mut parts = vec![
        plural(number(&["sessions"]), "session"),
        plural(number(&["logins"]), "login"),
        format!(
            "{} ({} NO, {} BAD)",
            plural(number(&["commands", "total"]), "command"),
            number(&["commands", "NO"]),
            number(&["commands", "BAD"])
        ),
    ];
    if let Some(p95) = stats
        .get("latency")
        .and_then(|latency| latency.get("p95"))
        .and_then(Value::as_f64)
    {
        parts.push(format!("p95 {p95:.2} ms"));
    }
    parts.push(format!(
        "in {}, out {}",
        size(number(&["bytes", "in"])),
        size(number(&["bytes", "out"]))
    ));
    format!("IMAP: {}", parts.join("  \u{b7}  "))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn values(value: Value) -> Values {
        value.as_object().cloned().unwrap()
    }

    #[test]
    fn accounts_are_checked() {
        let users = vec![json!({ "username": "testuser", "password": "testpass" })];
        let check = |index, value| check_account(&users, index, &values(value));
        assert_eq!(
            check(None, json!({ "username": "testuser", "password": "x" })).as_deref(),
            Some("An account named testuser already exists.")
        );
        // the account edited keeps its own name
        assert_eq!(check(Some(0), json!({ "username": "testuser", "password": "x" })), None);
        assert!(check(None, json!({ "username": "a b", "password": "x" })).is_some());
        assert!(check(None, json!({ "username": "", "password": "x" })).is_some());
        // while the name is typed: empty waits, a taken one says why
        let name = |value| check_account_name(&users, None, &values(value));
        assert_eq!(name(json!({ "username": "" })), Some(None));
        assert!(matches!(name(json!({ "username": "testuser" })), Some(Some(_))));
        assert_eq!(name(json!({ "username": "alice" })), None);
        assert_eq!(
            check(None, json!({ "username": "alice@example.com", "password": "" })).as_deref(),
            Some("The account needs a password.")
        );
        assert_eq!(
            check(None, json!({ "username": "alice@example.com", "password": "x" })),
            None
        );
    }

    #[test]
    fn rejected_recipients_and_clients_are_checked() {
        assert_eq!(check_rejected(&values(json!({ "address": "*", "code": "550" }))), None);
        assert!(check_rejected(&values(json!({ "address": "", "code": "550" }))).is_some());
        assert!(check_rejected(&values(json!({ "address": "a", "code": "250" }))).is_some());
        assert!(check_rejected(&values(json!({ "address": "a", "code": "x" }))).is_some());
        let clients = vec![json!({ "id": "imapkit" })];
        assert_eq!(
            check_client(&clients, None, &values(json!({ "id": "imapkit" }))).as_deref(),
            Some("There is already a client imapkit.")
        );
        assert_eq!(
            check_client(&clients, Some(0), &values(json!({ "id": "imapkit" }))),
            None
        );
        assert!(check_client(&clients, None, &values(json!({ "id": "" }))).is_some());
    }

    #[test]
    fn rows_say_what_they_hold() {
        assert_eq!(
            script_rule(&json!({ "on": "command", "match": "FETCH", "respond": "NO", "delay": 50 })),
            (
                "On command matching FETCH".to_string(),
                "delay 50, respond NO".to_string()
            )
        );
        assert_eq!(
            script_rule(&json!({ "drop": true })),
            ("On command matching everything".to_string(), "drop true".to_string())
        );
        assert_eq!(plural(1, "message"), "1 message");
        assert_eq!(plural(0, "session"), "0 sessions");
        assert_eq!(size(512), "512 bytes");
        assert_eq!(size(1536), "1.5 KB");
        assert_eq!(size(20 * 1024 * 1024), "20 MB");
        assert_eq!(
            stats_line(&json!({
                "sessions": 2, "logins": 1, "commands": { "total": 7, "NO": 1, "BAD": 0 },
                "latency": { "p95": 1.234 }, "bytes": { "in": 100, "out": 2048 }
            })),
            "IMAP: 2 sessions  \u{b7}  1 login  \u{b7}  7 commands (1 NO, 0 BAD)  \u{b7}  p95 1.23 ms  \u{b7}  in 100 bytes, out 2.0 KB"
        );
    }
}
