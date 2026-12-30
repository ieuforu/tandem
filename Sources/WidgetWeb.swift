import SwiftUI
import WebKit

// Keep scripts in a separate opaque origin. The enclosing document has no
// content from disk and no access to the file's URL or directory.
struct WidgetWeb: NSViewRepresentable {
  let fragment: String
  let onHeight: (CGFloat) -> Void
  let onFailure: () -> Void

  private static let rules = Task { @MainActor in
    try await WKContentRuleListStore.default().compileContentRuleList(
      forIdentifier: "TandemWidget-v1", encodedContentRuleList: """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^data:image/"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^about:srcdoc$"},"action":{"type":"ignore-previous-rules"}}]
        """)
  }

  private static func document(_ fragment: String) -> String {
    let policy = """
      <!doctype html><meta charset="utf-8">
      <meta http-equiv="x-dns-prefetch-control" content="off">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none';
      """
    let child = """
      \(policy) frame-src 'none'">
      <style>:root{color-scheme:light dark}body{margin:0;display:flow-root}*{-webkit-user-drag:none!important}</style>
      \(fragment)
      """.replacingOccurrences(of: "&", with: "&amp;", options: .literal)
        .replacingOccurrences(of: "\"", with: "&quot;", options: .literal)
        .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
    return """
      \(policy) frame-src about:">
      <style>:root{color-scheme:light dark}html,body,iframe{width:100%;height:100%;margin:0;border:0;display:block;overflow:hidden}</style>
      <iframe sandbox="allow-scripts" allow="camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'; fullscreen 'none'; payment 'none'" srcdoc="\(child)"></iframe>
      """
  }

  // Disable APIs outside the usual URL-loading path before fragment scripts
  // can use them. This is additional hardening, not the network filter.
  private static let restrict = WKUserScript(source: """
    {
      const hide = (object, name) => {
        try { Object.defineProperty(object, name, { value: undefined, configurable: false }); } catch {}
      };
      for (const key of ['RTCPeerConnection','webkitRTCPeerConnection','Notification','PaymentRequest',
                         'speechSynthesis','SpeechRecognition','webkitSpeechRecognition']) hide(window,key);
      for (const key of ['geolocation','clipboard','mediaDevices']) hide(Navigator.prototype,key);
      hide(Document.prototype,'execCommand');
      for (const event of ['copy','cut','paste','drop','dragstart']) {
        addEventListener(event, e => { e.preventDefault(); e.stopImmediatePropagation(); }, true);
      }
    }
    """, injectionTime: .atDocumentStart, forMainFrameOnly: false)

  // Inject into an isolated JS world. Only that world can see the handler,
  // and its sole output is a bounded number, never a widget command.
  private static let measure = WKUserScript(source: """
    if (parent === top && location.href === "about:srcdoc" && document.body) {
      let last = 0, timer;
      const measure = () => {
        timer = null;
        const height = Math.min(800, Math.ceil(document.body.getBoundingClientRect().bottom));
        if (height > 0 && height !== last) {
          last = height;
          window.webkit.messageHandlers.size.postMessage(height);
        }
      };
      measure();
      new ResizeObserver(() => { timer ??= setTimeout(measure, 80); }).observe(document.body);
    }
    """, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)

  final class Coordinator: NSObject, WKScriptMessageHandler {
    weak var page: Page?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      guard let page, !message.frameInfo.isMainFrame, message.webView === page,
        let number = message.body as? NSNumber, (1...800).contains(number.intValue) else { return }
      page.pending?.cancel()
      page.height?(CGFloat(number.intValue))
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  final class Page: WKWebView, WKNavigationDelegate, WKUIDelegate {
    var height: ((CGFloat) -> Void)?
    var failure: (() -> Void)?
    var pending: Task<Void, Never>?
    private var initial = true
    private var loadingFrame = true

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
      guard !action.shouldPerformDownload, action.navigationType == .other,
        let target = action.targetFrame, let url = action.request.url?.absoluteString else { return .cancel }
      if initial && target.isMainFrame && url == "about:blank" {
        initial = false
        return .allow
      }
      if loadingFrame && !target.isMainFrame && action.sourceFrame.isMainFrame && url == "about:srcdoc" {
        loadingFrame = false
        return .allow
      }
      return .cancel
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
      initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
      initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
    @available(macOS 27, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
      initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision { .deny }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error) { failure?() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
      withError error: Error) { failure?() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failure?() }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
  }

  func makeNSView(context: Context) -> Page {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    config.allowsAirPlayForMediaPlayback = false
    config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "size")
    config.userContentController.addUserScript(Self.restrict)
    config.userContentController.addUserScript(Self.measure)
    let page = Page(frame: .zero, configuration: config)
    context.coordinator.page = page
    page.navigationDelegate = page
    page.uiDelegate = page
    page.allowsLinkPreview = false
    page.height = onHeight
    page.failure = onFailure
    page.pending = Task { @MainActor [weak page, fragment] in
      guard let rules = try? await Self.rules.value else { page?.failure?(); return }
      guard !Task.isCancelled else { return }
      page?.configuration.userContentController.add(rules)
      page?.loadHTMLString(Self.document(fragment), baseURL: nil)
      do { try await Task.sleep(for: .seconds(8)) } catch { return }
      page?.failure?()
    }
    return page
  }

  func updateNSView(_ view: Page, context: Context) {
    view.height = onHeight
    view.failure = onFailure
  }

  static func dismantleNSView(_ page: Page, coordinator: Coordinator) {
    page.pending?.cancel()
    coordinator.page = nil
    page.height = nil
    page.failure = nil
    page.configuration.userContentController.removeAllScriptMessageHandlers()
    page.stopLoading()
  }
}
