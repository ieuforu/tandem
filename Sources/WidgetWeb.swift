import SwiftUI
import WebKit

// Keep scripts in a separate opaque origin. The enclosing document has no
// content from disk and no access to the file's URL or directory.
struct WidgetWeb: NSViewRepresentable {
  struct Identity: Hashable {
    let chat: UUID
    let account: Int?
    let session: String
    let row: String
    let section: Int
    let line: Int
    let path: Data
  }

  struct Document: Sendable {
    let fragment: String
    let revision: Int

    // Calculated alongside the file read off the main thread. This process-local
    // fingerprint is for layout only. Page recovery still checks every byte.
    init(_ html: String) {
      var html = html
      var hash = Hasher()
      html.withUTF8 { hash.combine(bytes: UnsafeRawBufferPointer($0)) }
      fragment = html
      revision = hash.finalize()
    }
  }

  let identity: Identity
  let source: Document
  let width: CGFloat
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

  nonisolated private static func document(_ fragment: String) -> String {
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
  // and it can only report layout dimensions and scrollability.
  private static let measure = WKUserScript(source: """
    if (parent === top && location.href === "about:srcdoc" && document.body) {
      let lastHeight = 0, lastWidth = 0, lastOverflow = false, lastTime = 0, timer = null, path = [];
      const measure = () => {
        timer = null;
        lastTime = performance.now();
        if (!document.body) return;
        const bottom = Math.ceil(document.body.getBoundingClientRect().bottom);
        const height = Math.min(800, bottom);
        const width = innerWidth;
        if (height <= 0 || width <= 0) return;
        const overflow = bottom > 800 || document.documentElement.scrollHeight > 800 ||
          path.some(el => el.isConnected && el.clientHeight > 0 && el.scrollHeight > el.clientHeight &&
            ["auto", "scroll", "overlay"].includes(getComputedStyle(el).overflowY));
        if (height === lastHeight && width === lastWidth && overflow === lastOverflow) return;
        lastWidth = width;
        lastHeight = height;
        lastOverflow = overflow;
        window.webkit.messageHandlers.size.postMessage({height, width, overflow});
      };
      const schedule = () => {
        timer ??= setTimeout(measure, Math.max(0, 40 - (performance.now() - lastTime)));
      };
      // Leave scrollable controls and nested panels to WebKit under the pointer.
      addEventListener("pointerover", event => {
        if (!event.isTrusted) return;
        path = event.composedPath().filter(el => el instanceof Element &&
          el !== document.body && el !== document.documentElement);
        schedule();
      }, true);
      addEventListener("pointerout", event => {
        if (!event.isTrusted || event.relatedTarget) return;
        path = [];
        schedule();
      }, true);
      addEventListener("input", schedule, true);
      addEventListener("resize", schedule);
      measure();
      new ResizeObserver(schedule).observe(document.body);
    }
    """, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)

  final class Receiver: NSObject, WKScriptMessageHandler {
    weak var page: Page?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      guard let page, !message.frameInfo.isMainFrame, message.webView === page,
        let size = message.body as? [String: Any], let number = size["height"] as? NSNumber,
        let width = size["width"] as? NSNumber, width.intValue > 0,
        let overflow = size["overflow"] as? Bool, (1...800).contains(number.intValue) else { return }
      page.hasOverflow = overflow
      guard page.measured != CGFloat(number.intValue) || page.measuredWidth != CGFloat(width.intValue) else { return }
      page.measuredWidth = CGFloat(width.intValue)
      page.measured = CGFloat(number.intValue)
      if let update = page.height {
        page.pending?.cancel()
        update(page.measured)
      }
    }
  }

  final class Page: WKWebView, WKNavigationDelegate, WKUIDelegate {
    var height: ((CGFloat) -> Void)?
    var failure: (() -> Void)?
    var pending: Task<Void, Never>?
    var identity: Identity?
    var source: Document?
    var measuredWidth: CGFloat = 0
    var measured: CGFloat = 0
    func dispose() {
      pending?.cancel()
      identity = nil
      source = nil
      navigationDelegate = nil
      uiDelegate = nil
      configuration.userContentController.removeAllScriptMessageHandlers()
      stopLoading()
    }
    func fail() {
      measured = 0
      if let identity { WidgetWeb.hints.removeAll { $0.key == identity } }
      identity = nil
      if let failure { failure() }
      else if let index = WidgetWeb.recent.firstIndex(where: { $0 === self }) {
        WidgetWeb.evict(index)
      }
    }
    var hasOverflow = false
    private weak var wheelFeed: FeedScroll?
    private var wheelRouted = false
    private var wheelStart: NSEvent?

    func resetGesture() {
      wheelStart = nil
      wheelRouted = false
      wheelFeed = nil
    }

    override func scrollWheel(with event: NSEvent) {
      let phase = event.phase, momentum = event.momentumPhase
      let discrete = phase.isEmpty && momentum.isEmpty
      if discrete || !phase.intersection([.mayBegin, .began]).isEmpty {
        resetGesture()
      }
      // Lock on the first movement. A touch may start with a zero delta,
      // and its momentum can continue after the pointer leaves the widget.
      if !wheelRouted {
        let dx = abs(event.scrollingDeltaX), dy = abs(event.scrollingDeltaY)
        if !discrete && dx == 0 && dy == 0 {
          if phase.contains(.began) { wheelStart = event }
          if !phase.intersection([.ended, .cancelled]).isEmpty { wheelStart = nil }
          return
        }
        wheelRouted = true
        if !hasOverflow && dy > dx
          && event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
        {
          // A wide preview can be inside another, horizontal scroll view.
          var ancestor = superview
          while let view = ancestor {
            if let feed = view as? FeedScroll { wheelFeed = feed; break }
            ancestor = view.superview
          }
        }
      }
      let start = wheelStart
      wheelStart = nil
      if let feed = wheelFeed {
        guard feed.window != nil, !feed.isHiddenOrHasHiddenAncestor else { return }
        if let start { feed.scrollWheel(with: start) }
        feed.scrollWheel(with: event)
      } else {
        if let start { super.scrollWheel(with: start) }
        super.scrollWheel(with: event)
      }
    }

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
      withError error: Error) { fail() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
      withError error: Error) { fail() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
  }

  // Park at most two detached documents. Keeping the opaque document itself
  // avoids extracting form values, running replay scripts or persisting state.
  private static var recent: [Page] = []
  private static var pressure: DispatchSourceMemoryPressure?

  private static func take(_ index: Int) -> Page {
    let page = recent.remove(at: index)
    page.pending?.cancel()
    if recent.isEmpty {
      pressure?.cancel()
      pressure = nil
    }
    return page
  }

  private static func evict(_ index: Int) { take(index).dispose() }

  // Only retain dimensions and a revision beyond a parked page's lifetime.
  // No DOM, form data or source text is copied into these in-memory hints.
  private struct HeightHint {
    let key: Identity
    let revision: Int
    let width, height: CGFloat
  }
  private static var hints: [HeightHint] = []

  static func reservedHeight(_ key: Identity, width: CGFloat) -> CGFloat? {
    hints.last { $0.key == key && $0.width == width.rounded() }?.height
  }

  static func hasPage(_ key: Identity) -> Bool {
    recent.contains { $0.identity == key }
  }

  static func validateHeight(_ key: Identity, source: Document) {
    hints.removeAll { $0.key == key && $0.revision != source.revision }
  }

  static func discard(_ key: Identity) {
    hints.removeAll { $0.key == key }
    if let i = recent.firstIndex(where: { $0.identity == key }) {
      evict(i)
    }
  }

  private func recover() -> Page? {
    guard let index = Self.recent.firstIndex(where: { $0.identity == identity }) else { return nil }
    let page = Self.take(index)
    // Always recheck the file through ProjectReader before reuse, including
    // byte-exact content. A path may have been rewritten between two visits.
    guard page.source?.fragment.utf8.elementsEqual(source.fragment.utf8) == true else {
      page.dispose()
      return nil
    }
    return page
  }

  final class Container: NSView {
    let page: Page
    init(_ page: Page) {
      self.page = page
      super.init(frame: .zero)
      page.frame = bounds
      page.autoresizingMask = [.width, .height]
      addSubview(page)
    }
    required init?(coder: NSCoder) { fatalError() }
  }

  func makeNSView(context: Context) -> Container {
    let page: Page
    if let existing = recover() {
      page = existing
      let resized = existing.measuredWidth != width.rounded()
      page.pending = Task { @MainActor [weak page] in
        // Give WebKit a chance to report the new viewport before revealing.
        // A measurement cancels this fallback, even if only the width changed.
        if resized {
          do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        }
        guard !Task.isCancelled, let page, page.measured > 0 else { return }
        page.height?(page.measured)
      }
    } else {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      config.preferences.javaScriptCanOpenWindowsAutomatically = false
      config.allowsAirPlayForMediaPlayback = false
      let receiver = Receiver()
      config.userContentController.add(receiver, contentWorld: .defaultClient, name: "size")
      config.userContentController.addUserScript(Self.restrict)
      config.userContentController.addUserScript(Self.measure)
      page = Page(frame: .zero, configuration: config)
      receiver.page = page
      page.identity = identity
      page.source = source
      page.navigationDelegate = page
      page.uiDelegate = page
      page.allowsLinkPreview = false
      page.underPageBackgroundColor = .clear
      page.pending = Task { @MainActor [weak page, fragment = source.fragment] in
        guard let rules = try? await Self.rules.value else { page?.fail(); return }
        guard !Task.isCancelled else { return }
        let build = Task.detached(priority: .userInitiated) {
          Self.document(WidgetStyle.prefix + fragment)
        }
        let html = await build.value
        guard !Task.isCancelled else { return }
        page?.configuration.userContentController.add(rules)
        page?.loadHTMLString(html, baseURL: nil)
        do { try await Task.sleep(for: .seconds(8)) } catch { return }
        page?.fail()
      }
    }
    page.height = onHeight
    page.failure = onFailure
    return Container(page)
  }

  func updateNSView(_ view: Container, context: Context) {
    view.page.height = onHeight
    view.page.failure = onFailure
  }

  static func dismantleNSView(_ view: Container, coordinator: ()) {
    let page = view.page
    page.pending?.cancel()
    page.height = nil
    page.failure = nil
    page.resetGesture()
    page.removeFromSuperview()
    guard page.measured > 0, let key = page.identity, let source = page.source else { page.dispose(); return }
    page.pauseAllMediaPlayback(completionHandler: nil)
    discard(key)
    hints.append(HeightHint(key: key, revision: source.revision, width: page.measuredWidth, height: page.measured))
    if hints.count > 64 { hints.removeFirst() }
    recent.append(page)
    if recent.count > 2 { evict(0) }
    if pressure == nil {
      let signal = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
      signal.setEventHandler {
        MainActor.assumeIsolated {
          while !recent.isEmpty { evict(0) }
        }
      }
      pressure = signal
      signal.activate()
    }
    page.pending = Task { @MainActor [weak page] in
      do { try await Task.sleep(for: .seconds(120)) } catch { return }
      guard let page, let i = recent.firstIndex(where: { $0 === page }) else { return }
      evict(i)
    }
  }
}
