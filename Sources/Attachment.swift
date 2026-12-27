import Foundation
#if canImport(AppKit)
import AppKit
#endif

struct Attachment: Identifiable {
  let id = UUID()
  let data: Data
  #if canImport(AppKit)
    var image: NSImage? { NSImage(data: data) }
  #endif
  func input(codex: Bool) -> JSON {
    let encoded = data.base64EncodedString()
    if codex { return ["type": "image", "url": "data:image/png;base64," + encoded] }
    return ["type": "image", "mimeType": "image/png", "data": encoded]
  }
}
