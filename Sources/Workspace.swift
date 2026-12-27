import ImageIO
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

enum InspectorTab: String, CaseIterable {
  case activity = "动态"
  case files = "文件"
  case diff = "差异"
  var icon: String {
    switch self {
    case .activity: "waveform.path.ecg"
    case .files: "doc.text"
    case .diff: "plus.forwardslash.minus"
    }
  }
}

struct InspectorButtons: View {
  @Binding var selection: InspectorTab?
  @State private var hover: InspectorTab?
  var body: some View {
    HStack(spacing: 2) {
      button(.activity)
      Divider().frame(height: 16).opacity(selection == nil ? 0.8 : 0)
      button(.files)
    }
    .fixedSize().padding(3)
    .background {
      Capsule()
        .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
        .surface(18)
        .shadow(color: .black.opacity(0.09), radius: 8, y: 3)
    }
    .contextMenu { Button("查看 Git 差异") { selection = .diff } }
  }

  private func button(_ tab: InspectorTab) -> some View {
    let selected = selection == tab || (tab == .files && selection == .diff)
    return Button {
      selection = selected ? nil : tab
    } label: {
      HStack(spacing: 7) {
        Image(systemName: tab.icon).symbolRenderingMode(.monochrome)
        Text(verbatim: tab.rawValue)
      }
      .font(.system(size: 13, weight: .medium))
      .padding(.horizontal, 11).frame(height: 30)
      .foregroundStyle(selected ? Color.accentColor : Color(nsColor: .labelColor))
      .background(selected ? Color.accentColor.opacity(0.13)
        : Color.primary.opacity(hover == tab ? 0.06 : 0), in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { inside in
      if inside { hover = tab } else if hover == tab { hover = nil }
    }
    .accessibilityLabel(tab.rawValue)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

struct ProjectEntry: Identifiable, Sendable {
  let url: URL
  let directory: Bool
  var id: URL { url }
}
struct Change: Identifiable, Sendable {
  let path: String, status: String
  var id: String { path }
}
enum ProjectReader {
  static func local(_ path: String, root: URL) -> URL? {
    let base = root.standardizedFileURL.resolvingSymlinksInPath()
    let file = URL(
      fileURLWithPath: path, relativeTo: base.appendingPathComponent("", isDirectory: true)
    ).standardizedFileURL.resolvingSymlinksInPath()
    guard file.path.hasPrefix(base.path == "/" ? "/" : base.path + "/") else { return nil }
    return file
  }
  // The browser starts at a resolved root. A listed item or its parent
  // may have become a symlink since the last directory refresh.
  static func canBrowse(_ url: URL, root: URL) -> Bool {
    let path = url.path
    guard url.isFileURL, path == root.path || path.hasPrefix(root.path == "/" ? "/" : root.path + "/"),
      url.resolvingSymlinksInPath().path == path else { return false }
    return FileManager.default.fileExists(atPath: path)
  }
  static func entries(_ dir: URL) throws -> [ProjectEntry] {
    let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
    return try FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
    )
    .compactMap { url -> ProjectEntry? in
      guard let a = try? url.resourceValues(forKeys: Set(keys)), a.isSymbolicLink != true,
        a.isDirectory == true || a.isRegularFile == true
      else { return nil }
      return ProjectEntry(url: url, directory: a.isDirectory == true)
    }.sorted { a, b in
      a.directory != b.directory
        ? a.directory
        : a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent)
          == .orderedAscending
    }
  }
  static func text(_ file: URL) throws -> String {
    guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
      throw Issue("无法预览这个文件")
    }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: 262145) ?? Data()
    guard !data.contains(0) else { throw Issue("二进制文件，无法显示文本") }
    return String(decoding: data.prefix(262144), as: UTF8.self)
      + (data.count > 262144 ? "\n… 已截取前 256 KB" : "")
  }
  static func git(_ root: URL, _ args: [String]) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments =
      [
        "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c",
        "core.quotePath=false",
      ] + args
    process.currentDirectoryURL = root
    process.environment = [
      "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_OPTIONAL_LOCKS": "0",
      "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C", "GIT_NO_LAZY_FETCH": "1",
    ]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    var data = Data()
    while let chunk = try pipe.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
      if data.count + chunk.count > 2_000_000 {
        process.terminate()
        try? pipe.fileHandleForReading.close()
        throw Issue("差异过大，请在 Git 客户端中查看")
      }
      data.append(chunk)
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Issue("没有可读取的 Git 工作区，或 Git 命令执行失败。") }
    return String(decoding: data, as: UTF8.self)
  }
  static func changes(_ root: URL) throws -> [Change] {
    let prefix = try git(root, ["rev-parse", "--show-prefix"]).dropLast()
    let raw = try git(
      root, ["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--", "."])
    return raw.split(separator: "\0").compactMap {
      let file = $0.dropFirst(3)
      guard file.hasPrefix(prefix) else { return nil }
      return Change(path: String(file.dropFirst(prefix.count)), status: String($0.prefix(2)))
    }
  }
  static func patch(_ root: URL, _ change: Change) throws -> String {
    if change.status == "??" {
      guard let file = local(change.path, root: root) else { throw Issue("文件不在当前目录内") }
      return try text(file).split(separator: "\n", omittingEmptySubsequences: false).map {
        "+" + String($0)
      }.joined(separator: "\n")
    }
    let flags = ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames"]
    var output = [String]()
    for cached in [true, false] {
      let delta = try git(root, flags + (cached ? ["--cached"] : []) + ["--", change.path])
      if !delta.isEmpty { output.append((cached ? "已暂存" : "未暂存") + "\n" + delta) }
    }
    return output.isEmpty ? "文件状态已改变，请刷新。" : output.joined(separator: "\n")
  }
}

struct ImageReference {
  let alt: String, path: String
  static func parse(_ line: String) -> Self? {
    // Avoid bridging a whole paragraph to NSString just to reject a non-image.
    guard let first = line.unicodeScalars.first,
      first == "!" || CharacterSet.whitespacesAndNewlines.contains(first) else { return nil }
    let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard s.hasPrefix("!["), s.last == ")", let middle = s.range(of: "](") else { return nil }
    // Only replace a standalone image. A second link or caption that also
    // ends in ")" must go through the ordinary inline Markdown renderer.
    let destination = s[middle.upperBound...].dropLast().trimmingCharacters(in: .whitespaces)
    let path: String
    if destination.first == "<" {
      guard destination.last == ">", !destination.dropLast().contains(">") else { return nil }
      path = String(destination.dropFirst().dropLast())
    } else {
      var depth = 0, escaped = false
      var value = ""
      for ch in destination {
        if escaped {
          if ch != "(" && ch != ")" && ch != "\\" { value.append("\\") }
          escaped = false
        } else if ch == "\\" {
          escaped = true
          continue
        } else if ch == "(" {
          depth += 1
        } else if ch == ")" {
          guard depth > 0 else { return nil }
          depth -= 1
        }
        value.append(ch)
      }
      guard depth == 0, !escaped else { return nil }
      path = value
    }
    guard !path.isEmpty else { return nil }
    return Self(alt: String(s[..<middle.lowerBound].dropFirst(2)), path: path)
  }
  func url(_ root: URL) -> URL? {
    if let u = URL(string: path), let scheme = u.scheme {
      if scheme == "https" { return u }
      guard u.isFileURL, u.host?.isEmpty != false else { return nil }
      return ProjectReader.local(u.path, root: root)
    }
    return ProjectReader.local(path.removingPercentEncoding ?? path, root: root)
  }
}

@MainActor enum ThumbnailStore {
  private static let cache: NSCache<NSString, NSImage> = {
    let store = NSCache<NSString, NSImage>()
    store.totalCostLimit = 48 * 1024 * 1024
    store.countLimit = 96
    return store
  }()
  static func lookup(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }
  static func decode(_ data: Data, key: String?, pixels: Int) async -> NSImage? {
    if let key, let existing = lookup(key) { return existing }
    let decoded = await Task.detached(priority: .utility) { () -> CGImage? in
      guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }.value
    guard let decoded, !Task.isCancelled else { return nil }
    let image = NSImage(cgImage: decoded, size: .zero)
    if let key {
      cache.setObject(image, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
    }
    return image
  }
}
struct ChatThumbnail: View {
  let attachment: Attachment
  var fill = false
  @State private var image: NSImage?
  @State private var failed = false
  var body: some View {
    let key = attachment.id.uuidString
    Group {
      if let image = image ?? ThumbnailStore.lookup(key) {
        Image(nsImage: image).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
      } else if failed {
        Image(systemName: "photo.badge.exclamationmark").accessibilityLabel("无法显示图片")
      } else {
        ProgressView().controlSize(.small).frame(width: 72, height: 56)
          .task(id: key) {
            let decoded = await ThumbnailStore.decode(attachment.data, key: key, pixels: 560)
            guard !Task.isCancelled else { return }
            image = decoded
            failed = decoded == nil
          }
      }
    }
  }
}

struct Picture: View {
  let url: URL
  let alt: String
  @State private var image: NSImage?
  @State private var enlarged = false
  @State private var loadRemote = false
  @State private var failure = false
  nonisolated static let extensions: Set<String> = [
    "jpg", "jpeg", "webp", "png", "gif", "bmp", "tif", "tiff", "heic", "avif",
  ]
  var body: some View {
    Group {
      if let image {
        Button {
          enlarged = true
        } label: {
          Image(nsImage: image).resizable().scaledToFit()
            .frame(maxWidth: min(660, max(1, image.size.width)), maxHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).help("放大 · " + alt).accessibilityLabel(alt.isEmpty ? "查看图片" : alt)
          .sheet(isPresented: $enlarged) {
            ImagePreview(image: image, title: alt.isEmpty ? url.lastPathComponent : alt)
          }
      } else if failure {
        Label("无法显示图片 · " + (alt.isEmpty ? url.lastPathComponent : alt), systemImage: "photo")
          .foregroundStyle(.secondary)
      } else if !url.isFileURL && !loadRemote {
        Button {
          loadRemote = true
        } label: {
          Label("加载图片 · " + (url.host ?? alt), systemImage: "photo")
        }.help(url.absoluteString)
      } else {
        ProgressView().controlSize(.small)
      }
    }.task(id: loadRemote) {
      guard url.isFileURL || loadRemote else { return }
      do {
        let data: Data
        var cacheKey: String?
        if url.isFileURL {
          let file = try await Task.detached(priority: .utility) {
            let attrs = try url.resourceValues(forKeys: [
              .fileSizeKey, .isRegularFileKey, .contentModificationDateKey,
            ])
            guard attrs.isRegularFile == true, (attrs.fileSize ?? 0) < 32_000_000 else {
              throw Issue("图片过大")
            }
            let key = attrs.contentModificationDate.map {
              url.path + "/\($0.timeIntervalSince1970)/\(attrs.fileSize ?? 0)"
            }
            return (try Data(contentsOf: url, options: .mappedIfSafe), key)
          }.value
          (data, cacheKey) = file
        } else {
          let (bytes, response) = try await URLSession(configuration: .ephemeral).data(from: url)
          guard response.mimeType?.hasPrefix("image/") == true, bytes.count < 32_000_000 else {
            throw Issue("无效图片")
          }
          data = bytes
        }
        guard !Task.isCancelled else { return }
        let decoded = await ThumbnailStore.decode(data, key: cacheKey, pixels: 1800)
        guard !Task.isCancelled else { return }
        image = decoded
        failure = decoded == nil
      } catch { if !Task.isCancelled { failure = true } }
    }
  }
}

struct DiffText: View {
  let value: String
  var body: some View {
    let lines = value.components(separatedBy: "\n")
    ScrollView([.horizontal, .vertical]) {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(lines.indices, id: \.self) { i in
          let line = lines[i]
          let tint: Color =
            line.hasPrefix("+")
            ? .green : line.hasPrefix("-") ? .red : line.hasPrefix("@@") ? .blue : .clear
          Text(line.isEmpty ? " " : line).font(.system(size: 12, design: .monospaced))
            .fixedSize().padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.16))
        }
      }.textSelection(.enabled)
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}
// Subscribe only while Activity is visible. Read the records here so a stdout
// batch refreshes previews, filters and expanded output without resetting them.
private struct LiveActivityFeed: View {
  @ObservedObject var chat: Chat
  #if !LEGACY_COMMAND_OUTPUT
    @ObservedObject private var output: TranscriptRevision
    init(chat: Chat) {
      self.chat = chat
      self.output = chat.commandOutput
    }
  #endif
  var body: some View {
    ActivityFeed(records: chat.lines.filter { $0.kind == .tool }, running: chat.running)
  }
}
struct ActivityFeed: View {
  let records: [Line]
  let running: Bool
  @State private var filter = ""
  @State private var expanded = Set<String>()
  var body: some View {
    let visible = records.reversed().filter {
      filter.isEmpty || $0.label.localizedCaseInsensitiveContains(filter)
        || $0.activityTitle.localizedCaseInsensitiveContains(filter)
        || $0.text.localizedCaseInsensitiveContains(filter)
    }
    VStack(alignment: .leading, spacing: 10) {
      TextField("筛选命令和输出", text: $filter).textFieldStyle(.roundedBorder)
      if visible.isEmpty {
        ContentUnavailableView(filter.isEmpty ? "暂无工具调用" : "未找到匹配项", systemImage: "terminal")
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(visible) { row in
              let open = expanded.contains(row.id)
              VStack(alignment: .leading, spacing: 6) {
                Button {
                  if open { expanded.remove(row.id) } else { expanded.insert(row.id) }
                } label: {
                  HStack {
                    Image(systemName: row.activityIcon)
                    Text(row.activityTitle).lineLimit(2).font(.callout.bold())
                    ActivityStatus(activity: row.activity, running: running).font(.caption)
                      .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                  }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                if open {
                  if row.label.hasPrefix("文件变更") {
                    DiffText(value: row.text).frame(height: 260)
                  } else {
                    ScrollView {
                      Text(row.text.isEmpty ? "暂无输出" : row.text).font(
                        .system(size: 12, design: .monospaced)
                      ).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 280)
                  }
                  Button("复制内容") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.text, forType: .string)
                  }.controlSize(.small)
                } else if !row.text.isEmpty {
                  Text(String(row.text.prefix(240))).font(.system(size: 12, design: .monospaced))
                    .lineLimit(2).foregroundStyle(.secondary)
                }
              }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(
                .primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
            }
          }
        }
      }
    }
  }
}
struct FileBrowser: View {
  let root: URL
  let revision: Int
  @State private var folder: URL?
  @State private var selected: URL?
  @State private var entries = [ProjectEntry]()
  @State private var search = ""
  @State private var content = ""
  @State private var error = ""
  @State private var loading = false
  @State private var imageKey = ""
  private var dir: URL { folder ?? root }
  @ViewBuilder private func actions(_ url: URL) -> some View {
    Button("在访达中显示", systemImage: "folder") {
      guard ProjectReader.canBrowse(url, root: root) else { error = "项目内容已变化，请刷新"; return }
      NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    Button("复制路径", systemImage: "doc.on.doc") {
      guard ProjectReader.canBrowse(url, root: root) else { error = "项目内容已变化，请刷新"; return }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(url.path, forType: .string)
    }
  }
  var body: some View {
    let target = selected ?? dir
    let key = target.path + "#" + String(revision)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        if selected != nil || dir.path != root.path {
          Button {
            if selected != nil {
              selected = nil
            } else {
              folder = dir.deletingLastPathComponent()
              search = ""
            }
          } label: {
            Image(systemName: "chevron.left")
          }.buttonStyle(.plain).help("返回上一级").accessibilityLabel("返回上一级")
        }
        Text((selected ?? dir).lastPathComponent).lineLimit(1).truncationMode(.middle).font(
          .headline
        ).help((selected ?? dir).path)
        Spacer()
        if loading { ProgressView().controlSize(.small) }
        Menu { actions(target) } label: { Image(systemName: "ellipsis.circle") }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .help("在访达中显示或复制路径").accessibilityLabel("文件与目录操作")
      }
      if !error.isEmpty { Text(error).foregroundStyle(.secondary) }
      if let selected {
        if Picture.extensions.contains(selected.pathExtension.lowercased()) {
          if imageKey == key { Picture(url: selected, alt: selected.lastPathComponent).id(key) }
        } else {
          ScrollView([.vertical, .horizontal]) {
            Text(content).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
              .fixedSize()
          }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
      } else {
        let visible = search.isEmpty ? entries : entries.filter {
          $0.url.lastPathComponent.localizedCaseInsensitiveContains(search)
        }
        HStack(spacing: 6) {
          TextField("查找当前目录", text: $search).textFieldStyle(.roundedBorder)
            .onExitCommand { search = "" }
          if !search.isEmpty {
            Button("清空筛选", systemImage: "xmark.circle.fill") { search = "" }
              .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("清空筛选  Esc")
          }
        }
        ScrollView {
          LazyVStack(spacing: 2) {
            ForEach(visible) { entry in
              Button {
                if entry.directory {
                  folder = entry.url
                  search = ""
                } else {
                  selected = entry.url
                }
              } label: {
                HStack {
                  Image(systemName: entry.directory ? "folder.fill" : "doc").foregroundStyle(
                    entry.directory ? Color.accentColor : Color.secondary
                  ).frame(width: 18)
                  Text(entry.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                  Spacer()
                  if entry.directory {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption2)
                  }
                }.padding(.vertical, 6).contentShape(Rectangle())
              }.buttonStyle(.plain).help(entry.url.path)
                .contextMenu { actions(entry.url) }.accessibilityActions { actions(entry.url) }
            }
            if visible.isEmpty && !loading && error.isEmpty {
              Text(search.isEmpty ? "没有可见文件" : "未找到匹配项").foregroundStyle(.secondary)
            }
          }
        }
      }
      Spacer(minLength: 0)
    }.task(id: key) {
      loading = true
      error = ""
      content = ""
      entries = []
      defer { if !Task.isCancelled { loading = false } }
      imageKey = ""
      guard ProjectReader.canBrowse(target, root: root) else {
        error = "项目内容已变化或超出项目范围，请刷新"
        return
      }
      do {
        if selected == nil {
          let list = try await Task.detached { try ProjectReader.entries(target) }.value
          if !Task.isCancelled { entries = list }
        } else if Picture.extensions.contains(target.pathExtension.lowercased()) {
          imageKey = key
        } else {
          let text = try await Task.detached { try ProjectReader.text(target) }.value
          if !Task.isCancelled { content = text }
        }
      } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
  }
}
struct GitReview: View {
  let running: Bool
  let root: URL
  let revision: Int
  let records: [Line]
  @State private var repo: URL?
  @State private var changes = [Change]()
  @State private var selected: Change?
  @State private var patch = ""
  @State private var error = ""
  @State private var loading = false
  private var directory: URL { repo ?? root }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(directory.lastPathComponent).font(.headline).lineLimit(1).help(directory.path)
        Spacer()
        Button("选择仓库") {
          let panel = NSOpenPanel()
          panel.canChooseFiles = false
          panel.canChooseDirectories = true
          if panel.runModal() == .OK {
            repo = panel.url
            selected = nil
          }
        }.controlSize(.small)
      }
      if let selected {
        Button {
          self.selected = nil
        } label: {
          Label(selected.path, systemImage: "chevron.left").lineLimit(2).truncationMode(.middle)
        }.buttonStyle(.plain)
        DiffText(value: patch)
      } else {
        Text("工作区全部改动 · 含已暂存和未跟踪文件").font(.caption).foregroundStyle(.secondary)
        if !error.isEmpty {
          Text(error).foregroundStyle(.secondary)
        } else if changes.isEmpty && !loading {
          Label("工作区干净", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else {
          ScrollView {
            LazyVStack(spacing: 4) {
              ForEach(changes) { change in
                Button {
                  selected = change
                } label: {
                  HStack {
                    Text(change.status).font(.system(.caption, design: .monospaced).bold())
                      .foregroundStyle(change.status.contains("D") ? Color.red : Color.accentColor)
                    Text(change.path).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                  }.padding(.vertical, 5).contentShape(Rectangle())
                }.buttonStyle(.plain).help(change.path)
              }
            }
          }
        }
        if !records.isEmpty && repo == nil {
          Divider()
          Text("本会话报告的文件变更").font(.headline)
          ActivityFeed(records: records, running: running)
        }
      }
      if loading { ProgressView().controlSize(.small) }
      Spacer(minLength: 0)
    }.task(id: directory.path + "#" + (selected?.path ?? "") + "#" + String(revision)) {
      let path = directory
      loading = true
      error = ""
      patch = ""
      changes = []
      defer { if !Task.isCancelled { loading = false } }
      do {
        if let selected {
          let value = try await Task.detached { try ProjectReader.patch(path, selected) }.value
          if !Task.isCancelled { patch = value }
        } else {
          let files = try await Task.detached { try ProjectReader.changes(path) }.value
          if !Task.isCancelled { changes = files }
        }
      } catch {
        if !Task.isCancelled {
          self.error = error.localizedDescription
          patch = error.localizedDescription
        }
      }
    }
  }
}
struct InspectorPane: View {
  @ObservedObject var chat: Chat
  @Binding var selection: InspectorTab?
  var tab: InspectorTab { selection ?? .files }
  func close() { selection = nil }
  @State private var revision = 0
  var body: some View {
    let root = URL(fileURLWithPath: chat.cwd, isDirectory: true).resolvingSymlinksInPath()
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        if tab == .activity {
          Label(tab.rawValue, systemImage: tab.icon).font(.headline)
        } else {
          Picker("文件视图", selection: $selection) {
            Text("文件").tag(Optional(InspectorTab.files))
            Text("差异").tag(Optional(InspectorTab.diff))
          }.labelsHidden().pickerStyle(.segmented).frame(width: 148)
        }
        Spacer()
        if tab != .activity {
          Button {
            revision += 1
          } label: {
            Image(systemName: "arrow.clockwise")
          }.help("刷新")
        }
        Button(action: close) {
          Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
        }.help("关闭面板")
      }.buttonStyle(.plain)
      Divider()
      switch tab {
      case .activity:
        LiveActivityFeed(chat: chat)
      case .files: FileBrowser(root: root, revision: revision)
      case .diff:
        GitReview(
          running: chat.running,
          root: root, revision: revision,
          records: chat.lines.filter { $0.kind == .tool && $0.label.hasPrefix("文件变更") })
      }
      Spacer(minLength: 0)
    }.padding(15).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
          .fill(Color(nsColor: .textBackgroundColor).opacity(0.94))
          .surface(20)
          .shadow(color: .black.opacity(0.11), radius: 14, y: 5)
      }
      .onChange(of: chat.running) { _, running in if !running { revision += 1 } }
  }
}
