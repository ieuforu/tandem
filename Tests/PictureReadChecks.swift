import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum PictureReadChecks {
  static func run(_ tmp: URL) async throws {
    let fs = FileManager.default
    let root = tmp.appendingPathComponent("pictures")
    let folder = root.appendingPathComponent("报告")
    let file = folder.appendingPathComponent("同名图片.bmp")
    try fs.createDirectory(at: folder, withIntermediateDirectories: true)

    // Two valid 32×1 bitmaps with the same length and timestamp. Only
    // the last pixel changes, beyond Foundation's sampled hash prefix.
    var bitmap = Data([66, 77, 150, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0, 32, 0, 0, 0,
      1, 0, 0, 0, 1, 0, 24, 0])
    bitmap.append(Data(repeating: 0, count: 147 - bitmap.count))
    let red = bitmap + Data([0, 0, 255]), blue = bitmap + Data([255, 0, 0])
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    func stamp(_ url: URL) throws {
      try fs.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
    func rejects(_ url: URL, line: UInt = #line) {
      do {
        _ = try ProjectReader.picture(url)
        preconditionFailure("Expected image read to fail", line: line)
      } catch {}
    }
    try red.write(to: file)
    try stamp(file)
    let original = try await readProject { try ProjectReader.picture(file) }
    let handle = try FileHandle(forWritingTo: file)
    try handle.seek(toOffset: 147)
    try handle.write(contentsOf: blue.suffix(3))
    try handle.close()
    try stamp(file)
    let edited = try ProjectReader.picture(file)
    precondition(original.data == red && edited.data == blue && original.key != edited.key)
    let other = folder.appendingPathComponent("new.bmp")
    try red.write(to: other)
    try stamp(other)
    precondition(rename(other.path, file.path) == 0)
    let replaced = try ProjectReader.picture(file)
    precondition(replaced.data == red && replaced.key == original.key)
    try fs.removeItem(at: file)
    rejects(file)
    try Data().write(to: file)
    rejects(file)
    let empty = try FileHandle(forWritingTo: file)
    try empty.truncate(atOffset: 32_000_000)
    try empty.close()
    rejects(file)
    try blue.write(to: file, options: .atomic)
    let retried = try ProjectReader.picture(file)
    precondition(retried.data == blue && retried.key == edited.key)
    // Include the first byte after a full block in both the result and cache key.
    let block = Data(repeating: 1, count: 512 * 1024)
    var previous: String?
    for tail: UInt8 in [2, 3] {
      let bytes = block + Data([tail])
      try bytes.write(to: file)
      try stamp(file)
      let current = try await readProject { try ProjectReader.picture(file) }
      precondition(current.data == bytes && current.key != previous)
      previous = current.key
    }

    // A previously resolved Markdown URL must be checked again on open.
    let moved = tmp.appendingPathComponent("moved-pictures")
    try fs.moveItem(at: folder, to: moved)
    try fs.createSymbolicLink(at: folder, withDestinationURL: moved)
    rejects(file)
    try fs.removeItem(at: folder)
    try fs.createDirectory(at: folder, withIntermediateDirectories: true)
    try fs.createSymbolicLink(at: file, withDestinationURL: moved.appendingPathComponent(file.lastPathComponent))
    rejects(file)
    rejects(folder)
    print("PASS same-size image edits, atomic replacement, bounded reads, stale paths and retry")
    try await downloads()
  }

  // A private scheme ensures even a missing test handler cannot reach the network.
  private final class Response: URLProtocol {
    static let events = AsyncStream<String>.makeStream()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "tandem-test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
      let url = request.url!, name = url.lastPathComponent
      if name == "cancel" {
        Self.events.continuation.yield("start")
        return
      }
      let response = URLResponse(url: url, mimeType: name == "text" ? "text/plain" : "image/png",
        expectedContentLength: name == "advertised" ? 32_000_000 : -1, textEncodingName: nil)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      if name == "chunks" {
        let part = Data(repeating: 1, count: 1_000_000)
        for _ in 0..<32 { client?.urlProtocol(self, didLoad: part) }
      } else if name != "empty" {
        client?.urlProtocol(self, didLoad: Data([0, 1]))
        client?.urlProtocol(self, didLoad: Data([2, 3]))
      }
      client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
      if request.url?.lastPathComponent == "cancel" { Self.events.continuation.yield("stop") }
    }
  }

  private static func downloads() async throws {
    func load(_ name: String) async throws -> Data {
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [Response.self]
      return try await PictureDownload.read(URL(string: "tandem-test://fixture/" + name)!, configuration: config)
    }
    for name in ["text", "empty", "advertised", "chunks"] {
      do {
        _ = try await load(name)
        preconditionFailure("Accepted invalid response " + name)
      } catch let error as Issue {
        precondition(error.message == (name == "text" || name == "empty" ? "无效图片" : "图片过大"))
      }
    }
    let timer = Task {
      try await Task.sleep(for: .seconds(5))
      Response.events.continuation.finish()
    }
    defer { timer.cancel() }
    var events = Response.events.stream.makeAsyncIterator()
    let pending = Task { try await load("cancel") }
    let start = await events.next()
    precondition(start == "start")
    pending.cancel()
    let stop = await events.next()
    precondition(stop == "stop")
    do {
      _ = try await pending.value
      preconditionFailure("Cancelled image load succeeded")
    } catch is CancellationError {}
    let bytes = try await load("ok")
    precondition(bytes == Data([0, 1, 2, 3]))
    print("PASS offline image responses, MIME, declared and streamed limits, cancellation and retry")
  }
}
