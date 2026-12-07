//! The logic of Messages apart from its widgets: the list's messages as the sidecar describes them, the search, the
//! order, the folder list's names, the Outbox's SMTP envelope, the content rules of the web views and the light look
//! of a preview shown as sent.

use serde_json::{Value, json};

/// The path the sidecar takes for the Outbox (OUTBOX in sidecar/src/outbox.js)
pub const OUTBOX: &str = "\\Outbox";

/// A message of the list (the sidecar's `messages`)
#[derive(Clone, Debug, PartialEq)]
pub struct Summary {
    pub uid: u64,
    pub flags: Vec<String>,
    pub size: u64,
    pub from: String,
    pub from_name: String,
    pub to: String,
    pub subject: String,
    /// the ISO date of the message, or when it arrived
    pub received: String,
    pub has_attachments: bool,
}

impl Summary {
    pub fn from_value(value: &Value) -> Option<Summary> {
        let text = |key: &str| value.get(key).and_then(Value::as_str).unwrap_or("").to_string();
        Some(Summary {
            uid: value.get("uid")?.as_u64()?,
            flags: value
                .get("flags")
                .and_then(Value::as_array)
                .map(|flags| flags.iter().filter_map(Value::as_str).map(str::to_string).collect())
                .unwrap_or_default(),
            size: value.get("size").and_then(Value::as_u64).unwrap_or(0),
            from: text("from"),
            from_name: text("fromName"),
            to: text("to"),
            subject: text("subject"),
            received: text("received"),
            has_attachments: value.get("hasAttachments").and_then(Value::as_bool).unwrap_or(false),
        })
    }

    pub fn has(&self, flag: &str) -> bool {
        self.flags.iter().any(|own| own.eq_ignore_ascii_case(flag))
    }

    pub fn seen(&self) -> bool {
        self.has("\\Seen")
    }

    pub fn flagged(&self) -> bool {
        self.has("\\Flagged")
    }

    pub fn deleted(&self) -> bool {
        self.has("\\Deleted")
    }

    /// The flags column of the list: one mark (deleted, else flagged, else unread), its style class, and every state
    /// in words for the tooltip
    pub fn mark(&self) -> (&'static str, &'static str, String) {
        let mut states = Vec::new();
        if !self.seen() {
            states.push("Unread");
        }
        if self.flagged() {
            states.push("Flagged");
        }
        if self.deleted() {
            states.push("Deleted");
        }
        let (mark, class) = if self.deleted() {
            ("\u{2715}", "deleted-mark")
        } else if self.flagged() {
            ("\u{2605}", "flag-star")
        } else if !self.seen() {
            ("\u{25cf}", "unread-dot")
        } else {
            ("", "")
        };
        (mark, class, states.join(", "))
    }

    /// Whether the search finds it: in the sender, the subject or the recipients, any case
    pub fn matches(&self, query: &str) -> bool {
        let needle = query.trim().to_lowercase();
        needle.is_empty()
            || [&self.from, &self.from_name, &self.subject, &self.to]
                .iter()
                .any(|field| field.to_lowercase().contains(&needle))
    }
}

/// The messages of a folder as the list shows them: newest first, those the search finds
pub fn listed(messages: &[Value], query: &str) -> Vec<Summary> {
    let mut list: Vec<Summary> = messages
        .iter()
        .filter_map(Summary::from_value)
        .filter(|summary| summary.matches(query))
        .collect();
    // ISO dates in UTC sort as text; the same date keeps the newer UID first
    list.sort_by(|a, b| b.received.cmp(&a.received).then(b.uid.cmp(&a.uid)));
    list
}

/// A folder of the folder list (the sidecar's `mailboxes`)
#[derive(Clone, Debug, PartialEq)]
pub struct Folder {
    pub path: String,
    pub name: String,
    pub depth: usize,
    pub unseen: u64,
    pub special_use: Option<String>,
    pub selectable: bool,
    pub can_rename: bool,
    pub can_delete: bool,
}

/// The folders in the sidecar's order, each with how deep it sits under its parents
pub fn folders(mailboxes: &[Value]) -> Vec<Folder> {
    let mut folders: Vec<Folder> = Vec::new();
    for mailbox in mailboxes {
        let text = |key: &str| mailbox.get(key).and_then(Value::as_str).map(str::to_string);
        let flag = |key: &str| mailbox.get(key).and_then(Value::as_bool).unwrap_or(false);
        let Some(path) = text("path") else { continue };
        let parent = text("parent");
        let depth = parent
            .and_then(|parent| {
                folders
                    .iter()
                    .find(|folder| folder.path == parent)
                    .map(|folder| folder.depth + 1)
            })
            .unwrap_or(0);
        folders.push(Folder {
            name: text("name").unwrap_or_else(|| path.clone()),
            path,
            depth,
            unseen: mailbox.get("unseen").and_then(Value::as_u64).unwrap_or(0),
            special_use: text("specialUse"),
            selectable: mailbox.get("selectable").and_then(Value::as_bool).unwrap_or(true),
            can_rename: flag("canRename"),
            can_delete: flag("canDelete"),
        });
    }
    folders
}

/// The symbolic icon of a folder by its special use
pub fn folder_icon(special_use: Option<&str>, path: &str) -> &'static str {
    // Adwaita has no inbox or outbox icon, the app's own (shell/icons) stand in
    if path == "INBOX" {
        return "ic-mail-symbolic";
    }
    if path == OUTBOX {
        return "ic-mail-arrow-up-symbolic";
    }
    match special_use {
        Some("\\Sent") => "mail-send-symbolic",
        Some("\\Drafts") => "document-edit-symbolic",
        Some("\\Trash") => "user-trash-symbolic",
        Some("\\Junk") => "mail-mark-junk-symbolic",
        Some("\\Archive") => "folder-documents-symbolic",
        _ => "folder-symbolic",
    }
}

/// The lines of an Outbox message's SMTP envelope: MAIL FROM and RCPT TO, every recipient (a Bcc too)
pub fn envelope_lines(envelope: &Value) -> Vec<(&'static str, String)> {
    let from = envelope.get("from").and_then(Value::as_str).unwrap_or("");
    let to: Vec<String> = match envelope.get("to") {
        Some(Value::Array(list)) => list.iter().filter_map(Value::as_str).map(str::to_string).collect(),
        Some(Value::String(one)) => vec![one.clone()],
        _ => Vec::new(),
    };
    vec![
        (
            "MAIL FROM",
            if from.is_empty() {
                "<>".to_string()
            } else {
                from.to_string()
            },
        ),
        ("RCPT TO", to.join(", ")),
    ]
}

/// The address a test account's mail comes from: the user name when it is an address, else at imapkit.local
pub fn account_address(user: &str) -> String {
    if user.contains('@') {
        user.to_string()
    } else {
        format!("{user}@imapkit.local")
    }
}

/// The content rules of the web views (WebKit's content blockers): every load blocked but data: (and the document
/// itself, about:blank); with `pictures` also http(s) images, for a message whose pictures the user let in
pub fn content_rules(pictures: bool) -> String {
    let mut rules = vec![
        json!({ "trigger": { "url-filter": ".*" }, "action": { "type": "block" } }),
        // WebKit's rules take no alternatives in a filter: one rule each
        json!({ "trigger": { "url-filter": "^data:" }, "action": { "type": "ignore-previous-rules" } }),
        json!({ "trigger": { "url-filter": "^about:" }, "action": { "type": "ignore-previous-rules" } }),
    ];
    if pictures {
        rules.push(json!({
            "trigger": { "url-filter": "^https?://", "resource-type": ["image"] },
            "action": { "type": "ignore-previous-rules" }
        }));
    }
    Value::Array(rules).to_string()
}

/// A preview shown as sent in a dark window: its dark look taken out, so it shows in the light colors it was
/// written for whatever the window is (WebKit's prefers-color-scheme follows the app's style)
pub fn force_light(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let lower = html.to_ascii_lowercase();
    let mut at = 0;
    // a dark media query never matches; a page that asks for both looks asks for the light one only
    const DARK: &str = "prefers-color-scheme";
    while let Some(found) = lower[at..].find(DARK) {
        let start = at + found;
        let after = start + DARK.len();
        let rest = &lower[after..];
        let skipped = rest.len() - rest.trim_start_matches([' ', ':', '\t']).len();
        out.push_str(&html[at..after]);
        if rest[skipped..].starts_with("dark") && rest[..skipped].contains(':') {
            out.push_str(&html[after..after + skipped]);
            out.push_str("never-dark");
            at = after + skipped + "dark".len();
        } else {
            at = after;
        }
    }
    out.push_str(&html[at..]);
    out.replace("content=\"light dark\"", "content=\"light\"")
        .replace("color-scheme:light dark", "color-scheme:light")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(uid: u64, subject: &str, from: &str, received: &str, flags: &[&str]) -> Value {
        json!({ "uid": uid, "subject": subject, "from": from, "fromName": from, "to": "testuser@imapkit.local",
            "received": received, "flags": flags, "size": 100 })
    }

    #[test]
    fn the_list_is_newest_first_and_searched() {
        let messages = vec![
            message(
                1,
                "Welcome",
                "ImapKit <hello@imapkit.local>",
                "2026-12-01T10:00:00.000Z",
                &["\\Seen"],
            ),
            message(
                2,
                "Remote pictures",
                "Sender <sender@example.com>",
                "2026-12-07T10:00:00.000Z",
                &[],
            ),
            message(
                3,
                "Same time",
                "Other <o@example.com>",
                "2026-12-07T10:00:00.000Z",
                &["\\Flagged"],
            ),
        ];
        let uids = |list: Vec<Summary>| list.into_iter().map(|s| s.uid).collect::<Vec<_>>();
        assert_eq!(uids(listed(&messages, "")), [3, 2, 1]);
        assert_eq!(uids(listed(&messages, "remote")), [2]);
        assert_eq!(uids(listed(&messages, "SENDER@example")), [2]);
        assert_eq!(uids(listed(&messages, "testuser")), [3, 2, 1]);
        assert!(listed(&messages, "nothing").is_empty());
        let list = listed(&messages, "");
        assert!(list[0].flagged() && !list[0].seen());
        assert!(list[2].seen());
        assert!(Summary::from_value(&json!({ "subject": "no uid" })).is_none());
    }

    #[test]
    fn folders_know_their_depth() {
        let list = folders(&[
            json!({ "path": "INBOX", "name": "Inbox", "parent": null, "unseen": 1 }),
            json!({ "path": "Work", "name": "Work", "parent": null }),
            json!({ "path": "Work/Old", "name": "Old", "parent": "Work", "canRename": true, "canDelete": true }),
            json!({ "path": "Trash", "name": "Trash", "specialUse": "\\Trash" }),
        ]);
        assert_eq!(list.iter().map(|f| f.depth).collect::<Vec<_>>(), [0, 0, 1, 0]);
        assert_eq!(list[0].unseen, 1);
        assert!(list[2].can_delete && !list[0].can_delete);
        assert_eq!(
            folder_icon(list[3].special_use.as_deref(), "Trash"),
            "user-trash-symbolic"
        );
        assert_eq!(folder_icon(None, OUTBOX), "ic-mail-arrow-up-symbolic");
    }

    #[test]
    fn the_envelope_names_every_recipient() {
        let lines = envelope_lines(&json!({ "from": "a@example.com", "to": ["b@example.com", "hidden@example.com"] }));
        assert_eq!(lines[0], ("MAIL FROM", "a@example.com".to_string()));
        assert_eq!(lines[1], ("RCPT TO", "b@example.com, hidden@example.com".to_string()));
        assert_eq!(envelope_lines(&json!({}))[0].1, "<>");
        assert_eq!(account_address("testuser"), "testuser@imapkit.local");
        assert_eq!(account_address("alice@example.com"), "alice@example.com");
    }

    #[test]
    fn the_rules_block_all_but_data() {
        let blocked: Value = serde_json::from_str(&content_rules(false)).unwrap();
        assert_eq!(blocked.as_array().unwrap().len(), 3);
        assert_eq!(blocked[0]["action"]["type"], "block");
        assert_eq!(blocked[0]["trigger"]["url-filter"], ".*");
        assert_eq!(blocked[1]["trigger"]["url-filter"], "^data:");
        assert_eq!(blocked[2]["trigger"]["url-filter"], "^about:");
        // no alternatives in a filter, WebKit refuses them
        assert!(!content_rules(true).contains('|'));
        let pictures: Value = serde_json::from_str(&content_rules(true)).unwrap();
        assert_eq!(pictures[3]["trigger"]["resource-type"], json!(["image"]));
        assert_eq!(pictures[3]["action"]["type"], "ignore-previous-rules");
    }

    #[test]
    fn a_preview_shown_as_sent_drops_its_dark_look() {
        let html = "<meta name=\"color-scheme\" content=\"light dark\"><style>:root{color-scheme:light dark}\
            @media (prefers-color-scheme:dark){html{background:#222}}@media (Prefers-Color-Scheme: Dark){a{}}\
            @media (prefers-color-scheme: light){b{}}</style>";
        let light = force_light(html);
        assert!(!light.to_lowercase().contains("scheme:dark"));
        assert!(!light.to_lowercase().contains("scheme: dark"));
        assert!(light.contains("(prefers-color-scheme:never-dark)"));
        assert!(light.contains("(Prefers-Color-Scheme: never-dark)"));
        assert!(light.contains("(prefers-color-scheme: light)"));
        assert!(light.contains("content=\"light\"") && light.contains("color-scheme:light}"));
    }
}
