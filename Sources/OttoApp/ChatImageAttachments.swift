import AppKit
import Foundation
import UniformTypeIdentifiers

struct ChatImageAttachment: Identifiable, Equatable {
  let id = UUID()
  let path: String
  let name: String
}

/// Home and Chat save images in the owning workspace before referencing them in a prompt.
@MainActor
struct ChatImageAttachmentStore {
  let directory: String
  static let maximumImageBytes: Int64 = 50 * 1_048_576
  nonisolated static let supportedExtensions: Set<String> = [
    "png", "jpg", "jpeg", "gif", "tiff", "webp", "heic",
  ]
  static let dropContentTypes: [UTType] = [.fileURL, .image, .png, .jpeg, .tiff, .heic]

  /// Handles SwiftUI `.onDrop` for file URLs (Finder/Desktop) AND raw image data / promises
  /// (macOS floating screenshot thumbnails, browser images, Preview).
  static func acceptDrop(
    providers: [NSItemProvider],
    onURL: @escaping @MainActor (URL) -> Void,
    onImage: @escaping @MainActor (NSImage) -> Void
  ) -> Bool {
    var handled = false
    for provider in providers {
      if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        handled = true
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
          let url: URL?
          if let data = item as? Data {
            url = URL(dataRepresentation: data, relativeTo: nil)
          } else if let direct = item as? URL {
            url = direct
          } else if let str = item as? String {
            url = URL(string: str)
          } else {
            url = nil
          }
          guard let url, url.isFileURL,
            Self.supportedExtensions.contains(url.pathExtension.lowercased())
          else { return }
          Task { @MainActor in onURL(url) }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
        handled = true
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
          guard let data, let image = NSImage(data: data) else { return }
          Task { @MainActor in onImage(image) }
        }
      } else if provider.canLoadObject(ofClass: NSImage.self) {
        handled = true
        _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
          guard let image = object as? NSImage else { return }
          Task { @MainActor in onImage(image) }
        }
      }
    }
    return handled
  }

  enum AttachmentError: LocalizedError {
    case notAFile, fileTooLarge, unreadableImage, emptyClipboard

    var errorDescription: String? {
      switch self {
      case .notAFile: "Only image files can be attached."
      case .fileTooLarge: "The image exceeds the 50 MB attachment limit."
      case .unreadableImage: "Couldn’t read the image from the clipboard."
      case .emptyClipboard: "The clipboard does not contain a supported image."
      }
    }
  }

  func paste(from pasteboard: NSPasteboard) throws -> [ChatImageAttachment] {
    let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "tiff", "webp", "heic"]
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] {
      let images = urls.filter { extensions.contains($0.pathExtension.lowercased()) }
      if !images.isEmpty { return try images.map(saveFile) }
    }
    guard let image = NSImage(pasteboard: pasteboard) else { throw AttachmentError.emptyClipboard }
    return [try saveImage(image)]
  }

  func saveFile(_ url: URL) throws -> ChatImageAttachment {
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true else { throw AttachmentError.notAFile }
    guard Int64(values.fileSize ?? 0) <= Self.maximumImageBytes else {
      throw AttachmentError.fileTooLarge
    }
    let destination = try destination(preferredName: url.lastPathComponent)
    try FileManager.default.copyItem(atPath: url.path, toPath: destination.path)
    return ChatImageAttachment(path: destination.path, name: url.lastPathComponent)
  }

  func saveImage(_ image: NSImage) throws -> ChatImageAttachment {
    guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
      let data = bitmap.representation(using: .png, properties: [:])
    else { throw AttachmentError.unreadableImage }
    guard Int64(data.count) <= Self.maximumImageBytes else { throw AttachmentError.fileTooLarge }
    let destination = try destination(preferredName: "pasted-image.png")
    try data.write(to: destination, options: .atomic)
    return ChatImageAttachment(path: destination.path, name: "Pasted image")
  }

  private func destination(preferredName: String) throws -> URL {
    let name = preferredName.replacingOccurrences(of: "/", with: "-")
    let filename = "\(Int(Date.now.timeIntervalSince1970))-\(UUID())-\(name)"
    let primary = URL(fileURLWithPath: directory, isDirectory: true)
    if !directory.isEmpty, directory != "/", directory != "/.otto/chat-attachments" {
      do {
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
        return primary.appending(path: filename)
      } catch {
        // Fall through to a guaranteed-writable temp folder when a bot's workspace is read-only.
      }
    }
    let fallback = FileManager.default.temporaryDirectory
      .appending(path: "otto-chat-attachments", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
    return fallback.appending(path: filename)
  }

  static func compose(typed: String?, pastes: [ChatPastedText], images: [ChatImageAttachment])
    -> String?
  {
    let text = ChatPastedText.compose(typed: typed, pastes: pastes)
    guard text != nil || !images.isEmpty else { return nil }
    let base = text ?? "Please look at the attached image\(images.count == 1 ? "" : "s")."
    return AgentConversationBody.promptText(base, referencing: images.map(\.path))
  }
}
