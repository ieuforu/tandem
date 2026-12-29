import AppKit

@testable import TandemCore

@MainActor final class Live {
  static let shared = Live()
  let checking = CommandLine.arguments.contains("--check")
  let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  var run: URL { URL(fileURLWithPath: liveBuildPath) }
  var generation = 0
  var original: Chat?
  typealias Factory = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer
  func start(_ window: NSWindow, _ model: Model) {
    if checking {
      let chat = Chat(.codex, nil, base.path)
      original = chat
      chat.ready = true
      chat.draft = "保留草稿"
      chat.lines = [Line(kind: .agent, text: "历史消息")]
      model.chat = chat
    }
    let menu = NSMenuItem(title: "开发", action: nil, keyEquivalent: "")
    let sub = NSMenu(title: "开发")
    let status = sub.addItem(withTitle: "加载中", action: nil, keyEquivalent: "")
    menu.submenu = sub
    NSApp.mainMenu?.addItem(menu)
    let files =
      [
        "Glass", "ContextCompaction", "Desk", "Sessions", "HistorySearch", "ReplyMarkdown", "Formula", "Transcript", "Composer", "Panels", "Workspace", "Selection",
        "Typography", "ActivityRows", "TimelinePolicy", "Timeline",
      ].map {
        base.appendingPathComponent("Sources/" + $0 + ".swift")
      } + [base.appendingPathComponent("Dev/Factory.swift"), base.appendingPathComponent("Assets/OpenAI-Blossom.svg")]
    Task {
      let inputs = LiveSources(files)
      reload: for await _ in inputs.events {
        if await inputs.changed() {
          generation += 1
          let n = generation
          status.title = "正在编译界面 #\(n)"
          do {
            let url = run.appendingPathComponent("UI\(n).dylib")
            if n > 1
              || files.contains(where: {
                ((try? $0.resourceValues(forKeys: [.contentModificationDateKey])
                  .contentModificationDate) ?? .distantPast)
                  > ((try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast)
              })
            {
              let process = Process()
              process.executableURL = URL(fileURLWithPath: "/bin/bash")
              process.arguments = [base.path + "/Dev/ui.sh", run.path, String(n)]
              try process.run()
              while process.isRunning { try await Task.sleep(for: .milliseconds(100)) }
              guard process.terminationStatus == 0 else { throw Issue("编译失败，保留上次界面") }
            }
            // The background read can suspend. Recheck the actual first
            // responder on the main actor immediately before swapping views.
            while true {
              guard await inputs.stillCurrent() else { continue reload }
              guard (window.firstResponder as? NSTextView)?.hasMarkedText() == true else { break }
              repeat { try await Task.sleep(for: .milliseconds(150)) }
              while (window.firstResponder as? NSTextView)?.hasMarkedText() == true
            }
            guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL),
              let symbol = dlsym(handle, "tandem_create_view")
            else { throw Issue(String(cString: dlerror())) }
            let factory = unsafeBitCast(symbol, to: Factory.self)
            let view = Unmanaged<NSView>.fromOpaque(
              factory(Unmanaged.passUnretained(model).toOpaque())
            ).takeRetainedValue()
            window.contentView = view
            status.title = "界面已更新 #\(n)"
            print(status.title)
            if checking {
              try await Task.sleep(for: .milliseconds(600))
              view.layoutSubtreeIfNeeded()
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
              view.cacheDisplay(in: view.bounds, to: rep)
              try rep.representation(using: .png, properties: [:])!.write(
                to: run.appendingPathComponent("screen\(n).png"))
              guard model.chat === original, model.chat?.draft == "保留草稿",
                model.chat?.lines.count == 1,
                (window.firstResponder as? NSTextView)?.string == "保留草稿"
              else { exit(7) }
              if n == 2 {
                print("PASS same PID", getpid(), "same Chat, draft, history")
                exit(0)
              }
              let path = base.appendingPathComponent("Sources/Transcript.swift")
              let text = try String(contentsOf: path, encoding: .utf8)
              try (text + "\n// Live UI check\n").write(
                to: path, atomically: true, encoding: .utf8)
            }
          } catch {
            status.title = error.localizedDescription
            print(status.title)
            if checking { exit(8) }
          }
        }
      }
    }
  }
}
