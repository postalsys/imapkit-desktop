//! Names for screen readers: every control the app makes itself gets one through [`name`], which also keeps a weak
//! reference to it, so the UI test can tell a named control from one that has none (GTK has no getter for the
//! accessible properties it was given).

use std::cell::RefCell;

use gtk::glib;
use gtk::prelude::*;

thread_local! {
    static NAMED: RefCell<Vec<glib::WeakRef<gtk::Widget>>> = RefCell::default();
}

/// Gives `widget` its accessible name
pub fn name(widget: &impl IsA<gtk::Widget>, text: &str) {
    let widget = widget.as_ref();
    widget.update_property(&[gtk::accessible::Property::Label(text)]);
    NAMED.with(|named| {
        let mut named = named.borrow_mut();
        // the widgets gone are let go now and then, a list is built again on every refresh
        if named.len() > 2000 {
            named.retain(|weak| weak.upgrade().is_some());
        }
        named.push(widget.downgrade());
    });
}

/// Whether `widget` was given a name with [`name`]
#[cfg(feature = "e2e")]
pub fn is_named(widget: &gtk::Widget) -> bool {
    NAMED.with(|named| {
        named
            .borrow()
            .iter()
            .any(|weak| weak.upgrade().as_ref() == Some(widget))
    })
}
