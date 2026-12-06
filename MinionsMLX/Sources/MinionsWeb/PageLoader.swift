import Foundation
import ImageIO
import MinionsEngine
import Network
import WebKit
import os

// ST-004: one page load in an off-screen WKWebView. The view's data store is non-persistent and
// its only route out is the egress proxy with the task's credential (`proxyConfigurations`), so
// cookies and storage die with the view and every request meets the proxy's policy. JavaScript
// runs (many pages need it); images, media and fonts are blocked; only http(s) navigations in the
// main frame are followed; no pop-ups or downloads. When the page has loaded, a script of ours
// turns it into JSON text.

/// What a load produced.
struct LoadedPage: Sendable {
    var finalURL: URL
    var status: Int?
    /// The script's JSON text.
    var json: String
    /// rt-006: the first screen as PNG, when the load was a screenshot.
    var png: Data? = nil
}

enum LoadFailure: Error, Equatable {
    case timedOut
    case notText
    case tooLarge
    case failed
}

@MainActor
final class PageLoader: NSObject, WKNavigationDelegate {
    private static let log = Logger(subsystem: "com.willdee.minions", category: "web")
    /// Safari 26 on macOS (D-029: the user chose Safari's user agent).
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    static let maxBytes: Int64 = 20 * 1024 * 1024

    private static var rules: WKContentRuleList?
    private static var pictureRules: WKContentRuleList?

    private var continuation: CheckedContinuation<LoadedPage, Error>?
    private var reading = false
    /// Whether the script's JSON looks like a finished page (the reader: some real text).
    private let ready: (String) -> Bool
    static let settleStep: Duration = .milliseconds(300)
    static let settle: Duration = .seconds(4)
    private var status: Int?
    private var failure: LoadFailure?
    private let script: String
    private var webView: WKWebView?
    /// rt-006: take a snapshot of the first screen once the page is read.
    private let capture: Bool
    /// The view's size: what a screenshot shows.
    static let viewport = CGSize(width: 1280, height: 900)
    /// After the text looks ready, how long a screenshot waits for pictures and fonts.
    static let pictureSettle: Duration = .milliseconds(1200)

    private init(script: String, capture: Bool = false, ready: @escaping (String) -> Bool = { _ in true }) {
        self.script = script
        self.capture = capture
        self.ready = ready
    }

    /// The reader is ready when it has at least 200 characters of text.
    static func readerReady(_ json: String) -> Bool {
        ((try? Reader.decode(json))?.markdown.count ?? 0) >= 200
    }

    /// Loads `url` through the proxy on 127.0.0.1:`port` with `secret`, runs `script`, returns its
    /// JSON text. The view and its data store are gone when this returns.
    static func load(
        _ url: URL,
        proxyPort: UInt16,
        secret: String,
        script: String,
        capture: Bool = false,
        timeout: Duration = .seconds(30)
    ) async throws -> LoadedPage {
        let store = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort)!)
        )
        proxy.applyCredential(username: "minions", password: secret)
        proxy.allowFailover = false
        store.proxyConfigurations = [proxy]
        let loader = PageLoader(
            script: script,
            capture: capture,
            ready: script == PageScripts.reader ? readerReady : { _ in true }
        )
        return try await loader.run(store: store, timeout: timeout) {
            $0.load(URLRequest(url: url, timeoutInterval: timeout.timeInterval))
        }
    }

    /// Runs the reader on given HTML with no network at all: the base URL only makes links
    /// absolute, and the store's proxy is a closed port (the discard port on loopback), so even a
    /// stray subresource goes nowhere.
    static func read(html: String, baseURL: URL) async throws -> (title: String, markdown: String) {
        let store = WKWebsiteDataStore.nonPersistent()
        var dead = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
        dead.allowFailover = false
        store.proxyConfigurations = [dead]
        let loader = PageLoader(script: PageScripts.reader)
        let page = try await loader.run(store: store, timeout: .seconds(15)) {
            $0.loadHTMLString(html, baseURL: baseURL)
        }
        return try Reader.decode(page.json)
    }

    private func run(store: WKWebsiteDataStore, timeout: Duration, start: (WKWebView) -> Void) async throws
        -> LoadedPage
    {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        if let rules = try await Self.blockingRules(pictures: capture) {
            config.userContentController.add(rules)
        }
        let view = WKWebView(frame: CGRect(origin: .zero, size: Self.viewport), configuration: config)
        view.customUserAgent = Self.userAgent
        view.navigationDelegate = self
        webView = view
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            webView = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            start(view)
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finish(.failure(LoadFailure.timedOut))
            }
        }
    }

    private func finish(_ result: Result<LoadedPage, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    /// WebKit sends loopback straight out, never through the proxy (seen 19 Nov: 5 direct
    /// connections to a server on 127.0.0.1). So every request to this Mac or a local name is
    /// blocked here, whatever loads it (document, frame, subresource, fetch, WebSocket, redirect).
    /// Content-rule URL filters have no alternation, so one rule per form. Images, media and fonts
    /// are blocked everywhere.
    static let localHostFilters = [
        #"^[a-z]+://localhost[:/]"#, #"^[a-z]+://localhost$"#, #"^[a-z]+://[^/]*\.localhost[:/.]"#,
        #"^[a-z]+://[^/]*\.local[:/.]"#, #"^[a-z]+://127\."#, #"^[a-z]+://0\."#, #"^[a-z]+://\["#,
        #"^[a-z]+://[0-9]+[:/]"#, #"^[a-z]+://[0-9]+$"#,
    ]

    /// Reading blocks images, media and fonts; a screenshot (rt-006, `pictures`) lets images and
    /// fonts load through the same proxy so the page looks as it would to the user. Media never.
    static func rulesJSON(pictures: Bool = false) -> String {
        let block = ["type": "block"]
        let types = pictures ? ["media"] : ["image", "media", "font"]
        var rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*", "resource-type": types], "action": block]
        ]
        for filter in localHostFilters {
            rules.append(["trigger": ["url-filter": filter], "action": block])
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static func blockingRules(pictures: Bool) async throws -> WKContentRuleList? {
        if let cached = pictures ? pictureRules : rules { return cached }
        let compiled = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: pictures
                ? "com.willdee.minions.web-block-shot-1" : "com.willdee.minions.web-block-2",
            encodedContentRuleList: rulesJSON(pictures: pictures)
        )
        if pictures { pictureRules = compiled } else { rules = compiled }
        return compiled
    }

    /// The view's first screen as PNG bytes.
    private func snapshot(_ view: WKWebView) async -> Data? {
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(origin: .zero, size: Self.viewport)
        config.snapshotWidth = NSNumber(value: Double(Self.viewport.width))
        config.afterScreenUpdates = true
        guard let image = try? await view.takeSnapshot(configuration: config),
            let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        let png = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? png as Data : nil
    }

    /// Finishes with what was read, plus a snapshot when this load is a screenshot.
    private func deliver(_ view: WKWebView, json: String) async {
        let url = view.url ?? URL(string: "about:blank")!
        var page = LoadedPage(finalURL: url, status: status, json: json)
        if capture {
            try? await Task.sleep(for: Self.pictureSettle)
            guard continuation != nil else { return }
            guard let png = await snapshot(view) else {
                finish(.failure(LoadFailure.failed))
                return
            }
            page.png = png
        }
        finish(.success(page))
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        let scheme = action.request.url?.scheme?.lowercased()
        // The reader's own HTML loads as about:blank with a base URL.
        let allowed = scheme == "http" || scheme == "https" || scheme == "about"
        guard allowed, action.targetFrame != nil else { return (.cancel, preferences) }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async
        -> WKNavigationResponsePolicy
    {
        guard response.isForMainFrame else { return .allow }
        status = (response.response as? HTTPURLResponse)?.statusCode
        if response.response.expectedContentLength > Self.maxBytes {
            failure = .tooLarge
            return .cancel
        }
        guard response.canShowMIMEType else {
            failure = .notText
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A second load (a script that navigates on) finishes again; one reader is enough.
        guard !reading else { return }
        reading = true
        Task { @MainActor [weak self] in
            // Pages that fill themselves in with JavaScript after "load" (documentation apps,
            // redirecting pages) are read again until they look ready, for up to `settle`.
            var waited = Duration.zero
            var last: String?
            while true {
                try? await Task.sleep(for: Self.settleStep)
                waited += Self.settleStep
                guard let self, let view = self.webView, self.continuation != nil else { return }
                if let value = try? await view.evaluateJavaScript(self.script) as? String {
                    last = value
                    if self.ready(value) || waited >= Self.settle {
                        await self.deliver(view, json: value)
                        return
                    }
                } else if waited >= Self.settle {
                    // The page is still navigating: give back what was read, or fail.
                    if let last {
                        await self.deliver(view, json: last)
                    } else {
                        self.finish(.failure(LoadFailure.failed))
                    }
                    return
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        fail(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(LoadFailure.failed))
    }

    private func fail(_ error: Error) {
        if let failure {
            finish(.failure(failure))
            return
        }
        let code = (error as NSError).code
        Self.log.debug(
            "page load failed: \((error as NSError).domain, privacy: .public) \(code, privacy: .public)"
        )
        finish(.failure(code == NSURLErrorTimedOut ? LoadFailure.timedOut : LoadFailure.failed))
    }
}

enum Reader {
    private struct Output: Decodable {
        var title: String
        var markdown: String
    }

    static func decode(_ json: String) throws -> (title: String, markdown: String) {
        let output = try JSONDecoder().decode(Output.self, from: Data(json.utf8))
        return (output.title, output.markdown)
    }
}
