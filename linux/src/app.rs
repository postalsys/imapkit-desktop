//! The application: starts the sidecar, builds the primary menu and the actions from the command table
//! (generated/ui.rs), opens the main window and handles every command in one exhaustive match. Closing the window
//! quits: the sidecar's input is closed, which stops the servers and saves the mailboxes, and the app waits for it.

use std::cell::{Cell, OnceCell, RefCell};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::accounts::AccountsView;
use crate::client::{ClientStore, ClientView};
use crate::connections::{ConnectionsStore, ConnectionsView};
use crate::generated::{COMMANDS, Command, Menu, PAGES, SECTIONS, Section, words};
use crate::keys::{ActionKind, accel, action_of, detailed_action, info, is_accounts_command};
use crate::messages::{MessagesState, MessagesView};
use crate::sections::SectionContent;
use crate::sidecar::Sidecar;
use crate::state::{AppState, Appearance, Counts, Preferences, ServerState, restart_settings};
use crate::window::{MainWindow, SectionView};

/// Hears the sidecar's store events
pub type StoreListener = Rc<dyn Fn(&Value)>;

/// One request at a time: one asked for while another is out goes once that one is back
#[derive(Default)]
pub struct OneAtATime {
    busy: Cell<bool>,
    again: Cell<bool>,
}

impl OneAtATime {
    /// Whether the request may go now; false remembers to go again when the one out is back
    pub fn start(&self) -> bool {
        if self.busy.replace(true) {
            self.again.set(true);
            return false;
        }
        true
    }

    /// The request is back: whether another has to go
    pub fn done(&self) -> bool {
        self.busy.set(false);
        self.again.replace(false)
    }
}

/// The local time of an ISO date, None for one that does not parse
pub fn local_date(iso: &str) -> Option<glib::DateTime> {
    glib::DateTime::from_iso8601(iso, None).ok()?.to_local().ok()
}

pub const APP_ID: &str = "com.postalsys.ImapKitDesktop";

/// How long the sidecar gets to stop the servers and save before it is killed
const CLOSE_TIMEOUT: Duration = Duration::from_secs(10);

/// The filter of a file dialog: its name and the suffixes it takes
pub fn file_filters(name: &str, suffixes: &[&str]) -> gio::ListStore {
    let filter = gtk::FileFilter::new();
    filter.set_name(Some(name));
    for suffix in suffixes {
        filter.add_suffix(suffix);
    }
    let filters = gio::ListStore::new::<gtk::FileFilter>();
    filters.append(&filter);
    filters
}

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
    /// The server state and the appearance last applied to the actions and the style manager
    shown_server: Cell<Option<ServerState>>,
    shown_appearance: Cell<Option<Appearance>>,
    /// The overview of the server (the sidecar's overview method): services and email client settings
    pub overview: RefCell<Option<Value>>,
    overview_requests: OneAtATime,
    /// what the overview last asked for was of: the draft, the saved settings and the status
    overview_asked: RefCell<Option<Value>>,
    /// The sessions and the protocol log, kept while other sections show
    pub connections: Rc<ConnectionsStore>,
    /// The plaintext client's session, kept while other sections show
    pub client: Rc<ClientStore>,
    /// What Messages shows, so it comes back there
    pub messages: RefCell<MessagesState>,
    /// The Messages view shown, for the UI test
    pub messages_view: RefCell<std::rc::Weak<MessagesView>>,
    /// Hears the sidecar's store events while Messages shows
    pub on_store: RefCell<Option<StoreListener>>,
    /// The Accounts view shown, for its commands and the UI test
    pub accounts_view: RefCell<std::rc::Weak<AccountsView>>,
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
            shown_server: Cell::new(None),
            shown_appearance: Cell::new(None),
            overview: RefCell::default(),
            overview_requests: OneAtATime::default(),
            overview_asked: RefCell::default(),
            connections: Rc::default(),
            client: Rc::default(),
            messages: RefCell::default(),
            messages_view: RefCell::default(),
            on_store: RefCell::default(),
            accounts_view: RefCell::default(),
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
        let weak = Rc::downgrade(self);
        main.restart.connect_clicked(move |_| {
            if let Some(app) = weak.upgrade() {
                app.run(Command::RestartServer);
            }
        });
        let weak = Rc::downgrade(self);
        main.discard.connect_clicked(move |_| {
            if let Some(app) = weak.upgrade() {
                app.discard_changes();
            }
        });
        let _ = self.main.set(main);
        self.refresh_all();
        self.main().window.present();
        self.start_sidecar();
        let weak = Rc::downgrade(self);
        self.main().set_builder(Rc::new(move |info| {
            let app = weak.upgrade()?;
            if info.id == Section::Connections {
                return Some(ConnectionsView::new(&app) as Rc<dyn SectionView>);
            }
            if info.id == Section::Messages {
                let view = MessagesView::new(&app);
                app.messages_view.replace(Rc::downgrade(&view));
                return Some(view as Rc<dyn SectionView>);
            }
            if info.id == Section::Client {
                return Some(ClientView::new(&app) as Rc<dyn SectionView>);
            }
            if info.id == Section::Accounts {
                let view = AccountsView::new(&app);
                app.accounts_view.replace(Rc::downgrade(&view));
                return Some(view as Rc<dyn SectionView>);
            }
            PAGES
                .iter()
                .any(|page| page.section == info.id)
                .then(|| SectionContent::new(&app, info) as Rc<dyn SectionView>)
        }));
    }

    pub fn sidecar(&self) -> Option<&Sidecar> {
        self.sidecar.get()
    }

    /// A setting changed in a form: the draft keeps it until Restart
    pub fn edit(self: &Rc<Self>, key: &str, value: Value) {
        self.state.borrow_mut().set(key, value);
        self.refresh_settings();
    }

    /// Discard: the draft goes back to the saved settings
    pub fn discard_changes(self: &Rc<Self>) {
        {
            let mut state = self.state.borrow_mut();
            state.draft = state.config.clone();
        }
        self.refresh_settings();
    }

    pub fn toast(&self, text: &str) {
        if let Some(main) = self.main.get() {
            main.toast(text);
        }
    }

    /// The draft or the server changed: the restart bar, the section and the overview follow
    fn refresh_settings(self: &Rc<Self>) {
        if let Some(main) = self.main.get() {
            main.set_changed(self.state.borrow().changed());
            main.refresh_section();
        }
        self.refresh_overview();
    }

    /// Asks the sidecar for the overview of the draft (or of the running server) when the draft, the saved settings
    /// or the status changed, one request at a time; a change while one is out asks again when it is back
    pub fn refresh_overview(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let (params, fingerprint) = {
            let state = self.state.borrow();
            if state.version.is_empty() {
                return;
            }
            let params = if state.changed() {
                json!({ "config": restart_settings(&state.draft) })
            } else {
                json!({})
            };
            (params.clone(), json!([params, state.config, state.status]))
        };
        if self.overview_asked.borrow().as_ref() == Some(&fingerprint) {
            return;
        }
        if !self.overview_requests.start() {
            return;
        }
        self.overview_asked.replace(Some(fingerprint));
        let weak = Rc::downgrade(self);
        sidecar.send("overview", params, move |reply| {
            let Some(app) = weak.upgrade() else { return };
            let again = app.overview_requests.done();
            if let Ok(overview) = reply
                && app.overview.borrow().as_ref() != Some(&overview)
            {
                app.overview.replace(Some(overview));
                if let Some(main) = app.main.get() {
                    main.refresh_section();
                }
            }
            if again {
                app.refresh_overview();
            }
        });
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
        self.refresh_status();
        let app = self.clone();
        glib::spawn_future_local(async move {
            match sidecar.call("hello", json!({})).await {
                Ok(hello) => {
                    crate::web::compile(hello.get("previewRules").unwrap_or(&Value::Null));
                    app.state.borrow_mut().hello(&hello);
                    app.refresh_all();
                    app.refresh_settings();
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
                self.refresh_status();
                self.refresh_settings();
            }
            "trace" => self.connections.trace(data),
            "session" => self.connections.session(data),
            "client" => self.client.event(data),
            "store" => {
                let listener = self.on_store.borrow().clone();
                if let Some(listener) = listener {
                    listener(data);
                }
            }
            "counts" => {
                self.state.borrow_mut().counts = Counts::from_value(data);
                self.refresh_counts();
            }
            "accounts" | "accountCounters" => {
                let accounts = self.accounts_view.borrow().upgrade();
                if let Some(view) = accounts {
                    view.event(name, data);
                }
                let messages = self.messages_view.borrow().upgrade();
                if let (Some(view), "accounts") = (messages, name) {
                    view.accounts_changed(data);
                }
            }
            _ => {}
        }
    }

    fn refresh_all(&self) {
        self.refresh_status();
        self.refresh_counts();
        self.refresh_preferences();
    }

    /// Shows the server's state; when it changed, Start, Restart and Stop follow it: each is enabled for the state it
    /// needs, the menu hides the disabled ones, and the enabled one has the key (Start and Restart share Ctrl+R)
    fn refresh_status(&self) {
        let server = {
            let state = self.state.borrow();
            if let Some(main) = self.main.get() {
                main.update_status(&state);
            }
            state.server
        };
        if self.shown_server.replace(Some(server)) == Some(server) {
            return;
        }
        for info in COMMANDS {
            let Some(needs) = info.needs else { continue };
            let enabled = match needs {
                "stopped" => server != ServerState::Running && server != ServerState::Starting,
                "running" => server == ServerState::Running,
                _ => true,
            };
            if let Some(action) = self
                .application
                .lookup_action(&action_of(info).0)
                .and_downcast::<gio::SimpleAction>()
            {
                action.set_enabled(enabled);
            }
            let accels: Vec<String> = info.key.iter().filter(|_| enabled).map(accel).collect();
            let accels: Vec<&str> = accels.iter().map(String::as_str).collect();
            self.application.set_accels_for_action(&detailed_action(info), &accels);
        }
    }

    /// The counts after the sections
    fn refresh_counts(&self) {
        if let Some(main) = self.main.get() {
            main.update_counts(&self.state.borrow().counts);
        }
    }

    /// The ticks of the menu and, when it changed, the appearance
    fn refresh_preferences(&self) {
        let preferences = self.state.borrow().preferences;
        for info in COMMANDS {
            let (name, kind) = action_of(info);
            let value = info
                .check_preference
                .and_then(|preference| preferences.text(preference));
            let (Some(action), Some(value)) = (
                self.application
                    .lookup_action(&name)
                    .and_downcast::<gio::SimpleAction>(),
                value,
            ) else {
                continue;
            };
            match kind {
                ActionKind::Toggle => action.set_state(&(value == "true").to_variant()),
                ActionKind::Radio(_) => action.set_state(&value.to_variant()),
                ActionKind::Plain => {}
            }
        }
        if self.shown_appearance.replace(Some(preferences.appearance)) != Some(preferences.appearance) {
            adw::StyleManager::default().set_color_scheme(match preferences.appearance {
                Appearance::System => adw::ColorScheme::Default,
                Appearance::Light => adw::ColorScheme::ForceLight,
                Appearance::Dark => adw::ColorScheme::ForceDark,
            });
        }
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
                // a value of a preference: the menu's switcher gives the value, which goes to the sidecar as it is
                ActionKind::Radio(value) => {
                    let action =
                        gio::SimpleAction::new_stateful(&name, Some(glib::VariantTy::STRING), &value.to_variant());
                    let preference = info.check_preference.unwrap_or_default();
                    action.connect_activate(move |_, parameter| {
                        if let (Some(app), Some(value)) = (weak.upgrade(), parameter.and_then(|p| p.str())) {
                            app.set_preferences(json!({ preference: value }));
                        }
                    });
                    action
                }
                kind => {
                    let action = if kind == ActionKind::Toggle {
                        gio::SimpleAction::new_stateful(&name, None, &false.to_variant())
                    } else {
                        gio::SimpleAction::new(&name, None)
                    };
                    let command = info.id;
                    action.connect_activate(move |_, _| {
                        if let Some(app) = weak.upgrade() {
                            app.run(command);
                        }
                    });
                    action
                }
            };
            application.add_action(&action);
            if info.needs.is_none()
                && !is_accounts_command(info)
                && let Some(key) = &info.key
            {
                application.set_accels_for_action(&detailed_action(info), &[&accel(key)]);
            }
        }

        // the sections with keys: Ctrl+1 to 4
        let action = gio::SimpleAction::new("section", Some(glib::VariantTy::STRING));
        let weak = Rc::downgrade(self);
        action.connect_activate(move |_, parameter| {
            let name = parameter.and_then(|p| p.str()).unwrap_or("");
            if let (Some(app), Some(info)) = (weak.upgrade(), SECTIONS.iter().find(|s| s.name == name)) {
                app.main().select(info.id);
            }
        });
        application.add_action(&action);
        for info in SECTIONS {
            if let Some(key) = &info.key {
                application.set_accels_for_action(&format!("app.section::{}", info.name), &[&accel(key)]);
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
            Command::StartServer | Command::RestartServer => self.server_call("start"),
            Command::StopServer => self.server_call("stop"),
            Command::ImportMailboxes => self.import_mailboxes(),
            Command::ExportMailboxes => self.export_mailboxes(),
            Command::ResetMailboxes => self.reset_mailboxes(),
            Command::Quit => self.main().window.close(),
            Command::AppearanceSystem | Command::AppearanceLight | Command::AppearanceDark => {
                let info = info(command);
                if let (Some(preference), Some(value)) = (info.check_preference, info.check_value) {
                    self.set_preferences(json!({ preference: value }));
                }
            }
            Command::MessagesAsSent => {
                let on = self.state.borrow().preferences.messages_as_sent;
                self.set_preferences(json!({ "messagesAsSent": !on }));
            }
            Command::ReadingPaneRight | Command::ReadingPaneBottom | Command::ReadingPaneOff => {
                let info = info(command);
                if let (Some(preference), Some(value)) = (info.check_preference, info.check_value) {
                    self.set_preferences(json!({ preference: value }));
                }
            }
            Command::ShowFolders => {
                let on = self.state.borrow().preferences.show_folders;
                self.set_preferences(json!({ "showFolders": !on }));
            }
            // Messages opens with the message it had, then shows it as asked
            Command::FocusMessage => self.with_messages(|view| {
                view.focus(true);
            }),
            Command::ShowStructure => self.with_messages(|view| view.structure()),
            Command::ShowSource => self.with_messages(|view| view.source()),
            // the Accounts section's toolbar and More menu
            Command::AddAccounts => self.with_accounts(|view| {
                view.add_several();
            }),
            Command::ImportUsers => self.with_accounts(|view| view.import_users()),
            Command::ExportUsers => self.with_accounts(|view| view.export_users()),
            Command::CopyCredentials => self.with_accounts(|view| view.copy_credentials()),
            Command::MakeDefault => self.with_accounts(|view| view.make_default()),
            Command::RemoveAccounts => self.with_accounts(|view| view.remove_selected()),
            Command::CheckUpdates => self.check_updates(),
            Command::ThirdPartyNotices => self.open_notices(),
            Command::About => self.about(),
        }
    }

    /// Shows Messages and does `act` to it
    fn with_messages(&self, act: impl FnOnce(&MessagesView)) {
        self.main().select(Section::Messages);
        if let Some(view) = self.messages_view.borrow().upgrade() {
            act(&view);
        }
    }

    /// Shows Accounts and does `act` to it
    fn with_accounts(&self, act: impl FnOnce(&Rc<AccountsView>)) {
        self.main().select(Section::Accounts);
        if let Some(view) = self.accounts_view.borrow().upgrade() {
            act(&view);
        }
    }

    pub fn set_preferences(self: &Rc<Self>, changes: Value) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send("setPreferences", changes, move |reply| {
            if let (Some(app), Ok(preferences)) = (weak.upgrade(), reply) {
                app.state.borrow_mut().preferences = Preferences::from_value(&preferences);
                app.refresh_preferences();
                if let Some(main) = app.main.get() {
                    main.refresh_section();
                }
            }
        });
    }

    /// Starts or stops the server; its reply is the status, a failure shows as a failed start
    fn server_call(self: &Rc<Self>, method: &'static str) {
        let Some(sidecar) = self.sidecar.get() else { return };
        if method == "start" {
            self.state.borrow_mut().server = ServerState::Starting;
            self.refresh_status();
        }
        // a start applies the draft, which becomes the saved settings; without the accounts, which change at once
        let draft = self.state.borrow().draft.clone();
        let params = if method == "start" {
            json!({ "config": restart_settings(&draft) })
        } else {
            json!({})
        };
        let weak = Rc::downgrade(self);
        sidecar.send(method, params, move |reply| {
            let Some(app) = weak.upgrade() else { return };
            let status = match reply {
                Ok(status) => {
                    if method == "start" {
                        app.state.borrow_mut().config = draft;
                    }
                    status
                }
                Err(error) => json!({ "state": "failed", "detail": error.message }),
            };
            app.state.borrow_mut().apply_status(&status);
            app.refresh_status();
            app.refresh_settings();
        });
    }

    // File and Help

    fn json_filter() -> gio::ListStore {
        file_filters("JSON files", &["json"])
    }

    /// Enables or disables a command's action (the menus and buttons that use it follow)
    pub fn set_command_enabled(&self, command: Command, on: bool) {
        if let Some(action) = self
            .application
            .lookup_action(&action_of(info(command)).0)
            .and_downcast::<gio::SimpleAction>()
        {
            action.set_enabled(on);
        }
    }

    /// Asks before a change that cannot be undone: `verb` does it (in red), Cancel does nothing
    pub(crate) fn confirm(&self, heading: &str, body: &str, verb: &str, on_ok: impl Fn() + 'static) {
        let dialog = adw::AlertDialog::new(Some(heading), Some(body));
        dialog.add_responses(&[("cancel", words::CANCEL), ("ok", verb)]);
        dialog.set_response_appearance("ok", adw::ResponseAppearance::Destructive);
        dialog.set_default_response(Some("cancel"));
        dialog.set_close_response("cancel");
        dialog.connect_response(None, move |_, response| {
            if response == "ok" {
                on_ok();
            }
        });
        dialog.present(Some(&self.main().window));
    }

    /// Asks for a line of text: `heading`, an optional line under it, the field with `current` in it and `verb`, which
    /// gives `done` the text (trimmed, never empty)
    pub(crate) fn prompt(
        &self,
        heading: &str,
        body: Option<&str>,
        current: &str,
        verb: &str,
        done: impl Fn(String) + 'static,
    ) {
        let entry = gtk::Entry::builder().text(current).activates_default(true).build();
        crate::a11y::name(&entry, heading);
        let dialog = adw::AlertDialog::new(Some(heading), body);
        dialog.set_extra_child(Some(&entry));
        dialog.add_responses(&[("cancel", words::CANCEL), ("ok", verb)]);
        dialog.set_response_appearance("ok", adw::ResponseAppearance::Suggested);
        dialog.set_default_response(Some("ok"));
        dialog.set_close_response("cancel");
        dialog.connect_response(None, move |_, response| {
            let text = entry.text().trim().to_string();
            if response == "ok" && !text.is_empty() {
                done(text);
            }
        });
        dialog.present(Some(&self.main().window));
    }

    /// Saves text to a file the user picks, `name` offered; a failure shows under `failed`
    pub(crate) fn save_text(self: &Rc<Self>, title: &str, name: &str, text: String, failed: &'static str) {
        let dialog = gtk::FileDialog::builder()
            .title(title)
            .initial_name(name)
            .modal(true)
            .build();
        let weak = Rc::downgrade(self);
        dialog.save(Some(&self.main().window), gio::Cancellable::NONE, move |file| {
            let Some(path) = file.ok().and_then(|file| file.path()) else {
                return;
            };
            if let (Err(error), Some(app)) = (std::fs::write(&path, text), weak.upgrade()) {
                app.alert(failed, Some(&error.to_string()));
            }
        });
    }

    fn import_mailboxes(self: &Rc<Self>) {
        let dialog = gtk::FileDialog::builder()
            .title(words::IMPORT_TITLE.trim_end_matches('?'))
            .accept_label(words::IMPORT_ACTION)
            .filters(&Self::json_filter())
            .modal(true)
            .build();
        let app = self.clone();
        dialog.open(Some(&self.main().window), gio::Cancellable::NONE, move |file| {
            let Some(path) = file.ok().and_then(|file| file.path()) else {
                return;
            };
            let target = app.clone();
            app.confirm(
                words::IMPORT_TITLE,
                &words::IMPORT_TEXT.replace("{account}", "the first test account"),
                words::IMPORT_ACTION,
                move || {
                    target.request(
                        "importStorage",
                        json!({ "file": path }),
                        "Could not import the mailboxes",
                    )
                },
            );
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
        let app = self.clone();
        self.confirm(words::RESET_TITLE, words::RESET_TEXT, words::RESET_ACTION, move || {
            app.request("reset", json!({}), "Could not reset the mailboxes")
        });
    }

    /// Calls a method of the sidecar and shows its error, if it fails, under `heading`
    pub fn request(self: &Rc<Self>, method: &str, params: Value, heading: &'static str) {
        let Some(sidecar) = self.sidecar.get() else { return };
        let weak = Rc::downgrade(self);
        sidecar.send(method, params, move |reply| {
            if let (Some(app), Err(error)) = (weak.upgrade(), reply) {
                app.alert(heading, Some(&error.message));
            }
        });
    }

    pub fn alert(&self, heading: &str, body: Option<&str>) {
        let dialog = adw::AlertDialog::new(Some(heading), body);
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
                    app.alert(&words::UPDATE_FAILED.replace("{error}", &error.message), None);
                    return;
                }
            };
            let text = |key: &str| update.get(key).and_then(Value::as_str).map(str::to_string);
            let current = text("current").unwrap_or_default();
            let newer = update.get("newer").and_then(Value::as_bool).unwrap_or(false);
            let (true, Some(latest), Some(link)) = (newer, text("latest"), text("download")) else {
                app.alert(&words::UPDATE_LATEST.replace("{current}", &current), None);
                return;
            };
            let heading = words::UPDATE_AVAILABLE
                .replace("{latest}", &latest)
                .replace("{current}", &current);
            let dialog = adw::AlertDialog::new(Some(&heading), None);
            dialog.add_responses(&[("later", words::LATER), ("download", words::DOWNLOAD)]);
            dialog.set_response_appearance("download", adw::ResponseAppearance::Suggested);
            dialog.set_default_response(Some("download"));
            dialog.set_close_response("later");
            let window = app.main().window.clone();
            dialog.connect_response(None, move |_, response| {
                if response == "download" {
                    gtk::UriLauncher::new(&link).launch(Some(&window), gio::Cancellable::NONE, |_| {});
                }
            });
            dialog.present(Some(&app.main().window));
        });
    }

    fn open_notices(&self) {
        // the packages keep a copy beside the sidecar, as minimal systems leave /usr/share/doc out
        let path = resources_dir().join("THIRD-PARTY-NOTICES.txt");
        if !path.is_file() {
            self.alert(
                "Third-party notices",
                Some("The notices are not part of this build. They come with the installed package."),
            );
            return;
        }
        gtk::FileLauncher::new(Some(&gio::File::for_path(&path))).launch(
            Some(&self.main().window),
            gio::Cancellable::NONE,
            |_| {},
        );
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
            .comments(words::ABOUT)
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

/// The preference the switcher sets; the other radio values are submenus
pub const APPEARANCE_PREFERENCE: &str = "appearance";

/// The words and the action of the item that opens the keyboard shortcuts, a GNOME convention outside the table
pub const SHORTCUTS_LABEL: &str = "Keyboard shortcuts";
pub const SHORTCUTS_ACTION: &str = "app.shortcuts";
pub const SHORTCUTS_ACCEL: &str = "<Control>question";

/// An entry of the primary menu: a command, or a submenu of the radio values of a preference (Reading pane)
enum MenuEntry {
    Item(Command),
    Submenu(&'static str, Vec<Command>),
}

/// The primary menu from the command table: the appearance switcher at the top, then the commands in their groups
/// (a group starts with a new menu or a separator), the other radio values as submenus; Keyboard shortcuts, About
/// and Quit last, as GNOME's apps have them
pub fn build_menu() -> gio::Menu {
    let mut groups: Vec<Vec<MenuEntry>> = Vec::new();
    let mut last_menu = Menu::None;
    let mut switcher = false;
    let listed = COMMANDS
        .iter()
        .filter(|info| info.menu != Menu::None && info.id != Command::Quit);
    for info in listed {
        let radio = matches!(action_of(info).1, ActionKind::Radio(_));
        if radio && info.check_preference == Some(APPEARANCE_PREFERENCE) {
            switcher = true;
            continue;
        }
        if groups.is_empty() || info.menu != last_menu || info.separator_before {
            groups.push(Vec::new());
        }
        last_menu = info.menu;
        let Some(entries) = groups.last_mut() else { continue };
        match (radio, info.submenu) {
            (true, Some(title)) => match entries.last_mut() {
                Some(MenuEntry::Submenu(open, commands)) if *open == title => commands.push(info.id),
                _ => entries.push(MenuEntry::Submenu(title, vec![info.id])),
            },
            _ => entries.push(MenuEntry::Item(info.id)),
        }
    }

    let item = |command: Command| {
        let info = info(command);
        let item = gio::MenuItem::new(Some(info.label), Some(&detailed_action(info)));
        if info.needs.is_some() {
            item.set_attribute_value("hidden-when", Some(&"action-disabled".to_variant()));
        }
        item
    };
    let menu = gio::Menu::new();
    if switcher {
        let section = gio::Menu::new();
        let item = gio::MenuItem::new(None, None);
        item.set_attribute_value("custom", Some(&APPEARANCE_SWITCHER.to_variant()));
        section.append_item(&item);
        menu.append_section(None, &section);
    }
    let count = groups.len();
    for (index, entries) in groups.into_iter().enumerate() {
        let section = gio::Menu::new();
        let last = index + 1 == count;
        if last {
            section.append(Some(SHORTCUTS_LABEL), Some(SHORTCUTS_ACTION));
        }
        for entry in entries {
            match entry {
                MenuEntry::Item(command) => section.append_item(&item(command)),
                MenuEntry::Submenu(title, commands) => {
                    let submenu = gio::Menu::new();
                    for command in commands {
                        submenu.append_item(&item(command));
                    }
                    section.append_submenu(Some(title), &submenu);
                }
            }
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
                (
                    None,
                    names(&[
                        "Reading pane",
                        "Show folders",
                        "Focus on message",
                        "Show structure",
                        "Show source"
                    ])
                ),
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
        // every command is in the menu, but those of the Accounts section's toolbar and More menu
        let accounts = [
            Command::AddAccounts,
            Command::ImportUsers,
            Command::ExportUsers,
            Command::CopyCredentials,
            Command::MakeDefault,
            Command::RemoveAccounts,
        ];
        assert!(
            COMMANDS
                .iter()
                .all(|info| is_accounts_command(info) == accounts.contains(&info.id))
        );
    }
}
