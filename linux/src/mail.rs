//! The logic of Messages apart from its widgets: the list's messages as the sidecar describes them, the search, the
//! order, the folder list, the addresses of the reading pane and the light look of a preview shown as sent.

use serde_json::Value;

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
    /// the file name of Save as .eml
    pub eml_name: String,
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
            eml_name: text("emlName"),
        })
    }

    /// The flags of a flags event, `[{ uid, flags }]`: true when they changed this message's
    pub fn take_flags(&mut self, changes: &[Value]) -> bool {
        let Some(change) = changes
            .iter()
            .find(|change| change.get("uid").and_then(Value::as_u64) == Some(self.uid))
        else {
            return false;
        };
        let flags: Vec<String> = change
            .get("flags")
            .and_then(Value::as_array)
            .map(|flags| flags.iter().filter_map(Value::as_str).map(str::to_string).collect())
            .unwrap_or_default();
        if flags == self.flags {
            return false;
        }
        self.flags = flags;
        true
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

/// The messages of a folder as the list shows them: those the search finds, in the sidecar's order (the sort asked
/// for)
pub fn listed(messages: &[Value], query: &str) -> Vec<Summary> {
    messages
        .iter()
        .filter_map(Summary::from_value)
        .filter(|summary| summary.matches(query))
        .collect()
}

/// The line over the list: "2 messages, 1 unread"
pub fn count_line(messages: &[Value]) -> String {
    let unread = messages
        .iter()
        .filter_map(Summary::from_value)
        .filter(|summary| !summary.seen())
        .count();
    let count = messages.len();
    let total = format!("{count} message{}", if count == 1 { "" } else { "s" });
    if unread > 0 {
        format!("{total}, {unread} unread")
    } else {
        total
    }
}

/// A folder of the folder list (the sidecar's `mailboxes`)
#[derive(Clone, Debug, PartialEq)]
pub struct Folder {
    pub path: String,
    pub name: String,
    /// its icon in shell/icons
    pub icon: String,
    /// 0 at the top level
    pub depth: usize,
    pub unseen: u64,
    pub selectable: bool,
    pub can_rename: bool,
    pub can_delete: bool,
}

impl Folder {
    pub fn from_value(mailbox: &Value) -> Option<Folder> {
        let text = |key: &str| mailbox.get(key).and_then(Value::as_str).map(str::to_string);
        let flag = |key: &str| mailbox.get(key).and_then(Value::as_bool).unwrap_or(false);
        let path = text("path")?;
        Some(Folder {
            name: text("name").unwrap_or_else(|| path.clone()),
            icon: text("icon").unwrap_or_else(|| "folder".to_string()),
            path,
            depth: mailbox.get("depth").and_then(Value::as_u64).unwrap_or(0) as usize,
            unseen: mailbox.get("unseen").and_then(Value::as_u64).unwrap_or(0),
            selectable: mailbox.get("selectable").and_then(Value::as_bool).unwrap_or(true),
            can_rename: flag("canRename"),
            can_delete: flag("canDelete"),
        })
    }
}

/// An address as the reading pane shows it: `Name <address>`, or the address alone
pub fn address_text(name: &str, address: &str) -> String {
    match (name.is_empty(), address.is_empty()) {
        (true, _) => address.to_string(),
        (false, true) => name.to_string(),
        (false, false) => format!("{name} <{address}>"),
    }
}

/// A list of the sidecar's `[{ name, address }]` as one line
pub fn addresses_text(list: Option<&Value>) -> String {
    list.and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|entry| {
            let text = |key: &str| entry.get(key).and_then(Value::as_str).unwrap_or("");
            address_text(text("name"), text("address"))
        })
        .filter(|text| !text.is_empty())
        .collect::<Vec<_>>()
        .join(", ")
}

/// The sidecar's Source document (sourceDocument) in the desktop's monospace `font` at `size` points: the CSS
/// variables it takes its font from, before its head ends
pub fn with_mono_font(document: &str, font: &str, size: f64) -> String {
    let font = font.replace(['"', '<', '>', ';', '\\', '{', '}'], "");
    let style = format!("<style>:root{{--mono:\"{font}\",monospace;--mono-size:{size}pt}}</style>");
    match document.find("</head>") {
        Some(at) => format!("{}{style}{}", &document[..at], &document[at..]),
        None => format!("{style}{document}"),
    }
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
    use serde_json::json;

    fn message(uid: u64, subject: &str, from: &str, received: &str, flags: &[&str]) -> Value {
        json!({ "uid": uid, "subject": subject, "from": from, "fromName": from, "to": "testuser@imapkit.local",
            "received": received, "flags": flags, "size": 100 })
    }

    #[test]
    fn the_list_keeps_the_sidecars_order_and_is_searched() {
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
        assert_eq!(uids(listed(&messages, "")), [1, 2, 3]);
        assert_eq!(uids(listed(&messages, "remote")), [2]);
        assert_eq!(uids(listed(&messages, "SENDER@example")), [2]);
        assert_eq!(uids(listed(&messages, "testuser")), [1, 2, 3]);
        assert!(listed(&messages, "nothing").is_empty());
        let list = listed(&messages, "");
        assert!(list[2].flagged() && !list[2].seen());
        assert!(list[0].seen());
        assert_eq!(count_line(&messages), "3 messages, 2 unread");
        assert_eq!(count_line(&messages[..1]), "1 message");
        assert!(Summary::from_value(&json!({ "subject": "no uid" })).is_none());
    }

    #[test]
    fn folders_and_addresses_come_from_the_sidecar() {
        let folder = Folder::from_value(
            &json!({ "path": "Work/Old", "name": "Old", "icon": "folder", "depth": 1,
            "unseen": 2, "canDelete": true }),
        )
        .unwrap();
        assert_eq!((folder.depth, folder.unseen, folder.icon.as_str()), (1, 2, "folder"));
        assert!(folder.can_delete && !folder.can_rename);
        assert_eq!(address_text("Ann", "a@example.com"), "Ann <a@example.com>");
        assert_eq!(address_text("", "a@example.com"), "a@example.com");
        assert_eq!(
            addresses_text(Some(
                &json!([{ "name": "", "address": "a@x" }, { "name": "B", "address": "b@x" }])
            )),
            "a@x, B <b@x>"
        );
    }

    #[test]
    fn a_flags_event_changes_only_its_message() {
        let mut summary = Summary::from_value(&message(4, "s", "f", "", &[])).unwrap();
        assert!(!summary.take_flags(&[json!({ "uid": 5, "flags": ["\\Seen"] })]));
        assert!(summary.take_flags(&[json!({ "uid": 4, "flags": ["\\Seen"] })]));
        assert!(summary.seen());
        assert!(!summary.take_flags(&[json!({ "uid": 4, "flags": ["\\Seen"] })]));
    }

    #[test]
    fn the_source_takes_the_desktops_monospace_font() {
        let document = "<html><head><meta charset=\"utf-8\"></head><body><div class=\"src\"></div></body></html>";
        let out = with_mono_font(document, "Adwaita Mono", 11.0);
        assert!(out.contains("<style>:root{--mono:\"Adwaita Mono\",monospace;--mono-size:11pt}</style></head>"));
        assert!(with_mono_font("<p>x</p>", "a\"};b", 10.0).starts_with("<style>:root{--mono:\"ab\",monospace"));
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
