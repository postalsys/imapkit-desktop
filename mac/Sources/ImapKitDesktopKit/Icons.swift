// The icons of shell/icons (Fluent UI System Icons), which scripts/mac-build.sh turns into PDFs in the bundle's
// Resources/icons. Template images, so they take the color AppKit gives them.
import AppKit

@MainActor
enum Icons {
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String) -> NSImage {
        if let image = cache[name] { return image }
        let url = Bundle.main.resourceURL?.appendingPathComponent("icons/\(name).pdf")
        let image = url.flatMap(NSImage.init(contentsOf:)) ?? NSImage(size: NSSize(width: 20, height: 20))
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        cache[name] = image
        return image
    }
}
