import AppKit
import SwiftUI

struct Attachment: Identifiable {
  let id = UUID()
  let data: Data
  var image: NSImage? { NSImage(data: data) }
  func input(codex: Bool) -> JSON {
    let encoded = data.base64EncodedString()
    if codex { return ["type": "image", "url": "data:image/png;base64," + encoded] }
    return ["type": "image", "mimeType": "image/png", "data": encoded]
  }
}
