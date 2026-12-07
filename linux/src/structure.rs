//! Structure (docs/design.md, Messages): a message the way IMAP describes it to a client, for client developers. The
//! parts with their section numbers (what BODY[1.2] fetches), type, encoding, size and lines; the header fields in
//! their order; and the BODYSTRUCTURE as a FETCH sends it, to copy into a test. The sidecar's messageStructure gives
//! all three from ImapKit, so they never differ from what a client reads.

use adw::prelude::*;
use gtk::glib;
use serde_json::Value;

/// A part's row: its section number and type, then what else a developer looks for
pub fn part_text(part: &Value) -> (String, String) {
    let text = |key: &str| part.get(key).and_then(Value::as_str).unwrap_or("");
    let number = |key: &str| part.get(key).and_then(Value::as_u64);
    let section = if text("part").is_empty() { "Body" } else { text("part") };
    let mut details: Vec<String> = Vec::new();
    if !text("encoding").is_empty() {
        details.push(text("encoding").to_string());
    }
    if let Some(size) = number("size") {
        details.push(glib::format_size(size).to_string());
    }
    if let Some(lines) = number("lines") {
        details.push(if lines == 1 {
            "1 line".to_string()
        } else {
            format!("{lines} lines")
        });
    }
    if !text("disposition").is_empty() {
        details.push(text("disposition").to_string());
    }
    if !text("filename").is_empty() {
        details.push(format!("\u{201c}{}\u{201d}", text("filename")));
    }
    let parameters = part.get("parameters");
    for key in ["charset", "boundary"] {
        if let Some(value) = parameters.and_then(|p| p.get(key)).and_then(Value::as_str) {
            details.push(format!("{key} {value}"));
        }
    }
    if !text("id").is_empty() {
        details.push(format!("Content-ID {}", text("id")));
    }
    (format!("{section}  {}", text("type")), details.join(", "))
}

/// The parts in tree order with their depth
pub fn flatten(part: &Value, depth: usize, out: &mut Vec<(usize, Value)>) {
    out.push((depth, part.clone()));
    for child in part.get("parts").and_then(Value::as_array).into_iter().flatten() {
        flatten(child, depth + 1, out);
    }
}

fn boxed_list() -> gtk::ListBox {
    let list = gtk::ListBox::new();
    list.set_selection_mode(gtk::SelectionMode::None);
    list.add_css_class("boxed-list");
    // the card ends with its last row
    list.set_valign(gtk::Align::Start);
    list
}

fn page(list: &impl IsA<gtk::Widget>) -> gtk::ScrolledWindow {
    let clamp = adw::Clamp::builder().maximum_size(900).child(list).build();
    clamp.set_margin_top(12);
    clamp.set_margin_bottom(18);
    clamp.set_margin_start(12);
    clamp.set_margin_end(12);
    gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .child(&clamp)
        .vexpand(true)
        .build()
}

/// The Structure dialog of a message: Parts, Headers and BODYSTRUCTURE in a view switcher
pub fn dialog(subject: &str, structure: &Value) -> adw::Dialog {
    let parts = boxed_list();
    parts.update_property(&[gtk::accessible::Property::Label("Parts")]);
    let mut flat = Vec::new();
    flatten(structure.get("structure").unwrap_or(&Value::Null), 0, &mut flat);
    for (depth, part) in flat {
        let (title, subtitle) = part_text(&part);
        let row = adw::ActionRow::builder()
            .title(glib::markup_escape_text(&title))
            .subtitle(glib::markup_escape_text(&subtitle))
            .build();
        row.set_subtitle_selectable(true);
        // the tree: a part sits under its multipart
        if depth > 0 {
            row.add_prefix(&gtk::Box::builder().width_request(depth as i32 * 20).build());
        }
        parts.append(&row);
    }

    let headers = boxed_list();
    headers.update_property(&[gtk::accessible::Property::Label("Headers")]);
    for field in structure.get("headers").and_then(Value::as_array).into_iter().flatten() {
        let text = |key: &str| field.get(key).and_then(Value::as_str).unwrap_or("").to_string();
        let row = adw::ActionRow::builder()
            .title(glib::markup_escape_text(&text("name")))
            .subtitle(glib::markup_escape_text(&text("value")))
            .build();
        row.add_css_class("property");
        row.set_subtitle_selectable(true);
        headers.append(&row);
    }

    let list = structure
        .get("bodystructure")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let text = gtk::TextView::builder()
        .editable(false)
        .monospace(true)
        .wrap_mode(gtk::WrapMode::Char)
        .top_margin(12)
        .bottom_margin(12)
        .left_margin(12)
        .right_margin(12)
        .build();
    text.buffer().set_text(&list);
    text.update_property(&[gtk::accessible::Property::Label("BODYSTRUCTURE")]);
    text.add_css_class("card");
    let bodystructure = page(&text);

    let stack = adw::ViewStack::new();
    stack.add_titled_with_icon(
        &page(&parts),
        Some("parts"),
        "Parts",
        "ic-text-bullet-list-tree-symbolic",
    );
    stack.add_titled_with_icon(&page(&headers), Some("headers"), "Headers", "ic-mail-symbolic");
    stack.add_titled_with_icon(
        &bodystructure,
        Some("bodystructure"),
        "BODYSTRUCTURE",
        "ic-code-symbolic",
    );
    let switcher = adw::ViewSwitcher::builder()
        .stack(&stack)
        .policy(adw::ViewSwitcherPolicy::Wide)
        .build();

    let copy = gtk::Button::with_label("Copy BODYSTRUCTURE");
    copy.connect_clicked(move |button| {
        button.clipboard().set_text(&list);
    });
    let header = adw::HeaderBar::new();
    header.pack_start(&copy);
    // the switcher under the title, so the title keeps naming the message
    let bar = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    bar.set_halign(gtk::Align::Center);
    bar.set_margin_bottom(6);
    bar.append(&switcher);
    let view = adw::ToolbarView::new();
    view.add_top_bar(&header);
    view.add_top_bar(&bar);
    view.set_content(Some(&stack));
    adw::Dialog::builder()
        .title(format!("Structure of \u{201c}{subject}\u{201d}"))
        .content_width(760)
        .content_height(560)
        .child(&view)
        .build()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_part_says_its_section_type_and_details() {
        let part = json!({ "part": "2", "type": "application/pdf", "parameters": { "name": "a.pdf" }, "encoding": "base64",
            "size": 2048, "lines": null, "disposition": "attachment", "filename": "a.pdf", "id": null });
        let (title, subtitle) = part_text(&part);
        assert_eq!(title, "2  application/pdf");
        assert_eq!(subtitle, "base64, 2.0\u{a0}kB, attachment, \u{201c}a.pdf\u{201d}");
        let body = json!({ "part": "", "type": "multipart/mixed", "parameters": { "boundary": "b1" } });
        assert_eq!(
            part_text(&body),
            ("Body  multipart/mixed".to_string(), "boundary b1".to_string())
        );
        let text = json!({ "part": "1", "type": "text/plain", "parameters": { "charset": "utf-8" }, "encoding": "7bit", "lines": 1 });
        assert_eq!(part_text(&text).1, "7bit, 1 line, charset utf-8");
    }

    #[test]
    fn the_tree_is_listed_in_order_with_depths() {
        let tree = json!({ "part": "", "parts": [{ "part": "1" }, { "part": "2", "parts": [{ "part": "2.1" }] }] });
        let mut flat = Vec::new();
        flatten(&tree, 0, &mut flat);
        let seen: Vec<(usize, &str)> = flat
            .iter()
            .map(|(depth, part)| (*depth, part["part"].as_str().unwrap()))
            .collect();
        assert_eq!(seen, vec![(0, ""), (1, "1"), (1, "2"), (2, "2.1")]);
    }
}
