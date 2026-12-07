//! Structure (docs/design.md, Messages), a view of the reading pane: a message the way IMAP describes it to a client,
//! for client developers. The parts with their section numbers (what BODY[1.2] fetches), type, encoding, size and
//! lines; the header fields in their order; and the BODYSTRUCTURE as a FETCH sends it, to copy into a test. The
//! sidecar's messageStructure gives all three from ImapKit, so they never differ from what a client reads.

use std::cell::RefCell;

use adw::prelude::*;
use gtk::glib;
use serde_json::Value;

use crate::forms::plural;

/// A part's row of the sidecar's `flat` list: its section number, its type, then its encoding, size and lines before
/// the sidecar's `details` (disposition, file name, charset, boundary, Content-ID)
pub fn part_text(part: &Value) -> (String, String, String) {
    let text = |key: &str| part.get(key).and_then(Value::as_str).unwrap_or("");
    let number = |key: &str| part.get(key).and_then(Value::as_u64);
    let mut details: Vec<String> = Vec::new();
    if !text("encoding").is_empty() {
        details.push(text("encoding").to_string());
    }
    if let Some(size) = number("size") {
        details.push(glib::format_size(size).to_string());
    }
    if let Some(lines) = number("lines") {
        details.push(plural(lines, "line"));
    }
    if !text("details").is_empty() {
        details.push(text("details").to_string());
    }
    (text("part").to_string(), text("type").to_string(), details.join(", "))
}

fn boxed_list(name: &str) -> gtk::ListBox {
    let list = gtk::ListBox::new();
    list.set_selection_mode(gtk::SelectionMode::None);
    list.add_css_class("boxed-list");
    // the card ends with its last row
    list.set_valign(gtk::Align::Start);
    list.update_property(&[gtk::accessible::Property::Label(name)]);
    list
}

fn page(list: &impl IsA<gtk::Widget>) -> gtk::ScrolledWindow {
    let clamp = adw::Clamp::builder().maximum_size(900).child(list).build();
    clamp.set_margin_top(6);
    clamp.set_margin_bottom(18);
    clamp.set_margin_start(16);
    clamp.set_margin_end(16);
    gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .child(&clamp)
        .vexpand(true)
        .build()
}

fn clear(list: &gtk::ListBox) {
    while let Some(row) = list.row_at_index(0) {
        list.remove(&row);
    }
}

/// Structure in the reading pane: Parts, Headers and BODYSTRUCTURE under a switcher of their own
pub struct StructurePane {
    pub root: gtk::Box,
    pub stack: adw::ViewStack,
    parts: gtk::ListBox,
    headers: gtk::ListBox,
    text: gtk::TextView,
    /// the BODYSTRUCTURE shown, for Copy BODYSTRUCTURE
    pub bodystructure: RefCell<String>,
}

impl StructurePane {
    pub fn new() -> StructurePane {
        let parts = boxed_list("Parts");
        let headers = boxed_list("Headers");
        let text = gtk::TextView::builder()
            .editable(false)
            .monospace(true)
            .wrap_mode(gtk::WrapMode::Char)
            .top_margin(12)
            .bottom_margin(12)
            .left_margin(12)
            .right_margin(12)
            .build();
        text.update_property(&[gtk::accessible::Property::Label("BODYSTRUCTURE")]);
        text.add_css_class("card");
        let stack = adw::ViewStack::new();
        stack.add_titled(&page(&parts), Some("parts"), "Parts");
        stack.add_titled(&page(&headers), Some("headers"), "Headers");
        stack.add_titled(&page(&text), Some("bodystructure"), "BODYSTRUCTURE");
        let switcher = adw::InlineViewSwitcher::builder()
            .stack(&stack)
            .display_mode(adw::InlineViewSwitcherDisplayMode::Labels)
            .halign(gtk::Align::Center)
            .margin_top(12)
            .margin_bottom(6)
            .css_classes(["flat"])
            .build();
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        root.append(&switcher);
        root.append(&stack);
        StructurePane {
            root,
            stack,
            parts,
            headers,
            text,
            bodystructure: RefCell::default(),
        }
    }

    /// Shows the sidecar's messageStructure of a message, nothing for null
    pub fn show(&self, structure: &Value) {
        clear(&self.parts);
        for part in structure.get("flat").and_then(Value::as_array).into_iter().flatten() {
            let depth = part.get("depth").and_then(Value::as_u64).unwrap_or(0);
            let (section, kind, details) = part_text(part);
            let row = adw::ActionRow::builder()
                .title(glib::markup_escape_text(&kind))
                .subtitle(glib::markup_escape_text(&details))
                .build();
            row.set_subtitle_selectable(true);
            // the section number in a column of its own, so the numbers line up however deep the part is
            let number = gtk::Label::builder()
                .label(&section)
                .width_chars(6)
                .xalign(0.0)
                .css_classes(["dim-label", "monospace"])
                .build();
            row.add_prefix(&number);
            // the tree: a part sits under its multipart
            if depth > 0 {
                row.add_prefix(&gtk::Box::builder().width_request(depth as i32 * 20).build());
            }
            self.parts.append(&row);
        }
        clear(&self.headers);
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
        let list = structure
            .get("bodystructure")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        self.text.buffer().set_text(&list);
        self.bodystructure.replace(list);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_part_says_its_section_type_and_details() {
        let part = json!({ "part": "2", "depth": 1, "type": "application/pdf", "encoding": "base64", "size": 2048,
            "lines": null, "details": "attachment, \u{201c}a.pdf\u{201d}" });
        let (section, kind, details) = part_text(&part);
        assert_eq!((section.as_str(), kind.as_str()), ("2", "application/pdf"));
        assert_eq!(details, "base64, 2.0\u{a0}kB, attachment, \u{201c}a.pdf\u{201d}");
        // a multipart body has no section number of its own
        let body = json!({ "part": "", "type": "multipart/mixed", "details": "boundary b1" });
        assert_eq!(
            part_text(&body),
            (String::new(), "multipart/mixed".to_string(), "boundary b1".to_string())
        );
        let text =
            json!({ "part": "1", "type": "text/plain", "encoding": "7bit", "lines": 1, "details": "charset utf-8" });
        assert_eq!(part_text(&text).2, "7bit, 1 line, charset utf-8");
    }
}
