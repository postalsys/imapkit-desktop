//! The web views of the message previews and sources, locked down: no JavaScript, no developer tools, no new
//! windows, nothing loaded from anywhere but the document itself and data: (the sidecar's content rules of hello,
//! compiled once; a message's pictures from the internet only after Show pictures), no navigation away from the document (links open
//! in the browser), and a context menu with copying only. The sidecar's documents carry a CSP of their own as well.

use std::cell::RefCell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, gio, glib};
use serde_json::Value;
use webkit::prelude::*;

/// The compiled content rules: every load blocked, and the same with http(s) images let in
#[derive(Default)]
struct Filters {
    blocked: Option<webkit::UserContentFilter>,
    pictures: Option<webkit::UserContentFilter>,
    /// views waiting for the rules, shown once they are compiled
    waiting: Vec<Box<dyn FnOnce()>>,
}

thread_local! {
    /// One network session for every view, kept in memory only
    static SESSION: webkit::NetworkSession = webkit::NetworkSession::new_ephemeral();
    /// the rules, compiled once hello gave them; views shown before that wait
    static FILTERS: Rc<RefCell<Filters>> = Rc::default();
}

/// Compiles the preview rules of hello (`{ blocked, remoteImages }`) into WebKit's store in the cache folder
pub fn compile(preview_rules: &Value) {
    let filters = FILTERS.with(Clone::clone);
    let dir = glib::user_cache_dir().join("imapkit-desktop").join("content-rules");
    let _ = std::fs::create_dir_all(&dir);
    let store = webkit::UserContentFilterStore::new(&dir.to_string_lossy());
    for pictures in [false, true] {
        let key = if pictures { "remoteImages" } else { "blocked" };
        let Some(list) = preview_rules.get(key) else {
            // without the rules nothing is shown: a document's loads would not be blocked
            eprintln!("hello gave no {key} content rules");
            continue;
        };
        let rules = glib::Bytes::from_owned(list.to_string().into_bytes());
        let name = if pictures { "pictures" } else { "blocked" };
        let filters = Rc::downgrade(&filters);
        store.save(name, &rules, gio::Cancellable::NONE, move |compiled| {
            let Some(filters) = filters.upgrade() else { return };
            match compiled {
                Ok(filter) => {
                    let ready = {
                        let mut own = filters.borrow_mut();
                        if pictures {
                            own.pictures = Some(filter);
                        } else {
                            own.blocked = Some(filter);
                        }
                        own.blocked.is_some() && own.pictures.is_some()
                    };
                    if ready {
                        let waiting = std::mem::take(&mut filters.borrow_mut().waiting);
                        for show in waiting {
                            show();
                        }
                    }
                }
                // without the rules nothing is shown: a document's loads would not be blocked
                Err(error) => eprintln!("the content rules could not be compiled: {error}"),
            }
        });
    }
}

/// The settings of every view: nothing runs, nothing is kept
fn settings() -> webkit::Settings {
    let settings = webkit::Settings::new();
    settings.set_enable_javascript(false);
    settings.set_enable_javascript_markup(false);
    settings.set_javascript_can_open_windows_automatically(false);
    settings.set_javascript_can_access_clipboard(false);
    settings.set_enable_developer_extras(false);
    settings.set_enable_html5_local_storage(false);
    settings.set_enable_html5_database(false);
    settings.set_enable_webgl(false);
    settings.set_enable_webaudio(false);
    settings.set_enable_webrtc(false);
    settings.set_enable_media_stream(false);
    settings.set_enable_mediasource(false);
    settings.set_enable_encrypted_media(false);
    settings.set_enable_page_cache(false);
    settings.set_enable_dns_prefetching(false);
    settings.set_enable_fullscreen(false);
    settings.set_enable_back_forward_navigation_gestures(false);
    settings.set_allow_file_access_from_file_urls(false);
    settings.set_allow_universal_access_from_file_urls(false);
    settings.set_allow_top_navigation_to_data_urls(false);
    settings.set_allow_modal_dialogs(false);
    settings
}

/// A document without fonts of its own shows in the desktop's interface font at its size (Adwaita Sans on GNOME),
/// as the rest of the window does, not in the web view's default sans-serif
fn follow_ui_font(view: &webkit::WebView) {
    let (Some(gtk_settings), Some(settings)) = (gtk::Settings::default(), WebViewExt::settings(view)) else {
        return;
    };
    let Some(name) = gtk_settings.gtk_font_name() else {
        return;
    };
    let font = gtk::pango::FontDescription::from_string(&name);
    if let Some(family) = font.family() {
        settings.set_default_font_family(&family);
        settings.set_sans_serif_font_family(&family);
    }
    if font.size() > 0 {
        // points to CSS pixels
        let points = f64::from(font.size()) / f64::from(gtk::pango::SCALE);
        settings.set_default_font_size((points * 96.0 / 72.0).round() as u32);
    }
}

/// What a web view paints before its document: the window's background, so nothing flashes white in dark
pub fn background() -> gdk::RGBA {
    let dark = adw::StyleManager::default().is_dark();
    gdk::RGBA::parse(if dark { "#222226" } else { "#ffffff" }).unwrap_or(gdk::RGBA::WHITE)
}

/// A web view that shows one document at a time
#[derive(Clone)]
pub struct DocumentView {
    pub view: webkit::WebView,
    manager: webkit::UserContentManager,
    /// set when the last document finished loading, and how many documents were shown (the UI test waits for them)
    pub loaded: Rc<std::cell::Cell<bool>>,
    pub shown: Rc<std::cell::Cell<u64>>,
}

impl DocumentView {
    pub fn new() -> DocumentView {
        let manager = webkit::UserContentManager::new();
        let view = webkit::WebView::builder()
            .network_session(&SESSION.with(Clone::clone))
            .settings(&settings())
            .user_content_manager(&manager)
            .vexpand(true)
            .hexpand(true)
            .build();
        view.set_background_color(&background());
        view.connect_decide_policy(decide);
        // no window opens from a document
        view.connect_create(|_, _| None);
        view.connect_context_menu(|_, menu, _| {
            keep_copying(menu);
            menu.n_items() == 0
        });
        let loaded: Rc<std::cell::Cell<bool>> = Rc::default();
        let finished = loaded.clone();
        view.connect_load_changed(move |_, event| {
            finished.set(event == webkit::LoadEvent::Finished);
        });
        DocumentView {
            view,
            manager,
            loaded,
            shown: Rc::default(),
        }
    }

    /// Shows a document of the sidecar; `pictures` lets in its images from the internet
    pub fn show(&self, html: &str, pictures: bool) {
        self.view.set_background_color(&background());
        follow_ui_font(&self.view);
        self.loaded.set(false);
        self.shown.set(self.shown.get() + 1);
        let view = self.view.clone();
        let manager = self.manager.clone();
        let html = html.to_string();
        let show = move || {
            FILTERS.with(|filters| {
                let filters = filters.borrow();
                let filter = if pictures { &filters.pictures } else { &filters.blocked };
                manager.remove_all_filters();
                if let Some(filter) = filter {
                    manager.add_filter(filter);
                }
            });
            view.load_html(&html, None);
        };
        FILTERS.with(|filters| {
            let ready = {
                let own = filters.borrow();
                own.blocked.is_some() && own.pictures.is_some()
            };
            if ready {
                show();
            } else {
                filters.borrow_mut().waiting.push(Box::new(show));
            }
        });
    }

    /// Insets every document 8 px more on the left and right: with the 8 px margin of a body, its text starts 16 px
    /// in, under the reading pane's header
    pub fn inset(&self) {
        let sheet = webkit::UserStyleSheet::new(
            "html { padding-left: 8px !important; padding-right: 8px !important; }",
            webkit::UserContentInjectedFrames::TopFrame,
            webkit::UserStyleLevel::User,
            &[],
            &[],
        );
        self.manager.add_style_sheet(&sheet);
    }

    /// An empty page in the window's background
    pub fn clear(&self) {
        self.view.set_background_color(&background());
        self.view.load_html("", None);
    }
}

/// Lets the document itself load (load_html's about:blank) and nothing else: a link opens in the browser
fn decide(view: &webkit::WebView, decision: &webkit::PolicyDecision, kind: webkit::PolicyDecisionType) -> bool {
    use webkit::PolicyDecisionType as Kind;
    match kind {
        Kind::NavigationAction | Kind::NewWindowAction => {
            let action = decision
                .downcast_ref::<webkit::NavigationPolicyDecision>()
                .and_then(|navigation| navigation.navigation_action());
            let uri = action
                .as_ref()
                .and_then(|action| action.request())
                .and_then(|request| request.uri())
                .map(|uri| uri.to_string())
                .unwrap_or_default();
            if kind == Kind::NavigationAction && uri == "about:blank" {
                decision.use_();
                return true;
            }
            decision.ignore();
            // only a link the user clicked opens in the browser: a meta refresh or a form of the message must not
            let clicked = action
                .as_ref()
                .is_some_and(|action| action.navigation_type() == webkit::NavigationType::LinkClicked);
            if opens_externally(clicked, &uri) {
                let window = view.root().and_downcast::<gtk::Window>();
                gtk::UriLauncher::new(&uri).launch(window.as_ref(), gio::Cancellable::NONE, |_| {});
            }
            true
        }
        _ => false,
    }
}

/// Whether a navigation the preview refused opens in the browser: a link the user clicked, to the web or to mail
fn opens_externally(clicked: bool, uri: &str) -> bool {
    let uri = uri.to_ascii_lowercase();
    clicked
        && ["http://", "https://", "mailto:"]
            .iter()
            .any(|scheme| uri.starts_with(scheme))
}

/// The items of a page's context menu that copy, and nothing else
fn keep_copying(menu: &webkit::ContextMenu) {
    use webkit::ContextMenuAction as Action;
    for item in menu.items() {
        let keep = matches!(
            item.stock_action(),
            Action::Copy | Action::CopyLinkToClipboard | Action::CopyImageToClipboard | Action::SelectAll
        );
        if !keep {
            menu.remove(&item);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_clicked_link_opens_in_the_browser() {
        assert!(opens_externally(true, "https://example.com/"));
        assert!(opens_externally(true, "MAILTO:someone@example.com"));
        // a meta refresh or any navigation the message starts by itself opens nothing
        assert!(!opens_externally(false, "https://attacker.example/t?id=1"));
        assert!(!opens_externally(true, "file:///etc/passwd"));
        assert!(!opens_externally(true, "javascript:alert(1)"));
    }
}
