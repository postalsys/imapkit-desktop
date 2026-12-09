//! Walks over the widget tree.

use gtk::prelude::*;

/// Every widget of type `T` in `root`, itself included, in depth-first order
pub fn descendants<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Vec<T> {
    let mut found = Vec::new();
    if let Some(widget) = root.downcast_ref::<T>() {
        found.push(widget.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        found.extend(descendants::<T>(&widget));
        child = widget.next_sibling();
    }
    found
}

/// The first widget of type `T` in `root`, itself included
pub fn descendant<T: IsA<gtk::Widget>>(root: &gtk::Widget) -> Option<T> {
    descendants(root).into_iter().next()
}
