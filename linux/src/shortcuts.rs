//! The Keyboard shortcuts window of the primary menu (Ctrl+?): the keys of the sections and of the commands of the
//! table, and GNOME's own (the primary menu, this window).

use adw::prelude::*;

use crate::app::{SHORTCUTS_ACCEL, SHORTCUTS_LABEL};
use crate::generated::{COMMANDS, SECTIONS};
use crate::keys::accel;

/// The groups of the window: their titles and their rows, each a title and its accelerator
pub fn groups() -> Vec<(&'static str, Vec<(String, String)>)> {
    let sections = SECTIONS
        .iter()
        .filter_map(|info| info.key.as_ref().map(|key| (info.title.to_string(), accel(key))))
        .collect();
    let mut server: Vec<(String, String)> = Vec::new();
    let mut general: Vec<(String, String)> = vec![
        (SHORTCUTS_LABEL.to_string(), SHORTCUTS_ACCEL.to_string()),
        ("Main menu".to_string(), "F10".to_string()),
        (NEXT_PANE_TITLE.to_string(), "F6".to_string()),
    ];
    for info in COMMANDS {
        let Some(key) = &info.key else { continue };
        let rows = if info.needs.is_some() {
            &mut server
        } else {
            &mut general
        };
        let accel = accel(key);
        // commands that share a key (Start and Restart) are one row
        match rows.iter_mut().find(|(_, other)| *other == accel) {
            Some((title, _)) => *title = SHARED_KEY_TITLE.to_string(),
            None => rows.push((info.label.to_string(), accel)),
        }
    }
    // the keys of Messages (messages.rs), apart from the table
    let messages = MESSAGES_KEYS
        .iter()
        .map(|(title, accel)| (title.to_string(), accel.to_string()))
        .collect();
    vec![
        ("Sections", sections),
        ("Server", server),
        ("Messages", messages),
        ("General", general),
    ]
}

/// The keys of Messages: focus mode, back to the list, Structure and Source (messages.rs)
pub const MESSAGES_KEYS: &[(&str, &str)] = &[
    ("Focus on message", "<Control><Shift>Return"),
    ("Back", "Escape <Control>bracketleft"),
    ("Show structure", "<Control><Shift>u"),
    ("Show source", "<Control>u"),
];

/// F6 of the window (window.rs)
const NEXT_PANE_TITLE: &str = "Move between the sidebar and the section";

/// The row of the one key two commands share: Ctrl+R starts the server, or restarts it while it runs
const SHARED_KEY_TITLE: &str = "Start or restart server";

/// The window, over `parent`
#[allow(deprecated)]
pub fn window(parent: &impl IsA<gtk::Window>) -> gtk::ShortcutsWindow {
    let section = gtk::ShortcutsSection::builder().section_name("shortcuts").build();
    for (title, rows) in groups() {
        let group = gtk::ShortcutsGroup::builder().title(title).build();
        for (title, accelerator) in rows {
            group.add_shortcut(
                &gtk::ShortcutsShortcut::builder()
                    .title(title)
                    .accelerator(accelerator)
                    .build(),
            );
        }
        section.add_group(&group);
    }
    let window = gtk::ShortcutsWindow::builder()
        .transient_for(parent)
        .modal(true)
        .build();
    window.add_section(&section);
    window
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_key_is_listed() {
        let groups = groups();
        let titles: Vec<&str> = groups.iter().map(|(title, _)| *title).collect();
        assert_eq!(titles, ["Sections", "Server", "Messages", "General"]);
        let row = |group: usize, n: usize| (groups[group].1[n].0.as_str(), groups[group].1[n].1.as_str());
        assert_eq!(groups[0].1.len(), 4);
        assert_eq!(row(0, 0), ("Overview", "<Control>1"));
        assert_eq!(row(0, 3), ("Client", "<Control>4"));
        assert_eq!(
            groups[1].1,
            [
                ("Start or restart server".to_string(), "<Control>r".to_string()),
                ("Stop server".to_string(), "<Control>period".to_string())
            ]
        );
        assert_eq!(row(2, 0), ("Focus on message", "<Control><Shift>Return"));
        assert_eq!(row(3, 0), ("Keyboard shortcuts", "<Control>question"));
        assert_eq!(row(3, 2), ("Move between the sidebar and the section", "F6"));
        assert_eq!(row(3, 3), ("Quit", "<Control>q"));
    }
}
