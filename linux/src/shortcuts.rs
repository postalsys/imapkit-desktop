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
            Some((title, _)) => *title = join(title, info.label),
            None => rows.push((info.label.to_string(), accel)),
        }
    }
    vec![("Sections", sections), ("Server", server), ("General", general)]
}

/// Two labels as one, their shared ending once: "Start server" and "Restart server" as "Start or restart server"
fn join(first: &str, second: &str) -> String {
    let a: Vec<&str> = first.split(' ').collect();
    let b: Vec<&str> = second.split(' ').collect();
    let shared = a.iter().rev().zip(b.iter().rev()).take_while(|(x, y)| x == y).count();
    let shared = shared.min(a.len() - 1).min(b.len() - 1);
    let mut words: Vec<String> = a[..a.len() - shared].iter().map(|w| w.to_string()).collect();
    words.push("or".to_string());
    let rest = &b[..b.len() - shared];
    words.extend(
        rest.iter()
            .enumerate()
            .map(|(i, w)| if i == 0 { w.to_lowercase() } else { w.to_string() }),
    );
    words.extend(a[a.len() - shared..].iter().map(|w| w.to_string()));
    words.join(" ")
}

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
    fn shared_keys_make_one_row() {
        assert_eq!(join("Start server", "Restart server"), "Start or restart server");
        assert_eq!(join("Open", "Close"), "Open or close");
        assert_eq!(join("Server", "Server"), "Server or server");
    }

    #[test]
    fn every_key_is_listed() {
        let groups = groups();
        let titles: Vec<&str> = groups.iter().map(|(title, _)| *title).collect();
        assert_eq!(titles, ["Sections", "Server", "General"]);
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
        assert_eq!(row(2, 0), ("Keyboard shortcuts", "<Control>question"));
        assert_eq!(row(2, 2), ("Quit", "<Control>q"));
    }
}
