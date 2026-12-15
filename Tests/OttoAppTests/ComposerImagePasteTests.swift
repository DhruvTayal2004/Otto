import AppKit
import SwiftUI
import Testing

@testable import OttoApp

@Suite("Native composer image paste", .serialized)
@MainActor
struct ComposerImagePasteTests {
  /// AppKit menu validation always consults the general pasteboard. Restore its complete
  /// contents after these synchronous checks, rather than replacing the person's clipboard.
  private func withClipboard(_ body: (NSPasteboard) throws -> Void) rethrows {
    _ = NSApplication.shared
    let pasteboard = NSPasteboard.general
    let saved = (pasteboard.pasteboardItems ?? []).map { item in
      item.types.compactMap { type -> (NSPasteboard.PasteboardType, Data)? in
        item.data(forType: type).map { (type, $0) }
      }
    }
    defer {
      pasteboard.clearContents()
      let items = saved.map { values in
        let item = NSPasteboardItem()
        for (type, data) in values { item.setData(data, forType: type) }
        return item
      }
      pasteboard.writeObjects(items)
    }
    pasteboard.clearContents()
    try body(pasteboard)
  }

  private func imageData() throws -> Data {
    let bitmap = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    bitmap.setColor(.blue, atX: 0, y: 0)
    return try #require(bitmap.representation(using: .png, properties: [:]))
  }

  private func composer(enabled: Bool = true, onPaste: (() -> Bool)? = nil)
    -> OttoComposerTextView
  {
    OttoComposerTextView(
      text: .constant("Existing draft"), placeholder: "Message bot", font: .systemFont(ofSize: 12),
      textColor: .textColor, placeholderColor: .placeholderTextColor,
      tintColor: .controlAccentColor,
      minHeight: 20, maxHeight: 170, isEnabled: enabled, focusToken: 0,
      onSubmit: {}, onPasteImage: onPaste)
  }

  private var pasteItem: NSMenuItem {
    NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
  }

  @Test("An image-only clipboard enables Paste and reaches the bot attachment handler")
  func imagePasteReachesAttachmentHandler() throws {
    try withClipboard { pasteboard in
      pasteboard.setData(try imageData(), forType: .png)
      let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      var attachments: [ChatImageAttachment] = []
      let parent = composer {
        do {
          attachments = try ChatImageAttachmentStore(directory: directory.path).paste(
            from: .general)
          return true
        } catch {
          Issue.record("Attachment paste failed: \(error)")
          return false
        }
      }
      let coordinator = parent.makeCoordinator()
      defer { withExtendedLifetime(coordinator) {} }
      let container = ComposerScrollContainerView(minHeight: 20, maxHeight: 170)
      let view = container.textView
      view.composerCoordinator = coordinator
      view.string = "Existing draft"
      #expect(!view.isRichText && !view.importsGraphics)
      #expect(view.validateUserInterfaceItem(pasteItem))
      let editMenu = NSMenu(title: "Edit")
      let item = pasteItem
      item.target = view
      editMenu.addItem(item)
      editMenu.update()
      #expect(item.isEnabled)
      let commandV = try #require(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
          windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
          isARepeat: false, keyCode: 9))
      #expect(editMenu.performKeyEquivalent(with: commandV))
      let image = try #require(attachments.first)
      #expect(attachments.count == 1)
      #expect(NSImage(contentsOfFile: image.path) != nil)
      #expect(view.string == "Existing draft")
    }
  }

  @Test("Read-only composers and composers without an attachment handler reject image Paste")
  func unsupportedComposersStayDisabled() throws {
    try withClipboard { pasteboard in
      pasteboard.setData(try imageData(), forType: .png)
      for enabled in [false, true] {
        let parent = composer(enabled: enabled, onPaste: enabled ? nil : { true })
        let coordinator = parent.makeCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        let view = ComposerNSTextView()
        view.isRichText = false
        view.importsGraphics = false
        view.isEditable = enabled
        view.composerCoordinator = coordinator
        #expect(!view.validateUserInterfaceItem(pasteItem))
      }
    }
  }

  @Test("Ordinary text Paste still uses AppKit's plain-text path")
  func plainTextPaste() {
    withClipboard { pasteboard in
      pasteboard.setString("Hello bot", forType: .string)
      var attached = false
      let parent = composer {
        attached = true
        return true
      }
      let coordinator = parent.makeCoordinator()
      defer { withExtendedLifetime(coordinator) {} }
      let view = ComposerNSTextView()
      view.isRichText = false
      view.importsGraphics = false
      view.composerCoordinator = coordinator
      #expect(view.validateUserInterfaceItem(pasteItem))
      view.paste(nil)
      #expect(view.string == "Hello bot")
      #expect(!attached)
    }
  }
}
