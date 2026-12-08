// The message preview: a WKWebView that runs no scripts and loads nothing from the network. JavaScript is off, the
// content rules (hello's previewRules from the sidecar) block every load but embedded data: URLs, http and https
// images only after the user asked for the pictures of that message, a link opens in the default browser (http,
// https and mailto) instead of in the view, no window opens and the context menu has Copy only. The sidecar's
// documents carry a Content-Security-Policy that says the same (docs/protocol.md), so a message has to get past both.
import AppKit
import WebKit

/// The web view of the preview: its context menu keeps Copy only
final class LockedWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        for item in menu.items where item.identifier?.rawValue != "WKMenuItemIdentifierCopy" {
            menu.removeItem(item)
        }
        super.willOpenMenu(menu, with: event)
    }
}

/// A view that tells when its effective appearance changed (light, dark)
final class AppearanceView: NSView {
    var onChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onChange?()
    }
}

@MainActor
final class MessagePreview: NSObject, WKNavigationDelegate, WKUIDelegate {
    /// The content rules of the sidecar (hello's previewRules), blocked and with remote images; set before a preview
    /// shows a message
    static var rules: [String: Any] = [:]
    /// The compiled rule lists, shared by every preview: blocked, and with remote images
    private static var compiled: [Bool: WKContentRuleList] = [:]
    private static var waiting: [Bool: [(WKContentRuleList?) -> Void]] = [:]

    /// The view to put in a window: the web view on the background of the document's look, so no white flashes
    let view = AppearanceView()
    let webView: LockedWebView
    /// Documents that finished loading, for the UI test
    private(set) var finishedLoads = 0
    var onFinish: (() -> Void)?
    private var messagesAsSent = false
    private var appliedAsSent: Bool?
    private var generation = 0
    /// The load of the document being shown, the web view shows once it finished
    private var pending: WKNavigation?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // nothing is kept between messages: no cookies, caches or storage
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        webView = LockedWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.allowsLinkPreview = false
        // until a document has painted the web view stays invisible and the view's layer, in the look's color, shows
        // through: WKWebView paints white before its first frame and macOS has no public way to turn that off
        webView.alphaValue = 0
        webView.setAccessibilityName("Message")
        view.wantsLayer = true
        view.onChange = { [weak self] in self?.updateBackground() }
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// The look of the preview: the app's appearance, or light when messages show as sent (the documents pick theirs
    /// by prefers-color-scheme, which follows the web view's appearance)
    func setAppearance(messagesAsSent: Bool) {
        // the app's state changes often, the look only now and then
        guard appliedAsSent != messagesAsSent else { return }
        appliedAsSent = messagesAsSent
        self.messagesAsSent = messagesAsSent
        webView.appearance = messagesAsSent ? NSAppearance(named: .aqua) : nil
        updateBackground()
    }

    /// The background of the sidecar's documents in the look the web view has (sidecar/src/dark.js)
    func updateBackground() {
        let dark = !messagesAsSent && view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let color = dark ? NSColor(srgbRed: 0x1E / 255, green: 0x1F / 255, blue: 0x22 / 255, alpha: 1) : .white
        view.layer?.backgroundColor = color.cgColor
        webView.underPageBackgroundColor = color
    }

    /// Shows a document of the sidecar (previewHtml or sourceDocument); remote images load only with `remoteImages`
    func show(_ html: String, remoteImages: Bool = false) {
        generation += 1
        let current = generation
        Self.ruleList(remoteImages: remoteImages) { [weak self] list in
            guard let self, current == self.generation else { return }
            let controller = self.webView.configuration.userContentController
            controller.removeAllContentRuleLists()
            // without the rules nothing is shown: the preview never loads a message unprotected
            self.webView.alphaValue = 0
            guard let list else {
                self.pending = self.webView.loadHTMLString("", baseURL: nil)
                return
            }
            controller.add(list)
            self.pending = self.webView.loadHTMLString(readerDocument(html), baseURL: nil)
        }
    }

    func clear() {
        show("")
    }

    /// The compiled rule list, compiled once
    private static func ruleList(remoteImages: Bool, _ done: @escaping (WKContentRuleList?) -> Void) {
        if let list = compiled[remoteImages] {
            done(list)
            return
        }
        if waiting[remoteImages] != nil {
            waiting[remoteImages]?.append(done)
            return
        }
        waiting[remoteImages] = [done]
        let list = rules[remoteImages ? "remoteImages" : "blocked"] as? [Any] ?? []
        let json = (try? JSONSerialization.data(withJSONObject: list, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        // the identifier names the rules' content, so a sidecar with other rules never gets a stored list of old ones
        let identifier = "imapkit-preview-\(remoteImages ? "remote-images" : "blocked")-\(ruleHash(json))"
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
            MainActor.assumeIsolated {
                if let error { FileHandle.standardError.write(Data("The preview's content rules did not compile: \(error)\n".utf8)) }
                compiled[remoteImages] = list
                let callbacks = waiting.removeValue(forKey: remoteImages) ?? []
                callbacks.forEach { $0(list) }
            }
        }
    }

    // MARK: navigation

    /// The document of loadHTMLString loads, nothing else: a link opens outside, everything else is cancelled
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.allowsContentJavaScript = false
        let url = navigationAction.request.url
        if navigationAction.navigationType == .other, url?.scheme == "about", navigationAction.targetFrame?.isMainFrame == true {
            decisionHandler(.allow, preferences)
            return
        }
        decisionHandler(.cancel, preferences)
        if navigationAction.navigationType == .linkActivated, opensExternally(url), let url {
            NSWorkspace.shared.open(url)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if navigation === pending { reveal() }
        finishedLoads += 1
        onFinish?()
    }

    /// A load that failed still shows what the web view has, rather than an empty pane
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === pending { reveal() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === pending { reveal() }
    }

    private func reveal() {
        pending = nil
        webView.alphaValue = 1
    }

    /// No new windows: a link with a target opens outside like any other
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.navigationType == .linkActivated, opensExternally(navigationAction.request.url), let url = navigationAction.request.url {
            NSWorkspace.shared.open(url)
        }
        return nil
    }
}

/// A stable hash of a text (FNV-1a, 64 bits) in hex, for the identifier of compiled content rules
func ruleHash(_ text: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in text.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    return String(hash, radix: 16)
}
