import AppKit
import SwiftUI

/// Native AppKit NSTextView for chat composers.
/// Processes keystrokes, Shift-Return, arrow navigation, and Cmd-V paste directly in AppKit
/// without triggering SwiftUI layout passes on every character.
struct OttoComposerTextView: NSViewRepresentable {
  @Environment(\.ottoSpaceVisible) private var spaceVisible
  @Binding var text: String
  let placeholder: String
  let font: NSFont
  let textColor: NSColor
  let placeholderColor: NSColor
  let tintColor: NSColor
  let minHeight: CGFloat
  let maxHeight: CGFloat
  let isEnabled: Bool
  let focusToken: Int
  var accessibilityLabel: String = ""
  var accessibilityHint: String = ""
  var onFocusChange: ((Bool) -> Void)? = nil
  var onSubmit: () -> Void
  var onMoveSelection: ((Int) -> Bool)? = nil
  var onPasteImage: (() -> Bool)? = nil
  var onPasteLargeText: (() -> Bool)? = nil
  var onDropImageURLs: (([URL]) -> Bool)? = nil
  var onDropImage: ((NSImage) -> Bool)? = nil

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  func makeNSView(context: Context) -> ComposerScrollContainerView {
    let container = ComposerScrollContainerView(minHeight: minHeight, maxHeight: maxHeight)
    let textView = container.textView
    textView.delegate = context.coordinator
    textView.composerCoordinator = context.coordinator
    textView.string = text
    applyAppearance(to: textView)
    container.updateHeightIfNeeded()
    context.coordinator.lastFocusToken = focusToken
    return container
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView: ComposerScrollContainerView, context: Context
  ) -> CGSize? {
    let width = proposal.width ?? nsView.bounds.width
    let height = nsView.measuredHeight(forWidth: width > 1 ? width : 320)
    return CGSize(width: proposal.width ?? 320, height: height)
  }

  func updateNSView(_ container: ComposerScrollContainerView, context: Context) {
    context.coordinator.parent = self
    let textView = container.textView
    container.minHeight = minHeight
    container.maxHeight = maxHeight

    applyAppearance(to: textView)
    textView.isEditable = isEnabled
    textView.isSelectable = isEnabled

    if textView.string != text {
      context.coordinator.isSyncingFromSwiftUI = true
      textView.string = text
      let end = NSRange(location: (text as NSString).length, length: 0)
      textView.setSelectedRange(end)
      context.coordinator.isSyncingFromSwiftUI = false
      textView.needsDisplay = true
      container.updateHeightIfNeeded()
    }

    if focusToken != context.coordinator.lastFocusToken {
      context.coordinator.lastFocusToken = focusToken
      if spaceVisible, isEnabled, let window = textView.window, window.firstResponder !== textView {
        window.makeFirstResponder(textView)
      }
    }
  }

  private func applyAppearance(to textView: ComposerNSTextView) {
    if textView.font != font { textView.font = font }
    if textView.textColor != textColor { textView.textColor = textColor }
    if textView.insertionPointColor != tintColor { textView.insertionPointColor = tintColor }
    if textView.placeholderText != placeholder || textView.placeholderColor != placeholderColor {
      textView.placeholderText = placeholder
      textView.placeholderColor = placeholderColor
      textView.needsDisplay = true
    }
    textView.setAccessibilityLabel(accessibilityLabel)
    textView.setAccessibilityHelp(accessibilityHint)
  }

  @MainActor
  final class Coordinator: NSObject, NSTextViewDelegate {
    var parent: OttoComposerTextView
    var isSyncingFromSwiftUI = false
    var lastFocusToken = 0

    init(parent: OttoComposerTextView) {
      self.parent = parent
    }

    func textDidChange(_ notification: Notification) {
      guard !isSyncingFromSwiftUI,
        let textView = notification.object as? ComposerNSTextView
      else { return }
      let updated = textView.string
      if parent.text != updated {
        parent.text = updated
      }
      textView.needsDisplay = true
      (textView.enclosingScrollView?.superview as? ComposerScrollContainerView)?
        .updateHeightIfNeeded()
    }

    func textDidBeginEditing(_ notification: Notification) {
      parent.onFocusChange?(true)
    }

    func textDidEndEditing(_ notification: Notification) {
      parent.onFocusChange?(false)
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
      if commandSelector == #selector(NSResponder.insertNewline(_:)) {
        let flags =
          NSApp.currentEvent?.modifierFlags.intersection([.shift, .option, .control, .command])
          ?? []
        if flags.contains(.shift) || flags.contains(.option) {
          textView.insertNewlineIgnoringFieldEditor(nil)
          return true
        }
        parent.onSubmit()
        return true
      }
      if commandSelector == #selector(NSResponder.moveUp(_:)) {
        if parent.onMoveSelection?(-1) == true { return true }
      }
      if commandSelector == #selector(NSResponder.moveDown(_:)) {
        if parent.onMoveSelection?(1) == true { return true }
      }
      return false
    }

    func handlePaste() -> Bool {
      if let onPasteImage = parent.onPasteImage, Self.pasteboardContainsImage() {
        if onPasteImage() { return true }
      }
      if let onPasteLargeText = parent.onPasteLargeText,
        let string = NSPasteboard.general.string(forType: .string),
        ChatPastedText.shouldAttach(string)
      {
        if onPasteLargeText() { return true }
      }
      return false
    }

    func canPasteImage() -> Bool {
      parent.isEnabled && parent.onPasteImage != nil && Self.pasteboardContainsImage()
    }

    private static func pasteboardContainsImage() -> Bool {
      let pasteboard = NSPasteboard.general
      if NSImage(pasteboard: pasteboard) != nil { return true }
      guard let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else {
        return false
      }
      let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "tiff", "webp", "heic"]
      return urls.contains { imageExtensions.contains($0.pathExtension.lowercased()) }
    }
  }
}

final class ComposerNSTextView: NSTextView {
  weak var composerCoordinator: OttoComposerTextView.Coordinator?
  var placeholderText: String = ""
  var placeholderColor: NSColor = .secondaryLabelColor

  override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
    // AppKit validates the Edit menu before dispatching Cmd-V. A plain-text NSTextView
    // rejects image-only clipboards, even though our paste override can attach them.
    if item.action == #selector(NSText.paste(_:)), isEditable,
      composerCoordinator?.canPasteImage() == true
    {
      return true
    }
    return super.validateUserInterfaceItem(item)
  }

  override func paste(_ sender: Any?) {
    if composerCoordinator?.handlePaste() == true { return }
    // Paste plain text into chat composers so copied web/terminal styling never leaks in.
    pasteAsPlainText(sender)
  }

  private static let supportedImageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "gif", "tiff", "webp", "heic",
  ]

  private func imageURLs(from info: any NSDraggingInfo) -> [URL] {
    guard
      let urls = info.draggingPasteboard.readObjects(
        forClasses: [NSURL.self],
        options: [.urlReadingFileURLsOnly: true]
      ) as? [URL]
    else { return [] }
    return urls.filter {
      $0.isFileURL && Self.supportedImageExtensions.contains($0.pathExtension.lowercased())
    }
  }

  private func hasDroppedImage(in info: any NSDraggingInfo) -> Bool {
    if !imageURLs(from: info).isEmpty { return true }
    let pb = info.draggingPasteboard
    if pb.canReadObject(forClasses: [NSImage.self], options: nil) { return true }
    if pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) { return true }
    return false
  }

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    if composerCoordinator?.parent.onDropImageURLs != nil
      || composerCoordinator?.parent.onDropImage != nil,
      hasDroppedImage(in: sender)
    {
      return .copy
    }
    return super.draggingEntered(sender)
  }

  override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    if composerCoordinator?.parent.onDropImageURLs != nil
      || composerCoordinator?.parent.onDropImage != nil,
      hasDroppedImage(in: sender)
    {
      return true
    }
    return super.prepareForDragOperation(sender)
  }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let urls = imageURLs(from: sender)
    if !urls.isEmpty, let handler = composerCoordinator?.parent.onDropImageURLs, handler(urls) {
      return true
    }
    let pb = sender.draggingPasteboard
    if let onDropImage = composerCoordinator?.parent.onDropImage,
      let image = NSImage(pasteboard: pb),
      onDropImage(image)
    {
      return true
    }
    if let receivers = pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
      as? [NSFilePromiseReceiver], !receivers.isEmpty,
      let onDropURLs = composerCoordinator?.parent.onDropImageURLs
    {
      let tempDir = FileManager.default.temporaryDirectory
        .appending(path: "otto-promised-drops", directoryHint: .isDirectory)
      try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      let queue = OperationQueue()
      for receiver in receivers {
        receiver.receivePromisedFiles(atDestination: tempDir, options: [:], operationQueue: queue) {
          url, error in
          guard error == nil else { return }
          Task { @MainActor in _ = onDropURLs([url]) }
        }
      }
      return true
    }
    return super.performDragOperation(sender)
  }

  override func becomeFirstResponder() -> Bool {
    let result = super.becomeFirstResponder()
    if result { composerCoordinator?.parent.onFocusChange?(true) }
    return result
  }

  override func resignFirstResponder() -> Bool {
    let result = super.resignFirstResponder()
    if result { composerCoordinator?.parent.onFocusChange?(false) }
    return result
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    if string.isEmpty, !placeholderText.isEmpty {
      let attrs: [NSAttributedString.Key: Any] = [
        .font: font ?? NSFont.systemFont(ofSize: 13),
        .foregroundColor: placeholderColor,
      ]
      let inset = textContainerInset
      let padding = textContainer?.lineFragmentPadding ?? 0
      let rect = NSRect(
        x: inset.width + padding,
        y: inset.height,
        width: max(0, bounds.width - (inset.width + padding) * 2),
        height: max(0, bounds.height - inset.height * 2)
      )
      (placeholderText as NSString).draw(in: rect, withAttributes: attrs)
    }
  }
}

final class ComposerScrollContainerView: NSView {
  let scrollView: NSScrollView
  let textView: ComposerNSTextView
  var minHeight: CGFloat {
    didSet { if oldValue != minHeight { updateHeightIfNeeded() } }
  }
  var maxHeight: CGFloat {
    didSet { if oldValue != maxHeight { updateHeightIfNeeded() } }
  }
  private var measuredHeight: CGFloat
  private var lastLayoutWidth: CGFloat = 0

  init(minHeight: CGFloat, maxHeight: CGFloat) {
    self.minHeight = minHeight
    self.maxHeight = maxHeight
    self.measuredHeight = minHeight

    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    scroll.borderType = .noBorder
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let tv = ComposerNSTextView()
    tv.drawsBackground = false
    tv.isRichText = false
    tv.importsGraphics = false
    tv.allowsUndo = true
    tv.isAutomaticQuoteSubstitutionEnabled = false
    tv.isAutomaticDashSubstitutionEnabled = false
    tv.isAutomaticTextReplacementEnabled = false
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textContainerInset = NSSize(width: 0, height: 2)
    tv.textContainer?.lineFragmentPadding = 0
    var dragTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]
    dragTypes.append(
      contentsOf: NSFilePromiseReceiver.readableDraggedTypes.map {
        NSPasteboard.PasteboardType($0)
      }
    )
    tv.registerForDraggedTypes(dragTypes)
    tv.textContainer?.widthTracksTextView = true
    tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

    scroll.documentView = tv
    self.scrollView = scroll
    self.textView = tv

    super.init(frame: .zero)
    setContentHuggingPriority(.required, for: .vertical)
    setContentCompressionResistancePriority(.required, for: .vertical)
    addSubview(scroll)
    NSLayoutConstraint.activate([
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.topAnchor.constraint(equalTo: topAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize {
    NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
  }

  override func layout() {
    super.layout()
    let width = bounds.width
    if abs(width - lastLayoutWidth) > 0.5, width > 1 {
      lastLayoutWidth = width
      textView.textContainer?.containerSize = NSSize(
        width: width, height: CGFloat.greatestFiniteMagnitude)
      updateHeightIfNeeded()
    }
  }

  func measuredHeight(forWidth width: CGFloat) -> CGFloat {
    guard let layoutManager = textView.layoutManager,
      let textContainer = textView.textContainer
    else { return minHeight }
    if width > 1, abs(textContainer.containerSize.width - width) > 0.5 {
      textContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }
    layoutManager.ensureLayout(for: textContainer)
    let used = layoutManager.usedRect(for: textContainer).height
    let lineHeight = layoutManager.defaultLineHeight(
      for: textView.font ?? NSFont.systemFont(ofSize: 13))
    let rawHeight = max(used, lineHeight) + textView.textContainerInset.height * 2
    let clamped = ceil(min(max(rawHeight, minHeight), maxHeight))
    let needsScroll = rawHeight > maxHeight + 1
    if scrollView.hasVerticalScroller != needsScroll {
      scrollView.hasVerticalScroller = needsScroll
    }
    measuredHeight = clamped
    return clamped
  }

  func updateHeightIfNeeded() {
    let width = bounds.width > 1 ? bounds.width : (textView.textContainer?.containerSize.width ?? 0)
    guard width > 1 else { return }
    let previous = measuredHeight
    let clamped = measuredHeight(forWidth: width)
    if abs(clamped - previous) > 0.5 {
      invalidateIntrinsicContentSize()
    }
  }
}

/// Caches decoded image attachment thumbnails so typing or layout passes never re-read disk.
@MainActor
enum ComposerImageThumbnailCache {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 64
    return c
  }()

  static func image(forPath path: String) -> NSImage? {
    let key = path as NSString
    if let existing = cache.object(forKey: key) { return existing }
    guard let loaded = NSImage(contentsOfFile: path) else { return nil }
    cache.setObject(loaded, forKey: key)
    return loaded
  }
}

/// Isolated observable draft for Home so typing never re-evaluates WorkspaceView or PersonalHomeView.
@MainActor
@Observable
final class HomeComposerDraft {
  var text: String

  init(_ text: String = "") {
    self.text = text
  }
}

/// Isolated observable draft for AgentConversationBody so typing never re-evaluates the 4,000-line
/// conversation view or re-walks the transcript.
@MainActor
@Observable
final class AgentComposerDraft {
  var text: String = ""
  var focusToken: Int = 0
}
