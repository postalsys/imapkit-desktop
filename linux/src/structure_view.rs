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
    Part, Problem, TypeColor, WireLine, WireText, image_caption, parts, problem_list, problems_count, wire_lines,
    wire_text, without_joiners,
};

/// Reads a part's content: its section, Decoded or Raw, and what to do with the sidecar's answer
pub type PartReader = Rc<dyn Fn(&str, bool, Box<dyn FnOnce(Result<Value, String>)>)>;

/// Hears the part selected (None for none)
pub type SelectionListener = Rc<dyn Fn(Option<&Part>)>;

thread_local! {
    /// Hints in Wire and the inspector's height, kept while the app runs
    static HINTS: Cell<bool> = const { Cell::new(true) };
    static INSPECTOR_HEIGHT: Cell<i32> = const { Cell::new(300) };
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
    out += &format!(".structure .structure-nil {{ color: {}; }}\n", css(colors::NIL, dark));
    // a decoded picture on a checkerboard, so transparency shows: light squares in the light look, dark in the dark
    let (base, square) = if dark {
        ("#2a2a2e", "#3a3a3f")
    } else {
        ("#ffffff", "#d6d6d6")
    };
    out += &format!(
        ".structure .checkerboard {{ background-color: {base}; background-image: \
         linear-gradient(45deg, {square} 25%, transparent 25%, transparent 75%, {square} 75%), \
         linear-gradient(45deg, {square} 25%, transparent 25%, transparent 75%, {square} 75%); \
         background-size: 16px 16px; background-position: 0 0, 8px 8px; }}\n"
    );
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

/// The width of the track of a size bar in Outline
const BAR: i32 = 36;

/// The width of the Wire gutter's column of fold chevrons (12 px ones), between the numbers and the bars
const WIRE_FOLD_COLUMN: i32 = 16;

/// How narrow the editor is: 0 the type and the measures on the first line of a row, 1 the measures under the type
/// (when the pane is too narrow for the message's rows, fit_breakpoints sets the width)
type Narrow = u8;

pub struct StructureEditor {
    pub root: adw::BreakpointBin,
    me: Weak<StructureEditor>,
    /// Outline, Wire or Headers
    pub mode: adw::ToggleGroup,
    /// the problem count, which opens the Problems list
    pub problems: gtk::Button,
    pub hints: gtk::ToggleButton,
    pub copy: gtk::Button,
    /// Expand all and Collapse all
    more: gtk::MenuButton,
    search_bar: gtk::SearchBar,
    pub filter: gtk::SearchEntry,
    views: gtk::Stack,
    pub outline: gtk::ListBox,
    pub wire: gtk::TextView,
    wire_gutter: gtk::DrawingArea,
    headers: gtk::ListBox,
    paned: gtk::Paned,
    /// under the views: the inspector or the Problems list
    lower: gtk::Stack,
    /// the inspector or the Problems list is open (Headers hides it for a while)
    lower_open: Cell<bool>,
    pub problem_rows: gtk::ListBox,
    problems_close: gtk::Button,
    pub inspector: Inspector,
    /// the parts, the Wire layout, and what the editor shows
    pub parts: RefCell<Vec<Part>>,
    /// the sidecar's lines of Wire
    lines: RefCell<Vec<WireLine>>,
    bodystructure: RefCell<String>,
    doc: RefCell<WireText>,
    rows: RefCell<Vec<Option<gtk::ListBoxRow>>>,
    envelope_rows: RefCell<Vec<(usize, gtk::ListBoxRow, Vec<gtk::ListBoxRow>)>>,
    folded: RefCell<HashSet<usize>>,
    envelopes_open: RefCell<HashSet<usize>>,
    /// the column of the envelope's names
    envelope_names: RefCell<Option<gtk::SizeGroup>>,
    /// the parts folded when Wire was laid out
    wire_folds: RefCell<HashSet<usize>>,
    pub selected: Cell<Option<usize>>,
    narrow: Cell<Narrow>,
    /// the breakpoint of the narrow row layout, whose width follows the message (its depth, its types)
    tight: adw::Breakpoint,
    /// the bar is short: "No problems" does not show
    short_bar: Cell<bool>,
    /// the breakpoint of the short bar, and the width under which it applies (fit_bar sets it)
    short: adw::Breakpoint,
    short_from: Cell<i32>,
    /// set while the editor sets a selection itself, so the widgets' signals do not answer
    quiet: Cell<bool>,
    reader: RefCell<Option<PartReader>>,
    on_select: RefCell<Option<SelectionListener>>,
    /// the inspector's request, so an older answer does not replace a newer one
    request: Cell<u64>,
    /// the problem count's words ("2 warnings, 1 info")
    count_words: RefCell<String>,
    /// the section and Raw or Decoded of the inspector's content, asked for or shown (None after another message)
    content_key: RefCell<Option<(String, bool)>>,
    /// the section of the part selected while the next message loads, so it stays selected there
    kept_section: RefCell<Option<String>>,
}

/// The inspector under the editor: the part, its FETCH names and command, its content and its problems
pub struct Inspector {
    pub root: gtk::Box,
    /// the part's number, its type in its color and its details in the secondary color, on one line as long as
    /// they fit, then wrapping
    title: gtk::Label,
    fetch: adw::WrapBox,
    command: gtk::Box,
    /// what the content is ("BINARY[1.2.2], 70 bytes, image/png, 1 × 1 px"), beside Raw or Decoded
    pub caption: gtk::Label,
    pub decoded: adw::ToggleGroup,
    pub content: gtk::Stack,
    pub text: gtk::TextView,
    pub picture: gtk::Picture,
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

impl Inspector {
    fn new() -> Inspector {
        // the head: the part's number, its type in its color and its details on one baseline, wrapping only when
        // they do not fit; Close
        let title = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .selectable(true)
            .use_markup(true)
            .build();
        let close = icon_button("window-close-symbolic", words::CLOSE_INSPECTOR, "");
        close.set_valign(gtk::Align::Start);
        let head = gtk::Box::builder().spacing(10).build();
        head.append(&title);
        head.append(&close);
        // the FETCH names, wrapping onto more lines in a narrow pane, and the command on its own line
        let fetch = adw::WrapBox::builder().child_spacing(12).line_spacing(4).build();
        let command = gtk::Box::builder().spacing(4).build();
        // the content's caption beside Raw or Decoded
        let caption = label("", &["dim-label", "caption"]);
        caption.set_hexpand(true);
        caption.set_wrap(true);
        caption.set_wrap_mode(pango::WrapMode::WordChar);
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
        let caption_row = gtk::Box::builder().spacing(10).build();
        caption_row.append(&decoded);
        caption_row.append(&caption);
        let text = content_view();
        crate::a11y::name(&text, "Part content");
        let hex = content_view();
        hex.set_wrap_mode(gtk::WrapMode::None);
        crate::a11y::name(&hex, "Part content as hex");
        // the picture on a checkerboard, a small one scaled up by whole pixels (scaled_up)
        let picture = gtk::Picture::builder()
            .can_shrink(true)
            .content_fit(gtk::ContentFit::ScaleDown)
            .halign(gtk::Align::Start)
            .css_classes(["checkerboard"])
            .build();
        crate::a11y::name(&picture, "Part content as a picture");
        let image_page = gtk::Box::builder()
            .margin_top(8)
            .margin_bottom(8)
            .margin_start(10)
            .build();
        image_page.append(&picture);
        let note = label(words::STRUCTURE_NO_PART, &["dim-label"]);
        note.set_wrap(true);
        note.set_margin_top(8);
        note.set_margin_bottom(8);
        note.set_margin_start(10);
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
        root.append(&fetch);
        root.append(&command);
        root.append(&caption_row);
        root.append(&frame);
        root.append(&truncated);
        root.append(&problems);
        crate::a11y::name(&root, "Inspector");
        Inspector {
            root,
            title,
            fetch,
            command,
            caption,
            decoded,
            content,
            text,
            picture,
            hex,
            note,
            truncated,
            problems,
            close,
        }
    }
}

/// The inspector's head in Pango markup: the number (monospace) and the type (in its color) bold, the details in the
/// regular weight at the secondary color's opacity
fn inspector_title(number: &str, part: &Part) -> String {
    let escape = |text: &str| glib::markup_escape_text(text).to_string();
    let mut title = format!(
        "<span font_family=\"monospace\" weight=\"bold\">{}</span>  <span weight=\"bold\" foreground=\"{}\">{}</span>",
        escape(number),
        css(type_color(part.color()), dark()),
        escape(&part.kind)
    );
    if !part.details.is_empty() {
        title += &format!("  <span alpha=\"55%\">{}</span>", escape(&part.details));
    }
    title
}

/// Scrolls so that top to bottom shows with 8 px to spare, or top at the top when it does not fit
fn reveal(adjustment: &gtk::Adjustment, top: f64, bottom: f64) {
    let (top, bottom) = (top - 8.0, bottom + 8.0);
    let page = adjustment.page_size();
    if top < adjustment.value() || bottom - top > page {
        adjustment.set_value(top.max(0.0));
    } else if bottom > adjustment.value() + page {
        adjustment.set_value(bottom - page);
    }
}

/// A picture scaled up by whole pixels (nearest neighbor), so its small side is 64 px at least, at most 320 x 240;
/// a bigger one as it is
fn scaled_up(texture: &gdk::Texture) -> gdk::Texture {
    let (width, height) = (texture.width().max(1) as usize, texture.height().max(1) as usize);
    let factor = 64usize
        .div_ceil(width.min(height))
        .min(320 / width)
        .min(240 / height)
        .max(1);
    if factor == 1 {
        return texture.clone();
    }
    let stride = width * 4;
    let mut source = vec![0u8; stride * height];
    texture.download(&mut source, stride);
    let (scaled_width, scaled_height) = (width * factor, height * factor);
    let mut scaled = vec![0u8; scaled_width * scaled_height * 4];
    for y in 0..scaled_height {
        for x in 0..scaled_width {
            let from = (y / factor) * stride + (x / factor) * 4;
            let to = (y * scaled_width + x) * 4;
            scaled[to..to + 4].copy_from_slice(&source[from..from + 4]);
        }
    }
    gdk::MemoryTexture::new(
        scaled_width as i32,
        scaled_height as i32,
        gdk::MemoryFormat::B8g8r8a8Premultiplied,
        &glib::Bytes::from_owned(scaled),
        scaled_width * 4,
    )
    .upcast()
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

/// The editor's bar: the modes and Headers, the problem count (it opens the Problems list), then Hints, Filter, Copy
/// and a menu with Expand all and Collapse all
struct Bar {
    root: gtk::Box,
    mode: adw::ToggleGroup,
    problems: gtk::Button,
    hints: gtk::ToggleButton,
    find: gtk::Button,
    copy: gtk::Button,
    more: gtk::MenuButton,
}

impl Bar {
    fn new() -> Bar {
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
        // the modes keep their words whole, the problem count gives way first
        mode.set_width_request(mode.measure(gtk::Orientation::Horizontal, -1).1);
        // the count with the glyph of its worst problem
        let problems_content = gtk::Box::builder().spacing(6).build();
        problems_content.append(&gtk::Image::builder().pixel_size(14).css_classes(["problem"]).build());
        problems_content.append(&gtk::Label::builder().css_classes(["caption"]).build());
        let problems = gtk::Button::builder()
            .child(&problems_content)
            .tooltip_text(words::SHOW_PROBLEMS)
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .build();
        crate::a11y::name(&problems, words::SHOW_PROBLEMS);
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
        let find = icon_button("system-search-symbolic", words::STRUCTURE_FILTER, "");
        let copy = icon_button("edit-copy-symbolic", words::COPY_BODYSTRUCTURE, "");
        let menu = gtk::gio::Menu::new();
        menu.append(Some(words::EXPAND_ALL), Some("structure.expand-all"));
        menu.append(Some(words::COLLAPSE_ALL), Some("structure.collapse-all"));
        let more = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .menu_model(&menu)
            .tooltip_text("More")
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .build();
        crate::a11y::name(&more, "More");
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
        bar.append(&find);
        bar.append(&copy);
        bar.append(&more);

        Bar {
            root: bar,
            mode,
            problems,
            hints,
            find,
            copy,
            more,
        }
    }
}

/// The editor's views: Outline (a row per part), Wire (the BODYSTRUCTURE as text, the numbers of the parts in a
/// gutter of its own), Headers, and the note of a filter that finds nothing
struct Views {
    stack: gtk::Stack,
    outline: gtk::ListBox,
    wire: gtk::TextView,
    wire_gutter: gtk::DrawingArea,
    headers: gtk::ListBox,
}

impl Views {
    fn new() -> Views {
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
        let wire_gutter = gtk::DrawingArea::builder().width_request(56 + WIRE_FOLD_COLUMN).build();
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

        Views {
            stack: views,
            outline,
            wire,
            wire_gutter,
            headers,
        }
    }
}

/// The Problems list, where the inspector goes: its heading with Close, a row per problem
struct ProblemsPage {
    scroll: gtk::ScrolledWindow,
    rows: gtk::ListBox,
    close: gtk::Button,
}

impl ProblemsPage {
    fn new() -> ProblemsPage {
        let problem_rows = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .build();
        crate::a11y::name(&problem_rows, words::STRUCTURE_PROBLEMS_TITLE);
        let problems_close = icon_button("window-close-symbolic", "Close the problems", "");
        let problems_head = gtk::Box::builder().spacing(6).build();
        let problems_title = label(words::STRUCTURE_PROBLEMS_TITLE, &["heading"]);
        problems_title.set_hexpand(true);
        problems_head.append(&problems_title);
        problems_head.append(&problems_close);
        let problems_page = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(8)
            .margin_top(8)
            .margin_bottom(12)
            .margin_start(16)
            .margin_end(12)
            .build();
        problems_page.append(&problems_head);
        problems_page.append(&problem_rows);
        let problems_scroll = gtk::ScrolledWindow::builder()
            .child(&problems_page)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .css_classes(["structure-inspector"])
            .build();
        ProblemsPage {
            scroll: problems_scroll,
            rows: problem_rows,
            close: problems_close,
        }
    }
}

impl StructureEditor {
    pub fn new() -> Rc<StructureEditor> {
        ensure_style();
        let Bar {
            root: bar,
            mode,
            problems,
            hints,
            find,
            copy,
            more,
        } = Bar::new();

        let filter = gtk::SearchEntry::builder()
            .placeholder_text("Filter parts")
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

        let Views {
            stack: views,
            outline,
            wire,
            wire_gutter,
            headers,
        } = Views::new();

        let inspector = Inspector::new();
        inspector.root.set_visible(false);
        let inspector_scroll = gtk::ScrolledWindow::builder()
            .child(&inspector.root)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .css_classes(["structure-inspector"])
            .build();
        let ProblemsPage {
            scroll: problems_scroll,
            rows: problem_rows,
            close: problems_close,
        } = ProblemsPage::new();
        let lower = gtk::Stack::builder().build();
        lower.add_named(&inspector_scroll, Some("inspector"));
        lower.add_named(&problems_scroll, Some("problems"));
        let paned = gtk::Paned::builder()
            .orientation(gtk::Orientation::Vertical)
            .start_child(&views)
            .end_child(&lower)
            .resize_end_child(false)
            .shrink_end_child(false)
            .shrink_start_child(false)
            .vexpand(true)
            .build();
        lower.set_visible(false);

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
        // a short bar (fit_bar sets the width): Hints shows its icon and the problem count its total, so the modes keep
        // their words, and "No problems" goes.
        // A pane too narrow for the message's rows (fit_breakpoints sets the width): the measures go under the type.
        // The last breakpoint that matches applies, so the second repeats the setter of the first
        let short = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 519px").expect("a condition"));
        let tight = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 339px").expect("a condition"));
        for breakpoint in [&short, &tight] {
            if let Some(content) = hints.child().and_downcast::<adw::ButtonContent>() {
                breakpoint.add_setter(&content, "label", Some(&"".to_value()));
            }
        }
        root.add_breakpoint(short.clone());
        root.add_breakpoint(tight.clone());

        let editor = Rc::new_cyclic(|me| StructureEditor {
            root,
            me: me.clone(),
            mode,
            problems,
            hints,
            copy,
            more,
            search_bar,
            filter,
            views,
            outline,
            wire,
            wire_gutter,
            headers,
            paned,
            lower,
            lower_open: Cell::new(false),
            problem_rows,
            problems_close,
            inspector,
            parts: RefCell::default(),
            lines: RefCell::default(),
            bodystructure: RefCell::default(),
            doc: RefCell::default(),
            rows: RefCell::default(),
            envelope_rows: RefCell::default(),
            folded: RefCell::default(),
            envelopes_open: RefCell::default(),
            envelope_names: RefCell::default(),
            wire_folds: RefCell::default(),
            selected: Cell::new(None),
            narrow: Cell::new(0),
            tight: tight.clone(),
            short: short.clone(),
            short_from: Cell::new(0),
            short_bar: Cell::new(false),
            quiet: Cell::new(false),
            reader: RefCell::default(),
            on_select: RefCell::default(),
            request: Cell::new(0),
            count_words: RefCell::default(),
            content_key: RefCell::default(),
            kept_section: RefCell::default(),
        });
        editor.wire_up(&short, &tight);
        editor
    }

    fn weak(&self) -> Weak<StructureEditor> {
        self.me.clone()
    }

    /// The signals and the keys
    fn wire_up(self: &Rc<Self>, short: &adw::Breakpoint, tight: &adw::Breakpoint) {
        // either breakpoint makes the bar short, only the tight one changes the rows
        for (breakpoint, rows) in [(short, false), (tight, true)] {
            let weak = self.weak();
            breakpoint.connect_apply(move |_| {
                if let Some(editor) = weak.upgrade() {
                    editor.set_short_bar(true);
                    if rows {
                        editor.set_narrow(1);
                    }
                }
            });
            let weak = self.weak();
            breakpoint.connect_unapply(move |_| {
                if let Some(editor) = weak.upgrade() {
                    editor.set_short_bar(false);
                    if rows {
                        editor.set_narrow(0);
                    }
                }
            });
        }
        self.connect_bar();
        self.connect_outline();
        self.connect_inspector();
        self.connect_wire();
        let weak = self.weak();
        adw::StyleManager::default().connect_dark_notify(move |_| {
            ensure_style();
            if let Some(editor) = weak.upgrade() {
                editor.fill_wire();
                // the type's color in the inspector's head follows the look
                editor.show_inspector_part();
            }
        });
        self.add_keys();
    }

    /// The bar: the modes, Hints, the menu's actions, the problem count and the Problems list, Copy, the filter
    fn connect_bar(self: &Rc<Self>) {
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
        let actions = gtk::gio::SimpleActionGroup::new();
        for (name, act) in [
            ("expand-all", StructureEditor::expand_all as fn(&StructureEditor)),
            ("collapse-all", StructureEditor::collapse_all),
        ] {
            let action = gtk::gio::SimpleAction::new(name, None);
            let weak = self.weak();
            action.connect_activate(move |_, _| {
                if let Some(editor) = weak.upgrade() {
                    act(&editor);
                }
            });
            actions.add_action(&action);
        }
        self.root.insert_action_group("structure", Some(&actions));
        let weak = self.weak();
        self.problems.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.open_problems();
            }
        });
        let weak = self.weak();
        self.problems_close.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.close_inspector();
            }
        });
        let weak = self.weak();
        self.problem_rows.connect_row_activated(move |_, row| {
            let Some(editor) = weak.upgrade() else { return };
            let index = row
                .widget_name()
                .strip_prefix("problem-")
                .and_then(|index| index.parse::<usize>().ok());
            if let Some(index) = index {
                editor.reveal(index);
                editor.select(Some(index), true);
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
    }

    /// Outline: a row selects its part, activated it opens the inspector or the envelope
    fn connect_outline(self: &Rc<Self>) {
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
    }

    /// The inspector: Raw or Decoded, Close; its height is remembered
    fn connect_inspector(self: &Rc<Self>) {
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
    }

    /// Wire: a click selects the part under it, the gutter's chevrons fold, the gutter follows the scroll, a copy
    /// leaves the hints out
    fn connect_wire(self: &Rc<Self>) {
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
        let click = gtk::GestureClick::new();
        let weak = self.weak();
        click.connect_released(move |_, _, x, y| {
            if let Some(editor) = weak.upgrade() {
                editor.click_gutter(x, y);
            }
        });
        self.wire_gutter.add_controller(click);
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
        // the inspector's content is the message's and the part's: another message drops it, and any answer still on
        // its way. The part selected stays selected in the next message when it has the same section (the top part
        // of every message is TEXT), and its content loads for that message
        self.clear_content();
        let previous = self
            .selected
            .get()
            .and_then(|index| self.parts.borrow().get(index).map(|part| part.section.clone()));
        if previous.is_some() {
            self.kept_section.replace(previous);
        }
        let kept = if parts.is_empty() {
            None
        } else {
            self.kept_section
                .take()
                .and_then(|section| parts.iter().position(|part| part.section == section))
        };
        self.count_words.replace(problems_count(structure));
        self.show_problem_count(&parts);
        self.parts.replace(parts);
        self.fit_breakpoints();
        self.lines.replace(wire_lines(structure));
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
        self.selected.set(kept);
        self.fill_outline();
        self.fill_wire();
        self.fill_headers(structure);
        self.show_inspector_part();
        if self.problems_open() {
            self.open_problems();
        }
        self.show_mode();
    }

    fn show_mode(&self) {
        let mode = self
            .mode
            .active_name()
            .map_or_else(|| "outline".to_string(), |name| name.to_string());
        self.hints.set_visible(mode == "wire");
        let parts_view = mode != "headers";
        self.more.set_visible(mode != "headers");
        self.fit_bar();
        self.lower.set_visible(parts_view && self.lower_open.get());
        if mode == "outline" && self.visible_parts() == 0 && !self.parts.borrow().is_empty() {
            self.views.set_visible_child_name("no-match");
        } else {
            self.views.set_visible_child_name(&mode);
        }
        if mode == "wire" {
            self.mark_wire_selection();
        }
        self.reveal_selected();
    }

    /// The mode shown: outline, wire or headers
    pub fn mode_name(&self) -> String {
        self.mode
            .active_name()
            .map_or_else(|| "outline".to_string(), |name| name.to_string())
    }

    /// The problem count in the bar: its glyph and words, never cut short. A short bar shows the glyph and the
    /// total ("3"), the words in the tooltip and the accessible name; "No problems" goes there
    fn show_problem_count(&self, parts: &[Part]) {
        let Some(content) = self.problems.child() else { return };
        let worst = parts
            .iter()
            .flat_map(|part| part.problems.iter())
            .min_by_key(|problem| !problem.warning());
        if let Some(icon) = content.first_child().and_downcast::<gtk::Image>() {
            icon.set_icon_name(worst.map(problem_icon));
            icon.set_visible(worst.is_some());
        }
        let words = self.count_words.borrow().clone();
        let short = self.short_bar.get();
        if let Some(count) = content.last_child().and_downcast::<gtk::Label>() {
            let total = parts.iter().map(|part| part.problems.len()).sum::<usize>();
            count.set_label(&if short { total.to_string() } else { words.clone() });
        }
        // the split in the tooltip and the accessible name, whatever the bar shows
        self.problems.set_tooltip_text(Some(&words));
        crate::a11y::name(&self.problems, &format!("{}, {words}", words::SHOW_PROBLEMS));
        self.problems.set_sensitive(worst.is_some());
        self.problems.set_visible(worst.is_some() || !self.short_bar.get());
    }

    /// Sets the width under which the bar is short: where the problem count's words and the Hints label no longer
    /// fit beside the modes and the buttons, measured on copies of them
    fn fit_bar(&self) {
        let natural = |widget: &gtk::Widget| {
            if widget.is_visible() {
                widget.measure(gtk::Orientation::Horizontal, -1).1
            } else {
                0
            }
        };
        let words = self.count_words.borrow().clone();
        let count = gtk::Box::builder().spacing(6).build();
        count.append(&gtk::Image::builder().pixel_size(14).build());
        count.append(&gtk::Label::builder().label(&words).css_classes(["caption"]).build());
        let count = gtk::Button::builder().child(&count).css_classes(["flat"]).build();
        let hints = gtk::ToggleButton::builder()
            .child(
                &adw::ButtonContent::builder()
                    .icon_name("ic-text-bullet-list-tree-symbolic")
                    .label(words::SHOW_HINTS)
                    .build(),
            )
            .css_classes(["flat"])
            .build();
        let buttons = [
            self.mode.upcast_ref::<gtk::Widget>(),
            self.copy.upcast_ref(),
            self.more.upcast_ref(),
        ]
        .into_iter()
        .map(natural)
        .sum::<i32>();
        let hints = if self.hints.is_visible() {
            natural(hints.upcast_ref())
        } else {
            0
        };
        // the find button is as wide as Copy; the bar's margins (8, 6) and its spacing (4) between seven children
        // and a few pixels to spare for rounding
        let wide = buttons + natural(self.copy.upcast_ref()) + natural(count.upcast_ref()) + hints + 14 + 4 * 6 + 8;
        if self.short_from.replace(wide) != wide
            && let Ok(condition) = adw::BreakpointCondition::parse(&format!("max-width: {}px", wide - 1))
        {
            self.short.set_condition(Some(&condition));
        }
    }

    fn set_short_bar(&self, short: bool) {
        self.short_bar.set(short);
        self.show_problem_count(&self.parts.borrow());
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
        self.expand_all();
    }

    /// Every part and envelope open
    fn expand_all(&self) {
        self.folded.borrow_mut().clear();
        let count = self.parts.borrow().len();
        self.envelopes_open.borrow_mut().extend(0..count);
        self.refold();
    }

    /// Every part folded but the top, so its parts show, and every envelope
    fn collapse_all(&self) {
        let foldable: Vec<usize> = (0..self.parts.borrow().len())
            .filter(|index| self.foldable(*index))
            .collect();
        self.folded
            .borrow_mut()
            .extend(foldable.into_iter().filter(|index| *index > 0));
        self.envelopes_open.borrow_mut().clear();
        self.refold();
    }

    /// Unfolds the parts around a part, so its row shows
    fn reveal(&self, index: usize) {
        let parts = self.parts.borrow();
        let mut at = parts[index].parent;
        let mut folded = self.folded.borrow_mut();
        while let Some(above) = at {
            folded.remove(&above);
            at = parts[above].parent;
        }
        drop(folded);
        drop(parts);
        self.refold();
    }

    /// Clicks the Wire chevron of a part, as a pointer would
    #[cfg(feature = "e2e")]
    pub fn click_wire_chevron_for_test(&self, index: usize) {
        let open = self
            .doc
            .borrow()
            .parts
            .iter()
            .find(|place| place.part == index)
            .map(|place| place.open);
        let Some(open) = open else { return };
        let (top, height) = self.wire.line_yrange(&self.wire.buffer().iter_at_offset(open as i32));
        let (_, y) = self
            .wire
            .buffer_to_window_coords(gtk::TextWindowType::Left, 0, top + height.min(16) / 2);
        self.click_gutter(f64::from(self.wire_gutter.width() - WIRE_FOLD_COLUMN / 2), f64::from(y));
    }

    /// The selected part's row shows whole in Outline, above the inspector
    #[cfg(feature = "e2e")]
    pub fn selected_row_shows(&self) -> bool {
        let row = self
            .selected
            .get()
            .and_then(|index| self.rows.borrow().get(index).cloned().flatten());
        let Some(row) = row else { return false };
        let Some(scroll) = self.outline.parent().and_then(|viewport| viewport.parent()) else {
            return false;
        };
        row.compute_bounds(&scroll)
            .is_some_and(|bounds| bounds.y() >= 0.0 && bounds.y() + bounds.height() <= scroll.height() as f32)
    }

    /// The selected part's whole span shows in Wire, above the inspector
    #[cfg(feature = "e2e")]
    pub fn selected_span_shows(&self) -> bool {
        self.wire_span().is_some_and(|(adjustment, top, bottom)| {
            // with the 8 px to spare (a pixel of rounding allowed)
            top - 7.0 >= adjustment.value() && bottom + 7.0 <= adjustment.value() + adjustment.page_size()
        })
    }

    /// The inspector's Problems section shows
    #[cfg(feature = "e2e")]
    pub fn inspector_problems_shown(&self) -> bool {
        self.inspector.problems.is_visible()
    }

    /// The ⋮ menu shows
    #[cfg(feature = "e2e")]
    pub fn menu_shown(&self) -> bool {
        self.more.is_mapped()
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
            .is_some_and(|part| (part.multipart() || part.message()) && part.end > index + 1)
    }

    /// The rows of the parts, and an Envelope row with its fields under every embedded message
    fn fill_outline(&self) {
        self.quiet.set(true);
        clear_list(&self.outline);
        let parts = self.parts.borrow();
        let columns = Columns::of(&parts);
        let mut rows = Vec::new();
        let mut envelopes = Vec::new();
        // the envelope's names in one column, as wide as the widest
        let names = gtk::SizeGroup::new(gtk::SizeGroupMode::Horizontal);
        for (index, part) in parts.iter().enumerate() {
            let row = self.part_row(index, part, columns, self.narrow.get());
            self.outline.append(&row);
            rows.push(Some(row));
            if part.message() && !part.envelope.is_empty() {
                let head = self.envelope_row(index, part, columns);
                self.outline.append(&head);
                let fields: Vec<gtk::ListBoxRow> = part
                    .envelope
                    .iter()
                    .map(|(name, value)| field_row(name, value.as_deref(), part.depth + 2, columns, &names))
                    .collect();
                for field in &fields {
                    self.outline.append(field);
                }
                envelopes.push((index, head, fields));
            }
        }
        drop(parts);
        self.envelope_names.replace(Some(names));
        self.rows.replace(rows);
        self.envelope_rows.replace(envelopes);
        self.quiet.set(false);
        self.refold();
        self.mark_outline_selection();
    }

    /// Sets the width under which the rows put their measures under the type: where the first line of the widest
    /// row no longer fits (deep nesting, long types), with a few pixels to spare for the list around the rows
    fn fit_breakpoints(&self) {
        let parts = self.parts.borrow();
        let columns = Columns::of(&parts);
        let widest = parts
            .iter()
            .enumerate()
            .map(|(index, part)| {
                let row = self.part_row(index, part, columns, 0);
                row.measure(gtk::Orientation::Horizontal, -1).0
            })
            .max()
            .unwrap_or(0)
            .max(1);
        if let Ok(condition) = adw::BreakpointCondition::parse(&format!("max-width: {}px", widest + 3)) {
            self.tight.set_condition(Some(&condition));
        }
    }

    /// A part's row: the gutter (number, fold arrow, problem), the indent guides, then the type chip, the type and
    /// the encoding, size and size bar in a trailing column of their own on the first line, and the details whole on
    /// the second, wrapping. In a pane too narrow for that the measures get a line of their own under the type
    fn part_row(&self, index: usize, part: &Part, columns: Columns, narrow: Narrow) -> gtk::ListBoxRow {
        let color = part.color();
        let first = gtk::Box::builder().spacing(6).height_request(22).build();
        let chip = gtk::Box::builder()
            .width_request(10)
            .height_request(10)
            .valign(gtk::Align::Center)
            .css_classes(["structure-chip", &format!("chip-{}", color.name())])
            .build();
        first.append(&chip);
        // the type whole, at its own width (fit_breakpoints moves the measures down when it does not fit)
        let kind = label(&part.kind, &["structure-type", &format!("type-{}", color.name())]);
        first.append(&kind);
        kind.set_hexpand(true);
        let trailing = measures(part, columns);
        let details = label(&part.details, &["dim-label"]);
        details.set_wrap(true);
        details.set_wrap_mode(pango::WrapMode::WordChar);
        details.set_hexpand(true);
        let content = gtk::Box::builder().orientation(gtk::Orientation::Vertical).build();
        content.append(&first);
        // a multipart has no measures, so no room is kept for them
        if !part.multipart() && narrow == 0 {
            first.append(&trailing);
        } else if !part.multipart() {
            content.append(&second_line(&trailing));
        }
        if !part.details.is_empty() {
            content.append(&second_line(&details));
        }
        let fold = self.foldable(index).then(|| {
            let arrow = fold_button(&format!("Fold {}", part.kind));
            let weak = self.weak();
            arrow.connect_clicked(move |_| {
                if let Some(editor) = weak.upgrade() {
                    editor.toggle_fold(index);
                }
            });
            arrow
        });
        let row = outline_row(
            &gutter(&part.number, fold.as_ref(), &part.problems, columns),
            part.depth,
            &content,
        );
        row.set_widget_name(&format!("part-{index}"));
        crate::a11y::name(&row, &part.label);
        row
    }

    fn envelope_row(&self, message: usize, part: &Part, columns: Columns) -> gtk::ListBoxRow {
        let arrow = fold_button("Fold the envelope");
        arrow.set_icon_name("pan-end-symbolic");
        let weak = self.weak();
        arrow.connect_clicked(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.toggle_envelope(message);
            }
        });
        let content = gtk::Box::builder().height_request(22).build();
        content.append(&label(words::STRUCTURE_ENVELOPE, &["dim-label", "heading"]));
        let row = outline_row(&gutter("", Some(&arrow), &[], columns), part.depth + 1, &content);
        row.set_widget_name(&format!("envelope-{message}"));
        crate::a11y::name(&row, &format!("{} of {}", words::STRUCTURE_ENVELOPE, part.number));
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
            } else if let Some(up) = self.parts.borrow()[index].parent {
                self.select(Some(up), true);
            }
        } else if foldable && folded {
            self.toggle_fold(index);
        }
        true
    }

    /// The outermost folded part a part is in, None when no fold hides it
    fn hiding_fold(&self, index: usize) -> Option<usize> {
        let parts = self.parts.borrow();
        let folded = self.folded.borrow();
        let mut at = parts.get(index)?.parent;
        let mut hiding = None;
        while let Some(up) = at {
            if folded.contains(&up) {
                hiding = Some(up);
            }
            at = parts[up].parent;
        }
        hiding
    }

    /// Shows the rows the folds and the filter leave, and the arrows as they are
    fn refold(&self) {
        let parts = self.parts.borrow();
        let folded = self.folded.borrow();
        let filter = self.filter.text().to_string();
        let mut hidden = vec![false; parts.len()];
        for index in folded.iter() {
            if *index < parts.len() {
                for under in hidden.iter_mut().take(parts[*index].end).skip(index + 1) {
                    *under = true;
                }
            }
        }
        // the filter keeps the parts it finds and the parts they are in
        let mut found = vec![filter.trim().is_empty(); parts.len()];
        if !filter.trim().is_empty() {
            for (index, part) in parts.iter().enumerate() {
                if part.matches(&filter) {
                    found[index] = true;
                    let mut at = parts[index].parent;
                    while let Some(up) = at {
                        found[up] = true;
                        at = parts[up].parent;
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
        drop((parts, open));
        // Wire folds the same parts
        let changed = *self.wire_folds.borrow() != *folded;
        drop(folded);
        if changed {
            self.fill_wire();
        }
        // a fold that hides the selected part selects the folded part, as code editors do (unfolding leaves it)
        if let Some(fold) = self.selected.get().and_then(|index| self.hiding_fold(index)) {
            self.select(Some(fold), false);
        }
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
        self.reveal_selected();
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
            self.reveal(index);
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
                self.reveal_selected();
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
        Some(without_joiners(&out))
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
        let folded = self.folded.borrow().clone();
        let doc = wire_text(&self.lines.borrow(), self.hints.is_active(), &folded);
        self.wire_folds.replace(folded);
        self.quiet.set(true);
        let buffer = self.wire.buffer();
        buffer.set_text("");
        for (text, tag) in &doc.runs {
            let mut end = buffer.end_iter();
            match tag {
                Some(name) => buffer.insert_with_tags_by_name(&mut end, text, &[name]),
                None => buffer.insert(&mut end, text),
            }
        }
        // a wrapped line goes on just inside its part's bracket (two columns in from a line without one), so the blocks
        // keep their shape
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
            let spaces = spaces + if text[spaces..].starts_with('(') { 1 } else { 2 };
            let name = format!("wrap-{spaces}");
            let tag = table.lookup(&name).unwrap_or_else(|| {
                let tag = gtk::TextTag::new(Some(&name));
                table.add(&tag);
                tag
            });
            tag.set_indent(-((spaces as i32) * column));
            buffer.apply_tag(&tag, &start, &end);
        }
        buffer.place_cursor(&buffer.start_iter());
        self.doc.replace(doc);
        self.quiet.set(false);
        self.mark_wire_selection();
    }

    /// The Wire gutter: a part's number on the line of its opening bracket, a bar along the lines the part runs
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
        let accent = adw::StyleManager::default().accent_color_rgba();
        // the selected part's bar last, over the bars of the parts around it
        let mut places: Vec<_> = doc.parts.iter().collect();
        places.sort_by_key(|place| self.selected.get() == Some(place.part));
        for place in places {
            let Some(part) = parts.get(place.part) else { continue };
            let open = buffer.iter_at_offset(place.open as i32);
            let close = buffer.iter_at_offset(place.close as i32);
            let (top, _) = self.wire.line_yrange(&open);
            let (bottom_top, bottom_height) = self.wire.line_yrange(&close);
            let (_, y_top) = self.wire.buffer_to_window_coords(gtk::TextWindowType::Left, 0, top);
            let (_, y_bottom) =
                self.wire
                    .buffer_to_window_coords(gtk::TextWindowType::Left, 0, bottom_top + bottom_height);
            // the part's bar on the gutter's edge, from its first line to its last: the separator color, the accent
            // for the selected part
            if self.selected.get() == Some(place.part) {
                cairo.set_source_rgba(accent.red() as f64, accent.green() as f64, accent.blue() as f64, 1.0);
            } else {
                cairo.set_source_rgba(color.red() as f64, color.green() as f64, color.blue() as f64, 0.15);
            }
            cairo.rectangle(
                (width - 3) as f64,
                (y_top + 2) as f64,
                2.0,
                (y_bottom - y_top - 4).max(2) as f64,
            );
            let _ = cairo.fill();
            if part.number.is_empty() {
                continue;
            }
            let text_width = cairo
                .text_extents(&part.number)
                .map_or(0.0, |extents| extents.x_advance());
            let baseline = f64::from(y_top) + ascent + 1.0;
            cairo.set_source_rgba(color.red() as f64, color.green() as f64, color.blue() as f64, 0.55);
            cairo.move_to(f64::from(width - WIRE_FOLD_COLUMN - 4) - text_width, baseline);
            let _ = cairo.show_text(&part.number);
        }
        // the fold chevrons right of the numbers, on the lines of the opening brackets: down open, right folded
        let folded = self.folded.borrow();
        cairo.set_source_rgba(color.red() as f64, color.green() as f64, color.blue() as f64, 0.8);
        cairo.set_line_width(1.5);
        for place in &doc.parts {
            if !self.foldable(place.part) {
                continue;
            }
            let (top, _) = self.wire.line_yrange(&buffer.iter_at_offset(place.open as i32));
            let (_, y_top) = self.wire.buffer_to_window_coords(gtk::TextWindowType::Left, 0, top);
            let x = f64::from(width - WIRE_FOLD_COLUMN) + 2.0;
            let y = f64::from(y_top) + ascent * 0.65 + 1.0;
            if folded.contains(&place.part) {
                cairo.move_to(x + 4.0, y - 4.0);
                cairo.line_to(x + 8.0, y);
                cairo.line_to(x + 4.0, y + 4.0);
            } else {
                cairo.move_to(x + 2.0, y - 2.0);
                cairo.line_to(x + 6.0, y + 2.0);
                cairo.line_to(x + 10.0, y - 2.0);
            }
            let _ = cairo.stroke();
        }
    }

    /// A click on a chevron of the Wire gutter folds or opens its part
    fn click_gutter(&self, x: f64, y: f64) {
        if x < f64::from(self.wire_gutter.width() - WIRE_FOLD_COLUMN - 2) {
            return;
        }
        let (_, buffer_y) = self
            .wire
            .window_to_buffer_coords(gtk::TextWindowType::Left, 0, y as i32);
        let (line, _) = self.wire.line_at_y(buffer_y);
        let part = self
            .doc
            .borrow()
            .parts
            .iter()
            .find(|place| place.line == line.line() as usize && self.foldable(place.part))
            .map(|place| place.part);
        if let Some(part) = part {
            self.toggle_fold(part);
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
        // the area first, then the inspector in it: shown while the area was hidden, the inspector stayed hidden
        self.lower.set_visible(true);
        self.lower.set_visible_child_name("inspector");
        self.inspector.root.set_visible(true);
        self.show_inspector_part();
        self.open_lower();
    }

    /// The Problems list in the inspector's place: a row per problem, a click selects its part
    pub fn open_problems(&self) {
        self.inspector.root.set_visible(false);
        clear_list(&self.problem_rows);
        let parts = self.parts.borrow();
        for (index, number, problem) in problem_list(&parts) {
            let line = gtk::Box::builder()
                .spacing(8)
                .margin_top(6)
                .margin_bottom(6)
                .margin_start(10)
                .margin_end(10)
                .build();
            let number_label = label(&number, &["dim-label", "monospace"]);
            number_label.set_valign(gtk::Align::Start);
            line.append(&number_label);
            let icon = gtk::Image::builder()
                .icon_name(problem_icon(problem))
                .pixel_size(14)
                .valign(gtk::Align::Start)
                .margin_top(2)
                .css_classes(["problem"])
                .build();
            line.append(&icon);
            let text = label(&problem.text, &[]);
            text.set_wrap(true);
            text.set_wrap_mode(pango::WrapMode::WordChar);
            text.set_hexpand(true);
            line.append(&text);
            let row = gtk::ListBoxRow::builder().child(&line).activatable(true).build();
            row.set_widget_name(&format!("problem-{index}"));
            crate::a11y::name(&row, &format!("{number}, {}: {}", problem.level_word(), problem.text));
            self.problem_rows.append(&row);
        }
        drop(parts);
        self.lower.set_visible_child_name("problems");
        self.open_lower();
    }

    pub fn problems_open(&self) -> bool {
        self.lower_open.get() && self.lower.visible_child_name().as_deref() == Some("problems")
    }

    /// Shows the area under the views at its remembered height
    fn open_lower(&self) {
        self.lower_open.set(true);
        self.lower.set_visible(true);
        let weak = self.weak();
        let place = move || {
            let Some(editor) = weak.upgrade() else { return };
            let height = editor.paned.height();
            if height > 0 {
                editor
                    .paned
                    .set_position((height - editor.lower_height(height)).max(80));
            }
            editor.reveal_selected();
        };
        if self.paned.height() > 0 {
            place();
        } else {
            // not allocated yet: once it is
            glib::idle_add_local_once(place);
        }
    }

    /// The height of the inspector: the remembered one, or more when the part's head, names, command, caption, a
    /// 64 px preview and its problems need more, up to half the editor
    fn lower_height(&self, height: i32) -> i32 {
        let remembered = INSPECTOR_HEIGHT.get();
        if !self.inspector.root.is_visible() {
            return remembered;
        }
        let width = self.paned.width().max(1);
        let content = self.inspector.content.measure(gtk::Orientation::Vertical, width).1;
        let needed = self.inspector.root.measure(gtk::Orientation::Vertical, width).1 - content + 64 + 24;
        remembered.max(needed).min(height / 2).max(80)
    }

    /// Scrolls the selected part into view, 8 px clear of the edges, once the views have their new size: its row in
    /// Outline, its whole span (opening line to closing line) in Wire, or its opening line at the top when the span
    /// is taller than the view
    fn reveal_selected(&self) {
        let weak = self.weak();
        glib::timeout_add_local_once(std::time::Duration::from_millis(60), move || {
            let Some(editor) = weak.upgrade() else { return };
            let span = match editor.mode_name().as_str() {
                "outline" => editor.outline_span(),
                "wire" => editor.wire_span(),
                _ => None,
            };
            if let Some((adjustment, top, bottom)) = span {
                reveal(&adjustment, top, bottom);
            }
        });
    }

    /// The selected part's row in Outline: the scroll and the row's top and bottom
    fn outline_span(&self) -> Option<(gtk::Adjustment, f64, f64)> {
        let row = self
            .selected
            .get()
            .and_then(|index| self.rows.borrow().get(index).cloned().flatten())?;
        let adjustment = self
            .outline
            .parent()?
            .parent()
            .and_downcast::<gtk::ScrolledWindow>()?
            .vadjustment();
        let point = row.compute_point(&self.outline, &gtk::graphene::Point::new(0.0, 0.0))?;
        let top = f64::from(point.y());
        Some((adjustment, top, top + f64::from(row.height())))
    }

    /// The selected part's span in Wire: the scroll, the top of its opening line and the bottom of its closing line
    fn wire_span(&self) -> Option<(gtk::Adjustment, f64, f64)> {
        let index = self.selected.get()?;
        let place = self
            .doc
            .borrow()
            .parts
            .iter()
            .find(|place| place.part == index)
            .cloned()?;
        let buffer = self.wire.buffer();
        let (top, _) = self.wire.line_yrange(&buffer.iter_at_offset(place.open as i32));
        let (close_top, close_height) = self.wire.line_yrange(&buffer.iter_at_offset(place.close as i32));
        Some((
            self.wire.vadjustment()?,
            f64::from(top),
            f64::from(close_top + close_height),
        ))
    }

    /// Closes the inspector or the Problems list
    fn close_inspector(&self) {
        self.inspector.root.set_visible(false);
        self.lower_open.set(false);
        self.lower.set_visible(false);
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
        clear_box(&inspector.command);
        clear_box(&inspector.problems);
        let part = self
            .selected
            .get()
            .and_then(|index| self.parts.borrow().get(index).cloned());
        let Some(part) = part else {
            self.clear_content();
            inspector
                .title
                .set_label(&glib::markup_escape_text(words::STRUCTURE_NO_PART));
            inspector.decoded.set_visible(false);
            inspector.content.set_visible(false);
            return;
        };
        let number = if part.number.is_empty() {
            part.section.clone()
        } else {
            part.number.clone()
        };
        inspector.title.set_label(&inspector_title(&number, &part));
        for name in &part.fetch {
            inspector.fetch.append(&copy_chip(name));
        }
        if let Some(command) = &part.command {
            inspector.command.append(&copy_chip(command));
        }
        inspector.command.set_visible(part.command.is_some());
        // the Problems section only for a part that has problems
        inspector.problems.set_visible(!part.problems.is_empty());
        inspector
            .problems
            .append(&label(words::STRUCTURE_PROBLEMS_TITLE, &["heading"]));
        for problem in &part.problems {
            let line = gtk::Box::builder().spacing(6).build();
            let icon = gtk::Image::from_icon_name(if problem.warning() {
                "dialog-warning-symbolic"
            } else {
                "dialog-information-symbolic"
            });
            icon.add_css_class("problem");
            line.append(&icon);
            let words_label = label(&format!("{}: {}", problem.level_word(), problem.text), &[]);
            words_label.set_wrap(true);
            line.append(&words_label);
            inspector.problems.append(&line);
        }
        inspector.decoded.set_visible(true);
        inspector.content.set_visible(true);
        self.load_content();
    }

    /// Empties the content and its caption until the answer for the part of the moment comes
    fn clear_content(&self) {
        // an answer on its way is for the content before: it is dropped
        self.request.set(self.request.get() + 1);
        self.content_key.replace(None);
        let inspector = &self.inspector;
        inspector.text.buffer().set_text("");
        inspector.hex.buffer().set_text("");
        inspector.picture.set_paintable(None::<&gdk::Paintable>);
        inspector.caption.set_label("");
        inspector.truncated.set_visible(false);
        inspector.content.set_visible_child_name("text");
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
        // the content asked for (or shown) already: no second request. Another part's goes at once, so it never
        // shows under this one
        let key = (part.section.clone(), decoded);
        if self.content_key.borrow().as_ref() == Some(&key) {
            return;
        }
        self.clear_content();
        self.content_key.replace(Some(key));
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
                // a selection of the part again asks again
                self.content_key.replace(None);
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
        inspector.caption.set_label(text("caption"));
        match text("kind") {
            "image" => {
                let octets = glib::base64_decode(text("base64"));
                match gdk::Texture::from_bytes(&glib::Bytes::from_owned(octets)) {
                    Ok(texture) => {
                        // shown scaled up by whole pixels, the caption keeps its true size
                        let shown = scaled_up(&texture);
                        inspector
                            .picture
                            .set_size_request(shown.width().min(320), shown.height().min(240));
                        inspector.picture.set_paintable(Some(&shown));
                        inspector
                            .caption
                            .set_label(&image_caption(text("caption"), texture.width(), texture.height()));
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
                    .filter_map(|row| row.get("line").and_then(Value::as_str).map(str::to_string))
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

/// The widths every row shares, so the rows form columns: the section numbers and the encodings, in characters
#[derive(Clone, Copy)]
struct Columns {
    number: i32,
    encoding: i32,
}

impl Columns {
    fn of(parts: &[Part]) -> Columns {
        let widest = |counts: &mut dyn Iterator<Item = usize>| counts.max().unwrap_or(1).max(1) as i32;
        Columns {
            number: widest(&mut parts.iter().map(|part| part.number.chars().count())),
            encoding: widest(
                &mut parts
                    .iter()
                    .filter(|part| !part.multipart())
                    .filter_map(|part| part.encoding.as_ref())
                    .map(|encoding| encoding.chars().count()),
            ),
        }
    }
}

/// A row of Outline: the gutter, the indent guides the full height of the row (so they join the guides of the rows
/// around it), the content
fn outline_row(gutter: &gtk::Box, depth: usize, content: &gtk::Box) -> gtk::ListBoxRow {
    let line = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    line.append(gutter);
    line.append(&guides(depth));
    content.set_hexpand(true);
    content.set_margin_top(2);
    content.set_margin_bottom(2);
    content.set_margin_start(6);
    content.set_margin_end(10);
    line.append(content);
    gtk::ListBoxRow::builder().child(&line).build()
}

/// The gutter of a row: 12 px in, the section number right-aligned, the fold arrow, the problem glyph
fn gutter(number: &str, fold: Option<&gtk::Button>, problems: &[Problem], columns: Columns) -> gtk::Box {
    let gutter = gtk::Box::builder()
        .spacing(2)
        .margin_start(12)
        .margin_top(2)
        .height_request(22)
        .valign(gtk::Align::Start)
        .build();
    gutter.append(
        &gtk::Label::builder()
            .label(number)
            .width_chars(columns.number)
            .xalign(1.0)
            .css_classes(["dim-label", "monospace", "structure-number"])
            .build(),
    );
    match fold {
        Some(fold) => gutter.append(fold),
        None => gutter.append(&gtk::Box::builder().width_request(16).build()),
    }
    let icon = gtk::Image::builder()
        .pixel_size(14)
        .width_request(16)
        .valign(gtk::Align::Center)
        .build();
    let problem = problems.iter().find(|problem| problem.warning()).or(problems.first());
    if let Some(problem) = problem {
        icon.set_icon_name(Some(problem_icon(problem)));
        icon.add_css_class("problem");
        let all: Vec<String> = problems
            .iter()
            .map(|problem| format!("{}: {}", problem.level_word(), problem.text))
            .collect();
        icon.set_tooltip_text(Some(&all.join("\n")));
    }
    gutter.append(&icon);
    gutter
}

/// The glyph of a problem: a warning or an info
fn problem_icon(problem: &Problem) -> &'static str {
    if problem.warning() {
        "dialog-warning-symbolic"
    } else {
        // the circled i (Adwaita draws dialog-information as a light bulb)
        "help-about-symbolic"
    }
}

/// A fold arrow
fn fold_button(name: &str) -> gtk::Button {
    let arrow = gtk::Button::builder()
        .icon_name("pan-down-symbolic")
        .valign(gtk::Align::Center)
        .css_classes(["flat", "structure-fold"])
        .build();
    crate::a11y::name(&arrow, name);
    arrow
}

/// The trailing column: the encoding whole, the size and a thin bar of it against the whole message. A multipart
/// keeps the room empty, so the column lines up
fn measures(part: &Part, columns: Columns) -> gtk::Box {
    let measures = gtk::Box::builder().spacing(6).build();
    let leaf = !part.multipart();
    let encoding = label(
        if leaf {
            part.encoding.as_deref().unwrap_or("")
        } else {
            ""
        },
        &["dim-label", "caption"],
    );
    encoding.set_width_chars(columns.encoding);
    measures.append(&encoding);
    let size = part.size.unwrap_or(0);
    let text = label(
        if leaf {
            glib::format_size(size).to_string()
        } else {
            String::new()
        }
        .as_str(),
        &["numeric", "caption"],
    );
    text.set_width_chars(8);
    text.set_xalign(1.0);
    measures.append(&text);
    let track = gtk::Box::builder()
        .width_request(BAR)
        .height_request(4)
        .valign(gtk::Align::Center)
        .build();
    if leaf {
        track.add_css_class("structure-track");
        let width = (part.share * f64::from(BAR)).round().clamp(2.0, f64::from(BAR)) as i32;
        track.append(
            &gtk::Box::builder()
                .width_request(width)
                .css_classes(["structure-bar", &format!("bar-{}", part.color().name())])
                .build(),
        );
    }
    measures.append(&track);
    measures
}

/// An envelope field's row: its label in the column of the names (about 80 px), its value whole, wrapping,
/// NIL in the NIL color
fn field_row(
    name: &str,
    value: Option<&str>,
    depth: usize,
    columns: Columns,
    names: &gtk::SizeGroup,
) -> gtk::ListBoxRow {
    let content = gtk::Box::builder().height_request(22).build();
    let name_label = label(name, &["dim-label"]);
    name_label.set_margin_end(8);
    name_label.set_valign(gtk::Align::Start);
    names.add_widget(&name_label);
    content.append(&name_label);
    let value_label = label(
        value.unwrap_or("NIL"),
        if value.is_some() {
            &[]
        } else {
            &["structure-nil", "monospace"]
        },
    );
    value_label.set_wrap(true);
    value_label.set_wrap_mode(pango::WrapMode::WordChar);
    value_label.set_hexpand(true);
    value_label.set_selectable(true);
    content.append(&value_label);
    let row = outline_row(&gutter("", None, &[], columns), depth, &content);
    row.set_widget_name("envelope-field");
    crate::a11y::name(&row, &format!("{name}, {}", value.unwrap_or("NIL")));
    row
}

/// The indent guides: a 1 px line per level, the full height of the row
fn guides(depth: usize) -> gtk::Box {
    let guides = gtk::Box::builder().margin_start(6).build();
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

/// A second line of a row, under the type (past the chip)
fn second_line(child: &impl IsA<gtk::Widget>) -> gtk::Box {
    let line = gtk::Box::builder().margin_start(16).build();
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
