//! Names for screen readers: every control the app makes itself gets one through [`name`]. The UI test build also
//! keeps a weak reference to it, so the test can tell a named control from one that has none (GTK has no getter
//! for the accessible properties it was given).

use gtk::prelude::*;

#[cfg(feature = "e2e")]
thread_local! {
    static NAMED: std::cell::RefCell<Vec<gtk::glib::WeakRef<gtk::Widget>>> = std::cell::RefCell::default();
}

/// Gives `widget` its accessible name
pub fn name(widget: &impl IsA<gtk::Widget>, text: &str) {
    let widget = widget.as_ref();
    widget.update_property(&[gtk::accessible::Property::Label(text)]);
    #[cfg(feature = "e2e")]
    NAMED.with(|named| {
        let mut named = named.borrow_mut();
        // the widgets gone are let go now and then, a list is built again on every refresh
        if named.len() > 2000 {
            named.retain(|weak| weak.upgrade().is_some());
        }
        named.push(widget.downgrade());
    });
}

/// The widgets given a name with [`name`] that are still there
#[cfg(feature = "e2e")]
pub fn named() -> std::collections::HashSet<gtk::Widget> {
    NAMED.with(|named| named.borrow().iter().filter_map(|weak| weak.upgrade()).collect())
}
