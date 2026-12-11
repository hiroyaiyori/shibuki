
import WebKit

enum FileDocumentFormat {
    case markdown, html

    init?(url: URL) {
        if MarkdownPanelFileLinkResolver.isMarkdownFile(url) {
            self = .markdown
        } else if ["html", "htm"].contains(url.pathExtension.lowercased()) {
            self = .html
        } else {
            return nil
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .markdown: return "nmux.markdown.toggle"
        case .html: return "nmux.html.toggle"
        }
    }
}

@MainActor
enum FileDocumentPreview {
    case markdown(MarkdownRendererSession)
    case html(HTMLFilePreviewSession)

    var webView: WKWebView? {
        switch self {
        case .markdown(let session): return session.webView
        case .html(let session): return session.webView
        }
    }

    func close() {
        switch self {
        case .markdown(let session): session.close()
        case .html(let session): session.close()
        }
    }

    func readSurfaceSelection(filePath: String) async -> SurfaceSelectionReadResult {
        switch self {
        case .markdown(let session):
            return await session.readSurfaceSelection(filePath: filePath)
        case .html(let session):
            guard let view = session.webView else { return .snapshot(.none(kind: .filePreview, filePath: filePath)) }
            return await session.selectionReader.read(webView: view, kind: .filePreview, filePath: filePath)
        }
    }
}

@MainActor
final class HTMLFilePreviewSession: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    private static let scheme = "nmux-html"
    private static let document = URL(string: "nmux-html://preview/index.html")!
    private static let policy = "default-src 'none'; style-src 'unsafe-inline' nmux-html:; img-src data: nmux-html:; font-src data: nmux-html:; base-uri 'none'; form-action 'none'"

    private let localDocument: () -> URL?
    private var html: String?
    private var assetLoads: [ObjectIdentifier: Task<Void, Never>] = [:]
    private(set) weak var webView: WKWebView?
    let selectionReader = WebSurfaceSelectionReader()

    /// Remote previews carry a single downloaded document. Its relative URLs
    /// must never be looked up in the Mac's filesystem or on the network.
    /// The panel receives its remote lease after creation. Resolve the origin when an asset is requested.
    init(localDocument: @escaping () -> URL?) {
        self.localDocument = localDocument
    }

    func makeView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        WebSurfaceSelectionReader.installTracking(in: configuration.userContentController)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        webView = view
        html = nil
        return view
    }

    func render(_ source: String, in view: WKWebView) {
        guard view === webView, html != source else { return }
        html = source
        view.load(URLRequest(url: Self.document, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func close() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        html = nil
        for task in assetLoads.values { task.cancel() }
        assetLoads.removeAll()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        let isDocument = url?.scheme == Self.scheme && url?.host == Self.document.host && url?.path == Self.document.path
        let allowed = isDocument && action.targetFrame?.isMainFrame == true &&
            (action.navigationType == .other || (action.navigationType == .linkActivated && url?.fragment != nil))
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, start request: WKURLSchemeTask) {
        guard webView === self.webView, let url = request.request.url, url.host == Self.document.host else {
            request.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        if url.path == Self.document.path, let html {
            let headers = ["Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": Self.policy,
                           "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
                request.didFailWithError(URLError(.badServerResponse))
                return
            }
            request.didReceive(response)
            request.didReceive(Data(html.utf8))
            request.didFinish()
            return
        }
        guard let document = localDocument() else {
            request.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(request)
        assetLoads[id] = Task {
            let asset = await Self.readAsset(url, relativeTo: document)
            guard !Task.isCancelled else { return }
            assetLoads.removeValue(forKey: id)
            guard let (data, mime) = asset else {
                request.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            request.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
            request.didReceive(data)
            request.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop request: WKURLSchemeTask) {
        assetLoads.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    @concurrent
    private static func readAsset(_ url: URL, relativeTo document: URL) async -> (Data, String)? {
        let directory = document.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let file = directory.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        guard directory.path != "/", file.path.hasPrefix(prefix),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let mime: String
        if file.pathExtension.lowercased() == "css" {
            mime = "text/css"
        } else if let type = UTType(filenameExtension: file.pathExtension),
                  type.conforms(to: .image) || type.conforms(to: .font), let typeMIME = type.preferredMIMEType {
            mime = typeMIME
        } else {
            return nil
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (data, mime)
    }
}

struct HTMLFilePreviewView: NSViewRepresentable {
    let session: HTMLFilePreviewSession
    let source: String
    let requestFocus: Bool

    func makeNSView(context: Context) -> WKWebView {
        let view = session.makeView()
        if requestFocus {
            DispatchQueue.main.async { [weak view] in
                if let view { view.window?.makeFirstResponder(view) }
            }
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        session.render(source, in: view)
    }
}
