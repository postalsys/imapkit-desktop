//! The UI end-to-end test, built in with the `e2e` feature (never in a release): `imapkit-desktop --e2e <dir>` runs
//! the app in this process on a throwaway data folder (free ports in its config.json), drives the real window from
//! the window thread and saves a picture of it for each step into <dir>, light and dark, under the names the other
//! platforms' tests use (`linux-<light|dark>-<section id>.png`). It prints every check, then PASS or the number of
//! failed checks, and the exit code is 1 when one failed.

use std::cell::{Cell, RefCell};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk::{gdk, glib, graphene};
use serde_json::json;

use crate::app::App;
use crate::generated::{Command, SECTIONS, Section, words};
use crate::keys::section_id;
use crate::state::{Appearance, ServerState};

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

    fn server(&self) -> ServerState {
        self.app.state.borrow().server.clone()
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

    async fn run(self: Rc<Self>) {
        // the interface font of a GNOME desktop on Debian 13, which Xvfb has no settings daemon to give
        if let Some(settings) = gtk::Settings::default() {
            settings.set_gtk_font_name(Some("Cantarell 11"));
        }
        let main = self.app.main().clone();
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

        // a client connects: Connections counts it
        let client = TcpStream::connect(("127.0.0.1", self.imap_port)).ok();
        self.check(client.is_some(), "a client connects to the IMAP port");
        self.wait("Connections counts the open session", || {
            self.app.state.borrow().open_sessions == 1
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
                    main.selected() == info.id && main.content.title() == info.title,
                    &format!("{} is shown", info.title),
                );
                self.shot(&format!("linux-{name}-{}", section_id(info.id))).await;
            }
            main.select(Section::Overview);
            self.shot_menu(&format!("linux-{name}-menu")).await;
        }

        // a narrow window shows the sidebar alone, then the section with a back button
        main.window.set_default_size(400, 700);
        self.wait("a narrow window collapses the split view", || main.split.is_collapsed())
            .await;
        main.split.set_show_content(false);
        self.shot("linux-dark-narrow").await;
        main.select(Section::Connections);
        self.wait("a section takes the narrow window", || main.split.shows_content())
            .await;
        self.shot("linux-dark-narrow-section").await;
        main.window.set_default_size(1040, 700);
        self.wait("the wide window shows both again", || !main.split.is_collapsed())
            .await;
        main.select(Section::Overview);

        drop(client);
        self.wait("Connections counts no session once it closes", || {
            self.app.state.borrow().open_sessions == 0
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
            main.status.detail.label() == words::STATE_NOT_LISTENING,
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

/// Where a popover is in its window: under the middle of the widget it points to, kept inside the window
fn popover_origin(popover: &gtk::Popover, window: &gtk::Window) -> Option<graphene::Point> {
    let bounds = popover.parent()?.compute_bounds(window)?;
    let (width, height) = (popover.width() as f32, popover.height() as f32);
    let x = bounds.x() + bounds.width() / 2.0;
    let left = (x - width / 2.0).clamp(0.0, (window.width() as f32 - width).max(0.0));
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
