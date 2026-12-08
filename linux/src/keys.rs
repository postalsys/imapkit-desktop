//! The names GTK knows the commands by: the actions of the commands and the accelerators of the table's keys.

use crate::generated::{COMMANDS, Command, CommandInfo, Key, Menu};

/// The accelerator of a key of the table: "mod" is Ctrl on Linux
pub fn accel(key: &Key) -> String {
    let mut accel = String::new();
    if key.primary {
        accel.push_str("<Control>");
    }
    if key.shift {
        accel.push_str("<Shift>");
    }
    // a letter by its lower case name (GDK's key name for R is r), Enter by GDK's name, the rest (period, comma, 1,
    // F6) as it is
    match key.name {
        "Enter" => accel.push_str("Return"),
        name if name.len() == 1 => accel.push_str(&name.to_lowercase()),
        name => accel.push_str(name),
    }
    accel
}

/// A command of the Accounts section (its toolbar, More menu and table), the commands without a menu: their keys
/// belong to the table, not the window, so text fields keep them
pub fn is_accounts_command(info: &CommandInfo) -> bool {
    info.menu == Menu::None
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

/// The action of a command: its name (without `app.`) and kind. The values of a preference (the appearances) are
/// one stateful action named after the preference, the other commands are named after their id in the table
/// (`start-server`, `messages-as-sent`)
pub fn action_of(info: &CommandInfo) -> (String, ActionKind) {
    let named = || info.name.replace('_', "-");
    match (info.check_preference, info.check_value) {
        (Some(_), Some("true")) => (named(), ActionKind::Toggle),
        (Some(preference), Some(value)) => (preference.to_string(), ActionKind::Radio(value.to_string())),
        _ => (named(), ActionKind::Plain),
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
        assert_eq!(accel(&key("Enter", true)), "<Control><Shift>Return");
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
        // no two commands share an action, unless they are values of one radio action
        let mut seen = std::collections::HashSet::new();
        for info in COMMANDS {
            assert!(seen.insert(detailed_action(info)), "{:?}", info.id);
        }
    }
}
