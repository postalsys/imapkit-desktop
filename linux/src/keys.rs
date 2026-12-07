//! The names GTK knows the commands and sections by: the actions of the commands, the accelerators of the table's
//! keys, and the ids of the sections (those of shell/ui.toml).

use crate::generated::{COMMANDS, Command, CommandInfo, Key, Section};

/// `StartServer` as `start-server`, `MessagesAsSent` as `messages-as-sent`
fn kebab(name: &str) -> String {
    let mut out = String::new();
    for (i, c) in name.chars().enumerate() {
        if c.is_ascii_uppercase() {
            if i > 0 {
                out.push('-');
            }
            out.push(c.to_ascii_lowercase());
        } else {
            out.push(c);
        }
    }
    out
}

/// The id of a section in shell/ui.toml: `overview`, `limits`, `smtp`
pub fn section_id(section: Section) -> String {
    format!("{section:?}").to_lowercase()
}

/// The accelerator of a key of the table: "mod" is Ctrl on Linux
pub fn accel(key: &Key) -> String {
    let mut accel = String::new();
    if key.primary {
        accel.push_str("<Control>");
    }
    if key.shift {
        accel.push_str("<Shift>");
    }
    // a letter by its lower case name (GDK's key name for R is r), the rest (period, comma, 1, F6) as it is
    if key.name.len() == 1 {
        accel.push_str(&key.name.to_lowercase());
    } else {
        accel.push_str(key.name);
    }
    accel
}

/// How a command is an action of the app
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ActionKind {
    /// a plain action
    Plain,
    /// a stateful boolean action, a check item in the menu (Show messages as sent)
    Toggle,
    /// one value of a stateful string action, a radio item in the menu (the appearances)
    Radio(String),
}

/// The action of a command: its name (without `app.`) and kind. A command that ticks with a preference is the
/// preference's stateful action, the others are named after the command
pub fn action_of(info: &CommandInfo) -> (String, ActionKind) {
    match (info.check_preference, info.check_value) {
        (Some(preference), Some("true")) => (kebab(preference), ActionKind::Toggle),
        (Some(preference), Some(value)) => (kebab(preference), ActionKind::Radio(value.to_string())),
        _ => (kebab(&format!("{:?}", info.id)), ActionKind::Plain),
    }
}

/// The detailed action name of a command, for the menu and the accelerators: `app.start-server`,
/// `app.appearance::dark`
pub fn detailed_action(info: &CommandInfo) -> String {
    match action_of(info) {
        (name, ActionKind::Radio(value)) => format!("app.{name}::{value}"),
        (name, _) => format!("app.{name}"),
    }
}

/// The command of the table that a radio action's value stands for
pub fn command_for_value(action: &str, value: &str) -> Option<Command> {
    COMMANDS
        .iter()
        .find(|info| action_of(info) == (action.to_string(), ActionKind::Radio(value.to_string())))
        .map(|info| info.id)
}

pub fn info(command: Command) -> &'static CommandInfo {
    COMMANDS
        .iter()
        .find(|info| info.id == command)
        .expect("every command is in the table")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::generated::SECTIONS;

    #[test]
    fn keys_become_accelerators() {
        let key = |name, shift| Key {
            primary: true,
            shift,
            name,
        };
        assert_eq!(accel(&key("R", false)), "<Control>r");
        assert_eq!(accel(&key("period", false)), "<Control>period");
        assert_eq!(accel(&key("1", false)), "<Control>1");
        assert_eq!(accel(&key("Z", true)), "<Control><Shift>z");
        assert_eq!(
            accel(&Key {
                primary: false,
                shift: false,
                name: "F6"
            }),
            "F6"
        );
        // the table's own: start and restart share Ctrl+R, the sections take Ctrl+1 to 4
        assert_eq!(accel(&info(Command::StartServer).key.unwrap()), "<Control>r");
        assert_eq!(accel(&info(Command::StopServer).key.unwrap()), "<Control>period");
        assert_eq!(accel(&info(Command::Quit).key.unwrap()), "<Control>q");
        let section_keys: Vec<String> = SECTIONS.iter().filter_map(|s| s.key.as_ref().map(accel)).collect();
        assert_eq!(section_keys, ["<Control>1", "<Control>2", "<Control>3", "<Control>4"]);
    }

    #[test]
    fn commands_have_actions() {
        assert_eq!(
            action_of(info(Command::StartServer)),
            ("start-server".to_string(), ActionKind::Plain)
        );
        assert_eq!(
            detailed_action(info(Command::ThirdPartyNotices)),
            "app.third-party-notices"
        );
        assert_eq!(
            action_of(info(Command::MessagesAsSent)),
            ("messages-as-sent".to_string(), ActionKind::Toggle)
        );
        assert_eq!(detailed_action(info(Command::AppearanceDark)), "app.appearance::dark");
        assert_eq!(command_for_value("appearance", "light"), Some(Command::AppearanceLight));
        assert_eq!(command_for_value("appearance", "sepia"), None);
        // no two commands share an action, unless they are values of one radio action
        let mut seen = std::collections::HashSet::new();
        for info in COMMANDS {
            assert!(seen.insert(detailed_action(info)), "{:?}", info.id);
        }
    }

    #[test]
    fn sections_have_the_ids_of_the_table() {
        let ids: Vec<String> = SECTIONS.iter().map(|s| section_id(s.id)).collect();
        assert_eq!(
            ids,
            [
                "overview",
                "accounts",
                "extensions",
                "limits",
                "faults",
                "smtp",
                "oauth",
                "rest",
                "connections",
                "messages",
                "client"
            ]
        );
    }
}
