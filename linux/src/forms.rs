//! The words and checks of the settings' lists, apart from their widgets: what an account, a rejected recipient, a
//! client or a script rule says in its row, and what is wrong with the values of an editor dialog.

use serde_json::{Map, Value};

use crate::generated::words;

/// The values of an editor dialog by their keys
pub type Values = Map<String, Value>;

/// Values by their keys: an editor dialog's, or an object the sidecar answered with
pub trait Fields {
    fn field(&self, key: &str) -> Option<&Value>;
}

impl Fields for Values {
    fn field(&self, key: &str) -> Option<&Value> {
        self.get(key)
    }
}

impl Fields for Value {
    fn field(&self, key: &str) -> Option<&Value> {
        self.get(key)
    }
}

/// The string at `key`, empty when there is none
pub fn text<'a>(values: &'a impl Fields, key: &str) -> &'a str {
    values.field(key).and_then(Value::as_str).unwrap_or("")
}

/// What is wrong with an account's name while it is typed: None when it will do, Some(None) for an empty name (the
/// dialog's button waits for one), Some(reason) otherwise; `index` is the account edited, None for a new one
pub fn check_account_name(users: &[Value], index: Option<usize>, values: &Values) -> Option<Option<String>> {
    let name = text(values, "username").trim();
    if name.is_empty() {
        return Some(None);
    }
    if name.chars().any(char::is_whitespace) {
        return Some(Some(words::USER_NAME_SPACES.to_string()));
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
        return Some(problem.unwrap_or_else(|| words::USER_NAME_MISSING.to_string()));
    }
    if text(values, "password").is_empty() {
        return Some(words::PASSWORD_MISSING.to_string());
    }
    None
}

/// What is wrong with a rejected recipient
pub fn check_rejected(values: &Values) -> Option<String> {
    if text(values, "address").is_empty() {
        return Some(words::ADDRESS_MISSING.to_string());
    }
    match text(values, "code").trim().parse::<u32>() {
        Ok(code) if (400..=599).contains(&code) => None,
        _ => Some(words::REPLY_CODE.to_string()),
    }
}

/// What is wrong with a rejected recipient while it is typed: Some(None) while the address is empty (Add waits for
/// it), Some(reason) for a reply code that will not do, None when it will do
pub fn rejected_ready(values: &Values) -> Option<Option<String>> {
    if text(values, "address").trim().is_empty() {
        return Some(None);
    }
    check_rejected(values).map(Some)
}

/// What is wrong with an OAuth client while it is typed: Some(None) while the client ID is empty, Some(reason) for a
/// client ID that is taken, None when it will do (a client without redirect URIs takes loopback ones on any port)
pub fn client_ready(clients: &[Value], index: Option<usize>, values: &Values) -> Option<Option<String>> {
    if text(values, "id").trim().is_empty() {
        return Some(None);
    }
    check_client(clients, index, values).map(Some)
}

/// What is wrong with an OAuth client
pub fn check_client(clients: &[Value], index: Option<usize>, values: &Values) -> Option<String> {
    let id = text(values, "id");
    if id.is_empty() {
        return Some(words::CLIENT_ID_MISSING.to_string());
    }
    let taken = clients
        .iter()
        .enumerate()
        .any(|(at, client)| Some(at) != index && client.get("id").and_then(Value::as_str) == Some(id));
    taken.then(|| words::CLIENT_EXISTS.replace("{id}", id))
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
        // while typed: empty fields keep the button waiting without a reason, a wrong value says why
        assert_eq!(
            rejected_ready(&values(json!({ "address": " ", "code": "550" }))),
            Some(None)
        );
        assert_eq!(
            rejected_ready(&values(json!({ "address": "a", "code": "250" }))),
            Some(Some(words::REPLY_CODE.to_string()))
        );
        assert_eq!(rejected_ready(&values(json!({ "address": "a", "code": "550" }))), None);
        assert_eq!(client_ready(&clients, None, &values(json!({ "id": " " }))), Some(None));
        assert_eq!(client_ready(&clients, None, &values(json!({ "id": "app" }))), None);
        assert_eq!(
            client_ready(
                &clients,
                None,
                &values(json!({ "id": "imapkit", "redirectUris": "http://127.0.0.1/" }))
            ),
            Some(Some("There is already a client imapkit.".to_string()))
        );
        assert_eq!(
            client_ready(
                &clients,
                None,
                &values(json!({ "id": "app", "redirectUris": "http://127.0.0.1/" }))
            ),
            None
        );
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
    }
}
