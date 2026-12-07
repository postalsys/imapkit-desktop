//! The rows of the settings forms (docs/design.md, Rows): built from the table's rows (generated/ui.rs, PAGES) in
//! one exhaustive match over their kind, each bound to its setting in the draft by its dotted key path. A row shows
//! the draft's value and writes the user's changes back; a row whose setting depends on another is grayed out while
//! that one is off.

use std::cell::Cell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::glib;
use serde_json::{Value, json};

use crate::generated::{Row, RowKind, words};
use crate::state::{AppState, parse_number};

/// Writes a setting of the draft: its key path and value
pub type Edit = Rc<dyn Fn(&str, Value)>;

const PORT_MAX: f64 = 65535.0;

/// The width of every number field, so their left edges line up
const NUMBER_WIDTH: i32 = 140;
/// The column after a number field: its unit, or an optional port's switch
const UNIT_WIDTH: i32 = 76;

enum Control {
    Toggle(adw::SwitchRow),
    Port(gtk::SpinButton),
    OptionalPort(gtk::SpinButton, gtk::Switch),
    /// a number that may be empty, for no limit or the default
    NullableNumber(gtk::Entry),
    Number(gtk::SpinButton),
    /// text in the row itself
    TextRow(adw::EntryRow),
    /// text in a field on the right, for a row with a line of description
    TextField(gtk::Editable),
    Choice(gtk::DropDown),
}

pub struct SettingRow {
    pub row: &'static Row,
    pub widget: adw::PreferencesRow,
    control: Control,
    /// set while the row shows the draft, so its own signals do not write the value back
    updating: Cell<bool>,
    /// the port an optional port goes back to when it is switched on again
    last_port: Cell<i64>,
}

/// A number field of the one width, with up and down buttons
fn spin(row: &Row, min: f64, max: f64) -> gtk::SpinButton {
    let spin = gtk::SpinButton::with_range(min, max, 1.0);
    spin.set_digits(0);
    spin.set_numeric(true);
    spin.set_width_request(NUMBER_WIDTH);
    spin.set_valign(gtk::Align::Center);
    spin.update_property(&[gtk::accessible::Property::Label(row.title)]);
    spin
}

/// A row with a number field on the right, then the column of its unit (empty without one) or `after`
fn number_row(row: &Row, field: &impl IsA<gtk::Widget>, after: Option<&gtk::Widget>) -> adw::ActionRow {
    let action = action_row(row);
    action.add_suffix(field);
    let column = gtk::Box::builder()
        .width_request(UNIT_WIDTH)
        .valign(gtk::Align::Center)
        .build();
    if let Some(after) = after {
        column.append(after);
    } else if let Some(unit) = row.unit {
        column.append(&unit_label(unit));
    }
    action.add_suffix(&column);
    action.set_activatable_widget(Some(field));
    action
}

fn action_row(row: &Row) -> adw::ActionRow {
    let action = adw::ActionRow::builder().title(row.title).build();
    if let Some(description) = row.description {
        action.set_subtitle(&glib::markup_escape_text(description));
    }
    action
}

/// The unit after a number, in the quieter color
fn unit_label(unit: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(unit)
        .xalign(0.0)
        .css_classes(["dim-label"])
        .valign(gtk::Align::Center)
        .build()
}

impl SettingRow {
    /// The row's widget and control: every kind in one match, so a new kind fails the build until it is drawn
    pub fn new(row: &'static Row, edit: Edit) -> Rc<SettingRow> {
        let (widget, control): (adw::PreferencesRow, Control) = match row.kind {
            RowKind::Toggle => {
                let switch = adw::SwitchRow::builder().title(row.title).build();
                if let Some(description) = row.description {
                    switch.set_subtitle(&glib::markup_escape_text(description));
                }
                (switch.clone().upcast(), Control::Toggle(switch))
            }
            RowKind::Port => {
                let spin = spin(row, 1.0, PORT_MAX);
                (number_row(row, &spin, None).upcast(), Control::Port(spin))
            }
            RowKind::OptionalPort => {
                let spin = spin(row, 1.0, PORT_MAX);
                let switch = gtk::Switch::builder()
                    .valign(gtk::Align::Center)
                    .halign(gtk::Align::Start)
                    .build();
                switch.update_property(&[gtk::accessible::Property::Label(row.title)]);
                let action = number_row(row, &spin, Some(switch.upcast_ref()));
                (action.upcast(), Control::OptionalPort(spin, switch))
            }
            RowKind::Number if row.nullable => {
                let entry = gtk::Entry::builder()
                    // what an empty field means: the default's value, else no limit
                    .placeholder_text(row.empty.unwrap_or(words::NO_LIMIT))
                    .input_purpose(gtk::InputPurpose::Digits)
                    .width_chars(4)
                    .width_request(NUMBER_WIDTH)
                    .xalign(1.0)
                    .valign(gtk::Align::Center)
                    .build();
                entry.update_property(&[gtk::accessible::Property::Label(row.title)]);
                (number_row(row, &entry, None).upcast(), Control::NullableNumber(entry))
            }
            RowKind::Number => {
                let spin = spin(row, row.min as f64, row.max as f64);
                (number_row(row, &spin, None).upcast(), Control::Number(spin))
            }
            RowKind::Text if row.description.is_some() => {
                let action = action_row(row);
                let entry: gtk::Editable = if row.secret {
                    gtk::PasswordEntry::builder()
                        .show_peek_icon(true)
                        .width_request(220)
                        .valign(gtk::Align::Center)
                        .build()
                        .upcast()
                } else {
                    gtk::Entry::builder()
                        .width_request(220)
                        .valign(gtk::Align::Center)
                        .build()
                        .upcast()
                };
                entry.update_property(&[gtk::accessible::Property::Label(row.title)]);
                action.add_suffix(&entry);
                action.set_activatable_widget(Some(&entry));
                (action.upcast(), Control::TextField(entry))
            }
            RowKind::Text => {
                let entry: adw::EntryRow = if row.secret {
                    adw::PasswordEntryRow::builder().title(row.title).build().upcast()
                } else {
                    adw::EntryRow::builder().title(row.title).build()
                };
                (entry.clone().upcast(), Control::TextRow(entry))
            }
            RowKind::Choice => {
                // a drop-down on the right rather than a combo row, which cuts its value short beside a long line
                let action = action_row(row);
                let labels: Vec<&str> = row.choices.iter().map(|choice| choice.label).collect();
                let dropdown = gtk::DropDown::builder()
                    .model(&gtk::StringList::new(&labels))
                    .valign(gtk::Align::Center)
                    .build();
                dropdown.update_property(&[gtk::accessible::Property::Label(row.title)]);
                action.add_suffix(&dropdown);
                action.set_activatable_widget(Some(&dropdown));
                (action.upcast(), Control::Choice(dropdown))
            }
        };
        let setting = Rc::new(SettingRow {
            row,
            widget,
            control,
            updating: Cell::new(false),
            last_port: Cell::new(row.default_value),
        });
        setting.connect(edit);
        setting
    }

    /// Writes the user's changes back to the draft
    fn connect(self: &Rc<Self>, edit: Edit) {
        let key = self.row.key;
        let weak = Rc::downgrade(self);
        let write = move |value: Value| {
            if let Some(setting) = weak.upgrade()
                && !setting.updating.get()
            {
                edit(key, value);
            }
        };
        match &self.control {
            Control::Toggle(switch) => {
                switch.connect_active_notify(move |switch| write(json!(switch.is_active())));
            }
            Control::Port(spin) | Control::Number(spin) => {
                spin.connect_value_notify(move |spin| write(json!(spin.value() as i64)));
            }
            Control::OptionalPort(spin, switch) => {
                let weak = Rc::downgrade(self);
                let on_switch = write.clone();
                switch.connect_active_notify(move |switch| {
                    let port = weak.upgrade().map_or(0, |setting| setting.last_port.get());
                    on_switch(json!(if switch.is_active() { port } else { 0 }));
                });
                spin.connect_value_notify(move |spin| write(json!(spin.value() as i64)));
            }
            Control::NullableNumber(entry) => {
                let (min, max) = (self.row.min, self.row.max);
                entry.connect_changed(move |entry| {
                    let text = entry.text();
                    let value = if text.trim().is_empty() {
                        Some(Value::Null)
                    } else {
                        parse_number(&text, min, max).map(|number| json!(number))
                    };
                    match value {
                        Some(value) => {
                            entry.remove_css_class("error");
                            write(value);
                        }
                        None => entry.add_css_class("error"),
                    }
                });
            }
            Control::TextRow(entry) => {
                entry.connect_changed(move |entry| write(json!(entry.text().as_str())));
            }
            Control::TextField(entry) => {
                entry.connect_changed(move |entry| write(json!(entry.text().as_str())));
            }
            Control::Choice(dropdown) => {
                let choices = self.row.choices;
                dropdown.connect_selected_notify(move |dropdown| {
                    if let Some(choice) = choices.get(dropdown.selected() as usize) {
                        write(json!(choice.value));
                    }
                });
            }
        }
    }

    /// Shows the draft's value; a field keeps what the user types while it holds the same value
    pub fn refresh(&self, state: &AppState) {
        self.updating.set(true);
        let value = state.value(self.row.key);
        let number = value.and_then(Value::as_i64);
        let text = value.and_then(Value::as_str).unwrap_or("");
        let enabled = self
            .row
            .enabled_by
            .is_none_or(|key| state.value(key).and_then(Value::as_bool).unwrap_or(false));
        match &self.control {
            Control::Toggle(switch) => switch.set_active(value.and_then(Value::as_bool).unwrap_or(false)),
            Control::Port(spin) => set_spin(spin, number.unwrap_or(self.row.default_value)),
            Control::Number(spin) => set_spin(spin, number.unwrap_or(self.row.min)),
            Control::OptionalPort(spin, switch) => {
                let port = number.unwrap_or(0);
                if port > 0 {
                    self.last_port.set(port);
                }
                switch.set_active(port > 0);
                set_spin(spin, if port > 0 { port } else { self.last_port.get() });
                spin.set_sensitive(enabled && port > 0);
            }
            Control::NullableNumber(entry) => {
                // the field's own text stays while it means the same number (typing "0" before "08")
                let shown = parse_number(&entry.text(), self.row.min, self.row.max);
                if shown != number || (number.is_none() && !entry.text().is_empty()) {
                    entry.set_text(&number.map(|n| n.to_string()).unwrap_or_default());
                }
            }
            Control::TextRow(entry) => {
                if entry.text() != text {
                    entry.set_text(text);
                }
            }
            Control::TextField(entry) => {
                if entry.text() != text {
                    entry.set_text(text);
                }
            }
            Control::Choice(dropdown) => {
                let index = self
                    .row
                    .choices
                    .iter()
                    .position(|choice| Some(choice.value) == value.and_then(Value::as_str));
                dropdown.set_selected(index.unwrap_or(0) as u32);
            }
        }
        self.widget.set_sensitive(enabled);
        self.updating.set(false);
    }
}

fn set_spin(spin: &gtk::SpinButton, value: i64) {
    if spin.value() as i64 != value {
        spin.set_value(value as f64);
    }
}
