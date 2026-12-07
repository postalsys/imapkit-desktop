//! The main window (docs/design.md): a navigation split view with the sidebar (the server's state with Start or Stop,
//! then the sections in their groups) and the selected section. On a narrow window the split view collapses and the
//! sidebar and the section are shown one at a time, as libadwaita does.

use std::cell::Cell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gio, pango};

use crate::app::APPEARANCE_SWITCHER;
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
        root.update_property(&[gtk::accessible::Property::Label("Server")]);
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

pub struct MainWindow {
    pub window: adw::ApplicationWindow,
    pub split: adw::NavigationSplitView,
    pub list: gtk::ListBox,
    pub status: StatusView,
    pub content: adw::NavigationPage,
    toolbar: adw::ToolbarView,
    rows: Vec<SectionRow>,
    selected: Cell<Section>,
}

impl MainWindow {
    pub fn new(application: &adw::Application, menu: &gio::Menu) -> Rc<MainWindow> {
        let window = adw::ApplicationWindow::builder()
            .application(application)
            .title(words::APP_NAME)
            .default_width(1040)
            .default_height(700)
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
        if let Some(popover) = menu_button.popover().and_downcast::<gtk::PopoverMenu>() {
            popover.add_child(&appearance_switcher(), APPEARANCE_SWITCHER);
        }
        let sidebar_header = adw::HeaderBar::new();
        sidebar_header.pack_end(&menu_button);

        let status = StatusView::new();
        let list = gtk::ListBox::builder()
            .css_classes(["navigation-sidebar"])
            .selection_mode(gtk::SelectionMode::Single)
            .build();
        list.update_property(&[gtk::accessible::Property::Label("Sections")]);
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
        let sidebar = adw::NavigationPage::builder()
            .title(words::APP_NAME)
            .tag("sidebar")
            .child(&sidebar_view)
            .build();

        // the section: a header bar with its title, then its page
        let toolbar = adw::ToolbarView::new();
        toolbar.add_top_bar(&adw::HeaderBar::new());
        let content = adw::NavigationPage::builder()
            .title(SECTIONS[0].title)
            .tag("content")
            .child(&toolbar)
            .build();

        let split = adw::NavigationSplitView::builder()
            .sidebar(&sidebar)
            .content(&content)
            .min_sidebar_width(220.0)
            .max_sidebar_width(280.0)
            .build();
        window.set_content(Some(&split));
        // GNOME Settings collapses at about this width
        let breakpoint =
            adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 600sp").expect("a condition"));
        breakpoint.add_setter(&split, "collapsed", Some(&true.to_value()));
        window.add_breakpoint(breakpoint);

        let main = Rc::new(MainWindow {
            window,
            split,
            list,
            status,
            content,
            toolbar,
            rows,
            selected: Cell::new(Section::Overview),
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
                main.split.set_show_content(true);
            }
        });
        main.select(Section::Overview);
        main.split.set_show_content(false);
        main
    }

    /// Shows a section and selects it in the sidebar; on a narrow window the section takes the window
    pub fn select(&self, section: Section) {
        if let Some(row) = self.rows.iter().find(|row| row.info.id == section) {
            self.list.select_row(Some(&row.row));
        }
        self.show(section);
        self.split.set_show_content(true);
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
        if self.selected.replace(section) != section || self.toolbar.content().is_none() {
            self.content.set_title(info.title);
            self.toolbar.set_content(Some(&section_page(info)));
        }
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
                    row.row
                        .update_property(&[gtk::accessible::Property::Label(&format!("{title}, {count}"))]);
                }
                None => {
                    row.count.set_visible(false);
                    row.row.update_property(&[gtk::accessible::Property::Label(title)]);
                }
            }
        }
    }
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
    row.update_property(&[gtk::accessible::Property::Label(info.title)]);
    (row, count)
}

/// The page of a section: the line that says what it is for, then its content, for now a note that it is being built
fn section_page(info: &SectionInfo) -> adw::PreferencesPage {
    let page = adw::PreferencesPage::new();
    let intro = adw::PreferencesGroup::new();
    let subtitle = gtk::Label::builder()
        .label(info.subtitle)
        .xalign(0.0)
        .wrap(true)
        .css_classes(["dim-label", "section-subtitle"])
        .build();
    intro.add(&subtitle);
    page.add(&intro);

    let placeholder = adw::PreferencesGroup::new();
    let status = adw::StatusPage::builder()
        .icon_name(icon_name(info.icon))
        .description(words::COMING_SOON)
        .css_classes(["compact", "section-placeholder"])
        .vexpand(true)
        .build();
    placeholder.add(&status);
    page.add(&placeholder);
    page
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
        let button = gtk::CheckButton::builder()
            .action_name(format!("app.{name}"))
            .action_target(&value.to_variant())
            .tooltip_text(info.label)
            .css_classes([value.as_str()])
            .build();
        button.update_property(&[gtk::accessible::Property::Label(&format!(
            "{} {}",
            words::APPEARANCE,
            info.label
        ))]);
        match &first {
            Some(first) => button.set_group(Some(first)),
            None => first = Some(button.clone()),
        }
        switcher.append(&button);
    }
    switcher
}
