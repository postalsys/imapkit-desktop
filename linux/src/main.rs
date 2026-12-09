//! ImapKit Desktop on Linux: the window of the mock IMAP and SMTP server, in GTK 4 and libadwaita. The servers run
//! in the sidecar (sidecar/, on the bundled node), which the app starts and speaks to over stdio
//! (docs/protocol.md); the window shows what it reports.

mod a11y;
mod accounts;
mod app;
mod client;
mod connections;
#[cfg(feature = "e2e")]
mod e2e;
mod forms;
mod keys;
mod mail;
mod messages;
mod rows;
mod sections;
mod shortcuts;
mod sidecar;
mod state;
mod structure;
mod structure_view;
mod web;
mod widgets;
mod window;

// the sections, commands and words of shell/ui.toml (scripts/gen-shells.mjs)
#[rustfmt::skip]
#[path = "generated/ui.rs"]
mod generated;

use std::path::PathBuf;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, glib};

use crate::app::{APP_ID, App};

/// The command line: --data-dir <dir> keeps the settings and mailboxes there, --version prints the version,
/// --e2e <dir> runs the UI end-to-end test with its screenshots into <dir> (builds with the `e2e` feature only)
#[derive(Debug, Default, PartialEq)]
pub struct Arguments {
    pub data_dir: Option<PathBuf>,
    pub version: bool,
    pub e2e: Option<PathBuf>,
}

impl Arguments {
    pub fn parse<S: AsRef<str>>(args: &[S]) -> Arguments {
        let mut parsed = Arguments::default();
        let mut rest = args.iter().map(AsRef::as_ref);
        while let Some(arg) = rest.next() {
            match arg {
                "--data-dir" => parsed.data_dir = rest.next().map(PathBuf::from),
                "--e2e" => parsed.e2e = rest.next().map(PathBuf::from),
                "--version" => parsed.version = true,
                _ => {}
            }
        }
        parsed
    }
}

/// The app's look on top of libadwaita's: the sidebar's state and headings, the section's line under its title
fn load_style() {
    let provider = gtk::CssProvider::new();
    provider.load_from_string(include_str!("style.css"));
    if let Some(display) = gtk::gdk::Display::default() {
        gtk::style_context_add_provider_for_display(&display, &provider, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
}

fn main() -> glib::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let arguments = Arguments::parse(&args);
    if arguments.version {
        println!("{} {}", generated::words::APP_NAME, env!("CARGO_PKG_VERSION"));
        return glib::ExitCode::SUCCESS;
    }
    if let Some(out) = arguments.e2e {
        #[cfg(feature = "e2e")]
        return e2e::run(out);
        #[cfg(not(feature = "e2e"))]
        {
            eprintln!(
                "this build has no UI test (--e2e {}): build it with --features e2e",
                out.display()
            );
            return glib::ExitCode::FAILURE;
        }
    }
    let data_dir = arguments.data_dir.clone();
    run(data_dir, |_| {})
}

/// Runs the app on a data folder (the default one for None); `started` gets the app once it exists. Another start
/// for the default folder shows the window of the one running; one for another folder runs beside it
pub fn run(data_dir: Option<PathBuf>, started: impl Fn(&Rc<App>) + 'static) -> glib::ExitCode {
    let flags = if data_dir.is_some() {
        gio::ApplicationFlags::NON_UNIQUE
    } else {
        gio::ApplicationFlags::empty()
    };
    let application = adw::Application::builder()
        .application_id(APP_ID)
        .flags(flags)
        .resource_base_path("/com/postalsys/ImapKitDesktop")
        .build();
    let data_dir = data_dir.unwrap_or_else(app::default_data_dir);
    application.connect_startup(|_| {
        gio::resources_register_include!("imapkit-desktop.gresource").expect("the app's resources");
        gtk::Window::set_default_icon_name(APP_ID);
        load_style();
    });
    let app: Rc<std::cell::OnceCell<Rc<App>>> = Rc::default();
    application.connect_activate(move |application| {
        let app = app.get_or_init(|| {
            let created = App::new(application, data_dir.clone());
            started(&created);
            created
        });
        app.activate();
    });
    // the arguments are the app's own, GApplication sees none of them
    application.run_with_args(&[] as &[&str])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arguments() {
        let parsed = Arguments::parse(&["--data-dir", "/tmp/data", "--version"]);
        assert_eq!(parsed.data_dir, Some(PathBuf::from("/tmp/data")));
        assert!(parsed.version);
        assert_eq!(
            Arguments::parse(&["--e2e", "build/ui-e2e-linux"]).e2e,
            Some(PathBuf::from("build/ui-e2e-linux"))
        );
        assert_eq!(Arguments::parse(&["--data-dir"]), Arguments::default());
        assert_eq!(Arguments::parse(&["unknown"]), Arguments::default());
    }
}
