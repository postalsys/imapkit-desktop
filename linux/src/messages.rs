//! Messages (docs/design.md, decision 13 of docs/cross-platform-plan.md): the account picker over the folders (with
//! their unread counts, then the Outbox under SMTP), the message list (newest first, searched by sender, subject and
//! recipients) over the reading pane. The pane switches between Message (the header, for the Outbox the SMTP
//! envelope, the bar for blocked pictures, the attachments and the message in a locked-down web view, web.rs),
//! Structure (structure.rs) and Source. New Mail, Import (also by dropping .eml files), Delete, Mark read or unread,
//! Flag, Move to and Save as .eml; folders made, renamed and deleted from the folder list. The folders collapse into
//! an overlay on a narrow window.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, gio, glib};
use serde_json::{Value, json};

use crate::app::App;
use crate::forms;
use crate::generated::words;
use crate::mail::{self, Folder, OUTBOX, Summary};
use crate::sections::{Field, edit_dialog};
use crate::sidecar::Reply;
use crate::structure::StructurePane;
use crate::web::DocumentView;
use crate::window::SectionView;

/// What Messages shows, kept by the app so the section comes back where it was
#[derive(Default)]
pub struct MessagesState {
    pub account: Option<String>,
    pub path: Option<String>,
    pub uid: Option<u64>,
    /// the messages whose pictures from the internet the user let in: account, path and UID
    pub pictures: HashSet<(String, String, u64)>,
}

fn flat_icon(icon: &str, words: &str) -> gtk::Button {
    let button = gtk::Button::builder()
        .icon_name(icon)
        .tooltip_text(words)
        .valign(gtk::Align::Center)
        .css_classes(["flat"])
        .build();
    button.update_property(&[gtk::accessible::Property::Label(words.trim_end_matches('\u{2026}'))]);
    button
}

/// The date of a message as the list shows it: the time for today, else the date in the locale's format
pub fn list_date(iso: &str) -> String {
    let Some(time) = glib::DateTime::from_iso8601(iso, None)
        .ok()
        .and_then(|time| time.to_local().ok())
    else {
        return String::new();
    };
    let today = glib::DateTime::now_local()
        .ok()
        .is_some_and(|now| now.ymd() == time.ymd());
    time.format(if today { "%H:%M" } else { "%x" })
        .map(|text| text.to_string())
        .unwrap_or_default()
}

/// The date of the reading pane: the day, the month's short name in the locale's language, the year and the time
fn full_date(iso: &str) -> String {
    glib::DateTime::from_iso8601(iso, None)
        .ok()
        .and_then(|time| time.to_local().ok())
        .and_then(|time| time.format("%-d %b %Y, %X").ok())
        .map(|text| text.to_string())
        .unwrap_or_default()
}

/// The columns of the list: their titles, whether they take the extra width, and what each shows of a message
type CellText = fn(&Summary) -> String;
const COLUMNS: &[(&str, bool, CellText)] = &[
    ("", false, |m| m.mark().0.to_string()),
    ("Sender", false, |m| {
        if m.from_name.is_empty() {
            m.from.clone()
        } else {
            m.from_name.clone()
        }
    }),
    ("Subject", true, |m| m.subject.clone()),
    ("Date", false, |m| list_date(&m.received)),
    ("Size", false, |m| forms::size(m.size)),
];

pub struct MessagesView {
    app: Weak<App>,
    me: Weak<MessagesView>,
    root: adw::BreakpointBin,
    split: adw::OverlaySplitView,
    accounts: gtk::DropDown,
    account_names: RefCell<Vec<String>>,
    folder_list: gtk::ListBox,
    folders: RefCell<Vec<Folder>>,
    pub search: gtk::SearchEntry,
    model: gio::ListStore,
    pub selection: gtk::SingleSelection,
    table: gtk::ColumnView,
    list_stack: gtk::Stack,
    empty_outbox: gtk::Button,
    /// the folder's messages as the sidecar sent them
    messages: RefCell<Vec<Value>>,
    reading: gtk::Stack,
    /// Message, Structure or Source, at the top of the reading pane
    pub mode: adw::ToggleGroup,
    modes: gtk::Stack,
    pub copy_bodystructure: gtk::Button,
    pub structure_pane: StructurePane,
    pub source_web: DocumentView,
    /// the message (account, folder and UID) Structure and Source show
    structure_of: RefCell<Option<(String, String, u64)>>,
    source_of: RefCell<Option<(String, String, u64)>>,
    pub subject: gtk::Label,
    header: gtk::Grid,
    pub banner: adw::Banner,
    attachments: gtk::Box,
    flag_button: gtk::Button,
    read_button: gtk::Button,
    pub web: DocumentView,
    /// the message shown, as the sidecar sent it
    pub shown: RefCell<Option<Value>>,
    /// set while the list is filled again, so the selection's signal does not open a message for each step
    reloading: Cell<bool>,
    /// a reload asked for while one is out
    reload_again: Cell<bool>,
    loading: Cell<bool>,
    /// Show messages as sent as the preview shows it
    as_sent: Cell<bool>,
}

impl MessagesView {
    pub fn new(app: &Rc<App>) -> Rc<MessagesView> {
        // the folders: the account picker over the folder list
        let accounts = gtk::DropDown::builder()
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(6)
            .margin_end(6)
            .build();
        accounts.update_property(&[gtk::accessible::Property::Label("Account")]);
        let folder_list = gtk::ListBox::builder()
            .css_classes(["navigation-sidebar"])
            .selection_mode(gtk::SelectionMode::Single)
            .build();
        folder_list.update_property(&[gtk::accessible::Property::Label("Folders")]);
        // the Outbox holds what clients sent over SMTP, apart from the account's folders
        folder_list.set_header_func(|row, _| {
            if row.widget_name() != format!("folder-{OUTBOX}") {
                row.set_header(None::<&gtk::Widget>);
                return;
            }
            let heading = gtk::Label::builder()
                .label("SMTP")
                .xalign(0.0)
                .css_classes(["sidebar-heading", "dim-label"])
                .build();
            row.set_header(Some(&heading));
        });
        let folder_scroll = gtk::ScrolledWindow::builder()
            .child(&folder_list)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();
        let new_folder = gtk::Button::builder()
            .icon_name("folder-new-symbolic")
            .tooltip_text("New folder\u{2026}")
            .css_classes(["flat"])
            .halign(gtk::Align::Start)
            .margin_start(6)
            .margin_bottom(6)
            .build();
        let folder_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
        folder_pane.add_css_class("folder-pane");
        folder_pane.append(&accounts);
        folder_pane.append(&folder_scroll);
        folder_pane.append(&new_folder);

        // the list: its bar, then the messages
        let show_folders = gtk::ToggleButton::builder()
            .icon_name("sidebar-show-symbolic")
            .tooltip_text("Folders")
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .visible(false)
            .build();
        let search = gtk::SearchEntry::builder()
            .placeholder_text("Search sender, subject or recipients")
            .width_chars(8)
            .hexpand(true)
            .build();
        let new_mail = flat_icon("mail-message-new-symbolic", "New mail\u{2026}");
        let import = flat_icon("document-open-symbolic", "Import messages\u{2026}");
        let empty_outbox = flat_icon("user-trash-full-symbolic", "Empty Outbox\u{2026}");
        empty_outbox.set_visible(false);
        let list_bar = gtk::Box::builder()
            .spacing(4)
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(6)
            .margin_end(6)
            .build();
        list_bar.append(&show_folders);
        list_bar.append(&search);
        list_bar.append(&new_mail);
        list_bar.append(&import);
        list_bar.append(&empty_outbox);

        let model = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::SingleSelection::builder()
            .model(&model)
            .autoselect(false)
            .can_unselect(true)
            .build();
        let table = gtk::ColumnView::builder()
            .model(&selection)
            .css_classes(["data-table", "message-list"])
            .build();
        table.update_property(&[gtk::accessible::Property::Label("Messages")]);
        for (index, (title, expand, text)) in COLUMNS.iter().enumerate() {
            let text = *text;
            let factory = gtk::SignalListItemFactory::new();
            factory.connect_setup(move |_, item| {
                let label = gtk::Label::builder()
                    .xalign(match index {
                        0 => 0.5,
                        4 => 1.0,
                        _ => 0.0,
                    })
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .build();
                if index == 4 {
                    label.add_css_class("numeric");
                }
                item.downcast_ref::<gtk::ListItem>()
                    .expect("a list item")
                    .set_child(Some(&label));
            });
            factory.connect_bind(move |_, item| {
                let item = item.downcast_ref::<gtk::ListItem>().expect("a list item");
                let (Some(label), Some(object)) = (
                    item.child().and_downcast::<gtk::Label>(),
                    item.item().and_downcast::<glib::BoxedAnyObject>(),
                ) else {
                    return;
                };
                let message = object.borrow::<Summary>();
                label.set_label(&text(&message));
                // the row it is in, for the context menu to find
                label.set_widget_name(&format!("row-{}", item.position()));
                if message.seen() {
                    label.remove_css_class("unread");
                } else {
                    label.add_css_class("unread");
                }
                // the flags column: one mark in its color, every state in the tooltip
                if index == 0 {
                    let (_, class, states) = message.mark();
                    for other in ["unread-dot", "flag-star", "deleted-mark"] {
                        label.remove_css_class(other);
                    }
                    if !class.is_empty() {
                        label.add_css_class(class);
                    }
                    label.set_tooltip_text((!states.is_empty()).then_some(states.as_str()));
                }
            });
            let column = gtk::ColumnViewColumn::builder()
                .title(*title)
                .factory(&factory)
                .resizable(index > 0)
                .expand(*expand)
                .build();
            if index == 0 {
                column.set_fixed_width(24);
            }
            table.append_column(&column);
        }
        let table_scroll = gtk::ScrolledWindow::builder().child(&table).vexpand(true).build();
        let empty = adw::StatusPage::builder()
            .icon_name("mail-read-symbolic")
            .title("No messages")
            .description("There are no messages in this folder.")
            .css_classes(["compact"])
            .build();
        let list_stack = gtk::Stack::new();
        list_stack.add_named(&table_scroll, Some("list"));
        list_stack.add_named(&empty, Some("empty"));
        let list_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
        list_pane.append(&list_bar);
        list_pane.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        list_pane.append(&list_stack);

        // the reading pane: its bar (Message, Structure or Source, then what is done to the message), then the view
        let mode = adw::ToggleGroup::builder()
            .valign(gtk::Align::Center)
            .can_shrink(false)
            .build();
        for (name, label) in [("message", "Message"), ("structure", "Structure"), ("source", "Source")] {
            mode.add(adw::Toggle::builder().name(name).label(label).build());
        }
        mode.set_active_name(Some("message"));
        mode.upcast_ref::<gtk::Widget>()
            .update_property(&[gtk::accessible::Property::Label("View")]);
        let copy_bodystructure = flat_icon("edit-copy-symbolic", "Copy BODYSTRUCTURE");
        copy_bodystructure.set_visible(false);
        let spacer = gtk::Box::builder().hexpand(true).build();
        let flag_button = flat_icon("non-starred-symbolic", "Flag");
        let read_button = flat_icon("mail-unread-symbolic", "Mark as unread");
        let delete = flat_icon("user-trash-symbolic", "Delete");
        let more = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .tooltip_text("More")
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .build();
        let pane_bar = gtk::Box::builder()
            .spacing(4)
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(16)
            .margin_end(10)
            .build();
        pane_bar.append(&mode);
        pane_bar.append(&spacer);
        pane_bar.append(&copy_bodystructure);
        pane_bar.append(&flag_button);
        pane_bar.append(&read_button);
        pane_bar.append(&delete);
        pane_bar.append(&more);

        // Message: the header, the pictures bar, the attachments, the web view; the lines of the header are cut
        // short after a few lines, so the pane keeps a small least height
        let subject = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .width_chars(10)
            .selectable(true)
            .hexpand(true)
            .css_classes(["title-3"])
            .build();
        let header = gtk::Grid::builder().column_spacing(12).row_spacing(2).build();
        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(8)
            .margin_top(10)
            .margin_bottom(10)
            .margin_start(16)
            .margin_end(16)
            .build();
        header_box.append(&subject);
        header_box.append(&header);
        let banner = adw::Banner::builder()
            .title("Pictures from the internet are blocked.")
            .button_label("Show pictures")
            .revealed(false)
            .build();
        let attachments = gtk::Box::builder()
            .spacing(6)
            .margin_start(16)
            .margin_end(16)
            .margin_bottom(8)
            .visible(false)
            .build();
        let web = DocumentView::new();
        web.inset();
        let message_view = gtk::Box::new(gtk::Orientation::Vertical, 0);
        message_view.append(&header_box);
        message_view.append(&banner);
        message_view.append(&attachments);
        message_view.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        message_view.append(&web.view);
        let structure_pane = StructurePane::new();
        let source_web = DocumentView::new();
        source_web.inset();
        // the web views draw only inside the pane, off the window's border and corner
        let modes = gtk::Stack::builder()
            .vexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .build();
        modes.add_named(&message_view, Some("message"));
        modes.add_named(&structure_pane.root, Some("structure"));
        modes.add_named(&source_web.view, Some("source"));
        let message_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
        message_pane.append(&pane_bar);
        message_pane.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        message_pane.append(&modes);
        let none = adw::StatusPage::builder()
            .icon_name("ic-mail-symbolic")
            .title("No message selected")
            .css_classes(["compact"])
            .build();
        let reading = gtk::Stack::new();
        reading.add_named(&none, Some("none"));
        reading.add_named(&message_pane, Some("message"));
        reading.set_visible_child_name("none");

        let list_and_reading = gtk::Paned::builder()
            .orientation(gtk::Orientation::Vertical)
            .start_child(&list_pane)
            .end_child(&reading)
            .position(230)
            .resize_start_child(false)
            .shrink_start_child(false)
            .shrink_end_child(false)
            .build();
        let split = adw::OverlaySplitView::builder()
            .sidebar(&folder_pane)
            .content(&list_and_reading)
            .min_sidebar_width(170.0)
            .max_sidebar_width(230.0)
            .sidebar_width_fraction(0.26)
            .build();
        let root = adw::BreakpointBin::builder()
            .child(&split)
            .width_request(300)
            .height_request(300)
            .build();
        // a narrow section shows the folders over the list, with a button for them
        let narrow = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 560px").expect("a condition"));
        narrow.add_setter(&split, "collapsed", Some(&true.to_value()));
        narrow.add_setter(&show_folders, "visible", Some(&true.to_value()));
        narrow.add_setter(&split, "show-sidebar", Some(&false.to_value()));
        // and the reading pane's bar keeps its views whole: Flag and Mark as unread stay in the list's menu and on S
        // and M
        narrow.add_setter(&flag_button, "visible", Some(&false.to_value()));
        narrow.add_setter(&read_button, "visible", Some(&false.to_value()));
        narrow.add_setter(&pane_bar, "margin-start", Some(&10.to_value()));
        root.add_breakpoint(narrow);
        show_folders.set_active(true);
        show_folders
            .bind_property("active", &split, "show-sidebar")
            .bidirectional()
            .sync_create()
            .build();

        let view = Rc::new_cyclic(|me| MessagesView {
            app: Rc::downgrade(app),
            me: me.clone(),
            root,
            split,
            accounts,
            account_names: RefCell::default(),
            folder_list,
            folders: RefCell::default(),
            search,
            model,
            selection,
            table,
            list_stack,
            empty_outbox,
            messages: RefCell::default(),
            reading,
            mode,
            modes,
            copy_bodystructure,
            structure_pane,
            source_web,
            structure_of: RefCell::default(),
            source_of: RefCell::default(),
            subject,
            header,
            banner,
            attachments,
            flag_button,
            read_button,
            web,
            shown: RefCell::default(),
            reloading: Cell::new(false),
            reload_again: Cell::new(false),
            loading: Cell::new(false),
            as_sent: Cell::new(app.state.borrow().preferences.messages_as_sent),
        });
        view.add_actions();
        more.set_menu_model(Some(&view.more_menu()));
        view.wire(app, &new_folder, &new_mail, &import, &delete);
        view.load_accounts();
        view
    }

    fn app(&self) -> Option<Rc<App>> {
        self.app.upgrade()
    }

    /// The account and folder the view works on
    fn account(&self) -> Option<String> {
        self.app().and_then(|app| app.messages.borrow().account.clone())
    }

    fn path(&self) -> Option<String> {
        self.app().and_then(|app| app.messages.borrow().path.clone())
    }

    /// Calls a mailbox method of the sidecar for the account picked
    fn call(&self, method: &str, mut params: Value, reply: impl FnOnce(Reply) + 'static) {
        let Some(sidecar) = self.app().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        if let (Some(account), Some(object)) = (self.account(), params.as_object_mut()) {
            object.insert("account".to_string(), json!(account));
        }
        sidecar.send(method, params, reply);
    }

    /// Calls a method that changes something; its error shows under `heading`
    fn change(&self, method: &str, params: Value, heading: &'static str) {
        let app = self.app.clone();
        self.call(method, params, move |reply| {
            if let (Err(error), Some(app)) = (reply, app.upgrade()) {
                app.alert(heading, Some(&error.message));
            }
        });
    }

    fn wire(
        self: &Rc<Self>,
        app: &Rc<App>,
        new_folder: &gtk::Button,
        new_mail: &gtk::Button,
        import: &gtk::Button,
        delete: &gtk::Button,
    ) {
        let weak = Rc::downgrade(self);
        app.on_store.replace(Some(Rc::new(move |event| {
            if let Some(view) = weak.upgrade() {
                view.store_event(event);
            }
        })));
        let on = |button: &gtk::Button, act: fn(&Rc<MessagesView>)| {
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |_| {
                if let Some(view) = weak.upgrade() {
                    act(&view);
                }
            });
        };
        on(new_folder, |view| view.new_folder());
        on(new_mail, |view| {
            view.compose();
        });
        on(import, |view| view.import());
        on(delete, |view| view.delete());
        on(&self.flag_button, |view| view.toggle_flag());
        on(&self.read_button, |view| view.toggle_read());
        on(&self.empty_outbox, |view| view.empty_outbox());

        let weak = Rc::downgrade(self);
        self.accounts.connect_selected_notify(move |dropdown| {
            let Some(view) = weak.upgrade() else { return };
            let Some(name) = view.account_names.borrow().get(dropdown.selected() as usize).cloned() else {
                return;
            };
            let Some(app) = view.app() else { return };
            let changed = app.messages.borrow().account.as_deref() != Some(&name);
            if changed {
                let mut state = app.messages.borrow_mut();
                state.account = Some(name);
                state.path = Some("INBOX".to_string());
                state.uid = None;
            }
            view.load_folders();
            if changed {
                view.reload_list();
            }
        });
        let weak = Rc::downgrade(self);
        self.folder_list.connect_row_selected(move |_, row| {
            let (Some(view), Some(row)) = (weak.upgrade(), row) else {
                return;
            };
            let Some(folder) = view.folders.borrow().get(row.index() as usize).cloned() else {
                return;
            };
            let Some(app) = view.app() else { return };
            if app.messages.borrow().path.as_deref() == Some(&folder.path) {
                return;
            }
            {
                let mut state = app.messages.borrow_mut();
                state.path = Some(folder.path.clone());
                state.uid = None;
            }
            view.empty_outbox.set_visible(folder.path == OUTBOX);
            view.reload_list();
            if view.split.is_collapsed() {
                view.split.set_show_sidebar(false);
            }
        });
        let weak = Rc::downgrade(self);
        self.selection.connect_selected_notify(move |selection| {
            let Some(view) = weak.upgrade() else { return };
            if view.reloading.get() {
                return;
            }
            let uid = selection
                .selected_item()
                .and_downcast::<glib::BoxedAnyObject>()
                .map(|object| object.borrow::<Summary>().uid);
            if let Some(app) = view.app() {
                app.messages.borrow_mut().uid = uid;
            }
            view.open(uid);
        });
        let weak = Rc::downgrade(self);
        self.search.connect_search_changed(move |_| {
            if let Some(view) = weak.upgrade() {
                view.fill_list();
            }
        });
        let weak = Rc::downgrade(self);
        self.mode.connect_active_name_notify(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_mode();
            }
        });
        let weak = Rc::downgrade(self);
        self.copy_bodystructure.connect_clicked(move |button| {
            let Some(view) = weak.upgrade() else { return };
            button.clipboard().set_text(&view.structure_pane.bodystructure.borrow());
            if let Some(app) = view.app() {
                app.toast(words::COPIED);
            }
        });
        let weak = Rc::downgrade(self);
        self.banner.connect_button_clicked(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_pictures();
            }
        });
        // the look of the previews follows the app's, and Show messages as sent
        let weak = Rc::downgrade(self);
        adw::StyleManager::default().connect_dark_notify(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_document();
            }
        });

        // the folder list's menu
        let click = gtk::GestureClick::builder().button(gdk::BUTTON_SECONDARY).build();
        let weak = Rc::downgrade(self);
        click.connect_pressed(move |gesture, _, x, y| {
            let Some(view) = weak.upgrade() else { return };
            let Some(row) = view.folder_list.row_at_y(y as i32) else {
                return;
            };
            view.folder_list.select_row(Some(&row));
            view.folder_menu(&row, x, y);
            gesture.set_state(gtk::EventSequenceState::Claimed);
        });
        self.folder_list.add_controller(click);

        // the list's menu, on the row under the pointer
        let click = gtk::GestureClick::builder().button(gdk::BUTTON_SECONDARY).build();
        let weak = Rc::downgrade(self);
        click.connect_pressed(move |gesture, _, x, y| {
            let Some(view) = weak.upgrade() else { return };
            if let Some(position) = view.row_at(x, y) {
                view.selection.set_selected(position);
            }
            if view.selected().is_some() {
                let menu = gtk::PopoverMenu::from_model(Some(&view.message_menu()));
                menu.set_parent(&view.table);
                menu.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));
                menu.set_has_arrow(false);
                menu.connect_closed(|menu| {
                    let menu = menu.clone();
                    glib::idle_add_local_once(move || menu.unparent());
                });
                menu.popup();
            }
            gesture.set_state(gtk::EventSequenceState::Claimed);
        });
        self.table.add_controller(click);

        // .eml files dropped on the list are imported into the folder
        let drop = gtk::DropTarget::new(gdk::FileList::static_type(), gdk::DragAction::COPY);
        let weak = Rc::downgrade(self);
        drop.connect_drop(move |_, value, _, _| {
            let (Some(view), Ok(files)) = (weak.upgrade(), value.get::<gdk::FileList>()) else {
                return false;
            };
            let paths: Vec<String> = files
                .files()
                .iter()
                .filter_map(|file| file.path())
                .map(|path| path.to_string_lossy().into_owned())
                .collect();
            view.import_files(paths);
            true
        });
        self.list_stack.add_controller(drop);

        // keys: the letters on the list only, so they do not fire while typing in the search
        let list_keys = gtk::ShortcutController::new();
        for (trigger, action) in [
            ("Delete", "msg.delete"),
            ("m", "msg.toggle-read"),
            ("s", "msg.toggle-flag"),
        ] {
            list_keys.add_shortcut(gtk::Shortcut::new(
                gtk::ShortcutTrigger::parse_string(trigger),
                Some(gtk::NamedAction::new(action)),
            ));
        }
        self.table.add_controller(list_keys);
        let keys = gtk::ShortcutController::new();
        keys.set_scope(gtk::ShortcutScope::Managed);
        for (trigger, action) in [
            ("<Control>s", "msg.save"),
            ("<Control>u", "msg.source"),
            ("<Control>f", "msg.search"),
        ] {
            keys.add_shortcut(gtk::Shortcut::new(
                gtk::ShortcutTrigger::parse_string(trigger),
                Some(gtk::NamedAction::new(action)),
            ));
        }
        self.root.add_controller(keys);
    }

    /// The actions of a message, for the menus, the buttons and the keys
    fn add_actions(self: &Rc<Self>) {
        let group = gio::SimpleActionGroup::new();
        let add = |name: &str, act: fn(&Rc<MessagesView>)| {
            let action = gio::SimpleAction::new(name, None);
            let weak = Rc::downgrade(self);
            action.connect_activate(move |_, _| {
                if let Some(view) = weak.upgrade() {
                    act(&view);
                }
            });
            group.add_action(&action);
        };
        add("delete", |view| view.delete());
        add("toggle-read", |view| view.toggle_read());
        add("toggle-flag", |view| view.toggle_flag());
        add("save", |view| view.save_eml());
        add("structure", |view| view.structure());
        add("source", |view| view.source());
        add("search", |view| {
            view.search.grab_focus();
        });
        let move_to = gio::SimpleAction::new("move", Some(glib::VariantTy::STRING));
        let weak = Rc::downgrade(self);
        move_to.connect_activate(move |_, target| {
            if let (Some(view), Some(target)) = (weak.upgrade(), target.and_then(|t| t.str().map(str::to_string))) {
                view.move_to(&target);
            }
        });
        group.add_action(&move_to);
        self.root.insert_action_group("msg", Some(&group));
    }

    /// The reading pane's More menu: Move to, Save as .eml, Structure, Source
    fn more_menu(&self) -> gio::Menu {
        let menu = gio::Menu::new();
        menu.append_submenu(Some("Move to"), &self.move_menu());
        menu.append(Some("Save as .eml\u{2026}"), Some("msg.save"));
        menu.append(Some("Structure"), Some("msg.structure"));
        menu.append(Some("Source"), Some("msg.source"));
        menu
    }

    /// The folders a message can move to
    fn move_menu(&self) -> gio::Menu {
        let menu = gio::Menu::new();
        let current = self.path();
        for folder in self.folders.borrow().iter() {
            if folder.path == OUTBOX || !folder.selectable || Some(&folder.path) == current.as_ref() {
                continue;
            }
            let item = gio::MenuItem::new(Some(&folder.name), None);
            item.set_action_and_target_value(Some("msg.move"), Some(&folder.path.to_variant()));
            menu.append_item(&item);
        }
        menu
    }

    /// The list's menu for the selected message
    fn message_menu(&self) -> gio::Menu {
        let menu = gio::Menu::new();
        let selected = self.selected();
        let marks = gio::Menu::new();
        let seen = selected.as_ref().is_some_and(Summary::seen);
        let flagged = selected.as_ref().is_some_and(Summary::flagged);
        marks.append(
            Some(if seen { "Mark as unread" } else { "Mark as read" }),
            Some("msg.toggle-read"),
        );
        marks.append(Some(if flagged { "Unflag" } else { "Flag" }), Some("msg.toggle-flag"));
        menu.append_section(None, &marks);
        let others = gio::Menu::new();
        others.append_submenu(Some("Move to"), &self.move_menu());
        others.append(Some("Save as .eml\u{2026}"), Some("msg.save"));
        others.append(Some("Structure"), Some("msg.structure"));
        others.append(Some("Source"), Some("msg.source"));
        menu.append_section(None, &others);
        let delete = gio::Menu::new();
        delete.append(Some("Delete"), Some("msg.delete"));
        menu.append_section(None, &delete);
        menu
    }

    /// The position of the list's row under a point of the list
    fn row_at(&self, x: f64, y: f64) -> Option<u32> {
        let mut widget = self.table.pick(x, y, gtk::PickFlags::DEFAULT);
        while let Some(at) = widget {
            if let Some(position) = at.widget_name().strip_prefix("row-").and_then(|n| n.parse().ok()) {
                return Some(position);
            }
            if let Some(label) = at.first_child().and_downcast::<gtk::Label>()
                && let Some(position) = label.widget_name().strip_prefix("row-").and_then(|n| n.parse().ok())
            {
                return Some(position);
            }
            widget = at.parent();
        }
        None
    }

    pub fn selected(&self) -> Option<Summary> {
        self.selection
            .selected_item()
            .and_downcast::<glib::BoxedAnyObject>()
            .map(|object| object.borrow::<Summary>().clone())
    }

    // Accounts and folders

    fn load_accounts(self: &Rc<Self>) {
        let Some(sidecar) = self.app().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send("accounts", json!({}), move |reply| {
            let (Some(view), Ok(Value::Array(list))) = (weak.upgrade(), reply) else {
                return;
            };
            let names: Vec<String> = list
                .iter()
                .filter_map(|account| account.get("user").and_then(Value::as_str).map(str::to_string))
                .collect();
            let Some(app) = view.app() else { return };
            let chosen = app.messages.borrow().account.clone();
            let index = chosen
                .and_then(|name| names.iter().position(|other| *other == name))
                .unwrap_or(0);
            let labels: Vec<&str> = names.iter().map(String::as_str).collect();
            view.account_names.replace(names.clone());
            view.accounts.set_model(Some(&gtk::StringList::new(&labels)));
            {
                let mut state = app.messages.borrow_mut();
                state.account = names.get(index).cloned();
                if state.path.is_none() {
                    state.path = Some("INBOX".to_string());
                }
            }
            view.accounts.set_selected(index as u32);
            view.load_folders();
            view.reload_list();
        });
    }

    /// The account's folders with their unread counts, then the Outbox with its own
    fn load_folders(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.call("mailboxes", json!({}), move |reply| {
            let (Some(view), Ok(Value::Array(list))) = (weak.upgrade(), reply) else {
                return;
            };
            let weak = Rc::downgrade(&view);
            view.call("outboxStatus", json!({}), move |outbox| {
                let Some(view) = weak.upgrade() else { return };
                let mut folders = mail::folders(&list);
                folders.push(Folder {
                    path: OUTBOX.to_string(),
                    name: "Outbox".to_string(),
                    depth: 0,
                    unseen: outbox
                        .ok()
                        .and_then(|status| status.get("unseen").and_then(Value::as_u64))
                        .unwrap_or(0),
                    special_use: None,
                    selectable: true,
                    can_rename: false,
                    can_delete: false,
                });
                view.show_folders(folders);
            });
        });
    }

    fn show_folders(&self, folders: Vec<Folder>) {
        if *self.folders.borrow() == folders {
            return;
        }
        let current = self.path();
        // the selection is put back without the row-selected handler opening the folder again
        while let Some(row) = self.folder_list.row_at_index(0) {
            self.folder_list.remove(&row);
        }
        for folder in &folders {
            let icon = gtk::Image::from_icon_name(mail::folder_icon(folder.special_use.as_deref(), &folder.path));
            let name = gtk::Label::builder()
                .label(&folder.name)
                .xalign(0.0)
                .hexpand(true)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .build();
            let count = gtk::Label::builder()
                .label(folder.unseen.to_string())
                .visible(folder.unseen > 0)
                .css_classes(["dim-label", "numeric"])
                .build();
            let line = gtk::Box::builder()
                .spacing(10)
                .margin_start(16 * folder.depth as i32)
                .build();
            line.append(&icon);
            line.append(&name);
            line.append(&count);
            let row = gtk::ListBoxRow::builder().child(&line).build();
            row.set_widget_name(&format!("folder-{}", folder.path));
            row.set_sensitive(folder.selectable);
            let label = if folder.unseen > 0 {
                format!("{}, {} unread", folder.name, folder.unseen)
            } else {
                folder.name.clone()
            };
            row.update_property(&[gtk::accessible::Property::Label(&label)]);
            self.folder_list.append(&row);
        }
        let index = folders.iter().position(|folder| Some(&folder.path) == current.as_ref());
        self.folders.replace(folders);
        if let Some(row) = index.and_then(|index| self.folder_list.row_at_index(index as i32)) {
            self.folder_list.select_row(Some(&row));
        }
    }

    // The list

    /// Reads the folder's messages again, keeping the selection
    pub fn reload_list(self: &Rc<Self>) {
        let Some(path) = self.path() else { return };
        if self.loading.replace(true) {
            self.reload_again.set(true);
            return;
        }
        let weak = Rc::downgrade(self);
        self.call("messages", json!({ "path": path }), move |reply| {
            let Some(view) = weak.upgrade() else { return };
            view.loading.set(false);
            if view.path().as_deref() == Some(&path) {
                match reply {
                    Ok(Value::Array(list)) => view.messages.replace(list),
                    _ => view.messages.replace(Vec::new()),
                };
                view.fill_list();
            }
            if view.reload_again.replace(false) {
                view.reload_list();
            }
        });
    }

    /// Shows the folder's messages the search finds, newest first, and selects the one open
    fn fill_list(&self) {
        let list = mail::listed(&self.messages.borrow(), &self.search.text());
        let uid = self.app().and_then(|app| app.messages.borrow().uid);
        self.reloading.set(true);
        let items: Vec<glib::BoxedAnyObject> = list.iter().cloned().map(glib::BoxedAnyObject::new).collect();
        self.model.splice(0, self.model.n_items(), &items);
        let index = uid.and_then(|uid| list.iter().position(|message| message.uid == uid));
        self.selection
            .set_selected(index.map_or(gtk::INVALID_LIST_POSITION, |index| index as u32));
        self.reloading.set(false);
        self.list_stack
            .set_visible_child_name(if list.is_empty() { "empty" } else { "list" });
        match index {
            Some(_) => {
                // the message open: its flags in the list may have changed, the pane follows
                let shown = self
                    .shown
                    .borrow()
                    .as_ref()
                    .and_then(|m| m.get("uid").and_then(Value::as_u64));
                if shown != uid {
                    self.open(uid);
                } else {
                    self.update_buttons();
                }
            }
            None => self.open(None),
        }
    }

    /// A store event: the counts of the folders, and the list when it is of the open folder
    fn store_event(self: &Rc<Self>, event: &Value) {
        if let (Some(account), Some(own)) = (event.get("account").and_then(Value::as_str), self.account())
            && account != own
        {
            return;
        }
        self.load_folders();
        let path = event.get("path").and_then(Value::as_str);
        let kind = event.get("type").and_then(Value::as_str).unwrap_or("");
        if path.is_none() || path == self.path().as_deref() || kind == "reset" || kind == "mailbox" {
            self.reload_list();
        }
    }

    // The reading pane

    /// Opens a message of the folder (None shows none); opening marks it read
    fn open(&self, uid: Option<u64>) {
        let (Some(uid), Some(path)) = (uid, self.path()) else {
            self.shown.replace(None);
            self.reading.set_visible_child_name("none");
            self.web.clear();
            return;
        };
        let pictures = self.pictures_allowed(&path, uid);
        let me = self.me.clone();
        self.call(
            "message",
            json!({ "path": path, "uid": uid, "markSeen": true, "remoteImages": pictures }),
            move |reply| {
                let Some(view) = me.upgrade() else { return };
                let current = view.app().and_then(|app| app.messages.borrow().uid);
                if current != Some(uid) {
                    return;
                }
                match reply {
                    Ok(message) => view.show_message(message),
                    Err(error) => {
                        if let Some(app) = view.app() {
                            app.alert("Could not open the message", Some(&error.message));
                        }
                    }
                }
            },
        );
    }

    fn pictures_allowed(&self, path: &str, uid: u64) -> bool {
        let Some(app) = self.app() else { return false };
        let key = (self.account().unwrap_or_default(), path.to_string(), uid);
        app.messages.borrow().pictures.contains(&key)
    }

    fn show_message(&self, message: Value) {
        let text = |key: &str| message.get(key).and_then(Value::as_str).unwrap_or("").to_string();
        let subject = text("subject");
        self.subject
            .set_label(if subject.is_empty() { "(no subject)" } else { &subject });
        while let Some(child) = self.header.first_child() {
            self.header.remove(&child);
        }
        let mut lines: Vec<(String, String)> = Vec::new();
        for (label, key) in [("From", "from"), ("To", "to"), ("Cc", "cc")] {
            let value = text(key);
            if !value.is_empty() {
                lines.push((label.to_string(), value));
            }
        }
        let date = full_date(&text("date"));
        if !date.is_empty() {
            lines.push(("Date".to_string(), date));
        }
        if let Some(envelope) = message.get("envelope") {
            for (label, value) in mail::envelope_lines(envelope) {
                lines.push((label.to_string(), value));
            }
            let user = text("user");
            if !user.is_empty() {
                lines.push(("Logged in as".to_string(), user));
            }
        }
        for (row, (label, value)) in lines.iter().enumerate() {
            let name = gtk::Label::builder()
                .label(label)
                .xalign(1.0)
                .yalign(0.0)
                .css_classes(["dim-label"])
                .build();
            let value = gtk::Label::builder()
                .label(value)
                .tooltip_text(value)
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(gtk::pango::WrapMode::WordChar)
                .lines(3)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .width_chars(16)
                .selectable(true)
                .hexpand(true)
                .build();
            self.header.attach(&name, 0, row as i32, 1, 1);
            self.header.attach(&value, 1, row as i32, 1, 1);
        }
        self.show_attachments(&message);
        let path = self.path().unwrap_or_default();
        let uid = message.get("uid").and_then(Value::as_u64).unwrap_or(0);
        let remote = message.get("remoteImages").and_then(Value::as_bool).unwrap_or(false);
        self.banner.set_revealed(remote && !self.pictures_allowed(&path, uid));
        self.shown.replace(Some(message));
        self.reading.set_visible_child_name("message");
        self.show_document();
        self.show_mode();
        self.update_buttons();
    }

    /// The preview in the app's look, light while Show messages as sent is on
    fn show_document(&self) {
        let Some(message) = self.shown.borrow().clone() else {
            return;
        };
        let html = message.get("previewHtml").and_then(Value::as_str).unwrap_or("");
        let as_sent = self
            .app()
            .is_some_and(|app| app.state.borrow().preferences.messages_as_sent);
        let dark = adw::StyleManager::default().is_dark();
        let html = if as_sent && dark {
            mail::force_light(html)
        } else {
            html.to_string()
        };
        let path = self.path().unwrap_or_default();
        let uid = message.get("uid").and_then(Value::as_u64).unwrap_or(0);
        self.web.show(&html, self.pictures_allowed(&path, uid));
    }

    fn show_attachments(&self, message: &Value) {
        while let Some(child) = self.attachments.first_child() {
            self.attachments.remove(&child);
        }
        let list = message
            .get("attachments")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        self.attachments.set_visible(!list.is_empty());
        if list.is_empty() {
            return;
        }
        let icon = gtk::Image::from_icon_name("mail-attachment-symbolic");
        icon.add_css_class("dim-label");
        self.attachments.append(&icon);
        let files = adw::WrapBox::builder()
            .child_spacing(6)
            .line_spacing(6)
            .hexpand(true)
            .build();
        for (index, attachment) in list.iter().enumerate() {
            let name = attachment
                .get("filename")
                .and_then(Value::as_str)
                .unwrap_or("attachment");
            let size = attachment.get("size").and_then(Value::as_u64).unwrap_or(0);
            let button = gtk::Button::builder()
                .label(format!("{name}  \u{b7}  {}", forms::size(size)))
                .tooltip_text(format!("Save {name}\u{2026}"))
                .build();
            let me = self.me.clone();
            let file_name = name.to_string();
            button.connect_clicked(move |_| {
                if let Some(view) = me.upgrade() {
                    view.save_attachment(index, &file_name);
                }
            });
            files.append(&button);
        }
        self.attachments.append(&files);
        let all = gtk::Button::builder()
            .label("Save all\u{2026}")
            .valign(gtk::Align::Start)
            .css_classes(["flat"])
            .build();
        let me = self.me.clone();
        all.connect_clicked(move |_| {
            if let Some(view) = me.upgrade() {
                view.save_attachments();
            }
        });
        self.attachments.append(&all);
    }

    fn update_buttons(&self) {
        let selected = self.selected();
        let flagged = selected.as_ref().is_some_and(Summary::flagged);
        let seen = selected.as_ref().is_none_or(Summary::seen);
        self.flag_button.set_icon_name(if flagged {
            "starred-symbolic"
        } else {
            "non-starred-symbolic"
        });
        self.flag_button
            .set_tooltip_text(Some(if flagged { "Unflag" } else { "Flag" }));
        self.read_button.set_icon_name(if seen {
            "mail-unread-symbolic"
        } else {
            "mail-read-symbolic"
        });
        self.read_button
            .set_tooltip_text(Some(if seen { "Mark as unread" } else { "Mark as read" }));
    }

    fn show_pictures(&self) {
        let (Some(app), Some(path), Some(selected)) = (self.app(), self.path(), self.selected()) else {
            return;
        };
        let account = self.account().unwrap_or_default();
        app.messages.borrow_mut().pictures.insert((account, path, selected.uid));
        self.banner.set_revealed(false);
        self.open(Some(selected.uid));
    }

    // What is done to a message

    fn set_flag(&self, flag: &str, on: bool) {
        let (Some(path), Some(selected)) = (self.path(), self.selected()) else {
            return;
        };
        self.change(
            "setFlags",
            json!({ "path": path, "uids": [selected.uid], "flags": [flag], "mode": if on { "add" } else { "remove" } }),
            "Could not change the flags",
        );
    }

    pub fn toggle_flag(&self) {
        if let Some(selected) = self.selected() {
            self.set_flag("\\Flagged", !selected.flagged());
        }
    }

    pub fn toggle_read(&self) {
        if let Some(selected) = self.selected() {
            self.set_flag("\\Seen", !selected.seen());
        }
    }

    /// Delete: to Trash, or for good in Trash and the Outbox
    pub fn delete(&self) {
        let (Some(path), Some(selected)) = (self.path(), self.selected()) else {
            return;
        };
        if let Some(app) = self.app() {
            app.messages.borrow_mut().uid = None;
        }
        self.change(
            "deleteMessages",
            json!({ "path": path, "uids": [selected.uid] }),
            "Could not delete the message",
        );
    }

    fn move_to(&self, target: &str) {
        let (Some(path), Some(selected)) = (self.path(), self.selected()) else {
            return;
        };
        self.change(
            "moveMessages",
            json!({ "path": path, "uids": [selected.uid], "target": target }),
            "Could not move the message",
        );
    }

    fn window(&self) -> Option<gtk::Window> {
        self.root.root().and_downcast::<gtk::Window>()
    }

    fn save_eml(&self) {
        let (Some(path), Some(selected), Some(window)) = (self.path(), self.selected(), self.window()) else {
            return;
        };
        let name = if selected.subject.trim().is_empty() {
            "message".to_string()
        } else {
            selected.subject.replace(['/', '\\', ':'], "-")
        };
        let dialog = gtk::FileDialog::builder()
            .title("Save the message")
            .initial_name(format!("{name}.eml"))
            .modal(true)
            .build();
        let me = self.me.clone();
        dialog.save(Some(&window), gio::Cancellable::NONE, move |file| {
            let (Some(view), Some(file)) = (me.upgrade(), file.ok().and_then(|file| file.path())) else {
                return;
            };
            view.change(
                "saveMessage",
                json!({ "path": path, "uid": selected.uid, "file": file }),
                "Could not save the message",
            );
        });
    }

    fn save_attachment(&self, index: usize, name: &str) {
        let (Some(path), Some(selected), Some(window)) = (self.path(), self.selected(), self.window()) else {
            return;
        };
        let dialog = gtk::FileDialog::builder()
            .title("Save the attachment")
            .initial_name(name)
            .modal(true)
            .build();
        let me = self.me.clone();
        dialog.save(Some(&window), gio::Cancellable::NONE, move |file| {
            let (Some(view), Some(file)) = (me.upgrade(), file.ok().and_then(|file| file.path())) else {
                return;
            };
            view.change(
                "saveAttachment",
                json!({ "path": path, "uid": selected.uid, "index": index, "file": file }),
                "Could not save the attachment",
            );
        });
    }

    fn save_attachments(&self) {
        let (Some(path), Some(selected), Some(window)) = (self.path(), self.selected(), self.window()) else {
            return;
        };
        let dialog = gtk::FileDialog::builder()
            .title("Save the attachments to a folder")
            .modal(true)
            .build();
        let me = self.me.clone();
        dialog.select_folder(Some(&window), gio::Cancellable::NONE, move |folder| {
            let (Some(view), Some(dir)) = (me.upgrade(), folder.ok().and_then(|folder| folder.path())) else {
                return;
            };
            view.change(
                "saveAttachments",
                json!({ "path": path, "uid": selected.uid, "dir": dir }),
                "Could not save the attachments",
            );
        });
    }

    /// Structure: the reading pane shows the message the way IMAP describes it (its parts with their section
    /// numbers, its header fields and its BODYSTRUCTURE)
    pub fn structure(&self) {
        self.mode.set_active_name(Some("structure"));
    }

    /// Source: the reading pane shows the message as it is
    pub fn source(&self) {
        self.mode.set_active_name(Some("source"));
    }

    /// The message open: its account, folder and UID
    fn shown_key(&self) -> Option<(String, String, u64)> {
        let uid = self.shown.borrow().as_ref()?.get("uid")?.as_u64()?;
        Some((self.account().unwrap_or_default(), self.path()?, uid))
    }

    /// Shows the view of the reading pane picked; Structure and Source load for the message open when they show
    /// another one
    fn show_mode(&self) {
        let mode = self
            .mode
            .active_name()
            .map_or_else(|| "message".to_string(), |name| name.to_string());
        self.modes.set_visible_child_name(&mode);
        self.copy_bodystructure.set_visible(mode == "structure");
        let Some(key) = self.shown_key() else { return };
        match mode.as_str() {
            "structure" if self.structure_of.borrow().as_ref() != Some(&key) => self.load_structure(key),
            "source" if self.source_of.borrow().as_ref() != Some(&key) => self.load_source(key),
            _ => {}
        }
    }

    fn load_structure(&self, key: (String, String, u64)) {
        self.structure_of.replace(Some(key.clone()));
        self.structure_pane.show(&Value::Null);
        let me = self.me.clone();
        let params = json!({ "path": key.1, "uid": key.2 });
        self.call("messageStructure", params, move |reply| {
            let Some(view) = me.upgrade() else { return };
            if view.structure_of.borrow().as_ref() != Some(&key) {
                return;
            }
            match reply {
                Ok(structure) => view.structure_pane.show(&structure),
                Err(error) => {
                    view.structure_of.replace(None);
                    if let Some(app) = view.app() {
                        app.alert("Could not show the structure", Some(&error.message));
                    }
                }
            }
        });
    }

    /// The source in a locked-down web view of its own
    fn load_source(&self, key: (String, String, u64)) {
        self.source_of.replace(Some(key.clone()));
        self.source_web.clear();
        let me = self.me.clone();
        let params = json!({ "path": key.1, "uid": key.2 });
        self.call("messageSource", params, move |reply| {
            let Some(view) = me.upgrade() else { return };
            if view.source_of.borrow().as_ref() != Some(&key) {
                return;
            }
            match reply {
                Ok(source) => view
                    .source_web
                    .show(source.get("sourceHtml").and_then(Value::as_str).unwrap_or(""), false),
                Err(error) => {
                    view.source_of.replace(None);
                    if let Some(app) = view.app() {
                        app.alert("Could not show the source", Some(&error.message));
                    }
                }
            }
        });
    }

    // New Mail, Import

    /// New Mail: a message written here, added to the folder open
    pub fn compose(&self) -> Option<adw::Dialog> {
        let app = self.app()?;
        let path = self.path()?;
        let from = mail::account_address(&self.account().unwrap_or_else(|| "testuser".to_string()));
        let values = json!({ "from": from, "to": from, "subject": "", "cc": "" })
            .as_object()
            .cloned()
            .unwrap_or_default();
        let me = self.me.clone();
        let body = gtk::TextView::builder()
            .wrap_mode(gtk::WrapMode::WordChar)
            .top_margin(10)
            .bottom_margin(10)
            .left_margin(12)
            .right_margin(12)
            .build();
        body.update_property(&[gtk::accessible::Property::Label("Message")]);
        let text = body.clone();
        let dialog = edit_dialog(
            &app,
            &format!("New message in {}", self.folder_name(&path)),
            "Add",
            vec![
                Field::Text("From", "from"),
                Field::Text("To", "to"),
                Field::Text("Cc", "cc"),
                Field::Text("Subject", "subject"),
            ],
            values,
            None,
            |values| {
                let empty = |key: &str| values.get(key).and_then(Value::as_str).unwrap_or("").is_empty();
                if empty("from") || empty("to") {
                    Some("A message needs a sender and a recipient.".to_string())
                } else {
                    None
                }
            },
            move |values| {
                let Some(view) = me.upgrade() else { return };
                let buffer = text.buffer();
                let body = buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string();
                let mut params = json!({ "path": path, "text": body });
                for key in ["from", "to", "cc", "subject"] {
                    params[key] = values.get(key).cloned().unwrap_or(json!(""));
                }
                view.change("composeMessage", params, "Could not add the message");
            },
        );
        // the body under the fields
        if let Some(group) = descendant::<adw::PreferencesGroup>(dialog.upcast_ref()) {
            let frame = gtk::ScrolledWindow::builder()
                .child(&body)
                .min_content_height(180)
                .css_classes(["card"])
                .build();
            frame.set_overflow(gtk::Overflow::Hidden);
            if let Some(parent) = group.parent().and_downcast::<gtk::Box>() {
                parent.insert_child_after(&frame, Some(&group));
            }
        }
        dialog.set_content_width(560);
        // under the title: what New Mail does, and does not
        if let Some(header) = descendant::<adw::HeaderBar>(dialog.upcast_ref()) {
            header.set_title_widget(Some(&adw::WindowTitle::new(
                &dialog.title(),
                "The message is added to the folder as it is, nothing is sent.",
            )));
        }
        Some(dialog)
    }

    fn folder_name(&self, path: &str) -> String {
        self.folders
            .borrow()
            .iter()
            .find(|folder| folder.path == path)
            .map_or(path.to_string(), |folder| folder.name.clone())
    }

    fn import(&self) {
        let Some(window) = self.window() else { return };
        let filter = gtk::FileFilter::new();
        filter.set_name(Some("Email messages"));
        filter.add_suffix("eml");
        filter.add_mime_type("message/rfc822");
        let filters = gio::ListStore::new::<gtk::FileFilter>();
        filters.append(&filter);
        let dialog = gtk::FileDialog::builder()
            .title("Import messages")
            .accept_label("Import")
            .filters(&filters)
            .modal(true)
            .build();
        let me = self.me.clone();
        dialog.open_multiple(Some(&window), gio::Cancellable::NONE, move |files| {
            let (Some(view), Ok(files)) = (me.upgrade(), files) else {
                return;
            };
            let paths: Vec<String> = (0..files.n_items())
                .filter_map(|index| files.item(index).and_downcast::<gio::File>())
                .filter_map(|file| file.path())
                .map(|path| path.to_string_lossy().into_owned())
                .collect();
            view.import_files(paths);
        });
    }

    fn import_files(&self, files: Vec<String>) {
        let Some(path) = self.path() else { return };
        if !files.is_empty() {
            self.change(
                "importMessages",
                json!({ "path": path, "files": files }),
                "Could not import the messages",
            );
        }
    }

    // Folders

    fn folder_menu(self: &Rc<Self>, row: &gtk::ListBoxRow, x: f64, y: f64) {
        let Some(folder) = self.folders.borrow().get(row.index() as usize).cloned() else {
            return;
        };
        let popover = gtk::Popover::builder().has_arrow(false).css_classes(["menu"]).build();
        let items = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let item = |label: &str, act: FolderAction| {
            let button = gtk::Button::builder().label(label).css_classes(["flat"]).build();
            if let Some(child) = button.child().and_downcast::<gtk::Label>() {
                child.set_xalign(0.0);
            }
            let me = self.me.clone();
            let menu = popover.clone();
            button.connect_clicked(move |_| {
                menu.popdown();
                if let Some(view) = me.upgrade() {
                    act(&view);
                }
            });
            items.append(&button);
        };
        if folder.path == OUTBOX {
            item("Empty Outbox\u{2026}", Box::new(|view| view.empty_outbox()));
        } else {
            let parent = folder.path.clone();
            item(
                "New folder\u{2026}",
                Box::new(move |view| view.new_folder_in(Some(&parent))),
            );
            if folder.can_rename {
                let renamed = folder.clone();
                item("Rename\u{2026}", Box::new(move |view| view.rename_folder(&renamed)));
            }
            if folder.can_delete {
                let deleted = folder.clone();
                item("Delete\u{2026}", Box::new(move |view| view.delete_folder(&deleted)));
            }
        }
        popover.set_child(Some(&items));
        popover.set_parent(&self.folder_list);
        popover.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));
        popover.connect_closed(|popover| {
            let popover = popover.clone();
            glib::idle_add_local_once(move || popover.unparent());
        });
        popover.popup();
    }

    fn new_folder(&self) {
        self.new_folder_in(None);
    }

    /// Asks for a name and makes the folder, at the top or in `parent`
    pub fn new_folder_in(&self, parent: Option<&str>) {
        let me = self.me.clone();
        let parent = parent.map(str::to_string);
        self.ask_name(
            &match &parent {
                Some(parent) => format!("New folder in {}", self.folder_name(parent)),
                None => "New folder".to_string(),
            },
            "",
            "Create",
            move |name| {
                if let Some(view) = me.upgrade() {
                    view.create_folder(parent.as_deref(), &name);
                }
            },
        );
    }

    pub fn create_folder(&self, parent: Option<&str>, name: &str) {
        let params = match parent {
            Some(parent) => json!({ "parent": parent, "name": name }),
            None => json!({ "path": name }),
        };
        self.change("createMailbox", params, "Could not create the folder");
    }

    fn rename_folder(&self, folder: &Folder) {
        let me = self.me.clone();
        let path = folder.path.clone();
        self.ask_name(
            &format!("Rename {}", folder.name),
            &folder.name,
            "Rename",
            move |name| {
                if let Some(view) = me.upgrade() {
                    view.change(
                        "renameMailbox",
                        json!({ "path": path, "name": name }),
                        "Could not rename the folder",
                    );
                }
            },
        );
    }

    fn delete_folder(&self, folder: &Folder) {
        let Some(app) = self.app() else { return };
        let dialog = adw::AlertDialog::new(
            Some(&format!("Delete {}?", folder.name)),
            Some("The folder and every message in it are deleted."),
        );
        dialog.add_responses(&[("cancel", crate::generated::words::CANCEL), ("delete", "Delete")]);
        dialog.set_response_appearance("delete", adw::ResponseAppearance::Destructive);
        dialog.set_default_response(Some("cancel"));
        dialog.set_close_response("cancel");
        let me = self.me.clone();
        let path = folder.path.clone();
        dialog.connect_response(None, move |_, response| {
            if response == "delete"
                && let Some(view) = me.upgrade()
            {
                view.change("deleteMailbox", json!({ "path": path }), "Could not delete the folder");
            }
        });
        dialog.present(Some(&app.main().window));
    }

    fn empty_outbox(&self) {
        let Some(app) = self.app() else { return };
        let dialog = adw::AlertDialog::new(
            Some("Empty the Outbox?"),
            Some("Every message the clients sent is deleted."),
        );
        dialog.add_responses(&[("cancel", crate::generated::words::CANCEL), ("empty", "Empty")]);
        dialog.set_response_appearance("empty", adw::ResponseAppearance::Destructive);
        dialog.set_default_response(Some("cancel"));
        dialog.set_close_response("cancel");
        let me = self.me.clone();
        dialog.connect_response(None, move |_, response| {
            if response == "empty"
                && let Some(view) = me.upgrade()
            {
                view.change("emptyOutbox", json!({}), "Could not empty the Outbox");
            }
        });
        dialog.present(Some(&app.main().window));
    }

    /// A dialog with a name field
    fn ask_name(&self, heading: &str, current: &str, verb: &str, done: impl Fn(String) + 'static) {
        let Some(app) = self.app() else { return };
        let entry = gtk::Entry::builder().text(current).activates_default(true).build();
        entry.update_property(&[gtk::accessible::Property::Label("Name")]);
        let dialog = adw::AlertDialog::new(Some(heading), None);
        dialog.set_extra_child(Some(&entry));
        dialog.add_responses(&[("cancel", crate::generated::words::CANCEL), ("ok", verb)]);
        dialog.set_response_appearance("ok", adw::ResponseAppearance::Suggested);
        dialog.set_default_response(Some("ok"));
        dialog.set_close_response("cancel");
        dialog.connect_response(None, move |_, response| {
            let name = entry.text().trim().to_string();
            if response == "ok" && !name.is_empty() {
                done(name);
            }
        });
        dialog.present(Some(&app.main().window));
    }
}

/// What an item of the folder list's menu does
type FolderAction = Box<dyn Fn(&Rc<MessagesView>)>;

/// The first widget of a type in `root`
fn descendant<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Option<T> {
    if let Some(found) = root.downcast_ref::<T>() {
        return Some(found.clone());
    }
    let mut child = root.first_child();
    while let Some(at) = child {
        if let Some(found) = descendant::<T>(&at) {
            return Some(found);
        }
        child = at.next_sibling();
    }
    None
}

impl SectionView for MessagesView {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    /// The app's state changed: when Show messages as sent did, the preview shows again
    fn refresh(&self) {
        let as_sent = self
            .app()
            .is_some_and(|app| app.state.borrow().preferences.messages_as_sent);
        if self.as_sent.replace(as_sent) != as_sent {
            self.show_document();
        }
    }
}

impl Drop for MessagesView {
    fn drop(&mut self) {
        if let Some(app) = self.app.upgrade() {
            app.on_store.replace(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_dates_are_short() {
        assert_eq!(list_date("not a date"), "");
        let now = glib::DateTime::now_utc().unwrap().format_iso8601().unwrap();
        // today: the time only
        assert!(list_date(&now).contains(':'));
    }
}
