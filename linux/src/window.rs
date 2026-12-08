//! The main window (docs/design.md): an overlay split view with the sidebar (the server's state with Start or Stop,
//! then the sections in their groups) and the selected section. Below 920 sp the sidebar collapses: a toggle in the
//! section's header bar shows it over the section, as Files does.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, gio, glib, pango};

use crate::app::{APPEARANCE_PREFERENCE, APPEARANCE_SWITCHER};
use crate::generated::{COMMANDS, SECTIONS, Section, SectionInfo, group_title, words};
use crate::keys::{ActionKind, action_of};
use crate::state::{AppState, Counts, ServerState, count_text};

/// The icon name of a section's icon of shell/icons (build.rs puts them in the resources as symbolic icons)
pub fn icon_name(icon: &str) -> String {
    format!("ic-{}-symbolic", icon.replace('_', "-"))
}

/// The server's state at the top of the sidebar: a dot, Running or Stopped, where it listens, and Start or Stop
pub struct StatusView {
    pub root: gtk::Box,
    dot: gtk::Box,
    pub label: gtk::Label,
    pub detail: gtk::Label,
    pub button: gtk::Button,
}

impl StatusView {
    fn new() -> StatusView {
        let dot = gtk::Box::builder()
            .css_classes(["status-dot"])
            .valign(gtk::Align::Center)
            .halign(gtk::Align::Center)
            .build();
        let label = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["heading"])
            .ellipsize(pango::EllipsizeMode::End)
            .build();
        let detail = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["caption", "dim-label", "numeric"])
            .ellipsize(pango::EllipsizeMode::End)
            .build();
        let text = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .valign(gtk::Align::Center)
            .hexpand(true)
            .spacing(2)
            .build();
        text.append(&label);
        text.append(&detail);
        let button = gtk::Button::builder()
            .label(words::START)
            .valign(gtk::Align::Center)
            .build();
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(14)
            .css_classes(["server-status"])
            .build();
        root.append(&dot);
        root.append(&text);
        root.append(&button);
        crate::a11y::name(&root, "Server");
        StatusView {
            root,
            dot,
            label,
            detail,
            button,
        }
    }

    fn update(&self, state: &AppState) {
        self.label.set_label(state.server.label());
        for class in ["running", "stopped", "starting", "failed"] {
            self.dot.remove_css_class(class);
        }
        self.dot.add_css_class(state.server.dot_class());
        self.detail.set_label(&state.detail);
        self.detail.set_tooltip_text(Some(&state.detail));
        let running = state.server == ServerState::Running;
        self.button.set_label(if running { words::STOP } else { words::START });
        if running {
            self.button.remove_css_class("suggested-action");
        } else {
            self.button.add_css_class("suggested-action");
        }
        self.button.set_sensitive(state.server != ServerState::Starting);
        self.root
            .update_property(&[gtk::accessible::Property::Description(state.server.label())]);
    }
}

/// A section's row in the sidebar
struct SectionRow {
    info: &'static SectionInfo,
    row: gtk::ListBoxRow,
    count: gtk::Label,
}

/// What a section shows: its widget, and how it shows the app's state again
pub trait SectionView {
    fn widget(&self) -> gtk::Widget;
    fn refresh(&self);
    /// The buttons the section puts at the end of the header bar, in their order
    fn header_buttons(&self) -> Vec<gtk::Widget> {
        Vec::new()
    }
}

/// Makes the view of a section, None for a section that is not built yet
pub type SectionBuilder = Rc<dyn Fn(&'static SectionInfo) -> Option<Rc<dyn SectionView>>>;

pub struct MainWindow {
    pub window: adw::ApplicationWindow,
    pub split: adw::OverlaySplitView,
    pub list: gtk::ListBox,
    pub status: StatusView,
    /// the section's title in its header bar
    pub title: adw::WindowTitle,
    toolbar: adw::ToolbarView,
    /// the section's header bar, and the buttons the section shown put in it
    header: adw::HeaderBar,
    header_buttons: RefCell<Vec<gtk::Widget>>,
    toasts: adw::ToastOverlay,
    /// the bar over every section while the settings differ from the running ones
    pub restart_bar: gtk::Revealer,
    pub restart: gtk::Button,
    pub discard: gtk::Button,
    rows: Vec<SectionRow>,
    selected: Cell<Section>,
    builder: RefCell<Option<SectionBuilder>>,
    current: RefCell<Option<Rc<dyn SectionView>>>,
}

impl MainWindow {
    pub fn new(application: &adw::Application, menu: &gio::Menu) -> Rc<MainWindow> {
        let (width, height) = default_size();
        let window = adw::ApplicationWindow::builder()
            .application(application)
            .title(words::APP_NAME)
            .default_width(width)
            .default_height(height)
            .width_request(360)
            .height_request(400)
            .build();

        // the sidebar: its header bar with the primary menu, the server's state, the sections
        let menu_button = gtk::MenuButton::builder()
            .icon_name("open-menu-symbolic")
            .menu_model(menu)
            .primary(true)
            .tooltip_text("Main menu")
            .build();
        crate::a11y::name(&menu_button, "Main menu");
        if let Some(popover) = menu_button.popover().and_downcast::<gtk::PopoverMenu>() {
            popover.add_child(&appearance_switcher(), APPEARANCE_SWITCHER);
        }
        let sidebar_header = adw::HeaderBar::builder()
            .show_end_title_buttons(false)
            .title_widget(&adw::WindowTitle::new(words::APP_NAME, ""))
            .build();
        sidebar_header.pack_end(&menu_button);

        let status = StatusView::new();
        let list = gtk::ListBox::builder()
            .css_classes(["navigation-sidebar"])
            .selection_mode(gtk::SelectionMode::Single)
            .build();
        crate::a11y::name(&list, "Sections");
        let mut rows = Vec::new();
        for info in SECTIONS {
            let (row, count) = section_row(info);
            list.append(&row);
            rows.push(SectionRow { info, row, count });
        }
        // a heading over the first section of each group
        list.set_header_func(|row, before| {
            let group = SECTIONS[row.index() as usize].group;
            let first = before.is_none_or(|before| SECTIONS[before.index() as usize].group != group);
            if !first {
                row.set_header(None::<&gtk::Widget>);
                return;
            }
            let heading = gtk::Label::builder()
                .label(group_title(group))
                .xalign(0.0)
                .css_classes(["sidebar-heading", "dim-label"])
                .build();
            if before.is_none() {
                heading.add_css_class("first");
            }
            row.set_header(Some(&heading));
        });

        let sidebar_box = gtk::Box::new(gtk::Orientation::Vertical, 0);
        sidebar_box.append(&status.root);
        sidebar_box.append(&list);
        let sidebar_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .child(&sidebar_box)
            .build();
        let sidebar_view = adw::ToolbarView::new();
        sidebar_view.add_top_bar(&sidebar_header);
        sidebar_view.set_content(Some(&sidebar_scroll));
        // the section: a header bar with the sidebar's toggle and its title, the restart bar, then its page
        let toolbar = adw::ToolbarView::new();
        let title = adw::WindowTitle::new(SECTIONS[0].title, "");
        // the title stays in the middle whatever buttons a section puts at the end (Connections)
        let header = adw::HeaderBar::builder()
            .title_widget(&title)
            .centering_policy(adw::CenteringPolicy::Strict)
            .build();
        // active: the binding below gives the split view its state, and a wide window starts with the sidebar
        let show_sidebar = gtk::ToggleButton::builder()
            .icon_name("sidebar-show-symbolic")
            .tooltip_text("Show sidebar")
            .visible(false)
            .active(true)
            .build();
        crate::a11y::name(&show_sidebar, "Show sidebar");
        header.pack_start(&show_sidebar);
        toolbar.add_top_bar(&header);
        let (restart_bar, restart, discard) = restart_bar();
        toolbar.add_top_bar(&restart_bar);

        let split = adw::OverlaySplitView::builder()
            .sidebar(&sidebar_view)
            .content(&toolbar)
            .min_sidebar_width(220.0)
            .max_sidebar_width(280.0)
            .build();
        show_sidebar
            .bind_property("active", &split, "show-sidebar")
            .bidirectional()
            .sync_create()
            .build();
        let toasts = adw::ToastOverlay::new();
        toasts.set_child(Some(&split));
        window.set_content(Some(&toasts));
        // below this the sidebar goes over the section, shown with the toggle
        let breakpoint =
            adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 920sp").expect("a condition"));
        breakpoint.add_setter(&split, "collapsed", Some(&true.to_value()));
        breakpoint.add_setter(&show_sidebar, "visible", Some(&true.to_value()));
        // a narrow header bar keeps its title in the middle only where there is room
        breakpoint.add_setter(
            &header,
            "centering-policy",
            Some(&adw::CenteringPolicy::Loose.to_value()),
        );
        // collapsing hides the sidebar; a wide window shows it again
        let shown = split.clone();
        breakpoint.connect_unapply(move |_| shown.set_show_sidebar(true));
        let hidden = split.clone();
        breakpoint.connect_apply(move |_| hidden.set_show_sidebar(false));
        window.add_breakpoint(breakpoint);

        let main = Rc::new(MainWindow {
            window,
            split,
            list,
            status,
            title,
            toolbar,
            header,
            header_buttons: RefCell::default(),
            toasts,
            restart_bar,
            restart,
            discard,
            rows,
            selected: Cell::new(Section::Overview),
            builder: RefCell::default(),
            current: RefCell::default(),
        });
        let weak = Rc::downgrade(&main);
        main.list.connect_row_selected(move |_, row| {
            if let (Some(main), Some(row)) = (weak.upgrade(), row) {
                main.show(SECTIONS[row.index() as usize].id);
            }
        });
        let weak = Rc::downgrade(&main);
        main.list.connect_row_activated(move |_, _| {
            if let Some(main) = weak.upgrade() {
                main.show_section_only();
            }
        });
        // F6 (and Shift+F6) moves between the sidebar and the section
        let keys = gtk::ShortcutController::new();
        keys.set_scope(gtk::ShortcutScope::Global);
        for trigger in ["F6", "<Shift>F6"] {
            let weak = Rc::downgrade(&main);
            keys.add_shortcut(gtk::Shortcut::new(
                gtk::ShortcutTrigger::parse_string(trigger),
                Some(gtk::CallbackAction::new(move |_, _| {
                    if let Some(main) = weak.upgrade() {
                        main.next_pane();
                    }
                    glib::Propagation::Stop
                })),
            ));
        }
        main.window.add_controller(keys);
        main.select(Section::Overview);
        main
    }

    /// On a collapsed window the sidebar goes away, so the section is seen
    fn show_section_only(&self) {
        if self.split.is_collapsed() {
            self.split.set_show_sidebar(false);
        }
    }

    /// Shows a section and selects it in the sidebar; on a narrow window the section takes the window
    pub fn select(&self, section: Section) {
        if let Some(row) = self.rows.iter().find(|row| row.info.id == section) {
            self.list.select_row(Some(&row.row));
        }
        self.show(section);
        self.show_section_only();
    }

    /// F6: the focus from the sidebar to the section's first control, or back to the sidebar's selected row
    pub fn next_pane(&self) {
        let in_sidebar = gtk::prelude::GtkWindowExt::focus(&self.window)
            .is_some_and(|focus| focus.is_ancestor(&self.list) || focus == *self.list.upcast_ref::<gtk::Widget>());
        if in_sidebar {
            self.show_section_only();
            if let Some(content) = self.toolbar.content() {
                content.child_focus(gtk::DirectionType::TabForward);
            }
        } else {
            self.split.set_show_sidebar(true);
            if let Some(row) = self.list.selected_row() {
                row.grab_focus();
            }
        }
    }

    pub fn selected(&self) -> Section {
        self.selected.get()
    }

    /// The number of sections the sidebar lists
    pub fn section_count(&self) -> usize {
        let mut count = 0;
        let mut child = self.list.first_child();
        while let Some(widget) = child {
            if widget.is::<gtk::ListBoxRow>() {
                count += 1;
            }
            child = widget.next_sibling();
        }
        count
    }

    fn show(&self, section: Section) {
        let Some(info) = SECTIONS.iter().find(|info| info.id == section) else {
            return;
        };
        if self.selected.replace(section) == section && self.toolbar.content().is_some() {
            return;
        }
        self.title.set_title(info.title);
        // the view shown goes first, so it lets go of what it watches before the next one starts
        self.current.take();
        self.toolbar.set_content(None::<&gtk::Widget>);
        for button in self.header_buttons.take() {
            self.header.remove(&button);
        }
        let builder = self.builder.borrow().clone();
        if let Some(view) = builder.and_then(|build| build(info)) {
            self.toolbar.set_content(Some(&view.widget()));
            let buttons = view.header_buttons();
            // pack_end puts each one before the ones packed earlier
            for button in buttons.iter().rev() {
                self.header.pack_end(button);
            }
            self.header_buttons.replace(buttons);
            view.refresh();
            self.current.replace(Some(view));
        }
    }

    /// Makes the sections' views with `builder` from now on, starting with the one shown
    pub fn set_builder(&self, builder: SectionBuilder) {
        self.builder.replace(Some(builder));
        self.toolbar.set_content(None::<&gtk::Widget>);
        self.show(self.selected.get());
    }

    /// Shows the app's state again in the section shown
    pub fn refresh_section(&self) {
        let current = self.current.borrow().clone();
        if let Some(view) = current {
            view.refresh();
        }
    }

    /// The view of the section shown
    pub fn current(&self) -> Option<Rc<dyn SectionView>> {
        self.current.borrow().clone()
    }

    /// Shows or hides the restart bar
    pub fn set_changed(&self, changed: bool) {
        self.restart_bar.set_reveal_child(changed);
    }

    /// A short note at the bottom of the window (Copied)
    pub fn toast(&self, text: &str) {
        let toast = adw::Toast::new(text);
        // the words as they are (a user name with & or < in a result)
        toast.set_use_markup(false);
        toast.set_timeout(2);
        self.toasts.add_toast(toast);
    }

    /// The count after a section, None when none shows
    #[cfg(feature = "e2e")]
    pub fn count_shown(&self, section: Section) -> Option<String> {
        let row = self.rows.iter().find(|row| row.info.id == section)?;
        row.count.is_visible().then(|| row.count.label().to_string())
    }

    /// Shows the server's state and the line under it
    pub fn update_status(&self, state: &AppState) {
        self.status.update(state);
    }

    /// Shows the counts after the sections that have one (their `badge`), touching only the rows whose count changed
    pub fn update_counts(&self, counts: &Counts) {
        for row in &self.rows {
            let Some(badge) = row.info.badge else { continue };
            let count = count_text(counts.get(badge));
            if row.count.is_visible() == count.is_some() && count.as_deref().is_none_or(|c| row.count.label() == c) {
                continue;
            }
            let title = row.info.title;
            match count {
                Some(count) => {
                    row.count.set_label(&count);
                    row.count.set_visible(true);
                    crate::a11y::name(&row.row, &format!("{title}, {count}"));
                }
                None => {
                    row.count.set_visible(false);
                    crate::a11y::name(&row.row, title);
                }
            }
        }
    }
}

/// The window's first size: 1280 x 800 where it fits in 85% of the monitor, else 1040 x 700
fn default_size() -> (i32, i32) {
    let monitor = gdk::Display::default()
        .and_then(|display| display.monitors().item(0))
        .and_downcast::<gdk::Monitor>();
    let fits = monitor.is_some_and(|monitor| {
        let area = monitor.geometry();
        1280.0 <= area.width() as f64 * 0.85 && 800.0 <= area.height() as f64 * 0.85
    });
    if fits { (1280, 800) } else { (1040, 700) }
}

/// The restart bar: what changed needs a restart, Discard and Restart; hidden until the settings change
fn restart_bar() -> (gtk::Revealer, gtk::Button, gtk::Button) {
    let icon = gtk::Image::builder()
        .icon_name("view-refresh-symbolic")
        .valign(gtk::Align::Center)
        .build();
    let text = gtk::Label::builder()
        .label(words::RESTART_BAR)
        .wrap(true)
        .xalign(0.0)
        .hexpand(true)
        .build();
    let discard = gtk::Button::builder()
        .label(words::DISCARD)
        .valign(gtk::Align::Center)
        .build();
    let restart = gtk::Button::builder()
        .label(words::RESTART)
        .valign(gtk::Align::Center)
        .css_classes(["suggested-action"])
        .build();
    let bar = gtk::Box::builder().spacing(12).css_classes(["restart-bar"]).build();
    bar.append(&icon);
    bar.append(&text);
    bar.append(&discard);
    bar.append(&restart);
    crate::a11y::name(&bar, words::RESTART_BAR);
    let revealer = gtk::Revealer::builder()
        .child(&bar)
        .transition_type(gtk::RevealerTransitionType::SlideDown)
        .reveal_child(false)
        .build();
    (revealer, restart, discard)
}

/// A section's row: its icon, its title and the count after it
fn section_row(info: &SectionInfo) -> (gtk::ListBoxRow, gtk::Label) {
    let icon = gtk::Image::from_icon_name(&icon_name(info.icon));
    let title = gtk::Label::builder()
        .label(info.title)
        .xalign(0.0)
        .hexpand(true)
        .ellipsize(pango::EllipsizeMode::End)
        .build();
    let count = gtk::Label::builder()
        .css_classes(["dim-label", "numeric", "sidebar-count"])
        .visible(false)
        .build();
    let line = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    line.append(&icon);
    line.append(&title);
    line.append(&count);
    let row = gtk::ListBoxRow::builder().child(&line).name(info.name).build();
    crate::a11y::name(&row, info.title);
    (row, count)
}

/// The appearance at the top of the primary menu, as GNOME's apps have it: a round button for each value of the
/// table's radio commands (System, Light, Dark), on the stateful action of the preference
fn appearance_switcher() -> gtk::Box {
    let switcher = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(18)
        .halign(gtk::Align::Center)
        .css_classes(["appearance-switcher"])
        .build();
    let mut first: Option<gtk::CheckButton> = None;
    for info in COMMANDS {
        let (name, ActionKind::Radio(value)) = action_of(info) else {
            continue;
        };
        if info.check_preference != Some(APPEARANCE_PREFERENCE) {
            continue;
        }
        let button = gtk::CheckButton::builder()
            .action_name(format!("app.{name}"))
            .action_target(&value.to_variant())
            .tooltip_text(info.label)
            .css_classes([value.as_str()])
            .build();
        crate::a11y::name(&button, &format!("{} {}", words::APPEARANCE, info.label));
        match &first {
            Some(first) => button.set_group(Some(first)),
            None => first = Some(button.clone()),
        }
        switcher.append(&button);
    }
    switcher
}
