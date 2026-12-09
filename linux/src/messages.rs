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

use crate::app::{App, OneAtATime, local_date};
use crate::generated::{SORT_KEYS, SortInfo, messages_layout as layout, words};
use crate::mail::{self, Folder, OUTBOX, Summary};
use crate::sections::{Field, edit_dialog, icon_button};
use crate::sidecar::Reply;
use crate::state::ReadingPane;
use crate::structure_view::StructureEditor;
use crate::web::DocumentView;
use crate::window::{SectionView, icon_name};

/// What Messages shows, kept by the app so the section comes back where it was
#[derive(Default)]
pub struct MessagesState {
    pub account: Option<String>,
    pub path: Option<String>,
    pub uid: Option<u64>,
    /// the messages whose pictures from the internet the user let in: account, path and UID
    pub pictures: HashSet<(String, String, u64)>,
    /// the dividers as the user left them: the folders' width, the list's width (three panes, and the folder picker)
    /// and its height (reading pane at the bottom)
    pub folders_width: Option<i32>,
    pub list_width: Option<i32>,
    pub list_width_picker: Option<i32>,
    pub list_height: Option<i32>,
    /// the list's order, the name of one of the table's SORT_KEYS (date when None)
    pub sort: Option<String>,
}

/// How wide the section is (docs/design.md, Messages): three panes from 1000, the folders in a picker from 700, one
/// pane at a time under it
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tier {
    Wide,
    Picker,
    Narrow,
}

/// The date of a message as the list shows it: the time for today, else the date in the locale's format
pub fn list_date(iso: &str) -> String {
    let Some(time) = local_date(iso) else {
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
    local_date(iso)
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
    ("Size", false, |m| glib::format_size(m.size).to_string()),
];

/// The list's column beside the reading pane: the sender and the date over the subject
fn compact_column() -> gtk::ColumnViewColumn {
    let factory = gtk::SignalListItemFactory::new();
    factory.connect_setup(|_, item| {
        let label = |classes: &[&str]| {
            gtk::Label::builder()
                .xalign(0.0)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(classes.to_vec())
                .build()
        };
        let sender = label(&[]);
        sender.set_hexpand(true);
        let date = label(&["dim-label", "numeric", "caption"]);
        let top = gtk::Box::builder().spacing(6).build();
        top.append(&sender);
        top.append(&date);
        let cell = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .margin_top(4)
            .margin_bottom(4)
            .build();
        cell.append(&top);
        // the subject, and the size under the time
        let subject = label(&[]);
        subject.set_hexpand(true);
        let size = label(&["dim-label", "numeric", "caption"]);
        size.set_xalign(1.0);
        let bottom = gtk::Box::builder().spacing(6).build();
        bottom.append(&subject);
        bottom.append(&size);
        cell.append(&bottom);
        item.downcast_ref::<gtk::ListItem>()
            .expect("a list item")
            .set_child(Some(&cell));
    });
    factory.connect_bind(|_, item| {
        let item = item.downcast_ref::<gtk::ListItem>().expect("a list item");
        let (Some(cell), Some(object)) = (
            item.child().and_downcast::<gtk::Box>(),
            item.item().and_downcast::<glib::BoxedAnyObject>(),
        ) else {
            return;
        };
        let message = object.borrow::<Summary>();
        // the row it is in, for the context menu to find
        cell.set_widget_name(&format!("row-{}", item.position()));
        let top = cell.first_child();
        let sender = top
            .as_ref()
            .and_then(|top| top.first_child())
            .and_downcast::<gtk::Label>();
        let date = top
            .as_ref()
            .and_then(|top| top.last_child())
            .and_downcast::<gtk::Label>();
        let bottom = cell.last_child();
        let subject = bottom
            .as_ref()
            .and_then(|bottom| bottom.first_child())
            .and_downcast::<gtk::Label>();
        let size = bottom
            .as_ref()
            .and_then(|bottom| bottom.last_child())
            .and_downcast::<gtk::Label>();
        let (Some(sender), Some(date), Some(subject), Some(size)) = (sender, date, subject, size) else {
            return;
        };
        size.set_label(&glib::format_size(message.size));
        sender.set_label(&COLUMNS[1].2(&message));
        subject.set_label(&message.subject);
        date.set_label(&list_date(&message.received));
        for label in [&sender, &subject] {
            if message.seen() {
                label.remove_css_class("unread");
            } else {
                label.add_css_class("unread");
            }
        }
    });
    gtk::ColumnViewColumn::builder()
        .factory(&factory)
        .expand(true)
        .visible(false)
        .build()
}

pub struct MessagesView {
    app: Weak<App>,
    me: Weak<MessagesView>,
    root: adw::BreakpointBin,
    /// the folders over the rest when they are not a pane of their own (the picker's flyout)
    split: adw::OverlaySplitView,
    /// the panes: the folders beside the rest, the list beside or over the reading pane, or one of them alone
    folders_paned: gtk::Paned,
    reading_paned: gtk::Paned,
    area: gtk::Stack,
    single: gtk::Box,
    folder_pane: gtk::Box,
    list_pane: gtk::Box,
    reader: adw::BreakpointBin,
    narrow_breakpoint: adw::Breakpoint,
    /// the account and folder over the list when the folders fold away, which shows them
    pub picker: gtk::ToggleButton,
    picker_label: gtk::Label,
    /// "2 messages, 1 unread" and the list's order under the picker
    count_label: gtk::Label,
    sort: gtk::MenuButton,
    /// the reading pane's way back to the list (focus mode, a narrow section), and where it is in the list
    back: gtk::Button,
    back_label: gtk::Label,
    position: gtk::Label,
    step_up: gtk::Button,
    step_down: gtk::Button,
    expand: gtk::Button,
    /// the list's two kinds of columns: one per field, or one with two lines beside the reading pane
    wide_columns: Vec<gtk::ColumnViewColumn>,
    compact_column: gtk::ColumnViewColumn,
    /// focus mode, and the reading pane shown in a narrow section
    pub focused: Cell<bool>,
    pub narrow_reader: Cell<bool>,
    /// set while the panes are put in place, so their dividers are not remembered, and while the user drags one
    arranging: Cell<bool>,
    dragging: Cell<bool>,
    accounts: gtk::DropDown,
    account_names: RefCell<Vec<String>>,
    folder_list: gtk::ListBox,
    folders: RefCell<Vec<Folder>>,
    pub search: gtk::SearchEntry,
    model: gio::ListStore,
    pub selection: gtk::MultiSelection,
    /// the reading pane while several messages are selected: how many
    many: adw::StatusPage,
    table: gtk::ColumnView,
    list_stack: gtk::Stack,
    /// what an empty folder or Outbox says
    empty: adw::StatusPage,
    empty_outbox: gtk::Button,
    /// the version of the account list the picker shows (the sidecar's `accounts` event)
    accounts_version: Cell<Option<u64>>,
    /// store events of the last moments, taken together
    store_events: RefCell<Vec<Value>>,
    /// the folder's messages as the sidecar sent them
    messages: RefCell<Vec<Value>>,
    reading: gtk::Stack,
    /// Message, Structure or Source, at the top of the reading pane
    pub mode: adw::ToggleGroup,
    modes: gtk::Stack,
    /// Source's Wrap lines
    pub wrap_lines: gtk::ToggleButton,
    pub structure: Rc<StructureEditor>,
    /// the file name of an attachment whose part Structure selects once it has the message
    structure_file: RefCell<Option<String>>,
    /// the header, the pictures bar and the attachments over the web view, hidden while it shows the source
    message_header: gtk::Box,
    /// the message (account, folder and UID) Structure shows, and the one whose source the web view shows
    structure_of: RefCell<Option<MessageKey>>,
    source_of: RefCell<Option<MessageKey>>,
    pub subject: gtk::Label,
    header: gtk::Grid,
    pub banner: adw::Banner,
    attachments: gtk::Box,
    flag_button: gtk::Button,
    read_button: gtk::Button,
    /// the reading pane's More menu, with Flag and Mark as read in it when the pane is narrow
    more: gtk::MenuButton,
    narrow_bar: Cell<bool>,
    /// several messages selected: the bar keeps what applies to them all
    multi: Cell<bool>,
    /// Focus shows in this layout (arrange)
    expand_allowed: Cell<bool>,
    pub web: DocumentView,
    /// the message shown, as the sidecar sent it
    pub shown: RefCell<Option<Value>>,
    /// set while the list is filled again, so the selection's signal does not open a message for each step
    reloading: Cell<bool>,
    /// the folder's messages, one request at a time
    list_requests: OneAtATime,
    /// Show messages as sent as the preview shows it, and the reading pane and Show folders the panes are put for
    as_sent: Cell<bool>,
    layout: Cell<(ReadingPane, bool)>,
}

impl MessagesView {
    pub fn new(app: &Rc<App>) -> Rc<MessagesView> {
        // the folders: the account picker over the folder list
        // a picker of every account, with a search (type to find one of 1,000)
        let accounts = gtk::DropDown::builder()
            .enable_search(true)
            .search_match_mode(gtk::StringFilterMatchMode::Substring)
            .expression(gtk::PropertyExpression::new(
                gtk::StringObject::static_type(),
                gtk::Expression::NONE,
                "string",
            ))
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(6)
            .margin_end(6)
            .build();
        crate::a11y::name(&accounts, "Account");
        // its search says what it looks for, as every account search does
        for search in descendants::<gtk::SearchEntry>(accounts.upcast_ref()) {
            search.set_placeholder_text(Some(words::ACCOUNTS_SEARCH));
        }
        let folder_list = gtk::ListBox::builder()
            .css_classes(["navigation-sidebar"])
            .selection_mode(gtk::SelectionMode::Single)
            .build();
        crate::a11y::name(&folder_list, "Folders");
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
        crate::a11y::name(&new_folder, "New folder");
        let folder_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
        folder_pane.add_css_class("folder-pane");
        folder_pane.append(&accounts);
        folder_pane.append(&folder_scroll);
        folder_pane.append(&new_folder);

        // the list: its bar (the folder picker when the folders fold away, the search, New mail, Import), then the
        // messages
        // as wide as its words, up to the list's width; the chevron always shows
        let picker_label = gtk::Label::builder().ellipsize(gtk::pango::EllipsizeMode::End).build();
        let picker_content = gtk::Box::builder().spacing(4).build();
        picker_content.append(&picker_label);
        picker_content.append(&gtk::Image::from_icon_name("pan-down-symbolic"));
        let picker = gtk::ToggleButton::builder()
            .child(&picker_content)
            .tooltip_text("Folders")
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .visible(false)
            .build();
        let search = gtk::SearchEntry::builder()
            .placeholder_text(words::SEARCH)
            .tooltip_text("Search sender, subject or recipients")
            .width_chars(8)
            .hexpand(true)
            .build();
        let new_mail = icon_button("mail-message-new-symbolic", "New mail\u{2026}", "");
        let import = icon_button("document-open-symbolic", "Import messages\u{2026}", "");
        let empty_outbox = icon_button("user-trash-full-symbolic", "Empty Outbox\u{2026}", "");
        empty_outbox.set_visible(false);
        let list_bar = gtk::Box::builder()
            .spacing(4)
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(6)
            .margin_end(6)
            .build();
        list_bar.append(&search);
        list_bar.append(&new_mail);
        list_bar.append(&import);
        list_bar.append(&empty_outbox);

        let model = gio::ListStore::new::<glib::BoxedAnyObject>();
        // several at a time: Shift and Ctrl with a click, Ctrl+A (the list view's own keys)
        let selection = gtk::MultiSelection::new(Some(model.clone()));
        let table = gtk::ColumnView::builder()
            .model(&selection)
            .css_classes(["data-table", "message-list"])
            .build();
        crate::a11y::name(&table, "Messages");
        let mut wide_columns = Vec::new();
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
            wide_columns.push(column);
        }
        let compact_column = compact_column();
        table.insert_column(1, &compact_column);
        let table_scroll = gtk::ScrolledWindow::builder().child(&table).vexpand(true).build();
        let empty = adw::StatusPage::builder()
            .icon_name("mail-read-symbolic")
            .description(words::MESSAGES_EMPTY)
            .css_classes(["compact"])
            .build();
        let list_stack = gtk::Stack::new();
        list_stack.add_named(&table_scroll, Some("list"));
        list_stack.add_named(&empty, Some("empty"));
        // under the picker: how many messages and how many unread, and the list's order
        let count_label = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["dim-label", "caption"])
            .build();
        let sort_menu = gio::Menu::new();
        for key in SORT_KEYS {
            let item = gio::MenuItem::new(Some(&sort_label(key.label)), None);
            item.set_action_and_target_value(Some("msg.sort"), Some(&key.name.to_variant()));
            sort_menu.append_item(&item);
        }
        let sort = gtk::MenuButton::builder()
            .menu_model(&sort_menu)
            .css_classes(["flat"])
            .valign(gtk::Align::Center)
            .build();
        crate::a11y::name(&sort, "Sort");
        let info_line = gtk::Box::builder().spacing(6).margin_start(10).margin_end(6).build();
        info_line.append(&count_label);
        info_line.append(&sort);
        let list_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
        // the picker on a line of its own over the search, so the account and folder show whole
        picker.set_halign(gtk::Align::Start);
        picker.set_margin_start(6);
        picker.set_margin_top(6);
        list_pane.append(&picker);
        list_pane.append(&info_line);
        list_pane.append(&list_bar);
        list_pane.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        list_pane.append(&list_stack);

        // the reading pane: its bar (Message, Structure or Source, then what is done to the message), then the view
        let mode = adw::ToggleGroup::builder()
            .valign(gtk::Align::Center)
            .can_shrink(false)
            .build();
        for (name, label) in [
            ("message", words::VIEW_MESSAGE),
            ("structure", words::VIEW_STRUCTURE),
            ("source", words::VIEW_SOURCE),
        ] {
            mode.add(adw::Toggle::builder().name(name).label(label).tooltip(label).build());
        }
        mode.set_active_name(Some("message"));
        crate::a11y::name(&mode, "View");
        let wrap_lines = gtk::ToggleButton::builder()
            .child(
                &adw::ButtonContent::builder()
                    .icon_name("view-wrapped-symbolic")
                    .label("Wrap lines")
                    .build(),
            )
            .tooltip_text("Wrap lines")
            .active(true)
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .visible(false)
            .build();
        crate::a11y::name(&wrap_lines, "Wrap lines");
        let spacer = gtk::Box::builder().hexpand(true).build();
        let flag_button = icon_button("non-starred-symbolic", "Flag", "");
        let read_button = icon_button("mail-unread-symbolic", "Mark as unread", "");
        let delete = icon_button("user-trash-symbolic", "Delete", "");
        let more = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .tooltip_text("More")
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .build();
        crate::a11y::name(&more, "More");
        // focus mode and a narrow section: back to the list ("‹ Inbox"), and where the message is in it
        let back_label = gtk::Label::new(None);
        let back_content = gtk::Box::builder().spacing(2).build();
        back_content.append(&gtk::Image::from_icon_name("go-previous-symbolic"));
        back_content.append(&back_label);
        let back = gtk::Button::builder()
            .child(&back_content)
            .tooltip_text("Back to the list")
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .visible(false)
            .build();
        crate::a11y::name(&back, "Back to the list");
        let position = gtk::Label::builder()
            .css_classes(["dim-label", "numeric"])
            .visible(false)
            .build();
        let step_up = icon_button("go-up-symbolic", "Previous message", "");
        let step_down = icon_button("go-down-symbolic", "Next message", "");
        step_up.set_visible(false);
        step_down.set_visible(false);
        let expand = icon_button("view-fullscreen-symbolic", "Focus on message", "");
        let pane_bar = gtk::Box::builder()
            .spacing(2)
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(6)
            .margin_end(4)
            .build();
        pane_bar.append(&back);
        pane_bar.append(&position);
        pane_bar.append(&step_up);
        pane_bar.append(&step_down);
        pane_bar.append(&mode);
        pane_bar.append(&spacer);
        pane_bar.append(&wrap_lines);
        pane_bar.append(&flag_button);
        pane_bar.append(&read_button);
        pane_bar.append(&delete);
        pane_bar.append(&more);
        pane_bar.append(&expand);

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
        let message_header = gtk::Box::new(gtk::Orientation::Vertical, 0);
        message_header.append(&header_box);
        message_header.append(&banner);
        message_header.append(&attachments);
        message_header.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        // Message and Source share the web view: Source hides the header over it
        let message_view = gtk::Box::new(gtk::Orientation::Vertical, 0);
        message_view.append(&message_header);
        message_view.append(&web.view);
        let structure = StructureEditor::new();
        // the web views draw only inside the pane, off the window's border and corner
        let modes = gtk::Stack::builder()
            .vexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .build();
        modes.add_named(&message_view, Some("document"));
        modes.add_named(&structure.root, Some("structure"));
        // several messages selected: how many, under the bar with what applies to them all
        let many = adw::StatusPage::builder()
            .icon_name("ic-mail-symbolic")
            .css_classes(["compact"])
            .build();
        modes.add_named(&many, Some("many"));
        // the pane starts after the separator on its left, which an opaque preview would paint over (arrange)
        modes.set_margin_start(1);
        let message_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
        message_pane.append(&pane_bar);
        message_pane.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        message_pane.append(&modes);
        let none = adw::StatusPage::builder()
            .icon_name("ic-mail-symbolic")
            .title(words::NO_MESSAGE_SELECTED)
            .css_classes(["compact"])
            .build();
        let reading = gtk::Stack::new();
        reading.add_named(&none, Some("none"));
        reading.add_named(&message_pane, Some("message"));
        reading.set_visible_child_name("none");

        // the reading pane keeps its bar whole when it is narrow: Flag and Mark as unread stay in the list's menu and
        // on S and M, the way back shows its arrow only
        let reader = adw::BreakpointBin::builder()
            .child(&reading)
            .width_request(300)
            .height_request(200)
            .hexpand(true)
            .vexpand(true)
            .build();
        // a reading pane under 560: Wrap lines shows its icon only; under 440 Flag and Mark as read move into the More
        // menu (narrow_bar) and the way back shows its arrow only; under 360 the switcher's views become icons with
        // their tooltips. Delete always stays (the later breakpoint wins, so each repeats the setters before it)
        let wrap_label = wrap_lines.child().and_downcast::<adw::ButtonContent>();
        let snug = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 560px").expect("a condition"));
        let tight = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 440px").expect("a condition"));
        let tiny = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 360px").expect("a condition"));
        for breakpoint in [&snug, &tight, &tiny] {
            if let Some(content) = &wrap_label {
                breakpoint.add_setter(content, "label", Some(&"".to_value()));
            }
        }
        for breakpoint in [&tight, &tiny] {
            breakpoint.add_setter(&back_label, "visible", Some(&false.to_value()));
            breakpoint.add_setter(&flag_button, "visible", Some(&false.to_value()));
            breakpoint.add_setter(&read_button, "visible", Some(&false.to_value()));
        }
        for (name, icon) in [
            ("message", "ic-mail-symbolic"),
            ("structure", "ic-text-bullet-list-tree-symbolic"),
            ("source", "ic-code-symbolic"),
        ] {
            if let Some(toggle) = mode.toggle_by_name(name) {
                tiny.add_setter(&toggle, "icon-name", Some(&icon.to_value()));
                tiny.add_setter(&toggle, "label", Some(&None::<String>.to_value()));
            }
        }
        reader.add_breakpoint(snug);
        reader.add_breakpoint(tight.clone());
        reader.add_breakpoint(tiny.clone());

        // the panes, filled by arrange(): the folders beside the rest, the list beside (or over) the reading pane, or
        // one of them alone; the folders fold into the picker's flyout
        let reading_paned = gtk::Paned::builder()
            .resize_start_child(false)
            .shrink_start_child(false)
            .shrink_end_child(false)
            .wide_handle(false)
            .build();
        let single = gtk::Box::builder().hexpand(true).vexpand(true).build();
        let area = gtk::Stack::builder().hexpand(true).vexpand(true).build();
        area.add_named(&reading_paned, Some("split"));
        area.add_named(&single, Some("single"));
        let folders_paned = gtk::Paned::builder()
            .end_child(&area)
            .resize_start_child(false)
            .shrink_start_child(false)
            .shrink_end_child(false)
            .build();
        let split = adw::OverlaySplitView::builder()
            .content(&folders_paned)
            .collapsed(true)
            .show_sidebar(false)
            .min_sidebar_width(220.0)
            .max_sidebar_width(280.0)
            .build();
        let root = adw::BreakpointBin::builder()
            .child(&split)
            .width_request(300)
            .height_request(300)
            .build();
        // the tiers: the picker from 999 down, one pane at a time under 700 (the later breakpoint wins)
        let picker_breakpoint = adw::Breakpoint::new(
            adw::BreakpointCondition::parse(&format!("max-width: {}px", layout::WIDE_FROM - 1)).expect("a condition"),
        );
        root.add_breakpoint(picker_breakpoint);
        let narrow_breakpoint = adw::Breakpoint::new(
            adw::BreakpointCondition::parse(&format!("max-width: {}px", layout::MIDDLE_FROM - 1)).expect("a condition"),
        );
        root.add_breakpoint(narrow_breakpoint.clone());
        picker
            .bind_property("active", &split, "show-sidebar")
            .bidirectional()
            .build();

        let view = Rc::new_cyclic(|me| MessagesView {
            app: Rc::downgrade(app),
            me: me.clone(),
            root,
            split,
            folders_paned,
            reading_paned,
            area,
            single,
            folder_pane,
            list_pane,
            reader,
            narrow_breakpoint,
            picker,
            picker_label,
            count_label,
            sort,
            back,
            back_label,
            position,
            step_up,
            step_down,
            expand,
            wide_columns,
            compact_column,
            focused: Cell::new(false),
            narrow_reader: Cell::new(false),
            arranging: Cell::new(false),
            dragging: Cell::new(false),
            accounts,
            account_names: RefCell::default(),
            folder_list,
            folders: RefCell::default(),
            search,
            model,
            selection,
            many,
            table,
            list_stack,
            empty,
            empty_outbox,
            accounts_version: Cell::new(None),
            store_events: RefCell::default(),
            messages: RefCell::default(),
            reading,
            mode,
            modes,
            wrap_lines,
            structure,
            structure_file: RefCell::default(),
            message_header,
            structure_of: RefCell::default(),
            source_of: RefCell::default(),
            subject,
            header,
            banner,
            attachments,
            flag_button,
            read_button,
            more: more.clone(),
            narrow_bar: Cell::new(false),
            multi: Cell::new(false),
            expand_allowed: Cell::new(true),
            web,
            shown: RefCell::default(),
            reloading: Cell::new(false),
            list_requests: OneAtATime::default(),
            as_sent: Cell::new(app.state.borrow().preferences.messages_as_sent),
            layout: Cell::new({
                let preferences = app.state.borrow().preferences;
                (preferences.reading_pane, preferences.show_folders)
            }),
        });
        view.add_actions();
        view.wire_narrow_bar(&[&tight, &tiny]);
        view.refresh_more_menu();
        view.wire(app, &new_folder, &new_mail, &import, &delete);
        view.wire_layout();
        view.arrange();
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

        // the account picker's list is a popover of its own: the folders' flyout loses the focus to it and would
        // close under it, so it stays while the list shows
        let popup_open = Rc::new(Cell::new(false));
        for popover in descendants::<gtk::Popover>(self.accounts.upcast_ref()) {
            let open = popup_open.clone();
            popover.connect_visible_notify(move |popover| open.set(popover.is_visible()));
        }
        let open = popup_open.clone();
        self.split.connect_show_sidebar_notify(move |split| {
            if open.get() && split.is_collapsed() && !split.shows_sidebar() {
                split.set_show_sidebar(true);
            }
        });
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
            view.update_picker();
            view.reload_list();
            // the picker's flyout goes once a folder is picked
            view.picker.set_active(false);
        });
        let weak = Rc::downgrade(self);
        self.selection.connect_selection_changed(move |_, _, _| {
            let Some(view) = weak.upgrade() else { return };
            if view.reloading.get() {
                return;
            }
            let uid = view.selection_changed();
            // a narrow section shows the message in place of the list
            if uid.is_some() && view.tier() == Tier::Narrow && !view.narrow_reader.replace(true) {
                view.arrange();
            }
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
        self.wrap_lines.connect_toggled(move |_| {
            // the sidecar lays the source out again
            if let Some(view) = weak.upgrade()
                && view.mode_name() == "source"
                && view.source_of.replace(None).is_some()
            {
                view.show_mode();
            }
        });
        // Structure reads a part's content through messagePart, and its selection marks the attachment in Message
        let weak = Rc::downgrade(self);
        self.structure.set_reader(Rc::new(move |section, decoded, done| {
            let Some(view) = weak.upgrade() else { return };
            let Some((_, path, uid)) = view.structure_of.borrow().clone() else {
                return;
            };
            view.call(
                "messagePart",
                json!({ "path": path, "uid": uid, "part": section, "decoded": decoded }),
                move |reply| done(reply.map_err(|error| error.message)),
            );
        }));
        let weak = Rc::downgrade(self);
        self.structure.on_select(Rc::new(move |part| {
            if let Some(view) = weak.upgrade() {
                view.mark_attachment(part.and_then(|part| part.filename.as_deref()));
            }
        }));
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
            // a row outside the selection becomes the selection, one inside keeps it
            if let Some(position) = view.row_at(x, y)
                && !view.selection.is_selected(position)
            {
                view.selection.select_item(position, true);
            }
            if !view.selected_all().is_empty() {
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
        for (trigger, action) in [("<Control>s", "msg.save"), ("<Control>f", "msg.search")] {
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
        // the list's order, kept while the app runs
        let sort =
            gio::SimpleAction::new_stateful("sort", Some(glib::VariantTy::STRING), &self.sort_key().to_variant());
        let weak = Rc::downgrade(self);
        sort.connect_activate(move |action, key| {
            let (Some(view), Some(key)) = (weak.upgrade(), key.and_then(|key| key.str().map(str::to_string))) else {
                return;
            };
            action.set_state(&key.to_variant());
            if let Some(app) = view.app() {
                app.messages.borrow_mut().sort = Some(key);
            }
            view.update_sort();
            // the sidecar sorts
            view.reload_list();
        });
        group.add_action(&sort);
        self.root.insert_action_group("msg", Some(&group));
        self.update_sort();
    }

    /// The reading pane's More menu: Flag and Mark as read when the pane is narrow, Move to, and for one message
    /// Save as .eml, Structure and Source
    fn more_menu(&self) -> gio::Menu {
        let menu = gio::Menu::new();
        if self.narrow_bar.get() {
            let all = self.selected_all();
            let seen = !all.is_empty() && all.iter().all(Summary::seen);
            let flagged = !all.is_empty() && all.iter().all(Summary::flagged);
            let marks = gio::Menu::new();
            marks.append(Some(if flagged { "Unflag" } else { "Flag" }), Some("msg.toggle-flag"));
            marks.append(
                Some(if seen { "Mark as unread" } else { "Mark as read" }),
                Some("msg.toggle-read"),
            );
            menu.append_section(None, &marks);
        }
        let others = gio::Menu::new();
        others.append_submenu(Some("Move to"), &self.move_menu());
        if !self.multi.get() {
            others.append(Some(&format!("{}\u{2026}", words::SAVE_EML)), Some("msg.save"));
            others.append(Some(words::SHOW_STRUCTURE), Some("msg.structure"));
            others.append(Some(words::SHOW_SOURCE), Some("msg.source"));
        }
        menu.append_section(None, &others);
        menu
    }

    /// The bar for several messages: Flag, Mark as read, More and the rest of it shown, the switcher and Focus not
    #[cfg(feature = "e2e")]
    pub fn multi_bar_shown(&self) -> bool {
        self.flag_button.is_mapped()
            && self.read_button.is_mapped()
            && self.more.is_mapped()
            && !self.mode.is_mapped()
            && !self.expand.is_mapped()
    }

    /// A narrow bar: the switcher keeps its words, Flag is in the More menu instead of the bar
    #[cfg(feature = "e2e")]
    pub fn narrow_bar_keeps_words(&self) -> bool {
        let words = self
            .mode
            .toggle_by_name("message")
            .is_some_and(|toggle| toggle.label().is_some_and(|label| !label.is_empty()));
        let menu = self.more_menu();
        let flag_in_menu = (0..menu.n_items()).any(|index| {
            menu.item_link(index, "section").is_some_and(|section| {
                (0..section.n_items()).any(|at| {
                    section
                        .item_attribute_value(at, "action", None)
                        .and_then(|action| action.str().map(str::to_string))
                        .as_deref()
                        == Some("msg.toggle-flag")
                })
            })
        });
        words && flag_in_menu && !self.flag_button.is_mapped()
    }

    fn refresh_more_menu(&self) {
        self.more.set_menu_model(Some(&self.more_menu()));
    }

    /// A narrow reading pane puts Flag and Mark as read into the More menu
    fn wire_narrow_bar(self: &Rc<Self>, breakpoints: &[&adw::Breakpoint]) {
        for breakpoint in breakpoints {
            let weak = Rc::downgrade(self);
            breakpoint.connect_apply(move |_| {
                if let Some(view) = weak.upgrade() {
                    view.narrow_bar.set(true);
                    view.refresh_more_menu();
                }
            });
            let weak = Rc::downgrade(self);
            breakpoint.connect_unapply(move |_| {
                if let Some(view) = weak.upgrade() {
                    view.narrow_bar.set(false);
                    view.refresh_more_menu();
                }
            });
        }
    }

    /// The bar for one message or several: several leave out the switcher and Focus
    fn show_bar(&self) {
        let multi = self.multi.get();
        self.mode.set_visible(!multi);
        self.expand.set_visible(!multi && self.expand_allowed.get());
        if multi {
            self.wrap_lines.set_visible(false);
        }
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

    /// The list's menu for the messages selected
    fn message_menu(&self) -> gio::Menu {
        let menu = gio::Menu::new();
        let all = self.selected_all();
        let marks = gio::Menu::new();
        let seen = !all.is_empty() && all.iter().all(Summary::seen);
        let flagged = !all.is_empty() && all.iter().all(Summary::flagged);
        marks.append(
            Some(if seen { "Mark as unread" } else { "Mark as read" }),
            Some("msg.toggle-read"),
        );
        marks.append(Some(if flagged { "Unflag" } else { "Flag" }), Some("msg.toggle-flag"));
        menu.append_section(None, &marks);
        let others = gio::Menu::new();
        others.append_submenu(Some("Move to"), &self.move_menu());
        // the message itself, for one at a time
        if all.len() == 1 {
            others.append(Some(&format!("{}\u{2026}", words::SAVE_EML)), Some("msg.save"));
            others.append(Some(words::SHOW_STRUCTURE), Some("msg.structure"));
            others.append(Some(words::SHOW_SOURCE), Some("msg.source"));
        }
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

    /// The positions of the messages selected, in the list's order
    fn selected_positions(&self) -> Vec<u32> {
        let set = self.selection.selection();
        (0..set.size()).map(|nth| set.nth(nth as u32)).collect()
    }

    /// The messages selected, in the list's order
    pub fn selected_all(&self) -> Vec<Summary> {
        self.selected_positions()
            .into_iter()
            .filter_map(|position| self.model.item(position).and_downcast::<glib::BoxedAnyObject>())
            .map(|object| object.borrow::<Summary>().clone())
            .collect()
    }

    /// The message selected when it is one
    pub fn selected(&self) -> Option<Summary> {
        let mut all = self.selected_all();
        (all.len() == 1).then(|| all.remove(0))
    }

    /// The position of the message selected when it is one
    fn selected_position(&self) -> Option<u32> {
        let set = self.selection.selection();
        (set.size() == 1).then(|| set.nth(0))
    }

    /// How many messages are selected
    fn selected_count(&self) -> u64 {
        self.selection.selection().size()
    }

    /// The UID of the message at `position` in the list
    fn uid_at(&self, position: u32) -> Option<u64> {
        self.model
            .item(position)
            .and_downcast::<glib::BoxedAnyObject>()
            .map(|object| object.borrow::<Summary>().uid)
    }

    /// The UIDs of the messages selected
    fn selected_uids(&self) -> Vec<u64> {
        self.selected_positions()
            .into_iter()
            .filter_map(|position| self.uid_at(position))
            .collect()
    }

    /// The selection changed: one message opens, several show how many; the UID of the one open
    fn selection_changed(&self) -> Option<u64> {
        let count = self.selected_count();
        let uid = self.selected_position().and_then(|position| self.uid_at(position));
        if let Some(app) = self.app() {
            app.messages.borrow_mut().uid = uid;
        }
        if count > 1 {
            self.shown.replace(None);
            self.multi.set(true);
            self.many.set_title(&format!("{count} messages selected"));
            self.reading.set_visible_child_name("message");
            self.modes.set_visible_child_name("many");
            self.show_bar();
            self.update_buttons();
            return None;
        }
        if self.multi.replace(false) {
            self.show_bar();
        }
        self.open(uid);
        uid
    }

    // The layout

    /// The layout's controls: the tiers, the picker, the way back, the steps, focus mode, the dividers and the keys
    fn wire_layout(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.root.connect_current_breakpoint_notify(move |_| {
            if let Some(view) = weak.upgrade() {
                view.arrange();
            }
        });
        let on = |button: &gtk::Button, act: fn(&Rc<MessagesView>) -> bool| {
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |_| {
                if let Some(view) = weak.upgrade() {
                    act(&view);
                }
            });
        };
        on(&self.back, |view| view.go_back());
        on(&self.step_up, |view| view.step(-1));
        on(&self.step_down, |view| view.step(1));
        on(&self.expand, |view| view.focus(!view.focused.get()));
        // a double click or Enter on a row: the message in focus mode
        let weak = Rc::downgrade(self);
        self.table.connect_activate(move |_, position| {
            if let Some(view) = weak.upgrade() {
                view.selection.select_item(position, true);
                view.focus(true);
            }
        });
        // the dividers the user drags are remembered; GTK moving them as the window sizes is not
        for paned in [&self.folders_paned, &self.reading_paned] {
            let drag = gtk::GestureDrag::new();
            drag.set_propagation_phase(gtk::PropagationPhase::Capture);
            let weak = Rc::downgrade(self);
            drag.connect_drag_begin(move |_, _, _| {
                if let Some(view) = weak.upgrade() {
                    view.dragging.set(true);
                }
            });
            let weak = Rc::downgrade(self);
            drag.connect_drag_end(move |_, _, _| {
                if let Some(view) = weak.upgrade() {
                    view.dragging.set(false);
                }
            });
            paned.add_controller(drag);
        }
        // the even split of Reading pane Bottom follows the area's height until the user drags it
        let weak = Rc::downgrade(self);
        self.reading_paned.connect_max_position_notify(move |paned| {
            if let Some(view) = weak.upgrade()
                && paned.orientation() == gtk::Orientation::Vertical
                && view
                    .app()
                    .is_some_and(|app| app.messages.borrow().list_height.is_none())
            {
                view.arranging.set(true);
                paned.set_position(view.bottom_default());
                view.arranging.set(false);
            }
        });
        let weak = Rc::downgrade(self);
        self.folders_paned.connect_position_notify(move |paned| {
            if let Some(view) = weak.upgrade()
                && view.dragging.get()
                && !view.arranging.get()
                && paned.start_child().is_some()
                && let Some(app) = view.app()
            {
                app.messages.borrow_mut().folders_width = Some(paned.position());
            }
        });
        let weak = Rc::downgrade(self);
        self.reading_paned.connect_position_notify(move |paned| {
            let Some(view) = weak.upgrade() else { return };
            let Some(app) = view.app() else { return };
            if !view.dragging.get() || view.arranging.get() || paned.end_child().is_none() {
                return;
            }
            let mut state = app.messages.borrow_mut();
            let slot = match (paned.orientation(), view.tier()) {
                (gtk::Orientation::Vertical, _) => &mut state.list_height,
                (_, Tier::Wide) => &mut state.list_width,
                _ => &mut state.list_width_picker,
            };
            *slot = Some(paned.position());
            drop(state);
            if view.tier() == Tier::Picker && paned.orientation() == gtk::Orientation::Horizontal {
                view.cover_list(paned.position());
            }
        });
        // Escape and Ctrl+[ go back (Ctrl+Shift+Return, Focus on message, is the app's), the arrows step through the
        // list in focus mode
        let keys = gtk::ShortcutController::new();
        keys.set_scope(gtk::ShortcutScope::Managed);
        let key = |trigger: &str, act: fn(&Rc<MessagesView>) -> bool| {
            let weak = Rc::downgrade(self);
            gtk::Shortcut::new(
                gtk::ShortcutTrigger::parse_string(trigger),
                Some(gtk::CallbackAction::new(move |_, _| {
                    let handled = weak.upgrade().is_some_and(|view| act(&view));
                    if handled {
                        glib::Propagation::Stop
                    } else {
                        glib::Propagation::Proceed
                    }
                })),
            )
        };
        keys.add_shortcut(key("Escape", |view| view.go_back()));
        keys.add_shortcut(key("<Control>bracketleft", |view| view.go_back()));
        keys.add_shortcut(key("Up", |view| view.focused.get() && view.step(-1)));
        keys.add_shortcut(key("Down", |view| view.focused.get() && view.step(1)));
        self.root.add_controller(keys);
    }

    /// Where the divider between the list and the reading pane is (the UI test)
    pub fn list_width(&self) -> i32 {
        self.reading_paned.position()
    }

    /// The tier of the section's width
    pub fn tier(&self) -> Tier {
        match self.root.current_breakpoint() {
            Some(breakpoint) if breakpoint == self.narrow_breakpoint => Tier::Narrow,
            Some(_) => Tier::Picker,
            None => Tier::Wide,
        }
    }

    /// Puts the panes in place for the tier, the reading pane preference, Show folders and focus mode
    pub fn arrange(&self) {
        let Some(app) = self.app() else { return };
        let preferences = app.state.borrow().preferences;
        let tier = self.tier();
        let focused = self.focused.get();
        if tier != Tier::Narrow {
            self.narrow_reader.set(false);
        }
        self.arranging.set(true);
        // the folders: their own pane when the section is wide, else in the picker's flyout
        let folders_beside = tier == Tier::Wide && preferences.show_folders && !focused;
        if folders_beside {
            if self.folders_paned.start_child().is_none() {
                self.split.set_show_sidebar(false);
                self.split.set_sidebar(None::<&gtk::Widget>);
                self.folders_paned.set_start_child(Some(&self.folder_pane));
            }
            let width = in_range(
                app.messages.borrow().folders_width,
                layout::FOLDERS_WIDTH,
                layout::FOLDERS_MIN,
                layout::FOLDERS_MAX,
            );
            self.folders_paned.set_position(width);
        } else if self.split.sidebar().is_none() {
            self.folders_paned.set_start_child(None::<&gtk::Widget>);
            self.split.set_sidebar(Some(&self.folder_pane));
        }
        self.picker.set_visible(!folders_beside && !focused);
        // the picker's flyout covers the list whole, no strip of it beside the folders
        let middle_list = in_range(
            app.messages.borrow().list_width_picker,
            layout::MIDDLE_LIST_WIDTH,
            layout::LIST_MIN,
            layout::LIST_MAX,
        );
        self.cover_list(if tier == Tier::Picker {
            middle_list
        } else {
            layout::FOLDERS_MAX
        });
        // the list and the reading pane: side by side, one over the other, or one of them alone
        let reader_alone = focused || (tier == Tier::Narrow && self.narrow_reader.get());
        let single = reader_alone || tier == Tier::Narrow || preferences.reading_pane == ReadingPane::Off;
        // the separator on the reading pane's left: a divider's 1 px beside the list or the folders, else the 2 px
        // edge of the window's sidebar
        let beside_divider = !single && (preferences.reading_pane != ReadingPane::Bottom || folders_beside);
        self.modes.set_margin_start(if beside_divider { 1 } else { 2 });
        detach(self.list_pane.upcast_ref());
        detach(self.reader.upcast_ref());
        if single {
            self.single.append(if reader_alone {
                self.reader.upcast_ref::<gtk::Widget>()
            } else {
                self.list_pane.upcast_ref()
            });
            self.area.set_visible_child_name("single");
        } else {
            let state = app.messages.borrow();
            let (orientation, position) = match (preferences.reading_pane, tier) {
                (ReadingPane::Bottom, _) => (
                    gtk::Orientation::Vertical,
                    state.list_height.unwrap_or_else(|| self.bottom_default()),
                ),
                (_, Tier::Wide) => (
                    gtk::Orientation::Horizontal,
                    in_range(state.list_width, layout::LIST_WIDTH, layout::LIST_MIN, layout::LIST_MAX),
                ),
                _ => (gtk::Orientation::Horizontal, middle_list),
            };
            // beside the reading pane the list keeps its least width
            self.list_pane
                .set_width_request(if orientation == gtk::Orientation::Horizontal {
                    layout::LIST_MIN
                } else {
                    -1
                });
            self.reading_paned.set_orientation(orientation);
            self.reading_paned.set_start_child(Some(&self.list_pane));
            self.reading_paned.set_end_child(Some(&self.reader));
            self.reading_paned.set_position(position);
            self.area.set_visible_child_name("split");
        }
        // the list's columns: two lines beside the reading pane or in a narrow section, one per field otherwise
        let compact = tier == Tier::Narrow || (!single && preferences.reading_pane == ReadingPane::Right);
        self.compact_column.set_visible(compact);
        for column in self.wide_columns.iter().skip(1) {
            column.set_visible(!compact);
        }
        // the two-line column needs no heading (the column view's first child is its header)
        if let Some(header) = self.table.first_child() {
            header.set_visible(!compact);
        }
        // the reading pane's bar: the way back and the steps in focus mode, the way back in a narrow section
        self.back.set_visible(reader_alone);
        for widget in [
            self.position.upcast_ref::<gtk::Widget>(),
            self.step_up.upcast_ref(),
            self.step_down.upcast_ref(),
        ] {
            widget.set_visible(focused);
        }
        self.expand_allowed.set(tier != Tier::Narrow || focused);
        self.expand.set_visible(self.expand_allowed.get() && !self.multi.get());
        self.expand.set_icon_name(if focused {
            "view-restore-symbolic"
        } else {
            "view-fullscreen-symbolic"
        });
        self.expand
            .set_tooltip_text(Some(if focused { "Leave focus" } else { "Focus on message" }));
        self.arranging.set(false);
        self.update_position();
    }

    /// The list's height over the reading pane until the user drags it: half the area, the reading pane at least
    /// BOTTOM_READER_MIN
    fn bottom_default(&self) -> i32 {
        let height = self.area.height();
        if height <= 0 {
            return 230;
        }
        (height * layout::BOTTOM_LIST_PERCENT / 100)
            .min(height - layout::BOTTOM_READER_MIN)
            .max(0)
    }

    /// The folders' flyout `width` px wide
    fn cover_list(&self, width: i32) {
        let width = f64::from(width);
        self.split.set_min_sidebar_width(width.min(220.0));
        self.split.set_max_sidebar_width(width);
        self.split.set_sidebar_width_fraction(1.0);
    }

    /// Focus mode on or off: the reading pane takes the whole width; on needs a message
    pub fn focus(&self, on: bool) -> bool {
        if on && self.selected().is_none() {
            return false;
        }
        if self.focused.replace(on) != on {
            self.arrange();
        }
        true
    }

    /// Back to the list: out of focus mode, or from the message in a narrow section; false when already there
    pub fn go_back(&self) -> bool {
        if self.focused.get() {
            self.focus(false);
            return true;
        }
        if self.narrow_reader.replace(false) {
            // the message is let go, so picking it again opens it
            self.selection.unselect_all();
            self.arrange();
            return true;
        }
        false
    }

    /// The message before (-1) or after (1) the open one in the list
    pub fn step(&self, by: i32) -> bool {
        let count = self.model.n_items() as i64;
        let Some(at) = self.selected_position() else {
            return false;
        };
        let next = at as i64 + i64::from(by);
        if next < 0 || next >= count {
            return false;
        }
        self.selection.select_item(next as u32, true);
        true
    }

    /// "Inbox" on the way back, "3 of 12" beside it, the steps enabled where there is a message to go to
    fn update_position(&self) {
        let folder = self.path().map(|path| self.folder_name(&path)).unwrap_or_default();
        self.back_label.set_label(&folder);
        let count = self.model.n_items();
        let at = self.selected_position().unwrap_or(gtk::INVALID_LIST_POSITION);
        let known = at != gtk::INVALID_LIST_POSITION;
        self.position.set_label(&if known {
            format!("{} of {count}", at + 1)
        } else {
            String::new()
        });
        self.step_up.set_sensitive(known && at > 0);
        self.step_down.set_sensitive(known && at + 1 < count);
    }

    /// The list's order: one of the table's sort keys, the date when none was picked
    fn sort_info(&self) -> &'static SortInfo {
        let name = self.app().and_then(|app| app.messages.borrow().sort.clone());
        SORT_KEYS
            .iter()
            .find(|key| Some(key.name) == name.as_deref())
            .unwrap_or(&SORT_KEYS[0])
    }

    fn sort_key(&self) -> String {
        self.sort_info().name.to_string()
    }

    /// "Sort by date" on the sort button
    fn update_sort(&self) {
        self.sort.set_label(&sort_label(self.sort_info().label));
    }

    /// The picker's words: the account and the folder, "testuser · Inbox"
    fn update_picker(&self) {
        let account = self.account().unwrap_or_default();
        let folder = self.path().map(|path| self.folder_name(&path)).unwrap_or_default();
        self.picker_label.set_label(&format!("{account}  \u{b7}  {folder}"));
    }

    /// Whether the list has a message with this subject (the UI test)
    pub fn has_message(&self, subject: &str) -> bool {
        self.messages
            .borrow()
            .iter()
            .any(|message| message.get("subject").and_then(Value::as_str) == Some(subject))
    }

    /// Opens a folder of the folder list by its path
    pub fn open_folder(&self, path: &str) {
        let index = self.folders.borrow().iter().position(|folder| folder.path == path);
        if let Some(row) = index.and_then(|index| self.folder_list.row_at_index(index as i32)) {
            self.folder_list.select_row(Some(&row));
        }
    }

    /// Whether the folder list has a folder of this name (the UI test)
    pub fn has_folder(&self, name: &str) -> bool {
        self.folders.borrow().iter().any(|folder| folder.name == name)
    }

    // Accounts and folders

    /// The sidecar's `accounts` event: a new list (an account added, renamed or removed), which the picker follows
    pub fn accounts_changed(self: &Rc<Self>, data: &Value) {
        if data.get("version").and_then(Value::as_u64) != self.accounts_version.get() {
            self.load_accounts();
        }
    }

    fn load_accounts(self: &Rc<Self>) {
        let Some(sidecar) = self.app().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        // the rows of the Accounts table, which open no mailboxes (the picker of 1,000 accounts opens none)
        let weak = Rc::downgrade(self);
        sidecar.send("accountList", json!({}), move |reply| {
            let (Some(view), Ok(answer)) = (weak.upgrade(), reply) else {
                return;
            };
            let names: Vec<String> = crate::accounts::accounts_of(&answer)
                .into_iter()
                .map(|account| account.user)
                .collect();
            view.accounts_version.set(answer.get("version").and_then(Value::as_u64));
            if *view.account_names.borrow() == names
                && view.app().is_some_and(|app| app.messages.borrow().account.is_some())
            {
                return;
            }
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

    /// The account's folders with their unread counts, then the Outbox with its own, both asked at once
    fn load_folders(self: &Rc<Self>) {
        type Answers = (Option<Vec<Value>>, Option<u64>);
        let answers: Rc<RefCell<Answers>> = Rc::default();
        let show = {
            let (weak, answers) = (Rc::downgrade(self), answers.clone());
            move || {
                let (Some(view), (Some(list), Some(unseen))) = (weak.upgrade(), answers.borrow().clone()) else {
                    return;
                };
                let mut folders: Vec<Folder> = list.iter().filter_map(Folder::from_value).collect();
                folders.push(Folder {
                    path: OUTBOX.to_string(),
                    name: "Outbox".to_string(),
                    icon: "mail_arrow_up".to_string(),
                    depth: 0,
                    unseen,
                    selectable: true,
                    can_rename: false,
                    can_delete: false,
                });
                view.show_folders(folders);
            }
        };
        let show = Rc::new(show);
        let (got, then) = (answers.clone(), show.clone());
        self.call("mailboxes", json!({}), move |reply| {
            got.borrow_mut().0 = Some(match reply {
                Ok(Value::Array(list)) => list,
                _ => Vec::new(),
            });
            then();
        });
        self.call("outboxStatus", json!({}), move |outbox| {
            answers.borrow_mut().1 = Some(
                outbox
                    .ok()
                    .and_then(|status| status.get("unseen").and_then(Value::as_u64))
                    .unwrap_or(0),
            );
            show();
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
            let icon = gtk::Image::from_icon_name(&icon_name(&folder.icon));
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
            crate::a11y::name(&row, &label);
            self.folder_list.append(&row);
        }
        let index = folders.iter().position(|folder| Some(&folder.path) == current.as_ref());
        self.folders.replace(folders);
        if let Some(row) = index.and_then(|index| self.folder_list.row_at_index(index as i32)) {
            self.folder_list.select_row(Some(&row));
        }
        self.update_picker();
    }

    // The list

    /// Reads the folder's messages again, keeping the selection
    pub fn reload_list(self: &Rc<Self>) {
        let Some(path) = self.path() else { return };
        if !self.list_requests.start() {
            return;
        }
        let weak = Rc::downgrade(self);
        let sort = self.sort_info();
        let params = json!({ "path": path, "sort": sort.name, "ascending": sort.ascending });
        self.call("messages", params, move |reply| {
            let Some(view) = weak.upgrade() else { return };
            let again = view.list_requests.done();
            if view.path().as_deref() == Some(&path) {
                match reply {
                    Ok(Value::Array(list)) => view.messages.replace(list),
                    _ => view.messages.replace(Vec::new()),
                };
                view.fill_list();
            }
            if again {
                view.reload_list();
            }
        });
    }

    /// Shows the folder's messages the search finds, newest first, and selects the one open
    fn fill_list(&self) {
        let list = mail::listed(&self.messages.borrow(), &self.search.text());
        self.count_label.set_label(&mail::count_line(&self.messages.borrow()));
        let uid = self.app().and_then(|app| app.messages.borrow().uid);
        let before: HashSet<u64> = self.selected_uids().into_iter().collect();
        self.reloading.set(true);
        let items: Vec<glib::BoxedAnyObject> = list.iter().cloned().map(glib::BoxedAnyObject::new).collect();
        self.model.splice(0, self.model.n_items(), &items);
        let index = uid.and_then(|uid| list.iter().position(|message| message.uid == uid));
        // the selection is put back: the message open, or the messages selected before
        self.reselect(&list, index, &before);
        self.reloading.set(false);
        self.list_stack
            .set_visible_child_name(if list.is_empty() { "empty" } else { "list" });
        self.empty
            .set_description(Some(if self.path().as_deref() == Some(OUTBOX) {
                words::OUTBOX_EMPTY
            } else {
                words::MESSAGES_EMPTY
            }));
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
            None if self.selected_count() > 1 => {
                self.selection_changed();
            }
            None => self.open(None),
        }
    }

    /// Selects the message at `index` again, or else the messages of `before` that the list still has
    fn reselect(&self, list: &[Summary], index: Option<usize>, before: &HashSet<u64>) {
        let set = gtk::Bitset::new_empty();
        if let Some(index) = index {
            set.add(index as u32);
        } else {
            for (position, message) in list.iter().enumerate() {
                if before.contains(&message.uid) {
                    set.add(position as u32);
                }
            }
        }
        self.restore_selection(&set);
    }

    /// Makes `set` the selection, in one change
    fn restore_selection(&self, set: &gtk::Bitset) {
        let mask = gtk::Bitset::new_range(0, self.model.n_items());
        self.selection.set_selection(set, &mask);
    }

    /// A store event of the account: taken together with those of the next 120 ms
    fn store_event(self: &Rc<Self>, event: &Value) {
        if let (Some(account), Some(own)) = (event.get("account").and_then(Value::as_str), self.account())
            && account != own
        {
            return;
        }
        let first = {
            let mut events = self.store_events.borrow_mut();
            events.push(event.clone());
            events.len() == 1
        };
        if first {
            let weak = Rc::downgrade(self);
            glib::timeout_add_local_once(std::time::Duration::from_millis(120), move || {
                if let Some(view) = weak.upgrade() {
                    view.apply_store_events();
                }
            });
        }
    }

    /// The store events taken together: the counts of the folders, then the flags of the open folder's messages in
    /// place, or the whole list for anything else that touched it
    fn apply_store_events(self: &Rc<Self>) {
        let events = self.store_events.take();
        self.load_folders();
        let open = self.path();
        let mut reload = false;
        let mut flags: Vec<Value> = Vec::new();
        for event in &events {
            let path = event.get("path").and_then(Value::as_str);
            let kind = event.get("type").and_then(Value::as_str).unwrap_or("");
            if kind == "reset" || kind == "mailbox" || path.is_none() {
                reload = true;
            } else if path == open.as_deref() {
                match event.get("messages").and_then(Value::as_array) {
                    Some(changes) if kind == "flags" => flags.extend(changes.iter().cloned()),
                    _ => reload = true,
                }
            }
        }
        if reload {
            self.reload_list();
        } else if !flags.is_empty() {
            self.update_flags(&flags);
        }
    }

    /// New flags of messages of the open folder, `[{ uid, flags }]`: their rows change in place
    fn update_flags(&self, changes: &[Value]) {
        for message in self.messages.borrow_mut().iter_mut() {
            let uid = message.get("uid").and_then(Value::as_u64);
            if let Some(change) = changes
                .iter()
                .find(|change| change.get("uid").and_then(Value::as_u64) == uid)
            {
                message["flags"] = change.get("flags").cloned().unwrap_or(Value::Null);
            }
        }
        // a copy: the model's own set follows the rows replaced below
        let selected = self.selection.selection().copy();
        self.reloading.set(true);
        for position in 0..self.model.n_items() {
            let Some(object) = self.model.item(position).and_downcast::<glib::BoxedAnyObject>() else {
                continue;
            };
            let mut summary = object.borrow::<Summary>().clone();
            if summary.take_flags(changes) {
                // a new item, so the row is bound again
                self.model.splice(position, 1, &[glib::BoxedAnyObject::new(summary)]);
            }
        }
        self.restore_selection(&selected);
        self.reloading.set(false);
        // opening a message marks it read: the count over the list follows
        self.count_label.set_label(&mail::count_line(&self.messages.borrow()));
        self.update_buttons();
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
        self.subject.set_label(if subject.is_empty() {
            words::NO_SUBJECT
        } else {
            &subject
        });
        while let Some(child) = self.header.first_child() {
            self.header.remove(&child);
        }
        let mut lines: Vec<(String, String)> = Vec::new();
        let from = mail::address_text(&text("fromName"), &text("fromAddress"));
        let to = mail::addresses_text(message.get("toList"));
        let cc = mail::addresses_text(message.get("ccList"));
        for (label, value) in [("From", from), ("To", to), ("Cc", cc)] {
            if !value.is_empty() {
                lines.push((label.to_string(), value));
            }
        }
        let date = full_date(&text("date"));
        if !date.is_empty() {
            lines.push(("Date".to_string(), date));
        }
        // an Outbox message's SMTP envelope and login
        for detail in message.get("details").and_then(Value::as_array).into_iter().flatten() {
            let text = |key: &str| detail.get(key).and_then(Value::as_str).unwrap_or("").to_string();
            lines.push((text("label"), text("value")));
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
        // the web view shows the source: it is loaded again instead
        self.source_of.replace(None);
        if self.mode_name() == "source" {
            self.show_mode();
            return;
        }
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
            files.append(&self.attachment_chip(index, name, size));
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

    /// An attachment of the Message view: Save, or its part in Structure
    fn attachment_chip(&self, index: usize, name: &str, size: u64) -> gtk::MenuButton {
        let items = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let popover = gtk::Popover::builder().child(&items).css_classes(["menu"]).build();
        let chip = gtk::MenuButton::builder()
            .label(format!("{name}  \u{b7}  {}", glib::format_size(size)))
            .tooltip_text(name)
            .popover(&popover)
            .always_show_arrow(false)
            .build();
        chip.set_widget_name(&format!("attachment-{name}"));
        crate::a11y::name(&chip, &format!("{name}, {}", glib::format_size(size)));
        let item = |label: &str, act: FolderAction| {
            let button = gtk::Button::builder().label(label).css_classes(["flat"]).build();
            if let Some(child) = button.child().and_downcast::<gtk::Label>() {
                child.set_xalign(0.0);
            }
            let (me, menu) = (self.me.clone(), popover.clone());
            button.connect_clicked(move |_| {
                menu.popdown();
                if let Some(view) = me.upgrade() {
                    act(&view);
                }
            });
            items.append(&button);
        };
        let file = name.to_string();
        item("Save\u{2026}", Box::new(move |view| view.save_attachment(index, &file)));
        let file = name.to_string();
        item(
            words::SHOW_IN_STRUCTURE,
            Box::new(move |view| view.show_in_structure(&file)),
        );
        chip
    }

    /// Structure, with the part of an attachment selected
    pub fn show_in_structure(&self, file: &str) {
        self.structure_file.replace(Some(file.to_string()));
        if self.mode_name() == "structure" {
            self.show_mode();
        } else {
            self.mode.set_active_name(Some("structure"));
        }
    }

    /// Marks the attachment of the part selected in Structure, and only it
    fn mark_attachment(&self, file: Option<&str>) {
        let mut chips = Vec::new();
        collect_chips(self.attachments.upcast_ref(), &mut chips);
        for chip in chips {
            let mine = file.is_some_and(|file| chip.widget_name() == format!("attachment-{file}"));
            if mine {
                chip.add_css_class("linked-part");
            } else {
                chip.remove_css_class("linked-part");
            }
        }
    }

    fn update_buttons(&self) {
        self.update_position();
        let all = self.selected_all();
        let flagged = !all.is_empty() && all.iter().all(Summary::flagged);
        let seen = all.is_empty() || all.iter().all(Summary::seen);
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
        self.refresh_more_menu();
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

    /// Calls `method` for the messages `uids` of the open folder, `params` with the folder and the UIDs added; its
    /// error shows under `failed`, the heading for one message and for several. False when there is nothing to change
    fn change_messages(&self, method: &str, uids: Vec<u64>, mut params: Value, failed: [&'static str; 2]) -> bool {
        let Some(path) = self.path() else { return false };
        if uids.is_empty() {
            return false;
        }
        let heading = if uids.len() == 1 { failed[0] } else { failed[1] };
        params["path"] = json!(path);
        params["uids"] = json!(uids);
        self.change(method, params, heading);
        true
    }

    fn set_flag(&self, uids: Vec<u64>, flag: &str, on: bool) {
        self.change_messages(
            "setFlags",
            uids,
            json!({ "flags": [flag], "mode": if on { "add" } else { "remove" } }),
            ["Could not change the flags"; 2],
        );
    }

    /// Flags the messages selected, or takes the flag off when every one has it
    pub fn toggle_flag(&self) {
        let all = self.selected_all();
        let on = !all.iter().all(Summary::flagged);
        self.set_flag(all.iter().map(|message| message.uid).collect(), "\\Flagged", on);
    }

    /// Marks the messages selected read, or unread when every one is read
    pub fn toggle_read(&self) {
        let all = self.selected_all();
        let on = !all.iter().all(Summary::seen);
        self.set_flag(all.iter().map(|message| message.uid).collect(), "\\Seen", on);
    }

    /// Delete: to Trash, or for good in Trash and the Outbox
    pub fn delete(&self) {
        let failed = ["Could not delete the message", "Could not delete the messages"];
        if self.change_messages("deleteMessages", self.selected_uids(), json!({}), failed)
            && let Some(app) = self.app()
        {
            app.messages.borrow_mut().uid = None;
        }
    }

    fn move_to(&self, target: &str) {
        let failed = ["Could not move the message", "Could not move the messages"];
        self.change_messages(
            "moveMessages",
            self.selected_uids(),
            json!({ "target": target }),
            failed,
        );
    }

    fn window(&self) -> Option<gtk::Window> {
        self.root.root().and_downcast::<gtk::Window>()
    }

    fn save_eml(&self) {
        let (Some(path), Some(selected), Some(window)) = (self.path(), self.selected(), self.window()) else {
            return;
        };
        let name = if selected.eml_name.is_empty() {
            "message.eml".to_string()
        } else {
            selected.eml_name.clone()
        };
        let dialog = gtk::FileDialog::builder()
            .title("Save the message")
            .initial_name(name)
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
    fn shown_key(&self) -> Option<MessageKey> {
        let uid = self.shown.borrow().as_ref()?.get("uid")?.as_u64()?;
        Some((self.account().unwrap_or_default(), self.path()?, uid))
    }

    /// Message, Structure or Source
    fn mode_name(&self) -> String {
        self.mode
            .active_name()
            .map_or_else(|| "message".to_string(), |name| name.to_string())
    }

    /// Shows the view of the reading pane picked; Structure and Source load for the message open when they show
    /// another one, Message shows the preview again after the source
    fn show_mode(&self) {
        let mode = self.mode_name();
        self.modes
            .set_visible_child_name(if mode == "structure" { "structure" } else { "document" });
        self.message_header.set_visible(mode != "source");
        self.wrap_lines.set_visible(mode == "source");
        let Some(key) = self.shown_key() else { return };
        match mode.as_str() {
            "structure" if self.structure_of.borrow().as_ref() != Some(&key) => {
                self.structure.show(&Value::Null);
                self.load_view(
                    key,
                    "messageStructure",
                    |view| &view.structure_of,
                    |view, structure| {
                        view.structure.show(&structure);
                        if let Some(file) = view.structure_file.take() {
                            view.structure.select_file(&file);
                        }
                    },
                );
            }
            "structure" => {
                if let Some(file) = self.structure_file.take() {
                    self.structure.select_file(&file);
                }
            }
            "source" if self.source_of.borrow().as_ref() != Some(&key) => {
                self.web.clear();
                self.load_view(
                    key,
                    "messageSource",
                    |view| &view.source_of,
                    |view, source| {
                        let html = source.get("sourceDocument").and_then(Value::as_str).unwrap_or("");
                        view.show_source(html);
                    },
                );
            }
            "message" if self.source_of.borrow().is_some() => self.show_document(),
            _ => {}
        }
    }

    /// The source in the desktop's monospace font, a line each, wrapped as Wrap lines says
    fn show_source(&self, document: &str) {
        let font = gtk::pango::FontDescription::from_string(&adw::StyleManager::default().monospace_font_name());
        let size = match font.size() {
            0 => 10.0,
            size => f64::from(size) / f64::from(gtk::pango::SCALE),
        };
        let family = font
            .family()
            .map_or_else(|| "monospace".to_string(), |family| family.to_string());
        self.web.show(&mail::with_mono_font(document, &family, size), false);
    }

    /// Asks the sidecar for Structure or Source of a message (`method`), remembered in `slot` as shown; `show` puts
    /// the answer in the pane unless another message was picked meanwhile
    fn load_view(
        &self,
        key: MessageKey,
        method: &'static str,
        slot: fn(&MessagesView) -> &RefCell<Option<MessageKey>>,
        show: fn(&MessagesView, Value),
    ) {
        slot(self).replace(Some(key.clone()));
        let me = self.me.clone();
        let mut params = json!({ "path": key.1, "uid": key.2 });
        // the sidecar lays the source out wrapped or not
        if method == "messageSource" {
            params["wrap"] = json!(self.wrap_lines.is_active());
        }
        self.call(method, params, move |reply| {
            let Some(view) = me.upgrade() else { return };
            if slot(&view).borrow().as_ref() != Some(&key) {
                return;
            }
            match reply {
                Ok(answer) => show(&view, answer),
                Err(error) => {
                    slot(&view).replace(None);
                    if let Some(app) = view.app() {
                        app.alert("Could not show the message", Some(&error.message));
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
        // the account's address, as the sidecar gives it
        let account = self.account().unwrap_or_default();
        let from = if account.is_empty() {
            "testuser@imapkit.local".to_string()
        } else if account.contains('@') {
            account.clone()
        } else {
            format!("{account}@imapkit.local")
        };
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
        crate::a11y::name(&body, "Message text");
        body.set_widget_name("body");
        let text = body.clone();
        let dialog = edit_dialog(
            &app,
            &format!("New message in {}", self.folder_name(&path)),
            "Add message",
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
            // the body's label over it, as the fields have theirs
            let label = gtk::Label::builder()
                .label("Message text")
                .xalign(0.0)
                .margin_start(12)
                .css_classes(["dim-label", "caption"])
                .build();
            if let Some(parent) = group.parent().and_downcast::<gtk::Box>() {
                parent.insert_child_after(&label, Some(&group));
                parent.insert_child_after(&frame, Some(&label));
            }
        }
        dialog.set_content_width(560);
        // under the title: what New Mail does, and does not
        if let Some(header) = descendant::<adw::HeaderBar>(dialog.upcast_ref()) {
            header.set_title_widget(Some(&adw::WindowTitle::new(&dialog.title(), words::COMPOSE_NOTE)));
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

    /// Messages > Import sample messages: the Structure view's samples into a folder
    pub fn import_samples(&self, path: &str) {
        self.change(
            "importSamples",
            json!({ "path": path }),
            "Could not import the sample messages",
        );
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
        // the sample messages of the Structure view, into this folder
        let into = folder.path.clone();
        item(words::IMPORT_SAMPLES, Box::new(move |view| view.import_samples(&into)));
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
        let me = self.me.clone();
        let path = folder.path.clone();
        app.confirm(
            &words::DELETE_FOLDER_TITLE.replace("{name}", &folder.name),
            words::DELETE_FOLDER_TEXT,
            words::DELETE_ACTION,
            move || {
                if let Some(view) = me.upgrade() {
                    view.change("deleteMailbox", json!({ "path": path }), "Could not delete the folder");
                }
            },
        );
    }

    fn empty_outbox(&self) {
        let Some(app) = self.app() else { return };
        let me = self.me.clone();
        app.confirm(
            words::EMPTY_OUTBOX_TITLE,
            words::EMPTY_OUTBOX_TEXT,
            words::EMPTY_OUTBOX_ACTION,
            move || {
                if let Some(view) = me.upgrade() {
                    view.change("emptyOutbox", json!({}), "Could not empty the Outbox");
                }
            },
        );
    }

    /// A dialog with a name field
    fn ask_name(&self, heading: &str, current: &str, verb: &str, done: impl Fn(String) + 'static) {
        if let Some(app) = self.app() {
            app.prompt(heading, None, current, verb, done);
        }
    }
}

/// "Sort by date": the words of the sort button and its menu for a sort key's label
fn sort_label(label: &str) -> String {
    words::SORT_BY.replace("{key}", &label.to_lowercase())
}

/// A remembered divider, or `default` when there is none or it is out of `min..=max`
fn in_range(remembered: Option<i32>, default: i32, min: i32, max: i32) -> i32 {
    remembered
        .filter(|value| (min..=max).contains(value))
        .unwrap_or(default)
}

/// The attachment chips under a widget
fn collect_chips(widget: &gtk::Widget, out: &mut Vec<gtk::MenuButton>) {
    if let Some(chip) = widget.downcast_ref::<gtk::MenuButton>()
        && chip.widget_name().starts_with("attachment-")
    {
        out.push(chip.clone());
    }
    let mut child = widget.first_child();
    while let Some(at) = child {
        collect_chips(&at, out);
        child = at.next_sibling();
    }
}

/// Takes a widget out of the pane or box it is in
fn detach(widget: &gtk::Widget) {
    let Some(parent) = widget.parent() else { return };
    if let Some(paned) = parent.downcast_ref::<gtk::Paned>() {
        if paned.start_child().as_ref() == Some(widget) {
            paned.set_start_child(None::<&gtk::Widget>);
        } else {
            paned.set_end_child(None::<&gtk::Widget>);
        }
    } else if let Some(container) = parent.downcast_ref::<gtk::Box>() {
        container.remove(widget);
    }
}

/// A message by its account, folder and UID
type MessageKey = (String, String, u64);

/// What an item of the folder list's menu (or an attachment's) does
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

/// Every widget of type `T` inside `root`
fn descendants<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Vec<T> {
    let mut found = Vec::new();
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(widget) = widget.downcast_ref::<T>() {
            found.push(widget.clone());
        }
        found.extend(descendants::<T>(&widget));
        child = widget.next_sibling();
    }
    found
}

impl SectionView for MessagesView {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    /// The app's state changed: when Show messages as sent did, the preview shows again
    fn refresh(&self) {
        let Some(app) = self.app() else { return };
        let preferences = app.state.borrow().preferences;
        if self.as_sent.replace(preferences.messages_as_sent) != preferences.messages_as_sent {
            self.show_document();
        }
        // Reading pane and Show folders of the View menu
        let layout = (preferences.reading_pane, preferences.show_folders);
        if self.layout.replace(layout) != layout {
            self.arrange();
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
