//! The Structure editor of the reading pane (docs/structure-view-plan.md): Outline (a row per part: the gutter with
//! the section number, the fold arrow and the problem icon, the indent guides, the type chip and type in its color,
//! encoding and size with a size bar, the details) and Wire (the BODYSTRUCTURE laid out a part per block, colored,
//! with inlay hints that copying leaves out), the Headers tab, and the inspector under them: the part's FETCH names
//! and command with Copy, its content Raw or Decoded (text as text, images as images, the rest as hex, never as a
//! document) and its problems. Selecting a part in one mode selects it in the other. The data comes from the
//! sidecar (structure.rs); messages.rs gives the part content and links the selection with the Message view.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, glib, pango};
use serde_json::Value;

use crate::generated::{ThemeColor, structure_colors as colors, words};
use crate::sections::icon_button;
use crate::structure::{
    Part, Token, TypeColor, WireDoc, descendants, parent, parts, problems_count, total_size, wire_doc,
};

/// Reads a part's content: its section, Decoded or Raw, and what to do with the sidecar's answer
pub type PartReader = Rc<dyn Fn(&str, bool, Box<dyn FnOnce(Result<Value, String>)>)>;

/// Hears the part selected (None for none)
pub type SelectionListener = Rc<dyn Fn(Option<&Part>)>;

thread_local! {
    /// Hints in Wire and the inspector's height, kept while the app runs
    static HINTS: Cell<bool> = const { Cell::new(true) };
    static INSPECTOR_HEIGHT: Cell<i32> = const { Cell::new(240) };
}

/// A theme color as CSS
fn css(color: ThemeColor, dark: bool) -> String {
    format!("#{:06x}", if dark { color.dark } else { color.light })
}

fn type_color(kind: TypeColor) -> ThemeColor {
    match kind {
        TypeColor::Text => colors::TEXT,
        TypeColor::Image => colors::IMAGE,
        TypeColor::AudioVideo => colors::AUDIO_VIDEO,
        TypeColor::Application => colors::APPLICATION,
        TypeColor::Message => colors::MESSAGE,
        TypeColor::Multipart => colors::MULTIPART,
    }
}

fn dark() -> bool {
    adw::StyleManager::default().is_dark()
}

/// The style of the editor: the type colors for chips, bars and labels, the problem color and the indent guides,
/// in the look of the moment
fn style_css(dark: bool) -> String {
    let mut out = String::new();
    for kind in TypeColor::ALL {
        let color = css(type_color(kind), dark);
        out += &format!(
            ".structure .type-{name} {{ color: {color}; }}\n\
             .structure .chip-{name} {{ background-color: {color}; }}\n\
             .structure .bar-{name} {{ background-color: {color}; }}\n",
            name = kind.name()
        );
    }
    out += &format!(".structure .problem {{ color: {}; }}\n", css(colors::PROBLEM, dark));
    out
}

/// One provider for the editor's colors, updated with the look
fn ensure_style() {
    thread_local! {
        static PROVIDER: RefCell<Option<gtk::CssProvider>> = const { RefCell::new(None) };
    }
    PROVIDER.with(|provider| {
        let mut provider = provider.borrow_mut();
        let css_provider = provider.get_or_insert_with(|| {
            let css_provider = gtk::CssProvider::new();
            if let Some(display) = gdk::Display::default() {
                gtk::style_context_add_provider_for_display(
                    &display,
                    &css_provider,
                    gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
                );
            }
            css_provider
        });
        css_provider.load_from_string(&style_css(dark()));
    });
}

/// How narrow the editor is: 0 wide, 1 under 560 px (details on a second line), 2 under 480 (encoding and size too)
type Narrow = u8;

pub struct StructureEditor {
    pub root: adw::BreakpointBin,
    me: Weak<StructureEditor>,
    /// Outline, Wire or Headers
    pub mode: adw::ToggleGroup,
    problems: gtk::Label,
    pub hints: gtk::ToggleButton,
    expand_all: gtk::Button,
    collapse_all: gtk::Button,
    pub copy: gtk::Button,
    search_bar: gtk::SearchBar,
    pub filter: gtk::SearchEntry,
    views: gtk::Stack,
    pub outline: gtk::ListBox,
    pub wire: gtk::TextView,
    wire_gutter: gtk::DrawingArea,
    headers: gtk::ListBox,
    paned: gtk::Paned,
    pub inspector: Inspector,
    /// the parts, the Wire layout, and what the editor shows
    pub parts: RefCell<Vec<Part>>,
    list: RefCell<Value>,
    bodystructure: RefCell<String>,
    doc: RefCell<WireDoc>,
    rows: RefCell<Vec<Option<gtk::ListBoxRow>>>,
    envelope_rows: RefCell<Vec<(usize, gtk::ListBoxRow, Vec<gtk::ListBoxRow>)>>,
    folded: RefCell<HashSet<usize>>,
    envelopes_open: RefCell<HashSet<usize>>,
    pub selected: Cell<Option<usize>>,
    narrow: Cell<Narrow>,
    /// set while the editor sets a selection itself, so the widgets' signals do not answer
    quiet: Cell<bool>,
    reader: RefCell<Option<PartReader>>,
    on_select: RefCell<Option<SelectionListener>>,
    /// the inspector's request, so an older answer does not replace a newer one
    request: Cell<u64>,
}

/// The inspector under the editor: the part, its FETCH names and command, its content and its problems
pub struct Inspector {
    pub root: gtk::Box,
    title: gtk::Label,
    details: gtk::Label,
    fetch: adw::WrapBox,
    pub decoded: adw::ToggleGroup,
    pub content: gtk::Stack,
    pub text: gtk::TextView,
    pub picture: gtk::Picture,
    image_info: gtk::Label,
    hex: gtk::TextView,
    note: gtk::Label,
    truncated: gtk::Label,
    problems: gtk::Box,
    close: gtk::Button,
}

/// A label of the editor
fn label(text: &str, classes: &[&str]) -> gtk::Label {
    gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .css_classes(classes.to_vec())
        .build()
}

/// A text view for content: monospace, read only, wrapping
fn content_view() -> gtk::TextView {
    let view = gtk::TextView::builder()
        .css_classes(["structure-content"])
        .editable(false)
        .cursor_visible(false)
        .wrap_mode(gtk::WrapMode::WordChar)
        .top_margin(8)
        .bottom_margin(8)
        .left_margin(10)
        .right_margin(10)
        .build();
    view.set_monospace(true);
    view
}

/// A button of the editor bar with its words, which become an icon with a tooltip in a narrow pane
fn bar_button(icon: &str, text: &str) -> gtk::Button {
    let button = gtk::Button::builder()
        .child(&adw::ButtonContent::builder().icon_name(icon).label(text).build())
        .tooltip_text(text)
        .valign(gtk::Align::Center)
        .css_classes(["flat"])
        .build();
    crate::a11y::name(&button, text);
    button
}

impl Inspector {
    fn new() -> Inspector {
        let title = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .selectable(true)
            .css_classes(["heading"])
            .build();
        let close = icon_button("window-close-symbolic", "Close the inspector", "");
        let head = gtk::Box::builder().spacing(6).build();
        head.append(&title);
        let details = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .selectable(true)
            .css_classes(["dim-label"])
            .build();
        // the FETCH names and the command, wrapping onto more lines in a narrow pane
        let fetch = adw::WrapBox::builder().child_spacing(12).line_spacing(4).build();
        let decoded = adw::ToggleGroup::builder().valign(gtk::Align::Center).build();
        decoded.add(adw::Toggle::builder().name("raw").label(words::PART_RAW).build());
        decoded.add(
            adw::Toggle::builder()
                .name("decoded")
                .label(words::PART_DECODED)
                .build(),
        );
        decoded.set_active_name(Some("decoded"));
        crate::a11y::name(&decoded, "Content");
        // the head: the part, Raw or Decoded, Close
        head.append(&decoded);
        head.append(&close);
        let text = content_view();
        crate::a11y::name(&text, "Part content");
        let hex = content_view();
        hex.set_wrap_mode(gtk::WrapMode::None);
        crate::a11y::name(&hex, "Part content as hex");
        // the picture at its size, a small one shown at 48 px at least, and what it is under it
        let picture = gtk::Picture::builder()
            .can_shrink(true)
            .content_fit(gtk::ContentFit::Contain)
            .halign(gtk::Align::Start)
            .build();
        crate::a11y::name(&picture, "Part content as a picture");
        let image_info = label("", &["dim-label", "caption"]);
        let image_page = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .margin_top(8)
            .margin_bottom(8)
            .margin_start(10)
            .build();
        image_page.append(&picture);
        image_page.append(&image_info);
        let note = label(words::STRUCTURE_NO_PART, &["dim-label"]);
        note.set_wrap(true);
        let content = gtk::Stack::builder().vhomogeneous(false).build();
        content.add_named(&text, Some("text"));
        content.add_named(&image_page, Some("image"));
        content.add_named(&hex, Some("hex"));
        content.add_named(&note, Some("note"));
        let frame = gtk::Frame::builder().child(&content).build();
        let truncated = label(words::PART_TRUNCATED, &["dim-label", "caption"]);
        truncated.set_visible(false);
        let problems = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .build();
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(8)
            .margin_top(8)
            .margin_bottom(12)
            .margin_start(16)
            .margin_end(12)
            .build();
        root.append(&head);
        root.append(&details);
        root.append(&fetch);
        root.append(&frame);
        root.append(&truncated);
        root.append(&problems);
        crate::a11y::name(&root, "Inspector");
        Inspector {
            root,
            title,
            details,
            fetch,
            decoded,
            content,
            text,
            picture,
            image_info,
            hex,
            note,
            truncated,
            problems,
            close,
        }
    }
}

/// A monospace value with Copy, for the inspector's FETCH names and command
fn copy_chip(value: &str) -> gtk::Box {
    let text = gtk::Label::builder()
        .label(value)
        .selectable(true)
        .wrap(true)
        .wrap_mode(pango::WrapMode::Char)
        .xalign(0.0)
        .css_classes(["monospace"])
        .build();
    let copy = icon_button("edit-copy-symbolic", words::COPY, value);
    let to_copy = value.to_string();
    copy.connect_clicked(move |button| button.clipboard().set_text(&to_copy));
    let chip = gtk::Box::builder().spacing(2).build();
    chip.append(&text);
    chip.append(&copy);
    chip
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn clear_list(list: &gtk::ListBox) {
    while let Some(row) = list.row_at_index(0) {
        list.remove(&row);
    }
}

impl StructureEditor {
    pub fn new() -> Rc<StructureEditor> {
        ensure_style();
        // the bar: the modes and Headers, the problems, then Hints, Expand all, Collapse all, Filter and Copy
        let mode = adw::ToggleGroup::builder().valign(gtk::Align::Center).build();
        for (name, text) in [
            ("outline", words::STRUCTURE_OUTLINE),
            ("wire", words::STRUCTURE_WIRE),
            ("headers", words::STRUCTURE_HEADERS),
        ] {
            mode.add(adw::Toggle::builder().name(name).label(text).tooltip(text).build());
        }
        mode.set_active_name(Some("outline"));
        crate::a11y::name(&mode, "Structure view");
        let problems = gtk::Label::builder()
            .css_classes(["dim-label", "caption"])
            .ellipsize(pango::EllipsizeMode::End)
            .build();
        let spacer = gtk::Box::builder().hexpand(true).build();
        let hints = gtk::ToggleButton::builder()
            .child(
                &adw::ButtonContent::builder()
                    .icon_name("ic-text-bullet-list-tree-symbolic")
                    .label(words::SHOW_HINTS)
                    .build(),
            )
            .tooltip_text(words::SHOW_HINTS)
            .active(HINTS.get())
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .visible(false)
            .build();
        crate::a11y::name(&hints, words::SHOW_HINTS);
        let expand_all = bar_button("pan-down-symbolic", words::EXPAND_ALL);
        let collapse_all = bar_button("pan-end-symbolic", words::COLLAPSE_ALL);
        let find = icon_button("system-search-symbolic", words::STRUCTURE_FILTER, "");
        let copy = bar_button("edit-copy-symbolic", words::COPY_BODYSTRUCTURE);
        let bar = gtk::Box::builder()
            .spacing(4)
            .margin_top(6)
            .margin_bottom(6)
            .margin_start(8)
            .margin_end(6)
            .build();
        bar.append(&mode);
        bar.append(&problems);
        bar.append(&spacer);
        bar.append(&hints);
        bar.append(&expand_all);
        bar.append(&collapse_all);
        bar.append(&find);
        bar.append(&copy);

        let filter = gtk::SearchEntry::builder()
            .placeholder_text(words::STRUCTURE_FILTER)
            .hexpand(true)
            .build();
        crate::a11y::name(&filter, words::STRUCTURE_FILTER);
        // Escape closes it, the find button shows and hides it
        let search_bar = gtk::SearchBar::builder().child(&filter).build();
        search_bar.connect_entry(&filter);
        find.connect_clicked({
            let search_bar = search_bar.clone();
            move |_| search_bar.set_search_mode(!search_bar.is_search_mode())
        });

        // Outline: a row per part
        let outline = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::Single)
            .css_classes(["structure-outline"])
            .build();
        crate::a11y::name(&outline, words::STRUCTURE_OUTLINE);
        let outline_scroll = gtk::ScrolledWindow::builder()
            .child(&outline)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();
        let no_match = adw::StatusPage::builder()
            .description(words::STRUCTURE_NO_MATCH)
            .css_classes(["compact"])
            .build();

        // Wire: the BODYSTRUCTURE as text, the numbers of the parts in a gutter of its own
        let wire = gtk::TextView::builder()
            .css_classes(["structure-wire"])
            .editable(false)
            .cursor_visible(true)
            .wrap_mode(gtk::WrapMode::WordChar)
            .top_margin(8)
            .bottom_margin(8)
            .left_margin(6)
            .right_margin(10)
            .build();
        wire.set_monospace(true);
        crate::a11y::name(&wire, words::STRUCTURE_WIRE);
        let wire_gutter = gtk::DrawingArea::builder().width_request(56).build();
        wire.set_gutter(gtk::TextWindowType::Left, Some(&wire_gutter));
        let wire_scroll = gtk::ScrolledWindow::builder()
            .child(&wire)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();

        let headers = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .valign(gtk::Align::Start)
            .margin_top(6)
            .margin_bottom(18)
            .margin_start(16)
            .margin_end(16)
            .build();
        crate::a11y::name(&headers, words::STRUCTURE_HEADERS);
        let headers_scroll = gtk::ScrolledWindow::builder()
            .child(&headers)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();

        let views = gtk::Stack::builder().vexpand(true).build();
        views.add_named(&outline_scroll, Some("outline"));
        views.add_named(&wire_scroll, Some("wire"));
        views.add_named(&headers_scroll, Some("headers"));
        views.add_named(&no_match, Some("no-match"));

        let inspector = Inspector::new();
        inspector.root.set_visible(false);
        let inspector_scroll = gtk::ScrolledWindow::builder()
            .child(&inspector.root)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .css_classes(["structure-inspector"])
            .build();
        let paned = gtk::Paned::builder()
            .orientation(gtk::Orientation::Vertical)
            .start_child(&views)
            .end_child(&inspector_scroll)
            .resize_end_child(false)
            .shrink_end_child(false)
            .shrink_start_child(false)
            .vexpand(true)
            .build();
        inspector_scroll.set_visible(false);

        let column = gtk::Box::new(gtk::Orientation::Vertical, 0);
        column.add_css_class("structure");
        column.append(&bar);
        column.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        column.append(&search_bar);
        column.append(&paned);
        let root = adw::BreakpointBin::builder()
            .child(&column)
            .width_request(280)
            .height_request(200)
            .build();
        // a narrow pane: the bar's secondary buttons show their icons, the rows put their details on a line of their own
        let snug = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 559px").expect("a condition"));
        let tight = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 479px").expect("a condition"));
        for breakpoint in [&snug, &tight] {
            for button in [&expand_all, &collapse_all, &copy] {
                if let Some(content) = button.child().and_downcast::<adw::ButtonContent>() {
                    breakpoint.add_setter(&content, "label", Some(&"".to_value()));
                }
            }
            if let Some(content) = hints.child().and_downcast::<adw::ButtonContent>() {
                breakpoint.add_setter(&content, "label", Some(&"".to_value()));
            }
        }
        root.add_breakpoint(snug.clone());
        root.add_breakpoint(tight.clone());

        let editor = Rc::new_cyclic(|me| StructureEditor {
            root,
            me: me.clone(),
            mode,
            problems,
            hints,
            expand_all,
            collapse_all,
            copy,
            search_bar,
            filter,
            views,
            outline,
            wire,
            wire_gutter,
            headers,
            paned,
            inspector,
            parts: RefCell::default(),
            list: RefCell::new(Value::Null),
            bodystructure: RefCell::default(),
            doc: RefCell::default(),
            rows: RefCell::default(),
            envelope_rows: RefCell::default(),
            folded: RefCell::default(),
            envelopes_open: RefCell::default(),
            selected: Cell::new(None),
            narrow: Cell::new(0),
            quiet: Cell::new(false),
            reader: RefCell::default(),
            on_select: RefCell::default(),
            request: Cell::new(0),
        });
        editor.wire_up(&snug, &tight);
        editor
    }

    fn weak(&self) -> Weak<StructureEditor> {
        self.me.clone()
    }

    /// The signals and the keys
    fn wire_up(self: &Rc<Self>, snug: &adw::Breakpoint, tight: &adw::Breakpoint) {
        for (breakpoint, level) in [(snug, 1u8), (tight, 2u8)] {
            let weak = self.weak();
            breakpoint.connect_apply(move |_| {
                if let Some(editor) = weak.upgrade() {
                    editor.set_narrow(level);
                }
            });
            let weak = self.weak();
            breakpoint.connect_unapply(move |_| {
                if let Some(editor) = weak.upgrade() {
                    editor.set_narrow(level - 1);
                }
            });
        }
        let weak = self.weak();
        self.mode.connect_active_name_notify(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.show_mode();
            }
        });
        let weak = self.weak();
        self.hints.connect_toggled(move |button| {
            HINTS.set(button.is_active());
            if let Some(editor) = weak.upgrade() {
                editor.fill_wire();
            }
        });
        let weak = self.weak();
        self.expand_all.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.folded.borrow_mut().clear();
                let count = editor.parts.borrow().len();
                editor.envelopes_open.borrow_mut().extend(0..count);
                editor.refold();
            }
        });
        let weak = self.weak();
        self.collapse_all.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                let foldable: Vec<usize> = (0..editor.parts.borrow().len())
                    .filter(|index| editor.foldable(*index))
                    .collect();
                // the top stays open, so its parts show
                editor
                    .folded
                    .borrow_mut()
                    .extend(foldable.into_iter().filter(|index| *index > 0));
                editor.envelopes_open.borrow_mut().clear();
                editor.refold();
            }
        });
        let weak = self.weak();
        self.copy.connect_clicked(move |button| {
            if let Some(editor) = weak.upgrade() {
                button.clipboard().set_text(&editor.bodystructure.borrow());
            }
        });
        let weak = self.weak();
        self.filter.connect_search_changed(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.refold();
            }
        });
        let weak = self.weak();
        self.outline.connect_row_selected(move |_, row| {
            let Some(editor) = weak.upgrade() else { return };
            if editor.quiet.get() {
                return;
            }
            let index = row.and_then(|row| editor.part_of_row(row));
            if index.is_some() {
                editor.select(index, true);
            }
        });
        let weak = self.weak();
        self.outline.connect_row_activated(move |_, row| {
            let Some(editor) = weak.upgrade() else { return };
            if let Some(index) = editor.part_of_row(row) {
                editor.select(Some(index), true);
                editor.open_inspector();
            } else if let Some(message) = editor.envelope_of_row(row) {
                editor.toggle_envelope(message);
            }
        });
        // the inspector: Raw or Decoded, Close; its height is remembered
        let weak = self.weak();
        self.inspector.decoded.connect_active_name_notify(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.load_content();
            }
        });
        let weak = self.weak();
        self.inspector.close.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.close_inspector();
            }
        });
        self.paned.connect_position_notify(|paned| {
            if paned.end_child().is_some_and(|child| child.is_visible()) && paned.height() > 0 {
                INSPECTOR_HEIGHT.set((paned.height() - paned.position()).max(80));
            }
        });
        // Wire: a click selects the part under it, the gutter follows the scroll
        let weak = self.weak();
        self.wire.buffer().connect_mark_set(move |buffer, iter, mark| {
            if mark.name().as_deref() != Some("insert") {
                return;
            }
            let Some(editor) = weak.upgrade() else { return };
            if editor.quiet.get() || buffer.has_selection() {
                return;
            }
            if let Some(index) = editor.part_at(iter.offset() as usize) {
                editor.select(Some(index), false);
            }
        });
        let weak = self.weak();
        self.wire_gutter.set_draw_func(move |area, cairo, width, _| {
            if let Some(editor) = weak.upgrade() {
                editor.draw_gutter(area, cairo, width);
            }
        });
        if let Some(adjustment) = self.wire.vadjustment() {
            let gutter = self.wire_gutter.clone();
            adjustment.connect_value_changed(move |_| gutter.queue_draw());
        }
        // a copy of Wire leaves the hints out; with nothing selected it copies the part's slice
        let weak = self.weak();
        self.wire.connect_copy_clipboard(move |view| {
            let Some(editor) = weak.upgrade() else { return };
            view.stop_signal_emission_by_name("copy-clipboard");
            let text = editor.wire_selection().unwrap_or_else(|| editor.selected_wire());
            view.clipboard().set_text(&text);
        });
        let weak = self.weak();
        adw::StyleManager::default().connect_dark_notify(move |_| {
            ensure_style();
            if let Some(editor) = weak.upgrade() {
                editor.fill_wire();
            }
        });
        self.add_keys();
    }

    /// The keys: Left and Right fold, Mod+C copies the part's slice, Mod+F filters, Mod+1 and Mod+2 switch modes
    fn add_keys(self: &Rc<Self>) {
        let key = |trigger: &str, act: fn(&StructureEditor) -> bool| {
            let weak = self.weak();
            gtk::Shortcut::new(
                gtk::ShortcutTrigger::parse_string(trigger),
                Some(gtk::CallbackAction::new(move |_, _| {
                    if weak.upgrade().is_some_and(|editor| act(&editor)) {
                        glib::Propagation::Stop
                    } else {
                        glib::Propagation::Proceed
                    }
                })),
            )
        };
        let outline_keys = gtk::ShortcutController::new();
        outline_keys.add_shortcut(key("Left", |editor| editor.fold_selected(true)));
        outline_keys.add_shortcut(key("Right", |editor| editor.fold_selected(false)));
        outline_keys.add_shortcut(key("<Control>c", |editor| {
            let text = editor.selected_wire();
            editor.outline.clipboard().set_text(&text);
            true
        }));
        self.outline.add_controller(outline_keys);
        let keys = gtk::ShortcutController::new();
        keys.add_shortcut(key("<Control>f", |editor| {
            editor.search_bar.set_search_mode(true);
            editor.filter.grab_focus();
            true
        }));
        keys.add_shortcut(key("<Control>1", |editor| {
            editor.mode.set_active_name(Some("outline"));
            true
        }));
        keys.add_shortcut(key("<Control>2", |editor| {
            editor.mode.set_active_name(Some("wire"));
            true
        }));
        self.root.add_controller(keys);
    }

    /// The content of the inspector comes from here (messages.rs calls messagePart)
    pub fn set_reader(&self, reader: PartReader) {
        self.reader.replace(Some(reader));
    }

    /// Hears the part selected, for the links with the Message view
    pub fn on_select(&self, listener: SelectionListener) {
        self.on_select.replace(Some(listener));
    }

    /// Shows a messageStructure answer; Value::Null shows nothing
    pub fn show(&self, structure: &Value) {
        let parts = parts(structure);
        self.problems.set_label(&problems_count(&parts));
        self.problems.set_tooltip_text(Some(words::STRUCTURE_PROBLEMS_TITLE));
        self.parts.replace(parts);
        self.list.replace(structure.get("list").cloned().unwrap_or(Value::Null));
        self.bodystructure.replace(
            structure
                .get("bodystructure")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
        );
        // an embedded message's parts start folded open, its envelope folded
        self.folded.borrow_mut().clear();
        self.envelopes_open.borrow_mut().clear();
        self.selected.set(None);
        self.fill_outline();
        self.fill_wire();
        self.fill_headers(structure);
        self.show_inspector_part();
        self.show_mode();
    }

    fn show_mode(&self) {
        let mode = self
            .mode
            .active_name()
            .map_or_else(|| "outline".to_string(), |name| name.to_string());
        self.hints.set_visible(mode == "wire");
        let parts_view = mode != "headers";
        self.expand_all.set_visible(mode == "outline");
        self.collapse_all.set_visible(mode == "outline");
        if let Some(child) = self.paned.end_child() {
            child.set_visible(parts_view && self.inspector.root.is_visible());
        }
        if mode == "outline" && self.visible_parts() == 0 && !self.parts.borrow().is_empty() {
            self.views.set_visible_child_name("no-match");
        } else {
            self.views.set_visible_child_name(&mode);
        }
        if mode == "wire" {
            self.mark_wire_selection();
        }
    }

    /// The mode shown: outline, wire or headers
    pub fn mode_name(&self) -> String {
        self.mode
            .active_name()
            .map_or_else(|| "outline".to_string(), |name| name.to_string())
    }

    fn set_narrow(&self, level: Narrow) {
        if self.narrow.replace(level) != level {
            self.fill_outline();
        }
    }

    /// The keys' actions, for the UI test
    #[cfg(feature = "e2e")]
    pub fn fold_selected_for_test(&self, fold: bool) {
        self.fold_selected(fold);
    }

    #[cfg(feature = "e2e")]
    pub fn expand_all_for_test(&self) {
        self.expand_all.emit_clicked();
    }

    #[cfg(feature = "e2e")]
    pub fn close_inspector_for_test(&self) {
        self.close_inspector();
    }

    // Outline

    fn foldable(&self, index: usize) -> bool {
        let parts = self.parts.borrow();
        parts
            .get(index)
            .is_some_and(|part| (part.multipart() || part.message()) && !descendants(&parts, index).is_empty())
    }

    /// The rows of the parts, and an Envelope row with its fields under every embedded message
    fn fill_outline(&self) {
        self.quiet.set(true);
        clear_list(&self.outline);
        let parts = self.parts.borrow();
        let total = total_size(&parts);
        let gutter = parts
            .iter()
            .map(|part| part.number.chars().count())
            .max()
            .unwrap_or(1)
            .max(1) as i32;
        let mut rows = Vec::new();
        let mut envelopes = Vec::new();
        for (index, part) in parts.iter().enumerate() {
            let row = self.part_row(index, part, total, gutter);
            self.outline.append(&row);
            rows.push(Some(row));
            if part.message() && !part.envelope.is_empty() {
                let head = self.envelope_row(index, part, gutter);
                self.outline.append(&head);
                let fields: Vec<gtk::ListBoxRow> = part
                    .envelope
                    .iter()
                    .map(|(name, value)| field_row(name, value.as_deref(), part.depth + 2, gutter))
                    .collect();
                for field in &fields {
                    self.outline.append(field);
                }
                envelopes.push((index, head, fields));
            }
        }
        drop(parts);
        self.rows.replace(rows);
        self.envelope_rows.replace(envelopes);
        self.quiet.set(false);
        self.refold();
        self.mark_outline_selection();
    }

    /// A part's row: the gutter (number, fold arrow, problem), the indent guides, the type chip and type, the
    /// encoding and size with its bar, the details
    fn part_row(&self, index: usize, part: &Part, total: u64, gutter: i32) -> gtk::ListBoxRow {
        let narrow = self.narrow.get();
        let line = gtk::Box::builder().spacing(6).build();
        line.append(&self.gutter(index, part, gutter));
        line.append(&guides(part.depth));
        let color = part.color();
        let chip = gtk::Box::builder()
            .width_request(10)
            .height_request(10)
            .valign(gtk::Align::Center)
            .css_classes(["structure-chip", &format!("chip-{}", color.name())])
            .build();
        line.append(&chip);
        let kind = label(&part.kind, &["structure-type", &format!("type-{}", color.name())]);
        kind.set_ellipsize(pango::EllipsizeMode::End);
        line.append(&kind);
        let measures = self.measures(part, total);
        let details = label(&part.details, &["dim-label"]);
        details.set_ellipsize(pango::EllipsizeMode::End);
        details.set_hexpand(true);
        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .hexpand(true)
            .build();
        match narrow {
            0 => {
                line.append(&measures);
                line.append(&details);
                column.append(&line);
            }
            1 => {
                kind.set_hexpand(true);
                line.append(&measures);
                column.append(&line);
                column.append(&indented(&details, gutter, part.depth));
            }
            _ => {
                kind.set_hexpand(true);
                column.append(&line);
                let second = gtk::Box::builder().spacing(6).build();
                second.append(&measures);
                second.append(&details);
                column.append(&indented(&second, gutter, part.depth));
            }
        }
        let row = gtk::ListBoxRow::builder().child(&column).build();
        row.set_widget_name(&format!("part-{index}"));
        crate::a11y::name(&row, &part.spoken());
        row
    }

    /// The gutter of a row: the section number dim and right-aligned, the fold arrow, the problem icon
    fn gutter(&self, index: usize, part: &Part, chars: i32) -> gtk::Box {
        let gutter = gtk::Box::builder().spacing(2).build();
        let number = gtk::Label::builder()
            .label(&part.number)
            .width_chars(chars)
            .xalign(1.0)
            .css_classes(["dim-label", "monospace", "structure-number"])
            .build();
        gutter.append(&number);
        if self.foldable(index) {
            let arrow = gtk::Button::builder()
                .icon_name("pan-down-symbolic")
                .valign(gtk::Align::Center)
                .css_classes(["flat", "structure-fold"])
                .build();
            crate::a11y::name(&arrow, &format!("Fold {}", part.kind));
            let weak = self.weak();
            arrow.connect_clicked(move |_| {
                if let Some(editor) = weak.upgrade() {
                    editor.toggle_fold(index);
                }
            });
            gutter.append(&arrow);
        } else {
            gutter.append(&gtk::Box::builder().width_request(24).build());
        }
        let problem = part
            .problems
            .iter()
            .find(|problem| problem.warning())
            .or(part.problems.first());
        let icon = gtk::Image::builder().pixel_size(14).width_request(16).build();
        if let Some(problem) = problem {
            icon.set_icon_name(Some(if problem.warning() {
                "dialog-warning-symbolic"
            } else {
                "dialog-information-symbolic"
            }));
            icon.add_css_class("problem");
            let all: Vec<String> = part
                .problems
                .iter()
                .map(|problem| format!("{}: {}", problem.level_word(), problem.text()))
                .collect();
            icon.set_tooltip_text(Some(&all.join("\n")));
        }
        gutter.append(&icon);
        gutter
    }

    /// Encoding and size, with a thin bar of the size against the whole message (none for multiparts)
    fn measures(&self, part: &Part, total: u64) -> gtk::Box {
        let measures = gtk::Box::builder().spacing(6).build();
        if part.multipart() {
            return measures;
        }
        // a column the encodings line up in, a long one cut short (its whole name in the tooltip)
        let encoding = label(part.encoding.as_deref().unwrap_or(""), &["dim-label", "caption"]);
        encoding.set_width_chars(10);
        encoding.set_max_width_chars(10);
        encoding.set_ellipsize(pango::EllipsizeMode::End);
        encoding.set_tooltip_text(part.encoding.as_deref());
        measures.append(&encoding);
        let size = part.size.unwrap_or(0);
        let text = label(&glib::format_size(size), &["numeric", "caption"]);
        text.set_width_chars(8);
        text.set_xalign(1.0);
        measures.append(&text);
        let track = gtk::Box::builder()
            .width_request(48)
            .height_request(4)
            .valign(gtk::Align::Center)
            .css_classes(["structure-track"])
            .build();
        let width = ((size as f64 / total as f64) * 48.0).round().clamp(2.0, 48.0) as i32;
        track.append(
            &gtk::Box::builder()
                .width_request(width)
                .css_classes(["structure-bar", &format!("bar-{}", part.color().name())])
                .build(),
        );
        measures.append(&track);
        measures
    }

    fn envelope_row(&self, message: usize, part: &Part, gutter: i32) -> gtk::ListBoxRow {
        let line = gtk::Box::builder().spacing(6).build();
        let gutter_box = gtk::Box::builder().spacing(2).build();
        gutter_box.append(&gtk::Label::builder().width_chars(gutter).build());
        let arrow = gtk::Button::builder()
            .icon_name("pan-end-symbolic")
            .valign(gtk::Align::Center)
            .css_classes(["flat", "structure-fold"])
            .build();
        crate::a11y::name(&arrow, "Fold the envelope");
        let weak = self.weak();
        arrow.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.toggle_envelope(message);
            }
        });
        gutter_box.append(&arrow);
        gutter_box.append(&gtk::Box::builder().width_request(16).build());
        line.append(&gutter_box);
        line.append(&guides(part.depth + 1));
        line.append(&label(words_envelope(), &["dim-label", "heading"]));
        let row = gtk::ListBoxRow::builder().child(&line).build();
        row.set_widget_name(&format!("envelope-{message}"));
        crate::a11y::name(&row, &format!("{} of {}", words_envelope(), part.number));
        row
    }

    fn part_of_row(&self, row: &gtk::ListBoxRow) -> Option<usize> {
        row.widget_name().strip_prefix("part-")?.parse().ok()
    }

    fn envelope_of_row(&self, row: &gtk::ListBoxRow) -> Option<usize> {
        row.widget_name().strip_prefix("envelope-")?.parse().ok()
    }

    fn toggle_fold(&self, index: usize) {
        {
            let mut folded = self.folded.borrow_mut();
            if !folded.remove(&index) {
                folded.insert(index);
            }
        }
        self.refold();
    }

    fn toggle_envelope(&self, message: usize) {
        {
            let mut open = self.envelopes_open.borrow_mut();
            if !open.remove(&message) {
                open.insert(message);
            }
        }
        self.refold();
    }

    /// Left folds the part selected (or goes to its parent), Right unfolds it
    fn fold_selected(&self, fold: bool) -> bool {
        let Some(index) = self.selected.get() else { return false };
        let foldable = self.foldable(index);
        let folded = self.folded.borrow().contains(&index);
        if fold {
            if foldable && !folded {
                self.toggle_fold(index);
            } else if let Some(up) = parent(&self.parts.borrow(), index) {
                self.select(Some(up), true);
            }
        } else if foldable && folded {
            self.toggle_fold(index);
        }
        true
    }

    /// Shows the rows the folds and the filter leave, and the arrows as they are
    fn refold(&self) {
        let parts = self.parts.borrow();
        let folded = self.folded.borrow();
        let filter = self.filter.text().to_string();
        let mut hidden = vec![false; parts.len()];
        for index in folded.iter() {
            if *index < parts.len() {
                for under in descendants(&parts, *index) {
                    hidden[under] = true;
                }
            }
        }
        // the filter keeps the parts it finds and the parts they are in
        let mut found = vec![filter.trim().is_empty(); parts.len()];
        if !filter.trim().is_empty() {
            for (index, part) in parts.iter().enumerate() {
                if part.matches(&filter) {
                    found[index] = true;
                    let mut at = parent(&parts, index);
                    while let Some(up) = at {
                        found[up] = true;
                        at = parent(&parts, up);
                    }
                }
            }
        }
        for (index, row) in self.rows.borrow().iter().enumerate() {
            let Some(row) = row else { continue };
            row.set_visible(!hidden[index] && found[index]);
            if let Some(arrow) = descendant_fold(row) {
                arrow.set_icon_name(if folded.contains(&index) {
                    "pan-end-symbolic"
                } else {
                    "pan-down-symbolic"
                });
            }
        }
        let open = self.envelopes_open.borrow();
        for (message, head, fields) in self.envelope_rows.borrow().iter() {
            let shown = !hidden[*message] && !folded.contains(message) && found[*message] && filter.trim().is_empty();
            head.set_visible(shown);
            if let Some(arrow) = descendant_fold(head) {
                arrow.set_icon_name(if open.contains(message) {
                    "pan-down-symbolic"
                } else {
                    "pan-end-symbolic"
                });
            }
            for field in fields {
                field.set_visible(shown && open.contains(message));
            }
        }
        drop((parts, folded, open));
        if self.mode_name() == "outline" {
            self.show_mode();
        }
    }

    fn visible_parts(&self) -> usize {
        self.rows
            .borrow()
            .iter()
            .flatten()
            .filter(|row| row.is_visible())
            .count()
    }

    // Selection

    /// Selects a part (None for none) in both modes, tells the Message view, and fills the inspector
    pub fn select(&self, index: Option<usize>, from_outline: bool) {
        if self.selected.replace(index) == index {
            return;
        }
        if !from_outline {
            self.mark_outline_selection();
        }
        self.mark_wire_selection();
        self.show_inspector_part();
        let listener = self.on_select.borrow().clone();
        if let Some(listener) = listener {
            let parts = self.parts.borrow();
            listener(index.and_then(|index| parts.get(index)));
        }
    }

    /// Selects the part of an attachment, by its file name (from the Message view)
    pub fn select_file(&self, file: &str) {
        let index = self
            .parts
            .borrow()
            .iter()
            .position(|part| part.filename.as_deref() == Some(file));
        if let Some(index) = index {
            // its folds open, so its row shows
            let mut at = parent(&self.parts.borrow(), index);
            while let Some(up) = at {
                self.folded.borrow_mut().remove(&up);
                at = parent(&self.parts.borrow(), up);
            }
            self.refold();
            self.select(Some(index), false);
        }
    }

    fn mark_outline_selection(&self) {
        self.quiet.set(true);
        let row = self
            .selected
            .get()
            .and_then(|index| self.rows.borrow().get(index).cloned().flatten());
        self.outline.select_row(row.as_ref());
        self.quiet.set(false);
    }

    /// The part under a char offset of Wire: the innermost whose brackets hold it
    fn part_at(&self, offset: usize) -> Option<usize> {
        self.doc
            .borrow()
            .parts
            .iter()
            .filter(|place| place.open <= offset && offset <= place.close)
            .min_by_key(|place| place.close - place.open)
            .map(|place| place.part)
    }

    /// The brackets of the part selected, highlighted, and the part in view
    fn mark_wire_selection(&self) {
        let buffer = self.wire.buffer();
        buffer.remove_tag_by_name("bracket-match", &buffer.start_iter(), &buffer.end_iter());
        let Some(index) = self.selected.get() else {
            self.wire_gutter.queue_draw();
            return;
        };
        let place = self
            .doc
            .borrow()
            .parts
            .iter()
            .find(|place| place.part == index)
            .cloned();
        if let Some(place) = place {
            for offset in [place.open, place.close] {
                let start = buffer.iter_at_offset(offset as i32);
                let end = buffer.iter_at_offset(offset as i32 + 1);
                buffer.apply_tag_by_name("bracket-match", &start, &end);
            }
            if self.mode_name() == "wire" {
                let mut at = buffer.iter_at_offset(place.open as i32);
                self.wire.scroll_to_iter(&mut at, 0.1, false, 0.0, 0.0);
            }
        }
        self.wire_gutter.queue_draw();
    }

    /// The part selected's slice of the BODYSTRUCTURE, what Mod+C copies
    pub fn selected_wire(&self) -> String {
        self.selected
            .get()
            .and_then(|index| self.parts.borrow().get(index).and_then(|part| part.wire.clone()))
            .unwrap_or_else(|| self.bodystructure.borrow().clone())
    }

    /// The text selected in Wire without its hints, None without a selection
    fn wire_selection(&self) -> Option<String> {
        let buffer = self.wire.buffer();
        let (start, end) = buffer.selection_bounds()?;
        let hint = buffer.tag_table().lookup("hint");
        let mut out = String::new();
        let mut at = start;
        while at < end {
            let mut next = at;
            if !next.forward_to_tag_toggle(hint.as_ref()) || next > end {
                next = end;
            }
            let in_hint = hint.as_ref().is_some_and(|hint| at.has_tag(hint));
            if !in_hint {
                out.push_str(&buffer.text(&at, &next, false));
            }
            at = next;
        }
        Some(out)
    }

    // Wire

    /// The tags of Wire in the look of the moment
    fn wire_tags(&self) {
        let dark = dark();
        let table = self.wire.buffer().tag_table();
        let tag = |name: &str| {
            table.lookup(name).unwrap_or_else(|| {
                let tag = gtk::TextTag::new(Some(name));
                table.add(&tag);
                tag
            })
        };
        for kind in TypeColor::ALL {
            tag(&format!("type-{}", kind.name())).set_foreground(Some(&css(type_color(kind), dark)));
        }
        tag("number").set_foreground(Some(&css(colors::NUMBER, dark)));
        tag("nil").set_foreground(Some(&css(colors::NIL, dark)));
        let hint = tag("hint");
        hint.set_foreground(Some(&css(colors::HINT, dark)));
        hint.set_style(pango::Style::Italic);
        tag("bracket");
        let accent = adw::StyleManager::default().accent_color_rgba();
        let alpha = if dark {
            colors::BRACKET.dark
        } else {
            colors::BRACKET.light
        };
        tag("bracket-match").set_background_rgba(Some(&gdk::RGBA::new(
            accent.red(),
            accent.green(),
            accent.blue(),
            alpha as f32,
        )));
    }

    fn fill_wire(&self) {
        self.wire_tags();
        let doc = wire_doc(&self.list.borrow(), &self.parts.borrow(), self.hints.is_active());
        self.quiet.set(true);
        let buffer = self.wire.buffer();
        buffer.set_text("");
        for (text, token) in &doc.runs {
            let mut end = buffer.end_iter();
            let name = match token {
                Token::Plain => None,
                Token::Bracket => Some("bracket".to_string()),
                Token::Number => Some("number".to_string()),
                Token::Nil => Some("nil".to_string()),
                Token::Type(kind) => Some(format!("type-{}", kind.name())),
                Token::Hint => Some("hint".to_string()),
            };
            match name {
                Some(name) => buffer.insert_with_tags_by_name(&mut end, text, &[&name]),
                None => buffer.insert(&mut end, text),
            }
        }
        // a wrapped line goes on two columns in from its own indent, so the blocks keep their shape
        let column = self.wire.create_pango_layout(Some("0")).pixel_size().0;
        let table = buffer.tag_table();
        for line in 0..buffer.line_count() {
            let Some(start) = buffer.iter_at_line(line) else {
                continue;
            };
            let mut end = start;
            end.forward_to_line_end();
            let text = buffer.text(&start, &end, false);
            let spaces = text.len() - text.trim_start_matches(' ').len();
            let name = format!("wrap-{spaces}");
            let tag = table.lookup(&name).unwrap_or_else(|| {
                let tag = gtk::TextTag::new(Some(&name));
                table.add(&tag);
                tag
            });
            tag.set_indent(-(((spaces + 2) as i32) * column));
            buffer.apply_tag(&tag, &start, &end);
        }
        buffer.place_cursor(&buffer.start_iter());
        self.doc.replace(doc);
        self.quiet.set(false);
        self.mark_wire_selection();
    }

    /// The Wire gutter: a part's number on the line of its opening bracket, a faint rule where the part runs, the
    /// selected part's rule stronger
    fn draw_gutter(&self, area: &gtk::DrawingArea, cairo: &gtk::cairo::Context, width: i32) {
        let doc = self.doc.borrow();
        let parts = self.parts.borrow();
        let buffer = self.wire.buffer();
        let color = area.color();
        // the numbers in the monospace font at the text's size
        let font = monospace_font();
        let size = f64::from(font.size()) / f64::from(pango::SCALE) * 96.0 / 72.0;
        cairo.select_font_face(
            font.family().as_deref().unwrap_or("monospace"),
            gtk::cairo::FontSlant::Normal,
            gtk::cairo::FontWeight::Normal,
        );
        cairo.set_font_size(if size > 0.0 { size * 0.9 } else { 12.0 });
        let ascent = cairo.font_extents().map_or(10.0, |extents| extents.ascent());
        for place in &doc.parts {
            let Some(part) = parts.get(place.part) else { continue };
            let open = buffer.iter_at_offset(place.open as i32);
            let close = buffer.iter_at_offset(place.close as i32);
            let (top, _) = self.wire.line_yrange(&open);
            let (bottom_top, bottom_height) = self.wire.line_yrange(&close);
            let (_, y_top) = self.wire.buffer_to_window_coords(gtk::TextWindowType::Left, 0, top);
            let (_, y_bottom) =
                self.wire
                    .buffer_to_window_coords(gtk::TextWindowType::Left, 0, bottom_top + bottom_height);
            let selected = self.selected.get() == Some(place.part);
            // the rule on the gutter's edge
            cairo.set_source_rgba(
                color.red() as f64,
                color.green() as f64,
                color.blue() as f64,
                if selected { 0.6 } else { 0.12 },
            );
            cairo.rectangle(
                (width - 3) as f64,
                (y_top + 2) as f64,
                if selected { 2.0 } else { 1.0 },
                (y_bottom - y_top - 4).max(1) as f64,
            );
            let _ = cairo.fill();
            if part.number.is_empty() {
                continue;
            }
            let text_width = cairo
                .text_extents(&part.number)
                .map_or(0.0, |extents| extents.x_advance());
            cairo.set_source_rgba(color.red() as f64, color.green() as f64, color.blue() as f64, 0.55);
            cairo.move_to(f64::from(width - 8) - text_width, f64::from(y_top) + ascent + 1.0);
            let _ = cairo.show_text(&part.number);
        }
    }

    // Headers

    fn fill_headers(&self, structure: &Value) {
        clear_list(&self.headers);
        for field in structure.get("headers").and_then(Value::as_array).into_iter().flatten() {
            let text = |key: &str| field.get(key).and_then(Value::as_str).unwrap_or("").to_string();
            let row = adw::ActionRow::builder()
                .title(glib::markup_escape_text(&text("name")))
                .subtitle(glib::markup_escape_text(&text("value")))
                .build();
            row.add_css_class("property");
            row.set_subtitle_selectable(true);
            self.headers.append(&row);
        }
    }

    // The inspector

    pub fn open_inspector(&self) {
        self.inspector.root.set_visible(true);
        if let Some(child) = self.paned.end_child() {
            child.set_visible(true);
        }
        let height = self.paned.height();
        if height > 0 {
            self.paned.set_position((height - INSPECTOR_HEIGHT.get()).max(80));
        } else {
            // not allocated yet: once it is
            let paned = self.paned.clone();
            glib::idle_add_local_once(move || {
                let height = paned.height();
                if height > 0 {
                    paned.set_position((height - INSPECTOR_HEIGHT.get()).max(80));
                }
            });
        }
        self.show_inspector_part();
    }

    fn close_inspector(&self) {
        self.inspector.root.set_visible(false);
        if let Some(child) = self.paned.end_child() {
            child.set_visible(false);
        }
    }

    pub fn inspector_open(&self) -> bool {
        self.inspector.root.is_visible()
    }

    /// The inspector for the part selected: what it is, how to fetch it, its content and its problems
    fn show_inspector_part(&self) {
        if !self.inspector_open() {
            return;
        }
        let inspector = &self.inspector;
        while let Some(child) = inspector.fetch.first_child() {
            inspector.fetch.remove(&child);
        }
        clear_box(&inspector.problems);
        let part = self
            .selected
            .get()
            .and_then(|index| self.parts.borrow().get(index).cloned());
        let Some(part) = part else {
            inspector.title.set_label(words::STRUCTURE_NO_PART);
            inspector.details.set_label("");
            inspector.decoded.set_visible(false);
            inspector.content.set_visible(false);
            inspector.truncated.set_visible(false);
            return;
        };
        let number = if part.number.is_empty() {
            part.section.clone()
        } else {
            part.number.clone()
        };
        inspector.title.set_label(&format!("{number}  {}", part.kind));
        inspector.details.set_label(&part.details);
        inspector.details.set_visible(!part.details.is_empty());
        for name in &part.fetch {
            inspector.fetch.append(&copy_chip(name));
        }
        if let Some(command) = &part.command {
            inspector.fetch.append(&copy_chip(command));
        }
        let heading = label(words::STRUCTURE_PROBLEMS_TITLE, &["heading"]);
        inspector.problems.append(&heading);
        if part.problems.is_empty() {
            inspector
                .problems
                .append(&label(words::STRUCTURE_NO_PROBLEMS, &["dim-label"]));
        }
        for problem in &part.problems {
            let line = gtk::Box::builder().spacing(6).build();
            let icon = gtk::Image::from_icon_name(if problem.warning() {
                "dialog-warning-symbolic"
            } else {
                "dialog-information-symbolic"
            });
            icon.add_css_class("problem");
            line.append(&icon);
            let words_label = label(&format!("{}: {}", problem.level_word(), problem.text()), &[]);
            words_label.set_wrap(true);
            line.append(&words_label);
            inspector.problems.append(&line);
        }
        inspector.decoded.set_visible(true);
        inspector.content.set_visible(true);
        self.load_content();
    }

    /// The part's content, Raw or Decoded, from the sidecar
    fn load_content(&self) {
        let Some(part) = self
            .selected
            .get()
            .and_then(|index| self.parts.borrow().get(index).cloned())
        else {
            return;
        };
        if !self.inspector_open() {
            return;
        }
        let Some(reader) = self.reader.borrow().clone() else {
            return;
        };
        let decoded = self.inspector.decoded.active_name().as_deref() == Some("decoded");
        let request = self.request.get() + 1;
        self.request.set(request);
        let weak = self.weak();
        reader(
            &part.section,
            decoded,
            Box::new(move |reply| {
                let Some(editor) = weak.upgrade() else { return };
                if editor.request.get() == request {
                    editor.show_content(reply);
                }
            }),
        );
    }

    /// Shows messagePart's answer: text as text, an image as a picture, the rest as hex; never as a document
    fn show_content(&self, reply: Result<Value, String>) {
        let inspector = &self.inspector;
        let answer = match reply {
            Ok(answer) => answer,
            Err(error) => {
                inspector.note.set_label(&error);
                inspector.content.set_visible_child_name("note");
                inspector.truncated.set_visible(false);
                return;
            }
        };
        inspector
            .truncated
            .set_visible(answer.get("truncated").and_then(Value::as_bool).unwrap_or(false));
        let text = |key: &str| answer.get(key).and_then(Value::as_str).unwrap_or("");
        match text("kind") {
            "image" => {
                let octets = glib::base64_decode(text("base64"));
                let length = octets.len() as u64;
                match gdk::Texture::from_bytes(&glib::Bytes::from_owned(octets)) {
                    Ok(texture) => {
                        inspector.picture.set_paintable(Some(&texture));
                        // its size, kept in proportion: 48 px at least, 320 by 240 at most
                        let (width, height) = (texture.width().max(1) as f64, texture.height().max(1) as f64);
                        let scale = (48.0 / width.min(height))
                            .max(1.0)
                            .min(320.0 / width)
                            .min(240.0 / height);
                        inspector
                            .picture
                            .set_size_request((width * scale) as i32, (height * scale) as i32);
                        inspector.image_info.set_label(&format!(
                            "{}, {} x {} px, {}",
                            text("imageType"),
                            texture.width(),
                            texture.height(),
                            glib::format_size(length)
                        ));
                        inspector.content.set_visible_child_name("image");
                    }
                    Err(error) => {
                        inspector.note.set_label(&error.to_string());
                        inspector.content.set_visible_child_name("note");
                    }
                }
            }
            "hex" => {
                let rows: Vec<String> = answer
                    .get("rows")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .map(|row| {
                        let offset = row.get("offset").and_then(Value::as_u64).unwrap_or(0);
                        let hex = row.get("hex").and_then(Value::as_str).unwrap_or("");
                        let printable = row.get("text").and_then(Value::as_str).unwrap_or("");
                        format!("{offset:08x}  {hex:<47}  {printable}")
                    })
                    .collect();
                if rows.is_empty() {
                    inspector.note.set_label(words::PART_EMPTY);
                    inspector.content.set_visible_child_name("note");
                } else {
                    inspector.hex.buffer().set_text(&rows.join("\n"));
                    inspector.content.set_visible_child_name("hex");
                }
            }
            _ => {
                let content = text("text");
                if content.is_empty() {
                    inspector.note.set_label(words::PART_EMPTY);
                    inspector.content.set_visible_child_name("note");
                } else {
                    inspector.text.buffer().set_text(content);
                    inspector.content.set_visible_child_name("text");
                }
            }
        }
    }
}

/// The heading of an embedded message's envelope rows
fn words_envelope() -> &'static str {
    "Envelope"
}

/// An envelope field's row: its label and value (NIL dim)
fn field_row(name: &str, value: Option<&str>, depth: usize, gutter: i32) -> gtk::ListBoxRow {
    let line = gtk::Box::builder().spacing(6).build();
    line.append(&gtk::Box::builder().width_request(gutter * 8 + 46).build());
    line.append(&guides(depth));
    let name_label = label(name, &["dim-label"]);
    name_label.set_width_chars(12);
    line.append(&name_label);
    let value_label = label(
        value.unwrap_or("NIL"),
        if value.is_some() { &[] } else { &["dim-label"] },
    );
    value_label.set_ellipsize(pango::EllipsizeMode::End);
    value_label.set_hexpand(true);
    value_label.set_selectable(true);
    line.append(&value_label);
    let row = gtk::ListBoxRow::builder().child(&line).build();
    row.set_widget_name("envelope-field");
    crate::a11y::name(&row, &format!("{name}, {}", value.unwrap_or("NIL")));
    row
}

/// The indent guides: a thin line per level
fn guides(depth: usize) -> gtk::Box {
    let guides = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    for _ in 0..depth {
        guides.append(
            &gtk::Box::builder()
                .width_request(12)
                .css_classes(["structure-guide"])
                .build(),
        );
    }
    guides
}

/// A second line of a row, under the type: past the gutter and the guides
fn indented(child: &impl IsA<gtk::Widget>, gutter: i32, depth: usize) -> gtk::Box {
    let line = gtk::Box::builder().spacing(6).build();
    line.append(&gtk::Box::builder().width_request(gutter * 8 + 46).build());
    line.append(&guides(depth));
    line.append(&gtk::Box::builder().width_request(10).build());
    line.append(child);
    line
}

/// The fold arrow of a row, if it has one
fn descendant_fold(row: &gtk::ListBoxRow) -> Option<gtk::Button> {
    fn find(widget: &gtk::Widget) -> Option<gtk::Button> {
        if widget.has_css_class("structure-fold") {
            return widget.downcast_ref::<gtk::Button>().cloned();
        }
        let mut child = widget.first_child();
        while let Some(at) = child {
            if let Some(found) = find(&at) {
                return Some(found);
            }
            child = at.next_sibling();
        }
        None
    }
    find(row.upcast_ref())
}

/// The desktop's monospace font, for the Wire gutter's numbers
fn monospace_font() -> pango::FontDescription {
    pango::FontDescription::from_string(&adw::StyleManager::default().monospace_font_name())
}
