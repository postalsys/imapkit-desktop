//! Compiles the app's resources into one gresource the binary carries: the icons of shell/icons as symbolic icons
//! (`ic-<name>-symbolic`, GTK draws them in the color of the text) and the app icon of data/.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

fn main() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
    let icons = root.join("shell/icons");
    let app_icon = "linux/data/com.postalsys.ImapKitDesktop.svg";
    let out = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    println!("cargo:rerun-if-changed={}", icons.display());
    println!("cargo:rerun-if-changed={}", root.join(app_icon).display());

    let mut names: Vec<String> = std::fs::read_dir(&icons)
        .expect("shell/icons")
        .filter_map(|entry| {
            let name = entry.ok()?.file_name().into_string().ok()?;
            name.strip_suffix(".svg").map(str::to_string)
        })
        .collect();
    names.sort();

    let mut xml = String::from("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gresources>\n");
    xml.push_str("  <gresource prefix=\"/com/postalsys/ImapKitDesktop\">\n");
    for name in names {
        let alias = format!("icons/scalable/actions/ic-{}-symbolic.svg", name.replace('_', "-"));
        writeln!(
            xml,
            "    <file alias=\"{alias}\" preprocess=\"xml-stripblanks\">shell/icons/{name}.svg</file>"
        )
        .unwrap();
    }
    writeln!(
        xml,
        "    <file alias=\"icons/scalable/apps/com.postalsys.ImapKitDesktop.svg\">{app_icon}</file>"
    )
    .unwrap();
    xml.push_str("  </gresource>\n</gresources>\n");
    let manifest = out.join("imapkit-desktop.gresource.xml");
    std::fs::write(&manifest, xml).expect("the resource list");
    glib_build_tools::compile_resources(
        &[root.as_path()],
        manifest.to_str().expect("a UTF-8 path"),
        "imapkit-desktop.gresource",
    );
}
