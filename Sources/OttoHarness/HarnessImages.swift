import Foundation
import OttoTools

/// Finds images Otto attached to a prompt and encodes them for each provider's request shape.
public enum HarnessImages {
  public static let maximumBytes = 10 * 1_024 * 1_024
  /// Only the newest images in a conversation are sent inline; older ones become a path note.
  public static let maximumInlineImages = 8
  /// Compaction's allowance for one inline image.
  public static let estimatedTokensPerImage = 1_600

  static let mimeTypes: [String: String] = [
    "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp",
    "gif": "image/gif",
  ]

  private static let trailerMarker = "[The user attached "
  private static let trailerInstruction =
    "View each one with your image or file reading tool before answering:"

  /// Splits Otto's `[The user attached … image…]` note off a prompt. Usable images are returned
  /// as attachments, and the note is reworded to say they are included. A missing, unreadable,
  /// oversized or unsupported file is left in the note as a path, so the turn falls back to text.
  public static func extract(from prompt: String) -> (
    prompt: String, images: [HarnessImageAttachment]
  ) {
    guard let start = prompt.range(of: trailerMarker, options: .backwards)?.lowerBound else {
      return (prompt, [])
    }
    let trailer = prompt[start...]
    guard trailer.hasSuffix("]"), trailer.contains(trailerInstruction),
      let firstLineEnd = trailer.firstIndex(of: "\n")
    else { return (prompt, []) }
    let listing = trailer[
      trailer.index(after: firstLineEnd)..<trailer.index(before: trailer.endIndex)]
    let paths = listing.split(whereSeparator: \.isNewline).compactMap { line -> String? in
      guard line.hasPrefix("- ") else { return nil }
      return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }
    guard !paths.isEmpty else { return (prompt, []) }
    var images: [HarnessImageAttachment] = []
    var unusable: [String] = []
    for path in paths {
      if let image = attachment(atPath: path) {
        images.append(image)
      } else {
        unusable.append(path)
      }
    }
    guard !images.isEmpty else { return (prompt, []) }
    let body = String(prompt[..<start])
    var note =
      "[The user attached \(images.count) image\(images.count == 1 ? "" : "s"), included with "
      + "this message. Local path\(images.count == 1 ? "" : "s"):\n"
      + images.map { "- \($0.path)" }.joined(separator: "\n")
    if !unusable.isEmpty {
      note +=
        "\nThese could not be attached (missing, unsupported or over 10 MB); read them with a "
        + "tool if needed:\n" + unusable.map { "- \($0)" }.joined(separator: "\n")
    }
    return (body + note + "]", images)
  }

  /// A regular, readable png/jpeg/webp/gif file under the size cap.
  public static func attachment(atPath path: String) -> HarnessImageAttachment? {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
      .resolvingSymlinksInPath()
    guard let mimeType = mimeTypes[url.pathExtension.lowercased()],
      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
      values.isRegularFile == true,
      let size = values.fileSize, size > 0, size <= maximumBytes,
      FileManager.default.isReadableFile(atPath: url.path)
    else { return nil }
    return HarnessImageAttachment(path: url.path, mimeType: mimeType)
  }

  struct Encoded: Equatable {
    var mimeType: String
    var base64: String
    var dataURL: String { "data:\(mimeType);base64,\(base64)" }
  }

  /// Image content to send for each message, keyed by message ID: the newest
  /// `maximumInlineImages` that can still be read. The rest are reported in `missing` by path.
  static func encode(_ messages: [HarnessMessage]) -> (
    inline: [UUID: [Encoded]], omitted: [UUID: [String]]
  ) {
    var inline: [UUID: [Encoded]] = [:]
    var omitted: [UUID: [String]] = [:]
    var remaining = maximumInlineImages
    for message in messages.reversed() where message.role == .user {
      // Newest first within a message too, so the cap keeps the latest images and the
      // reversal below restores each message's own order.
      for image in (message.images ?? []).reversed() {
        if remaining > 0, let encoded = load(image) {
          inline[message.id, default: []].append(encoded)
          remaining -= 1
        } else {
          omitted[message.id, default: []].append(image.path)
        }
      }
    }
    // Restore each message's own image order.
    for key in inline.keys { inline[key]?.reverse() }
    for key in omitted.keys { omitted[key]?.reverse() }
    return (inline, omitted)
  }

  private static func load(_ image: HarnessImageAttachment) -> Encoded? {
    guard let attachment = attachment(atPath: image.path),
      let data = try? Data(contentsOf: URL(fileURLWithPath: attachment.path))
    else { return nil }
    return Encoded(mimeType: attachment.mimeType, base64: data.base64EncodedString())
  }

  static func text(_ message: HarnessMessage, omitted: [String]?) -> String {
    guard let omitted, !omitted.isEmpty else { return message.content }
    return message.content + "\n"
      + omitted.map { "[Image not resent: \($0)]" }.joined(separator: "\n")
  }

  /// Builds a message for a provider: plain `content` when it has no inline images, else the
  /// provider's content-block array.
  static func messages(
    _ messages: [HarnessMessage],
    textBlock: (String) -> JSONValue,
    imageBlock: (Encoded) -> JSONValue
  ) -> [JSONValue] {
    let encoded = encode(messages)
    return messages.map { message in
      let text = Self.text(message, omitted: encoded.omitted[message.id])
      guard let images = encoded.inline[message.id], !images.isEmpty else {
        return .object(["role": .string(message.role.rawValue), "content": .string(text)])
      }
      return .object([
        "role": .string(message.role.rawValue),
        "content": .array([textBlock(text)] + images.map(imageBlock)),
      ])
    }
  }
}
