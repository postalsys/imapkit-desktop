//! The application: starts the sidecar, builds the primary menu and the actions from the command table
//! (generated/ui.rs), opens the main window and handles every command in one exhaustive match. Closing the window
//! quits: the sidecar's input is closed, which stops the servers and saves the mailboxes, and the app waits for it.

use std::cell::{Cell, OnceCell, RefCell};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::generated::{COMMANDS, Command, Menu, SECTIONS, words};
use crate::keys::{ActionKind, accel, action_of, command_for_value, detailed_action, info, section_id};
use crate::sidecar::{Reply, Sidecar};
use crate::state::{AppState, Appearance, ServerState};
use crate::window::MainWindow;

pub const APP_ID: &str = "com.postalsys.ImapKitDesktop";

/// How long the sidecar gets to stop the servers and save before it is killed
const CLOSE_TIMEOUT: Duration = Duration::from_secs(10);

/// Where the bundled node and the sidecar are: $IMAPKIT_DESKTOP_RESOURCES (development and the tests), else
/// lib/imapkit-desktop beside the bin folder of the app (the tarball in ~/.local), else /usr/lib/imapkit-desktop
pub fn resources_dir() -> PathBuf {
    if let Some(dir) = std::env::var_os("IMAPKIT_DESKTOP_RESOURCES") {
        return PathBuf::from(dir);
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(prefix) = exe.parent().and_then(Path::parent)
    {
        let dir = prefix.join("lib/imapkit-desktop");
        if dir.join("sidecar").is_dir() {
            return dir;
        }
    }
    PathBuf::from("/usr/lib/imapkit-desktop")
}

/// Where the app keeps its settings and mailboxes: $XDG_DATA_HOME/imapkit-desktop
pub fn default_data_dir() -> PathBuf {
    glib::user_data_dir().join("imapkit-desktop")
}

pub struct App {
    pub application: adw::Application,
    data_dir: PathBuf,
    main: OnceCell<Rc<MainWindow>>,
    sidecar: OnceCell<Sidecar>,
    pub state: RefCell<AppState>,
    sessions: RefCell<HashSet<String>>,
    quitting: Cell<bool>,
    /// Runs once the sidecar has answered hello and the window is open (the UI test starts there)
    on_ready: RefCell<Option<Box<dyn FnOnce()>>>,
}

impl App {
    pub fn new(application: &adw::Application, data_dir: PathBuf) -> Rc<App> {
        Rc::new(App {
            application: application.clone(),
            data_dir,
            main: OnceCell::new(),
            sidecar: OnceCell::new(),
            state: RefCell::default(),
            sessions: RefCell::default(),
            quitting: Cell::new(false),
            on_ready: RefCell::default(),
        })
    }

    pub fn on_ready(&self, handler: impl FnOnce() + 'static) {
        self.on_ready.replace(Some(Box::new(handler)));
    }

    pub fn main(&self) -> &Rc<MainWindow> {
        self.main.get().expect("the main window")
    }

    /// The first activation: the actions, the window and the sidecar; later ones show the window
    pub fn activate(self: &Rc<Self>) {
        if let Some(main) = self.main.get() {
            main.window.present();
            return;
        }
        self.add_actions();
        let main = MainWindow::new(&self.application, &build_menu());
        let weak = Rc::downgrade(self);
        main.status.button.connect_clicked(move |_| {
            if let Some(app) = weak.upgrade() {
                let running = app.state.borrow().server == ServerState::Running;
                app.run(if running {
                    Command::StopServer
                } else {
                    Command::StartServer
                });
            }
        });
        let weak = Rc::downgrade(self);
        main.window.connect_close_request(move |_| match weak.upgrade() {
            Some(app) if !app.sidecar_gone() => {
                app.shut_down();
                glib::Propagation::Stop
            }
            _ => glib::Propagation::Proceed,
        });
        let _ = self.main.set(main);
        self.refresh();
        self.main().window.present();
        self.start_sidecar();
    }

    fn sidecar_gone(&self) -> bool {
        self.sidecar.get().is_none_or(Sidecar::exited)
    }

    fn start_sidecar(self: &Rc<Self>) {
        let resources = resources_dir();
        let node = resources.join("node");
        let script = resources.join("sidecar/src/index.js");
        if let Err(error) = std::fs::create_dir_all(&self.data_dir) {
            self.fatal(&format!("Could not create {}: {error}", self.data_dir.display()));
            return;
        }
        let sidecar = match Sidecar::start(&node, &script, &self.data_dir) {
            Ok(sidecar) => sidecar,
            Err(error) => {
                self.fatal(&format!("Could not start {}: {error}", node.display()));
                return;
            }
        };
        let weak = Rc::downgrade(self);
        sidecar.on_event(move |name, data| {
            if let Some(app) = weak.upgrade() {
                app.event(name, data);
            }
        });
        let weak = Rc::downgrade(self);
        sidecar.on_exit(move |status| {
            if let Some(app) = weak.upgrade()
                && !app.quitting.get()
            {
                let code = status.map_or("unknown".to_string(), |code| code.to_string());
                app.fatal(&format!("The sidecar ended with code {code}."));
            }
        });
        let _ = self.sidecar.set(sidecar.clone());
        self.state.borrow_mut().server = ServerState::Starting;
        self.refresh();
        let app = self.clone();
        glib::spawn_future_local(async move {
            match sidecar.call("hello", json!({})).await {
                Ok(hello) => {
                    app.state.borrow_mut().hello(&hello);
                    app.refresh();
                    app.refresh_counts();
                    let ready = app.on_ready.take();
                    if let Some(ready) = ready {
                        ready();
                    }
                }
                Err(error) if !app.quitting.get() => app.fatal(&format!("The sidecar did not answer: {error}")),
                Err(_) => {}
            }
        });
    }

    fn event(self: &Rc<Self>, name: &str, data: &Value) {
        match name {
            "status" => {
                self.state.borrow_mut().apply_status(data);
                self.refresh();
            }
            "session" => {
                let Some(id) = data.get("id").and_then(Value::as_str) else {
                    return;
                };
                {
                    let mut sessions = self.sessions.borrow_mut();
                    if data.get("type").and_then(Value::as_str) == Some("close") {
                        sessions.remove(id);
                    } else {
                        sessions.insert(id.to_string());
                    }
                }
                self.set_open_sessions();
            }
            "store" => self.refresh_counts(),
            _ => {}
        }
    }

    fn set_open_sessions(&self) {
        let open = self.sessions.borrow().len();
        if self.state.borrow().open_sessions != open {
            self.state.borrow_mut().open_sessions = open;
            self.refresh();
        }
    }

    /// The counts of the sidebar: unread mail in the Outbox, open sessions
    fn refresh_counts(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send("outboxStatus", json!({}), move |reply| {
            if let (Some(app), Ok(outbox)) = (weak.upgrade(), reply) {
                let unread = outbox.get("unseen").and_then(Value::as_u64).unwrap_or(0);
                if app.state.borrow().outbox_unread != unread {
                    app.state.borrow_mut().outbox_unread = unread;
                    app.refresh();
                }
            }
        });
        let weak = Rc::downgrade(self);
        sidecar.send("sessions", json!({}), move |reply| {
            if let (Some(app), Ok(Value::Array(list))) = (weak.upgrade(), reply) {
                *app.sessions.borrow_mut() = list
                    .iter()
                    .filter_map(|session| session.get("id").and_then(Value::as_str).map(str::to_string))
                    .collect();
                app.set_open_sessions();
            }
        });
    }

    /// Shows the state everywhere: the window, the actions of the menu and the appearance
    fn refresh(&self) {
        let state = self.state.borrow().clone();
        if let Some(main) = self.main.get() {
            main.update(&state);
        }
        for info in COMMANDS {
            let (name, kind) = action_of(info);
            let Some(action) = self
                .application
                .lookup_action(&name)
                .and_downcast::<gio::SimpleAction>()
            else {
                continue;
            };
            // Start, Restart and Stop are enabled for the state they need; the menu hides the disabled ones, and the
            // enabled one has the key (Start and Restart share Ctrl+R)
            let enabled = match info.needs {
                Some("stopped") => state.server != ServerState::Running && state.server != ServerState::Starting,
                Some("running") => state.server == ServerState::Running,
                _ => true,
            };
            if info.needs.is_some() {
                action.set_enabled(enabled);
                let accels: Vec<String> = info.key.iter().filter(|_| enabled).map(accel).collect();
                let accels: Vec<&str> = accels.iter().map(String::as_str).collect();
                self.application.set_accels_for_action(&detailed_action(info), &accels);
            }
            let value = info
                .check_preference
                .and_then(|preference| state.preferences.text(preference));
            match (kind, value) {
                (ActionKind::Toggle, Some(value)) => action.set_state(&(value == "true").to_variant()),
                (ActionKind::Radio(_), Some(value)) => action.set_state(&value.to_variant()),
                _ => {}
            }
        }
        adw::StyleManager::default().set_color_scheme(match state.preferences.appearance {
            Appearance::System => adw::ColorScheme::Default,
            Appearance::Light => adw::ColorScheme::ForceLight,
            Appearance::Dark => adw::ColorScheme::ForceDark,
        });
    }

    /// The actions of the commands and the sections, with their keys
    fn add_actions(self: &Rc<Self>) {
        let application = &self.application;
        for info in COMMANDS {
            let (name, kind) = action_of(info);
            if application.lookup_action(&name).is_some() {
                // the other values of a radio action
                continue;
            }
            let weak = Rc::downgrade(self);
            let action = match kind {
                ActionKind::Plain => {
                    let action = gio::SimpleAction::new(&name, None);
                    let command = info.id;
                    action.connect_activate(move |_, _| {
                        if let Some(app) = weak.upgrade() {
                            app.run(command);
                        }
                    });
                    action
                }
                ActionKind::Toggle => {
                    let action = gio::SimpleAction::new_stateful(&name, None, &false.to_variant());
                    let command = info.id;
                    action.connect_activate(move |_, _| {
                        if let Some(app) = weak.upgrade() {
                            app.run(command);
                        }
                    });
                    action
                }
                ActionKind::Radio(value) => {
                    let action =
                        gio::SimpleAction::new_stateful(&name, Some(glib::VariantTy::STRING), &value.to_variant());
                    let action_name = name.clone();
                    action.connect_activate(move |_, parameter| {
                        let value = parameter.and_then(|p| p.str()).unwrap_or("");
                        if let (Some(app), Some(command)) = (weak.upgrade(), command_for_value(&action_name, value)) {
                            app.run(command);
                        }
                    });
                    action
                }
            };
            application.add_action(&action);
            if info.needs.is_none()
                && let Some(key) = &info.key
            {
                application.set_accels_for_action(&detailed_action(info), &[&accel(key)]);
            }
        }

        // the sections with keys: Ctrl+1 to 4
        let action = gio::SimpleAction::new("section", Some(glib::VariantTy::STRING));
        let weak = Rc::downgrade(self);
        action.connect_activate(move |_, parameter| {
            let id = parameter.and_then(|p| p.str()).unwrap_or("");
            if let (Some(app), Some(info)) = (weak.upgrade(), SECTIONS.iter().find(|s| section_id(s.id) == id)) {
                app.main().select(info.id);
            }
        });
        application.add_action(&action);
        for info in SECTIONS {
            if let Some(key) = &info.key {
                application.set_accels_for_action(&format!("app.section::{}", section_id(info.id)), &[&accel(key)]);
            }
        }

        // Keyboard shortcuts, Ctrl+?
        let action = gio::SimpleAction::new(SHORTCUTS_ACTION.trim_start_matches("app."), None);
        let weak = Rc::downgrade(self);
        action.connect_activate(move |_, _| {
            if let Some(app) = weak.upgrade() {
                app.show_shortcuts();
            }
        });
        application.add_action(&action);
        application.set_accels_for_action(SHORTCUTS_ACTION, &[SHORTCUTS_ACCEL]);
    }

    /// Opens the Keyboard shortcuts window
    #[allow(deprecated)]
    pub fn show_shortcuts(&self) -> gtk::ShortcutsWindow {
        let window = crate::shortcuts::window(&self.main().window);
        window.present();
        window
    }

    /// Every command of Linux, in one match: a command added to the table fails the build until it is handled here
    pub fn run(self: &Rc<Self>, command: Command) {
        match command {
            Command::StartServer | Command::RestartServer => self.start_server(),
            Command::StopServer => self.stop_server(),
            Command::ImportMailboxes => self.import_mailboxes(),
            Command::ExportMailboxes => self.export_mailboxes(),
            Command::ResetMailboxes => self.reset_mailboxes(),
            Command::Quit => self.main().window.close(),
            Command::AppearanceSystem => self.set_preferences(json!({ "appearance": "system" })),
            Command::AppearanceLight => self.set_preferences(json!({ "appearance": "light" })),
            Command::AppearanceDark => self.set_preferences(json!({ "appearance": "dark" })),
            Command::MessagesAsSent => {
                let on = self.state.borrow().preferences.messages_as_sent;
                self.set_preferences(json!({ "messagesAsSent": !on }));
            }
            Command::CheckUpdates => self.check_updates(),
            Command::ThirdPartyNotices => self.open_notices(),
            Command::About => self.about(),
        }
    }

    pub fn set_preferences(self: &Rc<Self>, changes: Value) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send("setPreferences", changes, move |reply| {
            if let (Some(app), Ok(preferences)) = (weak.upgrade(), reply) {
                app.state.borrow_mut().preferences = crate::state::Preferences::from_value(&preferences);
                app.refresh();
            }
        });
    }

    fn start_server(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar.get() else { return };
        self.state.borrow_mut().server = ServerState::Starting;
        self.refresh();
        let weak = Rc::downgrade(self);
        sidecar.send("start", json!({}), move |reply| {
            if let Some(app) = weak.upgrade() {
                app.server_reply(reply);
            }
        });
    }

    fn stop_server(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send("stop", json!({}), move |reply| {
            if let Some(app) = weak.upgrade() {
                app.server_reply(reply);
            }
        });
    }

    fn server_reply(&self, reply: Reply) {
        match reply {
            Ok(status) => self.state.borrow_mut().apply_status(&status),
            Err(error) => self
                .state
                .borrow_mut()
                .apply_status(&json!({ "running": false, "error": error.message })),
        }
        self.refresh();
    }

    // File and Help

    fn json_filter() -> gio::ListStore {
        let filter = gtk::FileFilter::new();
        filter.set_name(Some("JSON files"));
        filter.add_mime_type("application/json");
        filter.add_suffix("json");
        let filters = gio::ListStore::new::<gtk::FileFilter>();
        filters.append(&filter);
        filters
    }

    fn import_mailboxes(self: &Rc<Self>) {
        let dialog = gtk::FileDialog::builder()
            .title("Import mailboxes")
            .accept_label("Import")
            .filters(&Self::json_filter())
            .modal(true)
            .build();
        let app = self.clone();
        dialog.open(Some(&self.main().window), gio::Cancellable::NONE, move |file| {
            let Some(path) = file.ok().and_then(|file| file.path()) else {
                return;
            };
            let confirm = adw::AlertDialog::new(
                Some("Replace every mailbox?"),
                Some("The mailboxes in the file replace the ones of the first test account. Connected clients are disconnected."),
            );
            confirm.add_responses(&[("cancel", "Cancel"), ("replace", "Replace")]);
            confirm.set_response_appearance("replace", adw::ResponseAppearance::Destructive);
            confirm.set_default_response(Some("cancel"));
            confirm.set_close_response("cancel");
            let app2 = app.clone();
            confirm.connect_response(None, move |_, response| {
                if response == "replace" {
                    app2.request("importStorage", json!({ "file": path }), "Could not import the mailboxes");
                }
            });
            confirm.present(Some(&app.main().window));
        });
    }

    fn export_mailboxes(self: &Rc<Self>) {
        let dialog = gtk::FileDialog::builder()
            .title("Export mailboxes")
            .accept_label("Export")
            .initial_name("mailboxes.json")
            .filters(&Self::json_filter())
            .modal(true)
            .build();
        let app = self.clone();
        dialog.save(Some(&self.main().window), gio::Cancellable::NONE, move |file| {
            if let Some(path) = file.ok().and_then(|file| file.path()) {
                app.request(
                    "exportStorage",
                    json!({ "file": path }),
                    "Could not export the mailboxes",
                );
            }
        });
    }

    fn reset_mailboxes(self: &Rc<Self>) {
        let confirm = adw::AlertDialog::new(
            Some("Reset mailboxes?"),
            Some("Every message and folder is removed and the default mailboxes come back."),
        );
        confirm.add_responses(&[("cancel", "Cancel"), ("reset", "Reset")]);
        confirm.set_response_appearance("reset", adw::ResponseAppearance::Destructive);
        confirm.set_default_response(Some("cancel"));
        confirm.set_close_response("cancel");
        let app = self.clone();
        confirm.connect_response(None, move |_, response| {
            if response == "reset" {
                app.request("reset", json!({}), "Could not reset the mailboxes");
            }
        });
        confirm.present(Some(&self.main().window));
    }

    /// Calls a method of the sidecar and shows its error, if it fails, under `heading`
    fn request(self: &Rc<Self>, method: &str, params: Value, heading: &'static str) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send(method, params, move |reply| {
            if let (Some(app), Err(error)) = (weak.upgrade(), reply) {
                app.alert(heading, &error.message);
            }
        });
    }

    fn alert(&self, heading: &str, body: &str) {
        let dialog = adw::AlertDialog::new(Some(heading), Some(body));
        dialog.add_response("close", "Close");
        dialog.present(Some(&self.main().window));
    }

    fn check_updates(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send("checkUpdate", json!({}), move |reply| {
            let Some(app) = weak.upgrade() else { return };
            let update = match reply {
                Ok(update) => update,
                Err(error) => {
                    app.alert("Could not check for updates", &error.message);
                    return;
                }
            };
            let text = |key: &str| update.get(key).and_then(Value::as_str).map(str::to_string);
            let current = text("current").unwrap_or_default();
            let newer = update.get("newer").and_then(Value::as_bool).unwrap_or(false);
            match (newer, text("latest")) {
                (true, Some(latest)) => {
                    let dialog = adw::AlertDialog::new(
                        Some("An update is available"),
                        Some(&format!(
                            "{} {latest} is available, you have {current}.",
                            words::APP_NAME
                        )),
                    );
                    dialog.add_responses(&[("later", "Later"), ("download", "Download")]);
                    dialog.set_response_appearance("download", adw::ResponseAppearance::Suggested);
                    dialog.set_default_response(Some("download"));
                    dialog.set_close_response("later");
                    let link = text("download").or_else(|| text("url"));
                    let window = app.main().window.clone();
                    dialog.connect_response(None, move |_, response| {
                        if response == "download"
                            && let Some(link) = &link
                        {
                            gtk::UriLauncher::new(link).launch(Some(&window), gio::Cancellable::NONE, |_| {});
                        }
                    });
                    dialog.present(Some(&app.main().window));
                }
                _ => app.alert(
                    "No updates",
                    &format!("{} {current} is the latest version.", words::APP_NAME),
                ),
            }
        });
    }

    fn open_notices(&self) {
        let candidates = [
            resources_dir().join("THIRD-PARTY-NOTICES.txt"),
            PathBuf::from("/usr/share/doc/imapkit-desktop/THIRD-PARTY-NOTICES.txt"),
        ];
        match candidates.iter().find(|path| path.is_file()) {
            Some(path) => {
                gtk::FileLauncher::new(Some(&gio::File::for_path(path))).launch(
                    Some(&self.main().window),
                    gio::Cancellable::NONE,
                    |_| {},
                );
            }
            None => self.alert(
                "Third-party notices",
                "The notices are not part of this build. They come with the installed package.",
            ),
        }
    }

    fn about(&self) {
        let version = {
            let state = self.state.borrow();
            if state.version.is_empty() {
                env!("CARGO_PKG_VERSION").to_string()
            } else {
                state.version.clone()
            }
        };
        let about = adw::AboutDialog::builder()
            .application_name(words::APP_NAME)
            .application_icon(APP_ID)
            .developer_name("Postal Systems OÜ")
            .version(version)
            .comments("A mock IMAP and SMTP server for testing email clients, powered by ImapKit.")
            .website("https://imapkit.com")
            .issue_url("https://github.com/postalsys/imapkit-desktop/issues")
            .license_type(gtk::License::MitX11)
            .copyright("© Postal Systems OÜ")
            .build();
        about.present(Some(&self.main().window));
    }

    fn fatal(self: &Rc<Self>, message: &str) {
        let Some(main) = self.main.get() else {
            eprintln!("{message}");
            self.application.quit();
            return;
        };
        let dialog = adw::AlertDialog::new(Some(words::APP_NAME), Some(message));
        dialog.add_response("quit", "Quit");
        let app = self.clone();
        dialog.connect_response(None, move |_, _| {
            app.quitting.set(true);
            app.application.quit();
        });
        dialog.present(Some(&main.window));
    }

    /// Closing the window: the window goes, the sidecar stops the servers and saves (at most 10 s), then the app ends
    pub fn shut_down(self: &Rc<Self>) {
        if self.quitting.replace(true) {
            return;
        }
        let hold = self.application.hold();
        if let Some(main) = self.main.get() {
            main.window.set_visible(false);
        }
        let app = self.clone();
        glib::spawn_future_local(async move {
            if let Some(sidecar) = app.sidecar.get()
                && !sidecar.close(CLOSE_TIMEOUT).await
            {
                eprintln!("The sidecar did not end in time and was stopped.");
            }
            drop(hold);
            app.application.quit();
        });
    }
}

/// The name of the appearance switcher in the primary menu (window.rs puts the widget there)
pub const APPEARANCE_SWITCHER: &str = "appearance";

/// The words and the action of the item that opens the keyboard shortcuts, a GNOME convention outside the table
pub const SHORTCUTS_LABEL: &str = "Keyboard shortcuts";
pub const SHORTCUTS_ACTION: &str = "app.shortcuts";
pub const SHORTCUTS_ACCEL: &str = "<Control>question";

/// The primary menu from the command table: the appearance switcher at the top as GNOME's apps have it (the radio
/// commands of the table), then the commands of each menu in sections as the table separates them, Keyboard shortcuts
/// before About, and Quit last
pub fn build_menu() -> gio::Menu {
    let mut groups: Vec<Vec<Command>> = Vec::new();
    let mut last_menu = Menu::None;
    let mut switcher = false;
    let listed = COMMANDS
        .iter()
        .filter(|info| info.menu != Menu::None && info.id != Command::Quit);
    for info in listed {
        if matches!(action_of(info).1, ActionKind::Radio(_)) {
            switcher = true;
            continue;
        }
        if groups.is_empty() || info.menu != last_menu || info.separator_before {
            groups.push(Vec::new());
        }
        if let Some(commands) = groups.last_mut() {
            commands.push(info.id);
        }
        last_menu = info.menu;
    }

    let menu = gio::Menu::new();
    if switcher {
        let section = gio::Menu::new();
        let item = gio::MenuItem::new(None, None);
        item.set_attribute_value("custom", Some(&APPEARANCE_SWITCHER.to_variant()));
        section.append_item(&item);
        menu.append_section(None, &section);
    }
    let count = groups.len();
    for (index, commands) in groups.into_iter().enumerate() {
        let section = gio::Menu::new();
        let last = index + 1 == count;
        if last {
            section.append(Some(SHORTCUTS_LABEL), Some(SHORTCUTS_ACTION));
        }
        for command in commands {
            let info = info(command);
            let item = gio::MenuItem::new(Some(info.label), Some(&detailed_action(info)));
            if info.needs.is_some() {
                item.set_attribute_value("hidden-when", Some(&"action-disabled".to_variant()));
            }
            section.append_item(&item);
        }
        if last {
            let quit = info(Command::Quit);
            section.append(Some(quit.label), Some(&detailed_action(quit)));
        }
        menu.append_section(None, &section);
    }
    menu
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The menu's sections as labels, for the test
    fn sections(menu: &gio::Menu) -> Vec<(Option<String>, Vec<String>)> {
        (0..menu.n_items())
            .map(|i| {
                let label = menu
                    .item_attribute_value(i, "label", Some(glib::VariantTy::STRING))
                    .and_then(|v| v.get::<String>());
                let section = menu.item_link(i, "section").expect("a section");
                let labels = (0..section.n_items())
                    .filter_map(|j| {
                        section
                            .item_attribute_value(j, "label", Some(glib::VariantTy::STRING))
                            .and_then(|v| v.get::<String>())
                    })
                    .collect();
                (label, labels)
            })
            .collect()
    }

    #[test]
    fn the_primary_menu_follows_the_table() {
        let menu = build_menu();
        let got = sections(&menu);
        let names = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            got,
            vec![
                (None, vec![]),
                (None, names(&["Start server", "Restart server", "Stop server"])),
                (
                    None,
                    names(&[
                        "Import mailboxes\u{2026}",
                        "Export mailboxes\u{2026}",
                        "Reset mailboxes\u{2026}"
                    ])
                ),
                (None, names(&["Show messages as sent"])),
                (None, names(&["Check for updates\u{2026}", "Third-party notices"])),
                (None, names(&["Keyboard shortcuts", "About ImapKit Desktop", "Quit"])),
            ]
        );
        // the appearance is the switcher at the top
        let top = menu.item_link(0, "section").unwrap();
        let custom = top
            .item_attribute_value(0, "custom", Some(glib::VariantTy::STRING))
            .and_then(|v| v.get::<String>());
        assert_eq!(custom.as_deref(), Some(APPEARANCE_SWITCHER));
        // the server's commands hide while they do not apply
        let first = menu.item_link(1, "section").unwrap();
        let hidden = first
            .item_attribute_value(0, "hidden-when", Some(glib::VariantTy::STRING))
            .and_then(|v| v.get::<String>());
        assert_eq!(hidden.as_deref(), Some("action-disabled"));
        let action = first
            .item_attribute_value(0, "action", Some(glib::VariantTy::STRING))
            .and_then(|v| v.get::<String>());
        assert_eq!(action.as_deref(), Some("app.start-server"));
    }

    #[test]
    fn resources_come_from_the_environment_first() {
        // the only test that sets the variable
        unsafe { std::env::set_var("IMAPKIT_DESKTOP_RESOURCES", "/tmp/res") };
        assert_eq!(resources_dir(), PathBuf::from("/tmp/res"));
        unsafe { std::env::remove_var("IMAPKIT_DESKTOP_RESOURCES") };
        assert!(resources_dir().ends_with("lib/imapkit-desktop"));
    }

    #[test]
    fn every_section_and_command_is_reachable() {
        assert_eq!(SECTIONS.len(), 11);
        assert!(COMMANDS.iter().all(|info| info.menu != Menu::None));
    }
}
