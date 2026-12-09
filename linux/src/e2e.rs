//! The UI end-to-end test, built in with the `e2e` feature (never in a release): `imapkit-desktop --e2e <dir>` runs
//! the app in this process on a throwaway data folder (free ports in its config.json), drives the real window from
//! the window thread and saves a picture of it for each step into <dir>, light and dark, under the names the other
//! platforms' tests use (`linux-<light|dark>-<section id>.png`). It prints every check, then PASS or the number of
//! failed checks, and the exit code is 1 when one failed.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk::{gdk, glib, graphene};
use serde_json::{Value, json};
use webkit::prelude::*;

use crate::app::App;
use crate::generated::{Command, SECTIONS, Section, words};
use crate::state::{Appearance, ServerState};
use crate::window::SectionView;

thread_local! {
    static FAILURES: Cell<Option<usize>> = const { Cell::new(None) };
}

pub fn run(out: PathBuf) -> glib::ExitCode {
    if let Err(error) = std::fs::create_dir_all(&out) {
        eprintln!("could not create {}: {error}", out.display());
        return glib::ExitCode::FAILURE;
    }
    let data = std::env::temp_dir().join(format!("imapkit-desktop-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&data);
    let ports = [free_port(), free_port(), free_port()];
    let config = json!({ "imapPort": ports[0], "imapsPort": ports[1], "smtpPort": ports[2] });
    if let Err(error) =
        std::fs::create_dir_all(&data).and_then(|_| std::fs::write(data.join("config.json"), config.to_string()))
    {
        eprintln!("could not write the test's settings: {error}");
        return glib::ExitCode::FAILURE;
    }
    let imap_port = ports[0];
    crate::run(Some(data.clone()), move |app| {
        let test = Rc::new(Test {
            app: app.clone(),
            out: out.clone(),
            imap_port,
            failures: Cell::new(0),
        });
        app.on_ready(move || {
            glib::spawn_future_local(async move { test.run().await });
        });
    });
    let _ = std::fs::remove_dir_all(&data);
    match FAILURES.get() {
        Some(0) => glib::ExitCode::SUCCESS,
        _ => glib::ExitCode::FAILURE,
    }
}

/// A port nobody listens on now
fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .and_then(|listener| listener.local_addr())
        .map(|address| address.port())
        .expect("a free port")
}

async fn pause(ms: u64) {
    glib::timeout_future(Duration::from_millis(ms)).await;
}

struct Test {
    app: Rc<App>,
    out: PathBuf,
    imap_port: u16,
    failures: Cell<usize>,
}

impl Test {
    fn check(&self, ok: bool, what: &str) {
        println!("{} {what}", if ok { "ok  " } else { "FAIL" });
        if !ok {
            self.failures.set(self.failures.get() + 1);
        }
    }

    /// Waits until `condition` holds, at most 30 seconds (generous: a busy runner under emulation is slow)
    async fn wait(&self, what: &str, condition: impl Fn() -> bool) {
        let end = Instant::now() + Duration::from_secs(30);
        while !condition() && Instant::now() < end {
            pause(100).await;
        }
        self.check(condition(), what);
    }

    /// Waits until the answer of `condition` holds, at most 30 seconds, for conditions that ask the sidecar
    async fn wait_for<F: std::future::Future<Output = bool>>(&self, what: &str, condition: impl Fn() -> F) {
        let end = Instant::now() + Duration::from_secs(30);
        let mut holds = condition().await;
        while !holds && Instant::now() < end {
            pause(100).await;
            holds = condition().await;
        }
        self.check(holds, what);
    }

    fn server(&self) -> ServerState {
        self.app.state.borrow().server
    }

    async fn shot(&self, name: &str) {
        let window = self.app.main().window.clone().upcast::<gtk::Window>();
        self.shot_window(&window, name).await;
    }

    async fn shot_window(&self, window: &gtk::Window, name: &str) {
        pause(400).await;
        let saved = match capture(window).await {
            Some(texture) => texture.save_to_png(self.out.join(format!("{name}.png"))).is_ok(),
            None => false,
        };
        self.check(saved, &format!("a picture of {name}"));
    }

    /// The IMAP port the server listens on now
    fn port(&self) -> u16 {
        self.app
            .state
            .borrow()
            .status
            .get("imapPort")
            .and_then(Value::as_u64)
            .unwrap_or(0) as u16
    }

    /// The words the window shows: every label in it, dialogs too
    fn texts(&self) -> Vec<String> {
        descendants::<gtk::Label>(self.app.main().window.upcast_ref())
            .into_iter()
            .filter(|label| label.is_mapped())
            .map(|label| label.label().to_string())
            .collect()
    }

    /// A mapped label has the text (no-break spaces read as spaces)
    fn shows(&self, text: &str) -> bool {
        self.texts()
            .iter()
            .any(|label| label.replace('\u{a0}', " ").contains(text))
    }

    /// Overview: where it listens, the client settings, a changed port with the restart bar, Restart
    async fn overview(&self) {
        let main = self.app.main().clone();
        main.select(Section::Overview);
        self.wait("Overview lists the client settings", || self.shows("A test account"))
            .await;
        // no Account group: Login says a test account, with Show accounts
        self.check(
            !self.texts().iter().any(|text| text == "Account") && !self.shows("testpass"),
            "Overview has no Account group and no credentials",
        );
        let show_accounts = descendants::<gtk::Button>(main.window.upcast_ref())
            .into_iter()
            .find(|button| button.widget_name() == "show-accounts" && button.is_mapped());
        self.check(show_accounts.is_some(), "Login has Show accounts");
        if let Some(button) = show_accounts {
            button.emit_clicked();
            self.check(main.selected() == Section::Accounts, "Show accounts opens Accounts");
            main.select(Section::Overview);
        }
        let port = self.port();
        self.wait("Overview shows where IMAP listens", || {
            self.shows(&format!("127.0.0.1:{port}"))
        })
        .await;
        let login = descendants::<adw::ActionRow>(main.window.upcast_ref())
            .into_iter()
            .find(|row| row.title() == "Login");
        self.check(
            login.is_some_and(|row| {
                descendants::<gtk::Button>(row.upcast_ref())
                    .iter()
                    .all(|button| button.tooltip_text().as_deref() != Some(words::COPY))
            }),
            "the Login remark has no Copy",
        );
        let Some(imap) = descendants::<adw::ActionRow>(main.window.upcast_ref())
            .into_iter()
            .find(|row| row.title() == "IMAP port")
            .and_then(|row| descendants::<gtk::Entry>(row.upcast_ref()).into_iter().next())
        else {
            self.check(false, "Overview has the IMAP port row");
            return;
        };
        let changed = free_port();
        imap.set_text(&changed.to_string());
        self.wait("a changed port shows the restart bar", || {
            self.app.state.borrow().changed() && main.restart_bar.reveals_child()
        })
        .await;
        let after = words::AFTER_RESTART.replace("{value}", &changed.to_string());
        self.wait("the client settings show the new port after the restart", || {
            self.texts().iter().any(|text| text.contains(&after))
        })
        .await;
        self.check(
            self.texts().iter().any(|text| text.starts_with(&format!("{port}\n"))),
            "the client settings keep the port the server listens on",
        );
        self.shot("linux-light-overview-changed").await;
        self.app.run(Command::RestartServer);
        self.wait("Restart applies the change", || {
            !self.app.state.borrow().changed() && self.port() == changed
        })
        .await;
        self.check(
            self.app.state.borrow().config.get("imapPort").and_then(Value::as_u64) == Some(u64::from(changed)),
            "the new port is saved",
        );
        self.wait("the restart bar goes", || !main.restart_bar.reveals_child())
            .await;
    }

    /// Extensions: the catalog in groups, a switch that loads another extension, the restart bar, Discard
    async fn extensions(&self) {
        let main = self.app.main().clone();
        main.select(Section::Extensions);
        self.wait("Extensions lists the catalog", || {
            self.texts().iter().any(|text| text.starts_with("QRESYNC"))
        })
        .await;
        let switch = descendants::<adw::ActionRow>(main.window.upcast_ref())
            .into_iter()
            .find(|row| row.widget_name() == "extension-SEARCHRES")
            .and_then(|row| descendants::<gtk::Switch>(row.upcast_ref()).into_iter().next());
        let Some(switch) = switch else {
            self.check(false, "SEARCHRES has a switch");
            return;
        };
        switch.set_active(true);
        self.wait("SEARCHRES loads ESEARCH", || self.shows("Needed by SEARCHRES."))
            .await;
        self.check(
            self.app.state.borrow().changed() && main.restart_bar.reveals_child(),
            "a changed extension shows the restart bar",
        );
        self.shot("linux-light-extensions-changed").await;
        main.discard.emit_clicked();
        self.wait("Discard drops the change", || {
            !self.app.state.borrow().changed() && !self.shows("Needed by SEARCHRES.")
        })
        .await;
    }

    /// Accounts: the table, Add through its dialog with a refused name first, then 1,000 accounts from Add several
    /// (through the sidecar), the search, the sort, the selection, the More menu, Add several, the confirmation of a
    /// remove, the Messages account picker and a restart bar over Messages, light and dark
    async fn accounts(&self) {
        let main = self.app.main().clone();
        main.select(Section::Accounts);
        let view = || self.app.accounts_view.borrow().upgrade();
        self.wait("Accounts lists testuser", || {
            view().is_some_and(|view| view.count.label() == "1 account") && self.shows("testuser")
        })
        .await;
        let Some(accounts) = view() else {
            self.check(false, "Accounts shows its table");
            return;
        };
        let Some(add) = descendants::<gtk::Button>(main.window.upcast_ref())
            .into_iter()
            .find(|button| button.widget_name() == "add-account")
        else {
            self.check(false, "Accounts has Add");
            return;
        };
        add.emit_clicked();
        let dialog = || {
            descendants::<adw::Dialog>(main.window.upcast_ref())
                .into_iter()
                .find(|dialog| dialog.is_mapped())
        };
        self.wait("Add opens a dialog", || dialog().is_some()).await;
        let Some(sheet) = dialog() else { return };
        let entry = |name: &str| {
            descendants::<adw::EntryRow>(sheet.upcast_ref())
                .into_iter()
                .find(|row| row.widget_name() == name)
        };
        let accept = descendants::<gtk::Button>(sheet.upcast_ref())
            .into_iter()
            .find(|button| button.widget_name() == "accept");
        let (Some(user), Some(password), Some(accept)) = (entry("username"), entry("password"), accept) else {
            self.check(false, "the dialog has the user name, the password and Add");
            return;
        };
        self.check(!accept.is_sensitive(), "Add waits for a user name");
        user.set_text("testuser");
        password.set_text("secret");
        let exists = words::ACCOUNT_EXISTS.replace("{name}", "testuser");
        self.wait("a name that is taken is refused while it is typed", || {
            self.shows(&exists) && !accept.is_sensitive()
        })
        .await;
        self.shot("linux-light-accounts-sheet").await;
        user.set_text("alice@example.com");
        self.check(accept.is_sensitive() && !self.shows(&exists), "a free name lets Add go");
        accept.emit_clicked();
        self.wait("Add adds the account at once", || {
            accounts.count.label() == "2 accounts" && dialog().is_none()
        })
        .await;
        self.check(
            !self.app.state.borrow().changed() && !main.restart_bar.reveals_child(),
            "an account needs no restart",
        );
        // and it logs in at once
        let login = imap_login(self.port(), "alice@example.com", "secret");
        self.check(login, "the new account logs in without a restart");
        let account = |user: &str| accounts.position_of(user).and_then(|at| accounts.account_at(at));
        // its session logged out, so it goes without asking
        self.wait("the login's session ends", || {
            account("alice@example.com").is_some_and(|alice| alice.sessions == 0 && alice.messages.is_some())
        })
        .await;
        accounts.selection.select_all();
        accounts.remove_selected();
        self.check(
            accounts.selected().len() == 2,
            "Remove does nothing when no account would be left",
        );
        accounts.selection.unselect_all();
        if let Some(position) = accounts.position_of("alice@example.com") {
            accounts.selection.select_item(position, true);
        }
        accounts.remove_selected();
        self.wait("Remove takes the account away", || {
            accounts.count.label() == "1 account"
        })
        .await;
        // its toast gone before the pictures
        pause(2500).await;

        // 1,000 accounts at once, then the table makes only the rows it shows
        let seeded =
            match self.app.sidecar() {
                Some(sidecar) => sidecar
                    .call(
                        "addAccounts",
                        json!({ "pattern": "user{n}@example.com", "count": 1000, "pad": true, "password": "testpass" }),
                    )
                    .await,
                None => return,
            };
        self.check(seeded.is_ok(), "Add several adds 1,000 accounts");
        self.wait("the table counts 1,001 accounts", || {
            accounts.count.label() == "1,001 accounts"
        })
        .await;
        pause(300).await;
        // a row each has one Default badge (shown or not)
        let rows = descendants::<gtk::Label>(accounts.table.upcast_ref())
            .into_iter()
            .filter(|label| label.label() == words::DEFAULT_BADGE)
            .count();
        self.check(
            rows < 300,
            &format!("the table makes only the rows near the view ({rows} rows for 1,001 accounts)"),
        );
        // the drawn dash of an account not opened yet says so to a screen reader and in its tooltip
        let named = crate::a11y::named();
        let dash_cell = descendants::<gtk::Box>(accounts.table.upcast_ref())
            .into_iter()
            .find(|cell| cell.is_mapped() && cell.tooltip_text().as_deref() == Some(words::NOT_OPENED));
        self.check(
            dash_cell.is_some_and(|cell| named.contains(cell.upcast_ref::<gtk::Widget>())),
            "a Messages cell not opened yet is named for screen readers",
        );
        // a login and its session count
        let mut session = TcpStream::connect(("127.0.0.1", self.port())).ok();
        if let Some(session) = session.as_mut() {
            let _ = session.write_all(b"a LOGIN user0002@example.com testpass\r\n");
        }
        self.wait("a login counts in the Sessions column", || {
            accounts
                .position_of("user0002@example.com")
                .and_then(|at| accounts.account_at(at))
                .is_some_and(|account| account.sessions == 1)
        })
        .await;

        for appearance in [Appearance::Light, Appearance::Dark] {
            let name = appearance.as_str();
            self.app.set_preferences(json!({ "appearance": name }));
            self.wait(&format!("the window is {name}"), || {
                adw::StyleManager::default().is_dark() == (appearance == Appearance::Dark)
            })
            .await;
            self.accounts_pictures(name).await;
        }
        self.app.set_preferences(json!({ "appearance": "light" }));
        self.wait("the window is light", || !adw::StyleManager::default().is_dark())
            .await;
        drop(session);
    }

    /// The pictures of Accounts in one look: filtered, sorted by Sessions, several selected, the More menu, Add
    /// several, the confirmation of a remove, the Messages account picker, a restart bar over Messages
    async fn accounts_pictures(&self, look: &str) {
        let main = self.app.main().clone();
        // the section is made again when it shows: its view of now
        main.select(Section::Accounts);
        let Some(accounts) = self.app.accounts_view.borrow().upgrade() else {
            self.check(false, "Accounts shows its table");
            return;
        };
        self.wait("the table lists the accounts", || {
            accounts.count.label() == "1,001 accounts"
        })
        .await;
        // the search: one keystroke filters 1,001 accounts at once
        accounts.search.set_text("user07");
        let started = Instant::now();
        accounts.search.emit_by_name::<()>("search-changed", &[]);
        let took = started.elapsed();
        self.check(
            accounts.count.label() == "100 of 1,001 accounts" && took < Duration::from_millis(100),
            &format!("the search filters in {} ms", took.as_millis()),
        );
        self.shot(&format!("linux-{look}-accounts-filtered")).await;
        accounts.search.set_text("");
        accounts.search.emit_by_name::<()>("search-changed", &[]);

        // sorted by Sessions, the most first
        let sessions = accounts.table.columns().item(3).and_downcast::<gtk::ColumnViewColumn>();
        accounts
            .table
            .sort_by_column(sessions.as_ref(), gtk::SortType::Descending);
        self.wait("sorted by Sessions, the account logged in comes first", || {
            accounts
                .account_at(0)
                .is_some_and(|account| account.user == "user0002@example.com")
        })
        .await;
        accounts.table.scroll_to(0, None, gtk::ListScrollFlags::NONE, None);
        pause(200).await;
        self.shot(&format!("linux-{look}-accounts-sorted")).await;
        let user = accounts.table.columns().item(0).and_downcast::<gtk::ColumnViewColumn>();
        accounts.table.sort_by_column(user.as_ref(), gtk::SortType::Ascending);

        // several selected
        accounts.selection.select_range(2, 4, true);
        self.check(accounts.selected().len() == 4, "four accounts are selected");
        self.shot(&format!("linux-{look}-accounts-multi")).await;

        // the More menu
        let more = descendants::<gtk::Button>(main.window.upcast_ref())
            .into_iter()
            .find(|button| button.is_mapped() && button.tooltip_text().as_deref() == Some(words::MORE));
        if let Some(more) = &more {
            more.emit_clicked();
            let menu = || {
                descendants::<gtk::Popover>(more.upcast_ref())
                    .into_iter()
                    .find(|popover| popover.is_visible())
            };
            self.wait("the More menu opens", || menu().is_some()).await;
            self.shot(&format!("linux-{look}-accounts-menu")).await;
            if let Some(menu) = menu() {
                menu.popdown();
            }
        } else {
            self.check(false, "Accounts has its More menu");
        }

        // Add several, with its preview
        let dialog = accounts.add_several();
        self.wait("Add several previews the first and last user names", || {
            dialog.as_ref().is_some_and(|dialog| {
                descendants::<gtk::Label>(dialog.upcast_ref())
                    .into_iter()
                    .any(|label| label.widget_name() == "preview" && label.label().contains("user1@example.com"))
            })
        })
        .await;
        self.shot(&format!("linux-{look}-accounts-add-several")).await;
        if let Some(dialog) = dialog {
            dialog.close();
        }
        pause(300).await;

        // the confirmation of removing an account with a session
        accounts.selection.unselect_all();
        accounts.search.set_text("user0002@");
        accounts.search.emit_by_name::<()>("search-changed", &[]);
        accounts.selection.select_item(0, true);
        accounts.remove_selected();
        let alert = || {
            descendants::<adw::AlertDialog>(main.window.upcast_ref())
                .into_iter()
                .find(|dialog| dialog.is_mapped())
        };
        self.wait("removing an account with a session asks first", || {
            alert().is_some_and(|alert| alert.body().contains("disconnected"))
        })
        .await;
        self.shot(&format!("linux-{look}-accounts-remove")).await;
        if let Some(alert) = alert() {
            alert.close();
        }
        pause(300).await;
        accounts.search.set_text("");
        accounts.search.emit_by_name::<()>("search-changed", &[]);
        accounts.selection.unselect_all();

        // the Messages account picker: 1,001 accounts with a search
        main.select(Section::Messages);
        // the folders and the account picker: in the folder picker's flyout at this width
        self.wait("Messages folds its folders into the picker", || {
            self.messages_view().is_some_and(|view| view.picker.is_visible())
        })
        .await;
        if let Some(view) = self.messages_view() {
            view.picker.set_active(true);
        }
        pause(400).await;
        let find = || {
            descendants::<gtk::DropDown>(main.window.upcast_ref())
                .into_iter()
                .find(|picker| picker.is_mapped() && picker.enables_search())
        };
        self.wait("Messages shows its account picker", || find().is_some())
            .await;
        let picker = find();
        match picker {
            Some(picker) => {
                self.wait("the picker lists every account", || {
                    picker.model().is_some_and(|model| model.n_items() >= 1001)
                })
                .await;
                // as a click opens it: the picker's button
                match descendants::<gtk::ToggleButton>(picker.upcast_ref()).into_iter().next() {
                    Some(button) => button.set_active(true),
                    None => {
                        picker.activate();
                    }
                }
                pause(500).await;
                self.check(
                    self.messages_view().is_some_and(|view| view.picker.is_active())
                        && descendants::<gtk::Popover>(picker.upcast_ref())
                            .iter()
                            .any(|popover| popover.is_visible()),
                    "the account picker opens over the folders' flyout",
                );
                self.shot(&format!("linux-{look}-messages-accounts")).await;
                for popover in descendants::<gtk::Popover>(picker.upcast_ref()) {
                    popover.popdown();
                }
                if let Some(view) = self.messages_view() {
                    view.picker.set_active(false);
                }
            }
            None => self.check(false, "Messages has a searchable account picker"),
        }

        // a restart bar takes its own room: Messages starts under it
        self.app.edit("imapPort", json!(free_port()));
        self.wait("a changed setting shows the restart bar", || {
            main.restart_bar.reveals_child() && main.restart_bar.is_child_revealed()
        })
        .await;
        pause(300).await;
        let messages = self.messages_view().map(|view| view.widget());
        let (bar, content) = (
            main.restart_bar.compute_bounds(&main.window),
            messages.and_then(|messages| messages.compute_bounds(&main.window)),
        );
        self.check(
            match (bar, content) {
                (Some(bar), Some(content)) => content.y() >= bar.y() + bar.height() - 0.5,
                _ => false,
            },
            "the restart bar does not cover Messages",
        );
        self.shot(&format!("linux-{look}-messages-restart")).await;
        self.app.discard_changes();
        self.wait("the restart bar goes", || !main.restart_bar.reveals_child())
            .await;
    }

    /// The forms that add an item name their action and wait for their required fields: Reject a recipient (SMTP),
    /// Add client (OAuth), in light and the client form in dark too
    async fn item_sheets(&self) {
        let main = self.app.main().clone();
        let dialog = || {
            descendants::<adw::Dialog>(main.window.upcast_ref())
                .into_iter()
                .find(|dialog| dialog.is_mapped())
        };
        let sheets: [Sheet; 3] = [
            (
                Section::Smtp,
                "add-rejected",
                "light-smtp-reject-sheet",
                &[("address", "*")],
            ),
            (
                Section::Oauth,
                "add-client",
                "light-oauth-client-sheet",
                &[("id", "my-app")],
            ),
            (
                Section::Oauth,
                "add-client",
                "dark-oauth-client-sheet",
                &[("id", "my-app")],
            ),
        ];
        for (section, button, picture, fields) in sheets {
            let dark = picture.starts_with("dark");
            if dark {
                self.app.set_preferences(json!({ "appearance": "dark" }));
                self.wait("the window is dark", || adw::StyleManager::default().is_dark())
                    .await;
            }
            main.select(section);
            let find = || {
                descendants::<gtk::Button>(main.window.upcast_ref())
                    .into_iter()
                    .find(|add| add.widget_name() == button && add.is_mapped())
            };
            self.wait(&format!("{picture}: the section has Add"), || find().is_some())
                .await;
            if let Some(add) = find() {
                add.emit_clicked();
            }
            self.wait(&format!("{picture}: Add opens the form"), || dialog().is_some())
                .await;
            let Some(sheet) = dialog() else { continue };
            // opened at once after the section shows, the client form still has its Sign-in choice
            if section == Section::Oauth {
                self.check(
                    descendants::<adw::ComboRow>(sheet.upcast_ref())
                        .iter()
                        .any(|row| row.selected_item().is_some()),
                    &format!("{picture}: Sign-in has its value"),
                );
            }
            let accept = descendants::<gtk::Button>(sheet.upcast_ref())
                .into_iter()
                .find(|button| button.widget_name() == "accept");
            self.check(
                accept
                    .as_ref()
                    .is_some_and(|accept| accept.label().as_deref() == Some(words::ADD_ITEM) && !accept.is_sensitive()),
                &format!("{picture}: Add waits for the required fields"),
            );
            for (key, value) in fields {
                if let Some(entry) = descendants::<adw::EntryRow>(sheet.upcast_ref())
                    .into_iter()
                    .find(|row| row.widget_name() == *key)
                {
                    entry.set_text(value);
                }
            }
            self.check(
                accept.as_ref().is_some_and(|accept| accept.is_sensitive()),
                &format!("{picture}: filled in, Add goes"),
            );
            pause(300).await;
            self.shot(&format!("linux-{picture}")).await;
            sheet.close();
            self.wait("the form closes", || dialog().is_none()).await;
            if dark {
                self.app.set_preferences(json!({ "appearance": "light" }));
                self.wait("the window is light", || !adw::StyleManager::default().is_dark())
                    .await;
            }
        }
    }

    /// Connections: a real IMAP client logs in and out, its session and its lines show
    async fn connections(&self) {
        let main = self.app.main().clone();
        main.select(Section::Connections);
        let Ok(mut client) = TcpStream::connect(("127.0.0.1", self.port())) else {
            self.check(false, "a client connects");
            return;
        };
        let _ = client.write_all(b"a LOGIN testuser testpass\r\nb SELECT INBOX\r\n");
        self.wait("the session shows with its user", || self.shows("testuser"))
            .await;
        let log = || {
            descendants::<gtk::TextView>(main.window.upcast_ref())
                .into_iter()
                .next()
                .map(|view| {
                    let buffer = view.buffer();
                    buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string()
                })
                .unwrap_or_default()
        };
        self.wait("the log shows the client's LOGIN", || {
            log().contains("C: a LOGIN testuser testpass")
        })
        .await;
        self.check(
            log().contains(" IMAP 1 ") && !log().contains("imap-1"),
            "the log names the session as the list does",
        );
        let in_header = |name: &str| {
            descendants::<gtk::Button>(main.window.upcast_ref())
                .iter()
                .any(|button| {
                    button.is_mapped()
                        && (button.label().as_deref() == Some(name) || button.tooltip_text().as_deref() == Some(name))
                })
        };
        self.check(
            in_header("Disconnect") && in_header("Send raw data\u{2026}"),
            "Disconnect and Send raw data are in the header bar",
        );
        if let Some(selection) = descendants::<gtk::ColumnView>(main.window.upcast_ref())
            .into_iter()
            .next()
            .and_then(|table| table.model())
            .and_downcast::<gtk::SingleSelection>()
        {
            selection.set_selected(0);
        }
        self.wait("the selected session is INBOX", || self.shows("INBOX")).await;
        self.shot("linux-light-connections-session").await;
        let _ = client.write_all(b"c LOGOUT\r\n");
        let _ = client.shutdown(std::net::Shutdown::Write);
        self.wait("the session closes", || self.shows("Closed")).await;
    }

    /// Client: the app's own IMAP preset, Connect, a command and its answer, STARTTLS, Disconnect
    async fn client(&self) {
        let main = self.app.main().clone();
        main.select(Section::Client);
        let port = self.port().to_string();
        let entries = || descendants::<gtk::Entry>(main.window.upcast_ref());
        self.wait("the IMAP preset fills host and port", || {
            entries().iter().any(|entry| entry.text() == port)
        })
        .await;
        let button = |label: &str| {
            descendants::<gtk::Button>(main.window.upcast_ref())
                .into_iter()
                .find(|button| button.label().as_deref() == Some(label))
        };
        let session = || {
            descendants::<gtk::TextView>(main.window.upcast_ref())
                .into_iter()
                .next()
                .map(|view| {
                    let buffer = view.buffer();
                    buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string()
                })
                .unwrap_or_default()
        };
        self.check(session() == words::CLIENT_EMPTY, "an empty session says how to start");
        let Some(connect) = button("Connect") else {
            self.check(false, "Client has Connect");
            return;
        };
        connect.emit_clicked();
        self.wait("the server greets the client", || session().contains("S: * OK"))
            .await;
        self.check(!session().contains(words::CLIENT_EMPTY), "the session lines replace it");
        let command = entries()
            .into_iter()
            .find(|entry| entry.placeholder_text().as_deref() == Some("Type an IMAP or SMTP command"));
        let (Some(command), Some(send)) = (command, button("Send")) else {
            self.check(false, "Client has a command line with Send");
            return;
        };
        command.set_text("a CAPABILITY");
        send.emit_clicked();
        self.wait("the command and its answer show", || {
            let text = session();
            text.contains("C: a CAPABILITY") && text.contains("S: a OK")
        })
        .await;
        command.set_text("b STARTTLS");
        command.emit_activate();
        self.wait("STARTTLS upgrades the connection", || {
            self.texts().iter().any(|text| text.ends_with("with TLS"))
        })
        .await;
        self.shot("linux-light-client-session").await;
        if let Some(disconnect) = button("Disconnect") {
            disconnect.emit_clicked();
        }
        self.wait("Disconnect closes it", || self.shows("Not connected")).await;
        self.app.client.clear();
        self.wait("Clear leaves the line that says how to start", || {
            session() == words::CLIENT_EMPTY
        })
        .await;
    }

    fn messages_view(&self) -> Option<Rc<crate::messages::MessagesView>> {
        self.app.messages_view.borrow().upgrade()
    }

    /// Messages at three widths (three panes, the folder picker, a smaller window), and in the light look the picker
    /// open, focus mode and the reading pane at the bottom
    async fn messages_layout(&self, name: &str) {
        use crate::messages::Tier;
        let main = self.app.main().clone();
        // the panes at their first widths, whatever an earlier pass left
        {
            let mut state = self.app.messages.borrow_mut();
            state.folders_width = None;
            state.list_width = None;
            state.list_width_picker = None;
            state.list_height = None;
        }
        main.select(Section::Messages);
        let tier = |want: Tier| self.messages_view().is_some_and(|view| view.tier() == want);
        for (width, height, tier_wanted, picture) in [
            (1440, 900, Tier::Wide, format!("linux-{name}-messages-wide")),
            (760, 600, Tier::Picker, format!("linux-{name}-narrow-messages")),
        ] {
            main.window.set_default_size(width, height);
            self.wait(&format!("Messages at {width} wide is {tier_wanted:?}"), || {
                tier(tier_wanted)
            })
            .await;
            self.wait_message().await;
            if tier_wanted == Tier::Wide {
                self.check(
                    self.messages_view().is_some_and(|view| view.list_width() == 320),
                    "three panes open the list at 320",
                );
            }
            self.shot(&picture).await;
        }
        self.check(
            self.messages_view().is_some_and(|view| view.picker.is_visible()),
            "the folders fold into the picker",
        );
        main.window.set_default_size(1040, 700);
        self.wait("Messages at 1040 wide has the picker beside the sidebar", || {
            tier(Tier::Picker) && !main.split.is_collapsed() && main.split.shows_sidebar()
        })
        .await;
        if name != "light" {
            return;
        }
        let Some(view) = self.messages_view() else { return };
        view.picker.set_active(true);
        self.wait("the picker shows the folders", || view.picker.is_active())
            .await;
        self.shot("linux-light-messages-picker").await;
        view.picker.set_active(false);

        // focus mode: the reading pane alone, "‹ Inbox, 1 of 1"
        self.check(view.focus(true), "a message goes into focus mode");
        self.wait("focus mode gives the message the whole width", || {
            view.focused.get() && !view.picker.is_visible()
        })
        .await;
        self.check(self.shows(" of "), "focus mode says where the message is in the list");
        self.wait_message().await;
        self.shot("linux-light-messages-focus").await;
        self.check(view.go_back(), "Escape leaves focus mode");

        // the reading pane at the bottom keeps the list's columns
        self.app.set_preferences(json!({ "readingPane": "bottom" }));
        self.wait("Reading pane Bottom puts the message under the list", || {
            self.app.state.borrow().preferences.reading_pane == crate::state::ReadingPane::Bottom
                && self.shows("Subject")
        })
        .await;
        self.shot("linux-light-messages-bottom").await;
        self.app.set_preferences(json!({ "readingPane": "right" }));
        self.wait("Reading pane Right again", || {
            self.app.state.borrow().preferences.reading_pane == crate::state::ReadingPane::Right
        })
        .await;
    }

    /// Waits until the message of the reading pane has loaded
    async fn wait_message(&self) {
        self.wait("the message shows", || {
            self.messages_view()
                .is_some_and(|view| view.shown.borrow().is_some() && view.web.loaded.get())
        })
        .await;
    }

    /// Selects the message of the list with `subject` in its subject; false when the list has none
    fn select_message(&self, subject: &str) -> bool {
        let Some(view) = self.messages_view() else { return false };
        let model = view.selection.model();
        let Some(model) = model else { return false };
        for index in 0..model.n_items() {
            let found = model
                .item(index)
                .and_downcast::<glib::BoxedAnyObject>()
                .is_some_and(|object| object.borrow::<crate::mail::Summary>().subject.contains(subject));
            if found {
                view.selection.select_item(index, true);
                return true;
            }
        }
        false
    }

    /// The messages of a folder as the sidecar has them
    async fn folder_messages(&self, path: &str) -> Vec<Value> {
        let Some(sidecar) = self.app.sidecar().cloned() else {
            return Vec::new();
        };
        match sidecar.call("messages", json!({ "path": path })).await {
            Ok(Value::Array(list)) => list,
            _ => Vec::new(),
        }
    }

    /// Messages: the welcome message, mail with pictures from the internet delivered over SMTP and shown, a flag, a
    /// delete to Trash, a new folder, New Mail
    async fn messages(&self) {
        let main = self.app.main().clone();
        main.select(Section::Messages);
        self.wait("Messages lists the welcome message in INBOX", || {
            self.shows("Welcome to ImapKit Desktop")
        })
        .await;
        self.check(self.select_message("Welcome"), "the welcome message can be selected");
        self.wait_message().await;
        self.check(
            self.messages_view()
                .is_some_and(|view| view.subject.label().contains("Welcome to ImapKit Desktop")),
            "the reading pane shows its subject",
        );
        self.shot("linux-light-messages-reading").await;

        let smtp = self
            .app
            .state
            .borrow()
            .status
            .get("smtpPort")
            .and_then(Value::as_u64)
            .unwrap_or(0) as u16;
        let delivered = deliver(smtp);
        self.check(
            delivered.is_ok(),
            &format!("a message is delivered over SMTP {delivered:?}"),
        );
        self.wait("the delivered message lists", || self.shows("Remote pictures"))
            .await;
        // both selected: the reading pane says how many, and Mark as read marks both
        if let Some(view) = self.messages_view() {
            view.selection.select_all();
        }
        self.wait("two messages selected show as such", || {
            self.shows("2 messages selected")
        })
        .await;
        self.wait("several messages keep the bar with what applies to them all", || {
            self.messages_view().is_some_and(|view| view.multi_bar_shown())
        })
        .await;
        self.shot("linux-light-messages-multi").await;
        if let Some(view) = self.messages_view() {
            view.toggle_read();
        }
        self.wait_for("Mark as read marks both messages", || async {
            let list = self.folder_messages("INBOX").await;
            list.len() == 2
                && list.iter().all(|message| {
                    message["flags"]
                        .as_array()
                        .is_some_and(|flags| flags.iter().any(|f| f == "\\Seen"))
                })
        })
        .await;
        self.check(
            self.select_message("Remote pictures"),
            "the delivered message can be selected",
        );
        self.wait_message().await;
        self.wait("the pictures from the internet are blocked", || {
            self.messages_view().is_some_and(|view| view.banner.is_revealed())
        })
        .await;
        self.shot("linux-light-messages-remote").await;
        if let Some(view) = self.messages_view() {
            view.banner.emit_by_name::<()>("button-clicked", &[]);
        }
        self.wait("Show pictures lets them in", || {
            self.messages_view()
                .is_some_and(|view| !view.banner.is_revealed() && view.web.loaded.get())
        })
        .await;

        // Structure in the reading pane: the parts with their section numbers, the header fields, the BODYSTRUCTURE
        if let Some(view) = self.messages_view() {
            view.structure();
        }
        self.wait("Structure shows in the reading pane", || {
            self.messages_view()
                .is_some_and(|view| view.mode.active_name().as_deref() == Some("structure"))
                && self.shows("text/html")
        })
        .await;
        self.check(
            self.messages_view().is_some_and(|view| view.structure.copy.is_mapped()),
            "Structure has Copy BODYSTRUCTURE in its bar",
        );
        self.shot("linux-light-messages-structure").await;
        if let Some(view) = self.messages_view() {
            view.structure.mode.set_active_name(Some("headers"));
        }
        self.wait("Headers lists the header fields", || self.shows("Subject"))
            .await;
        if let Some(view) = self.messages_view() {
            view.structure.mode.set_active_name(Some("outline"));
        }

        // Source in the reading pane, in the preview's web view, then back to the message
        let shown = self.messages_view().map_or(0, |view| view.web.shown.get());
        if let Some(view) = self.messages_view() {
            view.source();
        }
        self.wait("Source shows the message as it is", || {
            self.messages_view().is_some_and(|view| {
                view.mode.active_name().as_deref() == Some("source")
                    && view.web.shown.get() > shown
                    && view.web.loaded.get()
            })
        })
        .await;
        self.shot("linux-light-messages-source").await;
        if let Some(view) = self.messages_view() {
            view.mode.set_active_name(Some("message"));
        }

        // the data of the other platforms' tests: the remote message deleted, the welcome message flagged, a
        // "Test results" folder and an unread "Notes from the test"
        if let Some(view) = self.messages_view() {
            view.delete();
        }
        self.wait_for("Delete moves the message to Trash", || async {
            self.folder_messages("Trash")
                .await
                .iter()
                .any(|message| message["subject"] == "Remote pictures")
        })
        .await;
        self.wait("the list no longer shows it", || !self.shows("Remote pictures"))
            .await;

        self.check(
            self.select_message("Welcome"),
            "the welcome message can be selected again",
        );
        self.wait_message().await;
        if let Some(view) = self.messages_view() {
            view.toggle_flag();
        }
        self.wait_for("Flag flags the message", || async {
            self.folder_messages("INBOX").await.iter().any(|message| {
                message["subject"] == "Welcome to ImapKit Desktop"
                    && message["flags"]
                        .as_array()
                        .is_some_and(|flags| flags.iter().any(|f| f == "\\Flagged"))
            })
        })
        .await;
        self.wait("the list shows the flag", || self.shows("\u{2605}")).await;

        if let Some(view) = self.messages_view() {
            view.create_folder(None, "Test results");
        }
        self.wait("a new folder lists", || {
            self.messages_view().is_some_and(|view| view.has_folder("Test results"))
        })
        .await;

        let dialog = self.messages_view().and_then(|view| view.compose());
        self.wait("New Mail opens its dialog", || {
            dialog.as_ref().is_some_and(|d| d.is_mapped())
        })
        .await;
        if let Some(dialog) = &dialog {
            let entry = |name: &str| {
                descendants::<adw::EntryRow>(dialog.upcast_ref())
                    .into_iter()
                    .find(|row| row.widget_name() == name)
            };
            if let Some(to) = entry("to") {
                to.set_text("Alice Example <alice@example.com>");
            }
            if let Some(subject) = entry("subject") {
                subject.set_text("Notes from the test");
            }
            if let Some(body) = descendants::<gtk::TextView>(dialog.upcast_ref())
                .into_iter()
                .find(|view| view.widget_name() == "body")
            {
                body.buffer().set_text("The client showed every folder.\n\nThanks");
            }
        }
        self.shot("linux-light-messages-compose").await;
        let accept = dialog.as_ref().and_then(|dialog| {
            descendants::<gtk::Button>(dialog.upcast_ref())
                .into_iter()
                .find(|button| button.widget_name() == "accept")
        });
        self.check(
            accept.as_ref().and_then(|button| button.label()).as_deref() == Some("Add message"),
            "New Mail adds with Add message",
        );
        if let Some(accept) = accept {
            accept.emit_clicked();
        }
        self.wait("the new message lists", || {
            self.messages_view()
                .is_some_and(|view| view.has_message("Notes from the test"))
        })
        .await;
        // opening the new message marks it read, and the count over the list follows; then it is unread again
        let count = || {
            descendants::<gtk::Label>(self.app.main().window.upcast_ref())
                .into_iter()
                .any(|label| label.is_mapped() && label.label() == "2 messages")
        };
        self.check(
            self.select_message("Notes from the test"),
            "the new message can be selected",
        );
        self.wait("opening a message updates the count over the list", count)
            .await;
        if let Some(view) = self.messages_view() {
            view.toggle_read();
        }
        self.wait("the list says how many messages and how many unread", || {
            self.shows("2 messages, 1 unread")
        })
        .await;
        // the welcome message open for the pictures of the sections
        self.select_message("Welcome");
        self.wait_message().await;
    }

    /// A section used with the keyboard and a screen reader: every control named, Tab reaches into the section from
    /// the sidebar, F6 goes there and back
    async fn accessibility(&self, info: &crate::generated::SectionInfo) {
        let main = self.app.main().clone();
        let missing = unnamed(main.window.upcast_ref());
        self.check(
            missing.is_empty(),
            &format!("{}: every control has a name {missing:?}", info.title),
        );
        self.next_pane(info).await;
    }

    /// F6: from the sidebar to the section's first control and back
    async fn next_pane(&self, info: &crate::generated::SectionInfo) {
        let main = self.app.main().clone();
        if let Some(row) = main.list.selected_row() {
            row.grab_focus();
        }
        let focus = || gtk::prelude::GtkWindowExt::focus(&main.window);
        self.wait(&format!("{}: the sidebar has the focus", info.title), || {
            focus().is_some_and(|widget| widget.is_ancestor(&main.list))
        })
        .await;
        main.next_pane();
        self.wait(&format!("{}: F6 moves the focus into the section", info.title), || {
            focus().is_some_and(|widget| widget.is_ancestor(&main.split) && !widget.is_ancestor(&main.list))
        })
        .await;
        main.next_pane();
        self.wait(&format!("{}: F6 moves it back to the sidebar", info.title), || {
            focus().is_some_and(|widget| widget.is_ancestor(&main.list))
        })
        .await;
    }

    /// Opens a message of the folder open by its subject, in Structure, and waits for its parts
    async fn open_structure(&self, subject: &str) {
        self.wait(&format!("the list has \u{201c}{subject}\u{201d}"), || {
            self.messages_view().is_some_and(|view| view.has_message(subject))
        })
        .await;
        if let Some(view) = self.messages_view() {
            view.selection.unselect_all();
        }
        self.check(self.select_message(subject), &format!("{subject} can be selected"));
        self.wait_message().await;
        if let Some(view) = self.messages_view() {
            view.structure();
        }
        self.wait(&format!("Structure shows the parts of {subject}"), || {
            self.messages_view().is_some_and(|view| {
                view.mode.active_name().as_deref() == Some("structure")
                    && view.structure.parts.borrow().iter().any(|part| !part.kind.is_empty())
                    && view
                        .structure
                        .outline
                        .row_at_index(0)
                        .is_some_and(|row| row.is_mapped())
            })
        })
        .await;
    }

    /// The Structure editor: the sample messages imported, Outline and Wire, hints, folding, the inspector Raw and
    /// Decoded, the filter, a problem, the links with the Message view, a narrow pane, light and dark
    async fn structure_editor(&self) {
        let main = self.app.main().clone();
        let Some(view) = self.messages_view() else {
            self.check(false, "Messages shows");
            return;
        };
        view.open_folder("Test results");
        self.wait("the sample folder opens", || {
            self.app.messages.borrow().path.as_deref() == Some("Test results")
        })
        .await;
        view.import_samples("Test results");
        self.open_structure("Invoice with a logo").await;
        let editor = view.structure.clone();
        self.check(
            self.shows("multipart/related") && self.shows("image/png") && self.shows("application/pdf"),
            "Outline lists the parts with their types",
        );
        self.shot("linux-light-structure-outline").await;

        // folding: the alternative part folds away its parts
        let visible = || {
            let mut count = 0;
            let mut at = 0;
            while let Some(row) = editor.outline.row_at_index(at) {
                count += usize::from(row.is_visible() && row.widget_name().starts_with("part-"));
                at += 1;
            }
            count
        };
        let all = visible();
        editor.outline.grab_focus();
        editor.select(Some(1), false);
        editor.fold_selected_for_test(true);
        self.check(visible() < all, "a multipart folds its parts away");
        editor.fold_selected_for_test(false);
        self.check(visible() == all, "and shows them again");

        // the inspector: the inline image decoded as a picture, then Raw; a text part decoded as text
        editor.select_file("logo.png");
        editor.open_inspector();
        self.wait("the inspector shows the inline image", || {
            editor.inspector.content.visible_child_name().as_deref() == Some("image")
        })
        .await;
        self.check(self.shows("BODY[1.2.2]"), "the inspector lists the part's FETCH names");
        self.wait("the inspector leaves the selected row in view", || {
            editor.selected_row_shows()
        })
        .await;
        self.check(
            !editor.inspector_problems_shown(),
            "a part without problems has no Problems section",
        );
        self.check(self.shows("UID FETCH"), "the inspector has the ready command");
        self.check(
            editor.inspector.caption.label().contains("[1.2.2]") && editor.inspector.caption.label().contains(" px"),
            "the caption names the part's FETCH, size, type and picture size",
        );
        self.shot("linux-light-structure-inspector").await;
        editor.inspector.decoded.set_active_name(Some("raw"));
        self.wait("Raw shows the part as BODY gives it", || {
            editor.inspector.content.visible_child_name().as_deref() == Some("text")
        })
        .await;
        editor.inspector.decoded.set_active_name(Some("decoded"));
        let text_part = editor.parts.borrow().iter().position(|part| part.kind == "text/plain");
        let text_section = text_part
            .and_then(|index| editor.parts.borrow().get(index).map(|part| part.section.clone()))
            .unwrap_or_default();
        editor.select(text_part, false);
        self.check(
            editor.inspector.picture.paintable().is_none(),
            "a new selection clears the content of the part before",
        );
        self.wait("a text part shows as text", || {
            editor.inspector.content.visible_child_name().as_deref() == Some("text") && {
                let buffer = editor.inspector.text.buffer();
                !buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).is_empty()
            }
        })
        .await;
        self.check(
            editor
                .inspector
                .caption
                .label()
                .starts_with(&format!("BINARY[{text_section}]")),
            "the decoded content belongs to the part selected",
        );

        // the attachment links: the PDF's part marks its chip in Message, its chip selects its part
        editor.select_file("invoice.pdf");
        self.check(
            descendants::<gtk::MenuButton>(main.window.upcast_ref())
                .iter()
                .any(|chip| chip.has_css_class("linked-part") && chip.widget_name() == "attachment-invoice.pdf"),
            "the part selected marks its attachment in Message",
        );
        editor.select(Some(0), false);
        view.show_in_structure("logo.png");
        self.check(
            editor
                .selected
                .get()
                .and_then(|index| editor.parts.borrow().get(index).map(|part| part.number.clone()))
                == Some("1.2.2".to_string()),
            "an attachment of Message selects its part in Structure",
        );

        // the filter
        editor.filter.set_text("png");
        self.wait("the filter keeps the parts it finds", || visible() < all)
            .await;
        editor.filter.set_text("");

        // Wire, with hints and without
        editor.hints.set_active(true);
        editor.mode.set_active_name(Some("wire"));
        let wire = || {
            let buffer = editor.wire.buffer();
            crate::structure::without_joiners(&buffer.text(&buffer.start_iter(), &buffer.end_iter(), false))
        };
        self.wait("Wire shows the BODYSTRUCTURE with hints", || wire().contains("size: "))
            .await;
        self.check(wire().contains("\"IMAGE\" \"PNG\""), "Wire has the parts' types");
        self.check(
            editor.menu_shown(),
            "Wire keeps the menu with Expand all and Collapse all",
        );
        // a chevron of the gutter folds a part to one line, and opens it again
        let alternative = editor
            .parts
            .borrow()
            .iter()
            .position(|part| part.kind == "multipart/alternative");
        if let Some(alternative) = alternative {
            editor.click_wire_chevron_for_test(alternative);
            self.check(
                wire().contains("\"ALTERNATIVE\"") && !wire().contains("\"TEXT\" \"PLAIN\""),
                "a Wire chevron folds its part",
            );
            // the new layout first, as a pointer would see it
            pause(300).await;
            editor.click_wire_chevron_for_test(alternative);
            self.check(wire().contains("\"TEXT\" \"PLAIN\""), "and opens it again");
        }
        // 1.2 folded: its opening and closing lines, nothing between
        let related = editor.parts.borrow().iter().position(|part| part.number == "1.2");
        if let Some(related) = related {
            // 1.2.2 selected, inside 1.2 (folding 1 above moved the selection to 1)
            editor.select_file("logo.png");
            pause(300).await;
            editor.click_wire_chevron_for_test(related);
            self.check(
                wire().contains("\"RELATED\"") && !wire().contains("\"IMAGE\" \"PNG\""),
                "a folded multipart shows its opening and closing lines",
            );
            self.check(
                editor.selected.get() == Some(related),
                "a fold that hides the selected part selects the folded part",
            );
            if let Some(adjustment) = editor.wire.vadjustment() {
                adjustment.set_value(0.0);
            }
            self.shot("linux-light-structure-wire-folded").await;
            pause(300).await;
            editor.click_wire_chevron_for_test(related);
            self.check(wire().contains("\"IMAGE\" \"PNG\""), "and all its lines again");
            self.check(
                editor.selected.get() == Some(related),
                "unfolding leaves the selection on it",
            );
            self.wait("the inspector follows the selection to 1.2", || {
                editor.inspector.caption.label().contains("[1.2]")
            })
            .await;
            // back to the picture's part
            editor.select_file("logo.png");
        }
        self.wait("Wire shows the selected part whole above the inspector", || {
            editor.inspector_open() && editor.selected_span_shows()
        })
        .await;
        self.shot("linux-light-structure-wire").await;
        editor.hints.set_active(false);
        self.check(!wire().contains("size: "), "Hints off leaves the hints out");
        editor.hints.set_active(true);

        // the dark look
        self.app.set_preferences(json!({ "appearance": "dark" }));
        self.wait("the window is dark", || adw::StyleManager::default().is_dark())
            .await;
        self.shot("linux-dark-structure-wire").await;
        editor.mode.set_active_name(Some("outline"));
        self.shot("linux-dark-structure-outline").await;
        self.app.set_preferences(json!({ "appearance": "light" }));
        self.wait("the window is light", || !adw::StyleManager::default().is_dark())
            .await;
        editor.close_inspector_for_test();

        // a problem: a cid: reference nothing matches
        self.open_structure("A cid reference nothing matches").await;
        // a short bar: the glyph and the total, the words in the tooltip
        self.check(
            editor
                .problems
                .tooltip_text()
                .is_some_and(|words| words.contains("2 warnings, 1 info"))
                && self.shows("3"),
            "the bar counts the problems",
        );
        self.check(
            editor.parts.borrow().iter().any(|part| !part.problems.is_empty()),
            "the parts carry their problems",
        );
        editor.problems.emit_clicked();
        self.wait("the count opens the Problems list", || {
            editor.problems_open() && editor.problem_rows.row_at_index(0).is_some_and(|row| row.is_mapped())
        })
        .await;
        self.shot("linux-light-structure-problems").await;
        if let Some(row) = editor.problem_rows.row_at_index(0) {
            let index = row
                .widget_name()
                .strip_prefix("problem-")
                .and_then(|index| index.parse::<usize>().ok());
            row.activate();
            self.check(
                index.is_some() && editor.selected.get() == index,
                "a problem selects its part",
            );
        }
        // the inspector on the top part (TEXT in every message): another message shows its own content
        let content = || {
            let buffer = editor.inspector.text.buffer();
            buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string()
        };
        editor.select(Some(0), false);
        editor.open_inspector();
        self.wait("the inspector shows the top part", || content().contains("cid:"))
            .await;

        // the forward chain, every envelope open
        self.open_structure("Fwd: Fwd: Fwd: The original").await;
        self.wait("another message shows its own top part in the inspector", || {
            content().contains("forwarded.eml") && !content().contains("cid:")
        })
        .await;
        editor.close_inspector_for_test();
        self.check(
            !self.shows("Message-ID") && self.shows("Fwd: Fwd: The original\u{201d}, from"),
            "an envelope starts folded, its message's row gives the subject and sender",
        );
        editor.expand_all_for_test();
        self.wait("the envelopes show their fields", || self.shows("Message-ID"))
            .await;
        self.shot("linux-light-structure-forward").await;

        // a signed message in a narrow pane: details on a line of their own
        self.open_structure("An S/MIME signed message").await;
        main.window.set_default_size(720, 600);
        self.wait("a narrow window narrows the editor", || editor.root.width() < 440)
            .await;
        self.shot("linux-light-narrow-structure").await;
        main.window.set_default_size(1040, 700);
        self.wait("the window is wide again", || main.window.width() >= 1000)
            .await;

        // back to the INBOX and its message
        editor.mode.set_active_name(Some("outline"));
        view.mode.set_active_name(Some("message"));
        view.open_folder("INBOX");
        self.wait("back in the INBOX", || {
            self.app.messages.borrow().path.as_deref() == Some("INBOX")
        })
        .await;
        self.wait("the INBOX lists its messages", || {
            self.messages_view()
                .is_some_and(|view| view.has_message("Notes from the test"))
        })
        .await;
        self.select_message("Welcome");
        self.wait_message().await;
    }

    async fn run(self: Rc<Self>) {
        // the interface font of a GNOME desktop on Debian 13, which Xvfb has no settings daemon to give
        if let Some(settings) = gtk::Settings::default() {
            settings.set_gtk_font_name(Some("Cantarell 11"));
        }
        let main = self.app.main().clone();
        // the pictures' size, whatever the screen lets the window open at
        main.window.set_default_size(1040, 700);
        main.window.present();
        self.check(!self.app.state.borrow().version.is_empty(), "the sidecar answers hello");
        self.check(
            SECTIONS.len() == 11 && main.section_count() == 11,
            "the sidebar lists 11 sections",
        );
        self.wait("the server runs with the saved settings", || {
            self.server() == ServerState::Running
        })
        .await;
        self.check(
            main.status.label.label() == words::STATE_RUNNING,
            "the sidebar says Running",
        );
        let address = format!("IMAP 127.0.0.1:{}", self.imap_port);
        self.check(
            main.status.detail.label() == address,
            &format!("the sidebar says {address}"),
        );

        // the steps of the sections, in the light look
        self.app.set_preferences(json!({ "appearance": "light" }));
        self.wait("the appearance is light", || !adw::StyleManager::default().is_dark())
            .await;
        self.overview().await;
        self.extensions().await;
        self.accounts().await;
        self.item_sheets().await;
        self.connections().await;
        self.client().await;
        self.messages().await;
        self.structure_editor().await;

        // a client logged in through the pictures, so Connections shows its count
        let mut client = TcpStream::connect(("127.0.0.1", self.port())).ok();
        if let Some(client) = client.as_mut() {
            let _ = client.write_all(b"a LOGIN testuser testpass\r\n");
        }
        self.check(client.is_some(), "a client connects to the IMAP port");
        self.wait("Connections counts the open session", || {
            main.count_shown(Section::Connections).as_deref() == Some("1")
        })
        .await;

        for appearance in [Appearance::Light, Appearance::Dark] {
            let name = appearance.as_str();
            self.app.set_preferences(json!({ "appearance": name }));
            self.wait(&format!("the appearance is {name}"), || {
                self.app.state.borrow().preferences.appearance == appearance
            })
            .await;
            self.wait(&format!("the window is {name}"), || {
                adw::StyleManager::default().is_dark() == (appearance == Appearance::Dark)
            })
            .await;
            for info in SECTIONS {
                main.select(info.id);
                self.check(
                    main.selected() == info.id && main.title.title() == info.title,
                    &format!("{} is shown", info.title),
                );
                if info.id == Section::Messages {
                    self.wait_message().await;
                }
                if appearance == Appearance::Light {
                    self.accessibility(info).await;
                }
                self.shot(&format!("linux-{name}-{}", info.name)).await;
                if info.id == Section::Messages {
                    self.shot(&format!("linux-{name}-messages-reading")).await;
                }
            }
            self.messages_layout(name).await;
            main.select(Section::Overview);
            self.shot_menu(&format!("linux-{name}-menu")).await;
        }

        // a narrow window shows the sidebar alone, then the section with a back button
        main.window.set_default_size(400, 700);
        self.wait("a narrow window collapses the split view", || main.split.is_collapsed())
            .await;
        main.split.set_show_sidebar(true);
        self.shot("linux-dark-narrow").await;
        main.select(Section::Connections);
        self.wait("a section takes the narrow window", || !main.split.shows_sidebar())
            .await;
        self.wait("a narrow log drops the milliseconds", || {
            descendants::<gtk::TextView>(main.window.upcast_ref())
                .into_iter()
                .find(|view| view.is_mapped())
                .is_some_and(|view| {
                    let buffer = view.buffer();
                    let text = buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string();
                    text.lines().next().is_some_and(|line| line.get(8..9) == Some(" "))
                })
        })
        .await;
        self.shot("linux-dark-narrow-section").await;
        // Messages one pane at a time: the list, then the message with the way back
        main.select(Section::Messages);
        self.wait("a narrow Messages shows one pane", || {
            self.messages_view()
                .is_some_and(|view| view.tier() == crate::messages::Tier::Narrow)
        })
        .await;
        if let Some(view) = self.messages_view() {
            view.selection.unselect_all();
        }
        self.select_message("Welcome");
        self.wait_message().await;
        self.wait("opening a message shows it in place of the list", || {
            self.messages_view().is_some_and(|view| view.narrow_reader.get())
        })
        .await;
        self.check(
            self.messages_view().is_some_and(|view| view.narrow_bar_keeps_words()),
            "a narrow reading pane keeps the switcher's words, Flag goes into More",
        );
        self.shot("linux-dark-narrow-messages-reader").await;
        if let Some(view) = self.messages_view() {
            view.go_back();
        }
        self.wait("Back shows the list again", || {
            self.messages_view().is_some_and(|view| !view.narrow_reader.get())
        })
        .await;
        main.window.set_default_size(1040, 700);
        self.wait("the wide window shows both again", || !main.split.is_collapsed())
            .await;
        main.select(Section::Overview);

        drop(client);
        self.wait("Connections counts no session once it closes", || {
            main.count_shown(Section::Connections).is_none()
        })
        .await;

        self.app.set_preferences(json!({ "appearance": "light" }));
        self.wait("the appearance is light again", || {
            !adw::StyleManager::default().is_dark()
        })
        .await;
        self.app.run(Command::StopServer);
        self.wait("Stop stops the server", || self.server() == ServerState::Stopped)
            .await;
        self.check(
            main.status.label.label() == words::STATE_STOPPED,
            "the sidebar says Stopped",
        );
        self.check(
            main.status.button.label().as_deref() == Some(words::START),
            "the sidebar offers Start",
        );
        self.check(
            main.status.detail.label() == "Not listening",
            "the sidebar says Not listening under Stopped",
        );
        self.shot("linux-light-stopped").await;
        self.app.run(Command::StartServer);
        self.wait("Start starts it again", || self.server() == ServerState::Running)
            .await;

        let before = self.app.state.borrow().preferences.messages_as_sent;
        self.app.run(Command::MessagesAsSent);
        self.wait("Show messages as sent is saved", || {
            self.app.state.borrow().preferences.messages_as_sent != before
        })
        .await;
        let toggled = self
            .app
            .application
            .action_state("messages-as-sent")
            .and_then(|state| state.get::<bool>());
        self.check(toggled == Some(!before), "the menu ticks Show messages as sent");
        self.shot_menu("linux-light-menu-as-sent").await;

        let shortcuts = self.app.show_shortcuts();
        self.wait("Keyboard shortcuts opens", || {
            shortcuts.is_visible() && shortcuts.width() > 0
        })
        .await;
        self.shot_window(shortcuts.upcast_ref(), "linux-light-shortcuts").await;
        shortcuts.close();
        self.app.set_preferences(json!({ "appearance": "system" }));

        let failures = self.failures.get();
        println!(
            "{}",
            if failures == 0 {
                "PASS".to_string()
            } else {
                format!("{failures} checks failed")
            }
        );
        let _ = std::fs::write(
            self.out.join("result.txt"),
            if failures == 0 { "PASS\n" } else { "FAIL\n" },
        );
        FAILURES.set(Some(failures));
        self.app.shut_down();
    }

    /// A picture of the window with the primary menu open
    async fn shot_menu(&self, name: &str) {
        let main = self.app.main();
        let Some(button) = descendants::<gtk::MenuButton>(main.window.upcast_ref())
            .into_iter()
            .next()
        else {
            self.check(false, "the primary menu button");
            return;
        };
        button.popup();
        self.wait("the primary menu opens", || {
            button.popover().is_some_and(|popover| popover.is_visible())
        })
        .await;
        self.shot(name).await;
        button.popdown();
    }
}

/// A form of the UI test: its section, the name of its Add button, its picture, and the fields to fill in
type Sheet = (
    Section,
    &'static str,
    &'static str,
    &'static [(&'static str, &'static str)],
);

/// Logs in over IMAP and says whether the server took the login
fn imap_login(port: u16, user: &str, password: &str) -> bool {
    use std::io::Read;
    let Ok(mut stream) = TcpStream::connect(("127.0.0.1", port)) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.write_all(format!("a LOGIN {user} {password}\r\nb LOGOUT\r\n").as_bytes());
    let mut answer = String::new();
    let mut buffer = [0u8; 4096];
    while let Ok(read) = stream.read(&mut buffer) {
        if read == 0 {
            break;
        }
        answer.push_str(&String::from_utf8_lossy(&buffer[..read]));
        if answer.contains("b OK") || answer.contains("a NO") || answer.contains("a BAD") {
            break;
        }
    }
    answer.contains("a OK")
}

/// Every widget of type `T` in `root`, itself included
fn descendants<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Vec<T> {
    let mut found = Vec::new();
    if let Some(widget) = root.downcast_ref::<T>() {
        found.push(widget.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        found.extend(descendants::<T>(&widget));
        child = widget.next_sibling();
    }
    found
}

/// The window drawn into a texture: GTK's drawing of it in its next paint, then the popovers open on it (they are
/// surfaces of their own) and the dialogs over it
async fn capture(window: &gtk::Window) -> Option<gdk::Texture> {
    let (width, height) = (window.width(), window.height());
    if width <= 0 || height <= 0 {
        return None;
    }
    let snapshot = gtk::Snapshot::new();
    paint_window(window, &snapshot, width, height).await;
    // WebKit draws its views itself: their pictures go over GTK's drawing of the window, but a dialog covers the
    // views of the window under it
    let dialog = descendants::<adw::Dialog>(window.upcast_ref())
        .into_iter()
        .find(|dialog| dialog.is_mapped());
    let top: gtk::Widget = dialog.map_or_else(|| window.clone().upcast(), |dialog| dialog.upcast());
    for view in descendants::<webkit::WebView>(&top) {
        draw_web_view(&snapshot, &view, window).await;
    }
    for popover in descendants::<gtk::Popover>(window.upcast_ref()) {
        if !popover.is_visible() {
            continue;
        }
        let Some(origin) = popover_origin(&popover, window) else {
            continue;
        };
        snapshot.save();
        snapshot.translate(&origin);
        gtk::WidgetPaintable::new(Some(&popover)).snapshot(&snapshot, popover.width() as f64, popover.height() as f64);
        snapshot.restore();
    }
    let node = snapshot.to_node()?;
    let renderer = window.renderer()?;
    Some(renderer.render_texture(node, Some(&graphene::Rect::new(0.0, 0.0, width as f32, height as f32))))
}

/// A web view as WebKit draws it, where it is in the window, clipped by the scrolled windows around it
async fn draw_web_view(snapshot: &gtk::Snapshot, view: &webkit::WebView, window: &gtk::Window) {
    if !view.is_drawable() {
        return;
    }
    let Some(bounds) = view.compute_bounds(window) else {
        return;
    };
    let Ok(texture) = view
        .snapshot_future(webkit::SnapshotRegion::Visible, webkit::SnapshotOptions::NONE)
        .await
    else {
        return;
    };
    let mut seen = bounds;
    let mut ancestor = view.parent();
    while let Some(widget) = ancestor {
        if (widget.is::<gtk::ScrolledWindow>() || widget.overflow() == gtk::Overflow::Hidden)
            && let Some(clip) = widget.compute_bounds(window)
        {
            match seen.intersection(&clip) {
                Some(inside) => seen = inside,
                None => return,
            }
        }
        ancestor = widget.parent();
    }
    // inside the window's one-pixel border, which GTK draws over the window's content after the web views
    let inside_border = graphene::Rect::new(1.0, 1.0, window.width() as f32 - 2.0, window.height() as f32 - 2.0);
    match seen.intersection(&inside_border) {
        Some(inside) => seen = inside,
        None => return,
    }
    snapshot.push_clip(&seen);
    snapshot.append_texture(&texture, &bounds);
    snapshot.pop();
}

/// Where a popover is in its window: under the middle of the widget it points to, kept inside the window
fn popover_origin(popover: &gtk::Popover, window: &gtk::Window) -> Option<graphene::Point> {
    let bounds = popover.parent()?.compute_bounds(window)?;
    let (width, height) = (popover.width() as f32, popover.height() as f32);
    // where GTK puts it under its parent: by its start, its end or centered, then inside the window
    let x = match popover.halign() {
        gtk::Align::Start => bounds.x(),
        gtk::Align::End => bounds.x() + bounds.width() - width,
        _ => bounds.x() + bounds.width() / 2.0 - width / 2.0,
    };
    let left = x.clamp(0.0, (window.width() as f32 - width).max(0.0));
    let top = (bounds.y() + bounds.height()).min((window.height() as f32 - height).max(0.0));
    Some(graphene::Point::new(left, top))
}

/// The window as it was painted, taken in its next paint
async fn paint_window(window: &gtk::Window, snapshot: &gtk::Snapshot, width: i32, height: i32) {
    let paint = || gtk::WidgetPaintable::new(Some(window)).current_image();
    let Some(clock) = window.frame_clock() else {
        paint().snapshot(snapshot, width as f64, height as f64);
        return;
    };
    let taken: Rc<RefCell<Option<gdk::Paintable>>> = Rc::default();
    let into = taken.clone();
    let painted = window.clone();
    let handler = clock.connect_after_paint(move |_| {
        if into.borrow().is_none() {
            into.replace(Some(gtk::WidgetPaintable::new(Some(&painted)).current_image()));
        }
    });
    window.queue_draw();
    let end = Instant::now() + Duration::from_secs(2);
    while taken.borrow().is_none() && Instant::now() < end {
        pause(20).await;
    }
    clock.disconnect(handler);
    let image = taken.take().unwrap_or_else(paint);
    image.snapshot(snapshot, width as f64, height as f64);
}

/// Delivers a message with a picture from the internet to the app's SMTP server, as a client without a login does
fn deliver(port: u16) -> std::io::Result<()> {
    use std::io::{BufRead, BufReader};
    let stream = TcpStream::connect(("127.0.0.1", port))?;
    stream.set_read_timeout(Some(Duration::from_secs(10)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut writer = stream;
    // a reply: its lines up to the one with a space after the code
    let mut reply = || -> std::io::Result<String> {
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line)? == 0 {
                return Err(std::io::ErrorKind::UnexpectedEof.into());
            }
            if line.len() < 4 || line.as_bytes()[3] == b' ' {
                return Ok(line);
            }
        }
    };
    let expect = |code: &str, reply: String| {
        if reply.starts_with(code) {
            Ok(())
        } else {
            Err(std::io::Error::other(reply))
        }
    };
    expect("220", reply()?)?;
    let message = "From: Sender <sender@example.com>\r\nTo: testuser@example.com\r\nSubject: Remote pictures\r\n\
        MIME-Version: 1.0\r\nContent-Type: text/html; charset=utf-8\r\n\r\n\
        <p>A picture from the internet:</p><p><img src=\"https://example.com/x.png\" alt=\"x\" width=\"64\" \
        height=\"64\"></p>\r\n.\r\n";
    for (command, code) in [
        ("EHLO e2e.local\r\n", "250"),
        ("MAIL FROM:<sender@example.com>\r\n", "250"),
        ("RCPT TO:<testuser@example.com>\r\n", "250"),
        ("DATA\r\n", "354"),
    ] {
        writer.write_all(command.as_bytes())?;
        expect(code, reply()?)?;
    }
    writer.write_all(message.as_bytes())?;
    expect("250", reply()?)?;
    writer.write_all(b"QUIT\r\n")?;
    Ok(())
}

/// The controls in `root` a screen reader would find without a name: buttons, switches, check buttons, entries,
/// spin buttons and drop-downs that were given none (crate::a11y::name) and show no words of their own. The parts
/// GTK and libadwaita build inside their own widgets (a spin row's buttons, an entry's text, the window's buttons,
/// a navigation view's back button) are theirs to name and are not walked into
fn unnamed(root: &gtk::Widget) -> Vec<String> {
    let mut found = Vec::new();
    walk_unnamed(root, &crate::a11y::named(), &mut found);
    found
}

fn has_words(widget: &gtk::Widget) -> bool {
    if let Some(label) = widget.downcast_ref::<gtk::Label>() {
        return !label.label().trim().is_empty();
    }
    // the words of a menu button's popover are not the button's
    if widget.is::<gtk::Popover>() {
        return false;
    }
    let mut child = widget.first_child();
    while let Some(at) = child {
        if has_words(&at) {
            return true;
        }
        child = at.next_sibling();
    }
    false
}

fn walk_unnamed(widget: &gtk::Widget, named: &HashSet<gtk::Widget>, found: &mut Vec<String>) {
    if !widget.is_visible() {
        return;
    }
    let control = widget.is::<gtk::Button>()
        || widget.is::<gtk::MenuButton>()
        || widget.is::<gtk::CheckButton>()
        || widget.is::<gtk::Switch>()
        || widget.is::<gtk::Entry>()
        || widget.is::<gtk::SearchEntry>()
        || widget.is::<gtk::PasswordEntry>()
        || widget.is::<gtk::SpinButton>()
        || widget.is::<gtk::DropDown>();
    // the back button of a navigation view, libadwaita's own
    let toolkit = widget.has_css_class("back");
    if control && !toolkit && !named.contains(widget) && !has_words(widget) {
        found.push(format!(
            "{} {:?} {:?}",
            widget.type_().name(),
            widget.widget_name(),
            widget.tooltip_text().unwrap_or_default()
        ));
    }
    let composite = control
        || widget.is::<adw::SpinRow>()
        || widget.is::<adw::EntryRow>()
        || widget.is::<adw::ComboRow>()
        || widget.is::<adw::SwitchRow>()
        || widget.is::<gtk::WindowControls>()
        || widget.is::<gtk::Popover>()
        || widget.is::<webkit::WebView>();
    if composite {
        return;
    }
    let mut child = widget.first_child();
    while let Some(at) = child {
        walk_unnamed(&at, named, found);
        child = at.next_sibling();
    }
}
