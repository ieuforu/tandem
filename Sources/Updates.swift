import AppKit
import Combine
import CryptoKit
import Darwin
#if LIVE
  @testable import TandemCore
#endif

// Trust only the upstream repository and its approved workflow runs.
// Leave authentication to gh. Never read, store or pass an access token.
enum UpdateFeed {
  static let repo = "ieuforu/tandem"
  static let identifier = "local.tandem.viewer"
  // Gate-only dispatches can succeed without creating an artifact.
  // Join by run ID rather than probing each run or trusting a SHA alone.
  static let feed = "repos/\(repo)/actions/workflows/macos.yml/runs?branch=main&event=workflow_dispatch&status=success&exclude_pull_requests=true&per_page=100"
  static let packages = "repos/\(repo)/actions/artifacts?name=Tandem-macOS&per_page=100"
  struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }
  struct Run: Decodable, Sendable, Identifiable {
    struct Repository: Decodable, Sendable {
      let id: Int
      let full_name: String
    }
    let id, run_number: Int
    let head_sha, head_branch, event, status, conclusion, path: String
    let repository: Repository
    let head_repository: Repository?

    var eligible: Bool {
      id > 0 && run_number > 0 && path == ".github/workflows/macos.yml"
        && event == "workflow_dispatch" && head_branch == "main"
        && status == "completed" && conclusion == "success"
        && repository.id > 0 && repository.full_name == UpdateFeed.repo
        && head_repository?.id == repository.id && head_repository?.full_name == UpdateFeed.repo
        && head_sha.count == 40 && head_sha.allSatisfy(\.isHexDigit)
    }
  }
  struct Artifact: Decodable, Sendable, Identifiable {
    let id, size_in_bytes: Int
    let name: String
    let digest: String?
    let expired: Bool
    struct Origin: Decodable, Sendable {
      let id, repository_id, head_repository_id: Int
      let head_sha, head_branch: String
    }
    let workflow_run: Origin?
  }
  struct Prepared: Sendable {
    let app: URL
    let version: String
    let build: Int
    let executableHash: String
  }
  private struct Page: Decodable {
    let total_count: Int?
    let workflow_runs: [Run]?
    let artifacts: [Artifact]?
  }
  private static func pages<Item: Identifiable>(_ route: String, _ key: KeyPath<Page, [Item]?>,
    fetch: (String) throws -> Data, until found: ([Item]) throws -> Bool) throws {
    var ids = Set<Item.ID>(), total: Int?
    for number in 1...10 {
      try Task.checkCancellation()
      let data = try fetch(number == 1 ? route : route + "&page=\(number)")
      let page = try JSONDecoder().decode(Page.self, from: data)
      if let count = page.total_count {
        guard count >= 0, total == nil || total == count else {
          throw Failure("构建记录在检查期间发生变化，请重试。")
        }
        total = count
      }
      guard let batch = page[keyPath: key], batch.count <= 100,
        batch.allSatisfy({ ids.insert($0.id).inserted }),
        total.map({ ids.count <= $0 && (batch.count == 100 || ids.count == $0) }) ?? true
      else { throw Failure("构建记录重复或不完整，请重试。") }
      try Task.checkCancellation()
      if try found(batch) { return }
      if batch.count < 100 || total == ids.count { return }
    }
    throw Failure("构建记录过多，无法确认最新安装包。")
  }
  static func discover(_ fetch: (String) throws -> Data) throws -> Artifact {
    var runs = [Run]()
    var catalog = [Artifact]()
    var remaining = Set<Int>()
    try pages(feed, \.workflow_runs, fetch: fetch) { batch in
      if runs.isEmpty {
        guard batch.contains(where: \.eligible) else { return false }
        // A second page can contain a newer build or a conflicting package
        // for the same run. Validate the complete catalog before choosing.
        try pages(packages, \.artifacts, fetch: fetch) { items in
          for item in items where item.name == "Tandem-macOS" && !item.expired {
            guard let id = item.workflow_run?.id else { continue }
            remaining.insert(id)
            catalog.append(item)
          }
          return false
        }
      }
      // Run numbers, not page order, decide which trusted build is newest.
      runs.append(contentsOf: batch)
      for run in batch { remaining.remove(run.id) }
      return remaining.isEmpty
    }
    return try matchingArtifact(catalog, from: trusted(runs))
  }
  static func sources(_ data: Data) throws -> [Run] {
    try trusted(JSONDecoder().decode(Page.self, from: data).workflow_runs ?? [])
  }
  private static func trusted(_ input: [Run]) throws -> [Run] {
    let runs = input.filter(\.eligible)
    guard !runs.isEmpty else { throw Failure("暂无成功的 main 分支手动 macOS 构建。") }
    return runs.sorted { $0.run_number > $1.run_number }
  }
  static func artifact(_ data: Data, from runs: [Run]) throws -> Artifact {
    try matchingArtifact(JSONDecoder().decode(Page.self, from: data).artifacts ?? [], from: runs)
  }
  private static func matchingArtifact(_ list: [Artifact], from runs: [Run]) throws -> Artifact {
    for run in runs where run.eligible {
      let matches = list.filter {
        $0.workflow_run?.id == run.id && $0.name == "Tandem-macOS" && !$0.expired
      }
      if matches.isEmpty { continue }
      // Only skip missing or expired packages. A conflicting identity,
      // duplicate package or missing integrity data must stop the update.
      guard matches.count == 1, let item = matches.first, let origin = item.workflow_run,
        origin.repository_id == run.repository.id, origin.head_repository_id == run.repository.id,
        origin.head_branch == run.head_branch, origin.head_sha == run.head_sha,
        item.id > 0, (1...100_000_000).contains(item.size_in_bytes), let digest = item.digest,
        digest.hasPrefix("sha256:"), digest.count == 71, digest.dropFirst(7).allSatisfy(\.isHexDigit)
      else { throw Failure("安装包来源或校验信息不完整，请检查构建记录。") }
      return item
    }
    throw Failure("最近的手动构建中没有可用安装包，可能已跳过或过期。")
  }
  static func hash(_ file: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
      .map { String(format: "%02x", $0) }.joined()
  }
  static func command(_ path: String, _ args: [String], to output: URL? = nil) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["GH_PROMPT_DISABLED"] = "1"
    env["GH_NO_UPDATE_NOTIFIER"] = "1"
    process.environment = env
    process.standardInput = FileHandle.nullDevice
    #if UPDATE_TEST
      process.standardError = FileHandle.standardError
    #else
      process.standardError = FileHandle.nullDevice
    #endif
    var handle: FileHandle?
    if let output {
      try Data().write(to: output, options: .withoutOverwriting)
      handle = try FileHandle(forWritingTo: output)
    }
    defer { try? handle?.close() }
    process.standardOutput = handle ?? FileHandle.nullDevice
    try process.run()
    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    while process.isRunning {
      if Task.isCancelled || ContinuousClock.now >= deadline {
        process.terminate()
        throw Failure("更新操作超时或已取消，请稍后重试。")
      }
      Thread.sleep(forTimeInterval: 0.025)
    }
    guard process.terminationStatus == 0 else {
      throw Failure(path.hasSuffix("/gh") ? "无法获取 GitHub Actions 构建。请检查网络，并确认已用 gh 登录 github.com。" : "安装包校验失败（\(process.executableURL?.lastPathComponent ?? "工具") \(process.terminationStatus)）。")
    }
  }
  static func check(current: Int, root: URL) throws -> Prepared? {
    let fm = FileManager.default
    let paths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh",
      fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/gh").path]
    guard let gh = paths.first(where: { fm.isExecutableFile(atPath: $0) }) else {
      throw Failure("更新来自 GitHub Actions 构建。请安装 GitHub CLI（gh）并登录 github.com。")
    }
    let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var keep = false
    defer { if !keep { try? fm.removeItem(at: dir) } }
    func api(_ route: String, _ name: String) throws -> URL {
      let target = dir.appendingPathComponent(name)
      try command(gh, ["api", "--hostname", "github.com", route], to: target)
      return target
    }
    var request = 0
    let info = try discover { route in
      request += 1
      return try Data(contentsOf: api(route, "metadata-\(request).json"))
    }
    let outer = try api("repos/\(repo)/actions/artifacts/\(info.id)/zip", "outer.zip")
    let prepared = try prepare(outer, info: info, in: dir, current: current)
    keep = prepared != nil
    return prepared
  }
  static func prepare(_ outer: URL, info: Artifact, in dir: URL, current: Int) throws -> Prepared? {
    let fm = FileManager.default
    guard try outer.resourceValues(forKeys: [.fileSizeKey]).fileSize == info.size_in_bytes,
      try "sha256:" + hash(outer) == info.digest else { throw Failure("下载包的 SHA-256 校验失败。") }
    let listing = dir.appendingPathComponent("names")
    try command("/usr/bin/unzip", ["-Z1", outer.path], to: listing)
    let names = try String(contentsOf: listing, encoding: .utf8).split(separator: "\n")
    guard names.count == 1, let name = names.first,
      name.wholeMatch(of: /^Tandem-[0-9]+\.[0-9]+\.[0-9]+-arm64\.zip$/) != nil
    else { throw Failure("不支持该安装包或处理器架构。") }
    let inner = dir.appendingPathComponent("app.zip")
    try command("/usr/bin/unzip", ["-p", outer.path, String(name)], to: inner)
    let files = dir.appendingPathComponent("contents")
    try command("/usr/bin/unzip", ["-Z1", inner.path], to: files)
    let contents = try String(contentsOf: files, encoding: .utf8).split(separator: "\n")
    guard !contents.isEmpty, contents.allSatisfy({ path in
      (path.hasPrefix("Tandem.app/") || path.hasPrefix("__MACOSX/Tandem.app/") || path == "__MACOSX/"
        || path == "__MACOSX/._Tandem.app") && !path.split(separator: "/").contains("..")
    }) else { throw Failure("应用归档包含意外路径。") }
    let stage = dir.appendingPathComponent("stage")
    try fm.createDirectory(at: stage, withIntermediateDirectories: false)
    try command("/usr/bin/ditto", ["-x", "-k", inner.path, stage.path])
    let app = stage.appendingPathComponent("Tandem.app")
    let binary = app.appendingPathComponent("Contents/MacOS/Tandem")
    let plist = try metadata(app)
    guard let version = plist["CFBundleShortVersionString"] as? String,
      name == "Tandem-\(version)-arm64.zip", let build = Int(plist["CFBundleVersion"] as? String ?? ""),
      fm.isExecutableFile(atPath: binary.path), binary.resolvingSymlinksInPath().standardizedFileURL ==
        stage.resolvingSymlinksInPath().appendingPathComponent("Tandem.app/Contents/MacOS/Tandem").standardizedFileURL
    else { throw Failure("应用版本或可执行文件不匹配。") }
    guard current > 0, build > current else { return nil }
    try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    let arch = dir.appendingPathComponent("arch")
    try command("/usr/bin/lipo", ["-archs", binary.path], to: arch)
    guard try String(contentsOf: arch, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "arm64"
    else { throw Failure("安装包缺少适用的 Apple Silicon 可执行文件。") }
    try fm.removeItem(at: inner)
    try fm.removeItem(at: outer)
    return try Prepared(app: app, version: version, build: build, executableHash: hash(binary))
  }
  static func metadata(_ app: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      dict["CFBundleIdentifier"] as? String == identifier,
      dict["CFBundleExecutable"] as? String == "Tandem", dict["CFBundlePackageType"] as? String == "APPL"
    else { throw Failure("应用标识校验失败。") }
    return dict
  }

  // Same-volume atomic exchange. Keep the complete old app for rollback.
  // Both the loader and this updater take the same per-directory lock.
  static func swap(_ item: Prepared, into destination: URL, current: Int) throws {
    let directory = destination.deletingLastPathComponent()
    let file = directory.appendingPathComponent(".tandem-update.lock")
    let lock = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard lock >= 0 else { throw Failure("无法写入应用目录，请将 Tandem 移到个人应用程序目录后重试。") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0, destination.pathExtension == "app",
      try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
      try metadata(destination)["CFBundleVersion"] as? String == String(current),
      try metadata(item.app)["CFBundleVersion"] as? String == String(item.build), item.build > current,
      try hash(item.app.appendingPathComponent("Contents/MacOS/Tandem")) == item.executableHash
    else { throw Failure("应用已更改或正在更新，请重新检查。") }
    try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", item.app.path])
    guard renamex_np(item.app.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
      throw Failure("无法原子替换。请确认应用位于本机可写的应用程序目录。")
    }
  }
}

@MainActor final class TandemUpdater: ObservableObject {
  @Published private(set) var busy = false
  @Published private(set) var message = "仅使用 main 分支手动触发并成功生成的 macOS 安装包。"
  @Published private(set) var pending: UpdateFeed.Prepared?
  private var work: Task<Void, Never>?
  private(set) var installRequested = false
  @Published private(set) var relaunchRequired = false
  private let defaults = UserDefaults.standard
  private let root = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Tandem/Updates", isDirectory: true)
  static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
  private let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
  private let revision = Bundle.main.object(forInfoDictionaryKey: "TandemRevision") as? String ?? "unknown"
  @Published private(set) var uiRevision: String?

  func didLoadInterface(_ handle: UnsafeMutableRawPointer) {
    guard let address = dlsym(handle, "tandem_ui_revision") else {
      uiRevision = "unknown"
      return
    }
    let read = unsafeBitCast(address, to: (@convention(c) () -> UnsafePointer<UInt8>).self)
    uiRevision = String(cString: read())
  }

  var buildLabel: String { build > 0 ? "\(Self.version) (\(build))" : Self.version }
  var revisionLabel: String {
    if let uiRevision, uiRevision != revision { return "宿主 \(revision) · 界面 \(uiRevision)" }
    return revision == "unknown" ? "" : revision
  }
  var displayVersion: String {
    revisionLabel.isEmpty ? buildLabel : buildLabel + " · " + revisionLabel
  }
  var aboutOptions: [NSApplication.AboutPanelOptionKey: Any] {
    var options: [NSApplication.AboutPanelOptionKey: Any] = [
      .applicationVersion: Self.version, .version: String(build),
    ]
    if !revisionLabel.isEmpty {
      let style = NSMutableParagraphStyle()
      style.alignment = .center
      options[.credits] = NSAttributedString(string: revisionLabel, attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
      ])
    }
    return options
  }
  var previous: URL? {
    guard let path = defaults.string(forKey: "Tandem.previousBuild"), path.hasPrefix(root.path + "/"),
      FileManager.default.fileExists(atPath: path) else { return nil }
    return URL(fileURLWithPath: path)
  }
  var available: Bool {
    #if LIVE
      return false
    #else
      return Bundle.main.bundleIdentifier == UpdateFeed.identifier && build > 0
    #endif
  }
  var installing: Bool { busy && pending != nil }
  var canCheck: Bool { available && !busy && !relaunchRequired }
  var menuTitle: String {
    if relaunchRequired { return "查看已安装的更新…" }
    if installing { return "正在安装更新…" }
    if busy { return "查看更新进度…" }
    return "检查更新…"
  }
  var statusMessage: String {
    if relaunchRequired { return "更新已安装。请退出并重新打开 Tandem 以使用新版本。" }
    if installing { return "正在安装更新，请稍候…" }
    return available ? message : "开发构建请通过源码更新。"
  }
  func automatic() {
    guard pending == nil, defaults.bool(forKey: "Tandem.autoUpdate"),
      Date().timeIntervalSince1970 - defaults.double(forKey: "Tandem.updateCheckTime") >= 86_400
    else { return }
    check()
  }
  func check() {
    guard canCheck else { return }
    if pending != nil { discard() }
    busy = true
    defaults.set(Date().timeIntervalSince1970, forKey: "Tandem.updateCheckTime")
    message = "正在检查主分支并校验安装包…"
    let current = build, folder = root
    let worker = Task.detached(priority: .utility) {
      try UpdateFeed.check(current: current, root: folder)
    }
    work = Task { [weak self] in
      defer { self?.busy = false }
      do {
        let result = try await withTaskCancellationHandler(operation: { try await worker.value },
          onCancel: { worker.cancel() })
        guard !Task.isCancelled else { return }
        self?.pending = result
        self?.message = result.map { "Tandem \($0.version) 已通过校验。" } ?? "已是当前可用的最新版本。"
      } catch {
        self?.message = error.localizedDescription
      }
    }
  }
  func apply(running: Bool) {
    guard pending != nil, !busy, !relaunchRequired else { return }
    guard !running else {
      message = "请先等待运行中的任务完成，再退出安装。"
      return
    }
    installRequested = true
    NSApp.terminate(nil)
    installRequested = false
  }
  func discard() {
    work?.cancel()
    guard let item = pending else { return }
    pending = nil
    defaults.removeObject(forKey: "Tandem.updateCheckTime")
    let dir = item.app.deletingLastPathComponent().deletingLastPathComponent()
    guard dir.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
      UUID(uuidString: dir.lastPathComponent) != nil else { return }
    try? FileManager.default.removeItem(at: dir)
  }
  // Reserve the staged app before yielding to the installer. A second
  // check would otherwise discard the directory used for rollback.
  func beginInstallation() -> Bool {
    guard !busy, !relaunchRequired, pending != nil, installRequested ||
      (defaults.bool(forKey: "Tandem.autoUpdate") && defaults.bool(forKey: "Tandem.installOnQuit"))
    else { return false }
    busy = true
    return true
  }

  // Invoked only while AppKit is waiting for the deferred termination reply.
  // Keep disk access, process waits and signature validation off the UI thread.
  func finish() async throws {
    defer { busy = false }
    guard let item = pending else { return }
    do {
      guard NSRunningApplication.runningApplications(withBundleIdentifier: UpdateFeed.identifier)
        .allSatisfy({ $0.processIdentifier == ProcessInfo.processInfo.processIdentifier }) else {
        throw UpdateFeed.Failure("请先关闭其他 Tandem 实例。")
      }
      let dest = Bundle.main.bundleURL, current = build
      try await Task.detached(priority: .userInitiated) {
        try UpdateFeed.swap(item, into: dest, current: current)
      }.value
      // A final draft save or a newly started task can cancel termination
      // after the exchange. The running process still reports the old build.
      relaunchRequired = true
      defaults.set(item.app.path, forKey: "Tandem.previousBuild")
      pending = nil
    } catch {
      defaults.set(false, forKey: "Tandem.installOnQuit")
      message = error.localizedDescription
      throw error
    }
  }
}
