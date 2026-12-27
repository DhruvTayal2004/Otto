import AppKit
import Combine
import OttoCore
import OttoModels
import SwiftUI
import Testing

@testable import OttoApp
@testable import OttoServices

private final class BoardTestWindow: NSWindow {
  override var canBecomeKey: Bool { true }
}

/// The test app is never in front, and a window behind ignores the first click unless it says so.
private final class BoardTestHost<Content: View>: NSHostingView<Content> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A wheel, trackpad or pinch event, which AppKit gives no way to build for a chosen window.
private final class BoardScrollEvent: NSEvent {
  var kind = NSEvent.EventType.scrollWheel
  var target: NSWindow?
  var place = NSPoint.zero
  var delta = CGSize.zero
  var trackpad = false
  var pinch: CGFloat = 0
  var held: NSEvent.ModifierFlags = []

  override var type: NSEvent.EventType { kind }
  override var window: NSWindow? { target }
  override var locationInWindow: NSPoint { place }
  override var scrollingDeltaX: CGFloat { delta.width }
  override var scrollingDeltaY: CGFloat { delta.height }
  override var hasPreciseScrollingDeltas: Bool { trackpad }
  override var magnification: CGFloat { pinch }
  override var modifierFlags: NSEvent.ModifierFlags { held }
}

/// Hosts the real whiteboard editor in an off-screen window.
@MainActor
final class BoardHarness {
  let root: URL
  let services: ApplicationServices
  let model = BoardModel()
  let window: NSWindow
  let host: NSView
  let path: String

  init(
    _ board: Whiteboard, size: CGSize = CGSize(width: 1100, height: 720),
    theme: String = "shorelight"
  ) throws {
    _ = NSApplication.shared
    root = FileManager.default.temporaryDirectory.appending(path: "board-ui-\(UUID())")
    services = ApplicationServices(store: CanvasStore(), workspacePath: root.path)
    let file = try services.office.create(.whiteboard, title: "Launch plan")
    path = file.path
    try services.office.saveBoard(board, path: path)
    let palette = OttoPalette(theme: OttoThemeCatalog.theme(id: theme))
    let editorModel = model
    let view = BoardEditorView(
      office: services.office, services: services, file: file, ask: { _ in }, bots: [],
      model: editorModel
    )
    .environment(\.ottoPalette, palette)
    .foregroundStyle(palette.paper)
    .background(palette.surface)
    .frame(width: size.width, height: size.height)
    host = BoardTestHost(rootView: view)
    window = BoardTestWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    host.layoutSubtreeIfNeeded()
  }

  func close() {
    window.close()
    try? FileManager.default.removeItem(at: root)
  }

  func settle(_ milliseconds: Int = 200) async throws {
    try await Task.sleep(for: .milliseconds(milliseconds))
    host.layoutSubtreeIfNeeded()
  }

  var board: Whiteboard { get throws { try services.office.loadBoard(path: path) } }

  /// The top bar and its line, above the board.
  private static let barHeight: CGFloat = 43

  /// Where a board point is on the drawing surface, which is what the mouse helpers take.
  func place(_ point: CGPoint) -> CGPoint { model.camera.value.screenPoint(point) }

  private func mouse(
    _ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1,
    _ modifiers: NSEvent.ModifierFlags = []
  ) {
    let event = NSEvent.mouseEvent(
      with: type,
      location: NSPoint(
        x: point.x, y: host.bounds.height - Self.barHeight - point.y),
      modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
      pressure: type == .leftMouseUp ? 0 : 1)!
    window.sendEvent(event)
  }

  func click(_ point: CGPoint) async throws {
    mouse(.leftMouseDown, point)
    mouse(.leftMouseUp, point)
    try await settle(60)
  }

  func drag(_ from: CGPoint, _ to: CGPoint, steps: Int = 8) async throws {
    mouse(.leftMouseDown, from)
    for step in 1...steps {
      let part = Double(step) / Double(steps)
      mouse(
        .leftMouseDragged,
        CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part))
      try await Task.sleep(for: .milliseconds(12))
    }
    mouse(.leftMouseUp, to)
    try await settle(80)
  }

  func key(_ characters: String, code: UInt16 = 0, _ modifiers: NSEvent.ModifierFlags = [])
    async throws
  {
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      window.sendEvent(
        NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: modifiers,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: characters, charactersIgnoringModifiers: characters,
          isARepeat: false, keyCode: code)!)
    }
    try await settle(50)
  }

  /// Types with a fixed gap between keys, as a quick typist does, without letting the board rest.
  func type(_ text: String, gap: Int) async throws {
    let codes: [Character: UInt16] = ["\t": 48, "\r": 36, " ": 49]
    for character in text {
      for type in [NSEvent.EventType.keyDown, .keyUp] {
        window.sendEvent(
          NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: String(character),
            charactersIgnoringModifiers: String(character), isARepeat: false,
            keyCode: codes[character] ?? 0)!)
      }
      if gap > 0 { try await Task.sleep(for: .milliseconds(gap)) }
    }
  }

  func waitForTyping(_ words: String) async throws {
    for _ in 0..<60 where model.draft != words { try await settle(50) }
  }

  /// Sends a wheel, trackpad or pinch event to the board. True when the board took it.
  func scroll(
    _ delta: CGSize = .zero, trackpad: Bool = false, pinch: CGFloat? = nil,
    _ modifiers: NSEvent.ModifierFlags = [], at point: CGPoint
  ) throws -> Bool {
    func find(_ view: NSView) -> BoardScrollCatcher.CatcherView? {
      (view as? BoardScrollCatcher.CatcherView) ?? view.subviews.lazy.compactMap(find).first
    }
    let event = BoardScrollEvent()
    event.kind = pinch == nil ? .scrollWheel : .magnify
    event.target = window
    event.place = NSPoint(x: point.x, y: host.bounds.height - Self.barHeight - point.y)
    event.delta = delta
    event.trackpad = trackpad
    event.pinch = pinch ?? 0
    event.held = modifiers
    return try #require(find(host)).take(event)
  }

  func picture(_ name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["OTTO_BOARD_SNAPSHOT_DIR"] else {
      return
    }
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
  }
}

@MainActor
@Suite("Whiteboard editor", .serialized)
struct BoardEditorTests {
  static var sample: Whiteboard {
    var board = BoardTemplate.kanban.board
    let words = [
      "Film the launch reel", "Write three hooks", "Book the studio", "Edit part one",
      "Thumbnail ideas", "Post the teaser",
    ]
    var index = 0
    for item in board.items.indices where board.items[item].kind == .note {
      board.items[item].text = words[index % words.count]
      index += 1
    }
    let notes = board.items.filter { $0.kind == .note }
    board.items.append(
      BoardItem(id: board.issueID(), kind: .arrow, from: notes[1].id, to: notes[2].id))
    return board
  }

  @Test("Pictures of the board for review")
  func pictures() async throws {
    for theme in ["shorelight", "highfell"] {
      let board = try BoardHarness(Self.sample, theme: theme)
      defer { board.close() }
      try await board.settle(400)
      try board.picture("board-\(theme)")
      let note = Self.sample.items.first { $0.kind == .note }!
      try await board.click(board.place(CGPoint(x: note.rect.midX, y: note.rect.midY)))
      try board.picture("selected-\(theme)")
      board.model.selection = []
      board.model.tool = .note
      try await board.settle(100)
      try board.picture("note-tool-\(theme)")
      let empty = try BoardHarness(Whiteboard(), theme: theme)
      defer { empty.close() }
      try await empty.settle(400)
      try empty.picture("empty-\(theme)")
    }
  }

  private func two(_ x: Double = 420) -> Whiteboard {
    Whiteboard(items: [
      BoardItem(id: "a", kind: .note, text: "First", x: 0, y: 0),
      BoardItem(id: "b", kind: .note, text: "Second", x: x, y: 260),
    ])
  }

  @Test("A board opens fitted, and stays fitted while its pane settles")
  func fitsOnOpen() async throws {
    let far = Whiteboard(items: [
      BoardItem(id: "a", kind: .note, x: -2_000, y: 900),
      BoardItem(id: "b", kind: .note, x: 1_500, y: 3_000),
    ])
    let board = try BoardHarness(far)
    defer { board.close() }
    try await board.settle()
    func allShown() -> Bool {
      let shown = board.model.camera.value.screenRect(far.bounds!)
      return CGRect(origin: .zero, size: board.model.viewSize).contains(shown)
    }
    #expect(board.model.viewSize.width > 1_000)
    #expect(allShown())
    board.model.viewSize = CGSize(width: 620, height: 500)
    #expect(allShown())
    // Once the person has looked around, a resize keeps the middle in the middle instead.
    board.model.zoom(to: 1, around: CGPoint(x: 10, y: 10))
    let middle = board.model.boardPoint(CGPoint(x: 310, y: 250))
    board.model.viewSize = CGSize(width: 900, height: 700)
    let after = board.model.boardPoint(CGPoint(x: 450, y: 350))
    #expect(abs(middle.x - after.x) < 0.01 && abs(middle.y - after.y) < 0.01)
  }

  @Test("Items can be clicked and dragged wherever the board has been moved and zoomed to")
  func draggingAnywhere() async throws {
    for (scale, pan) in [(1.0, 0.0), (0.5, -300), (1.8, -2_000)] {
      var start = two()
      for index in start.items.indices { start.items[index].x += -pan / scale }
      let board = try BoardHarness(start)
      defer { board.close() }
      try await board.settle()
      board.model.zoom(to: scale, around: .zero)
      board.model.centre(on: CGPoint(x: start.items[0].rect.midX, y: start.items[0].rect.midY))
      try await board.settle(250)
      let from = board.place(CGPoint(x: start.items[0].rect.midX, y: start.items[0].rect.midY))
      try await board.drag(from, CGPoint(x: from.x + 90, y: from.y - 60))
      let moved = try #require(try board.board.item("a"))
      #expect(board.model.selection == ["a"], "at \(scale)")
      #expect(abs(moved.x - start.items[0].x - 90 / scale) <= 8 / scale, "at \(scale)")
      #expect(abs(moved.y - start.items[0].y + 60 / scale) <= 8 / scale, "at \(scale)")
    }
  }

  @Test("Dragging near a neighbour lines up exactly with it")
  func dragLinesUp() async throws {
    let board = try BoardHarness(two(300))
    defer { board.close() }
    try await board.settle()
    let from = board.place(CGPoint(x: 390, y: 320))
    let scale = board.model.scale
    // Three points short of the first note's left edge.
    try await board.drag(from, CGPoint(x: from.x - 297 * scale, y: from.y + 37 * scale))
    #expect(try board.board.item("b")?.x == 0)
  }

  @Test("A + on the edge adds a joined note, or joins what it is dropped on")
  func joining() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle()
    try await board.click(board.place(CGPoint(x: 90, y: 60)))
    #expect(board.model.selection == ["a"])
    let edge = board.place(CGPoint(x: 180, y: 60))
    let button = CGPoint(x: edge.x + 24, y: edge.y)
    try await board.drag(button, board.place(CGPoint(x: 510, y: 320)))
    let joined = try board.board
    #expect(joined.items.last?.from == "a" && joined.items.last?.to == "b")

    board.model.selection = ["a"]
    try await board.settle(60)
    try await board.click(button)
    let grown = try board.board
    #expect(grown.items.count == 5)
    #expect(grown.items.last?.from == "a")
    #expect(board.model.editingID == grown.items.last?.to)
  }

  @Test("Any corner resizes")
  func resizing() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle()
    board.model.selection = ["b"]
    try await board.settle(80)
    let corner = board.place(CGPoint(x: 420, y: 260))
    let scale = board.model.scale
    try await board.drag(corner, CGPoint(x: corner.x - 50 * scale, y: corner.y - 40 * scale))
    let item = try #require(try board.board.item("b"))
    #expect(item.w == 230 && item.h == 160 && item.rect.maxX == 600 && item.rect.maxY == 380)
  }

  @Test("Tools place things anywhere, in the chosen colour, and by dragging out of the rail")
  func placing() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle()
    board.model.noteTint = .blue
    board.model.tool = .note
    try await board.settle(80)
    // On top of a note that is already there.
    try await board.click(board.place(CGPoint(x: 90, y: 60)))
    #expect(try board.board.items.count == 3)
    #expect(try board.board.items.last?.tint == .blue)
    #expect(board.model.tool == .select && board.model.editingID != nil)
    board.model.commitEditing()
    try await board.settle(80)

    // The Note button is the third in the rail, which is centred down the left side.
    let rail = CGPoint(x: 14 + 32, y: board.model.viewSize.height / 2 - 70)
    try await board.drag(rail, CGPoint(x: 700, y: 200))
    #expect(try board.board.items.count == 4)
    #expect(try board.board.items.last?.kind == .note)
  }

  @Test("Keys: zoom, fit, move around, pick tools and type notes one after another")
  func keys() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle(300)
    try await board.key("+", code: 24)
    #expect(board.model.scale > 1.2)
    try await board.key("1", code: 18)
    #expect(board.model.scale <= 1)
    let before = board.model.camera.value.offset.width
    try await board.key("\u{F703}", code: 124, [.function, .numericPad])
    #expect(board.model.camera.value.offset.width < before)
    try await board.key("n", code: 45)
    #expect(board.model.tool == .note)
    try await board.key("\u{1B}", code: 53)
    #expect(board.model.tool == .select)

    board.model.beginEditing("a")
    board.model.draft = "Changed"
    try await board.settle(100)
    let next = try #require(board.model.noteAfter("a"))
    #expect(try board.board.item(next)?.kind == .note)
    #expect(try board.board.item(next)?.rect.intersects(board.board.item("a")!.rect) == false)
  }

  @Test("The wheel and a pinch zoom towards the pointer, and two fingers move the board")
  func wheelAndPinch() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle()
    let pointer = CGPoint(x: 700, y: 210)
    let under = board.model.boardPoint(pointer)
    func stillUnder() -> Bool {
      let now = board.model.boardPoint(pointer)
      return abs(now.x - under.x) < 0.01 && abs(now.y - under.y) < 0.01
    }
    let start = board.model.scale
    #expect(try board.scroll(CGSize(width: 0, height: 3), at: pointer))
    #expect(board.model.scale > start && stillUnder())
    let wheeled = board.model.scale
    #expect(try board.scroll(pinch: 0.2, at: pointer))
    #expect(abs(board.model.scale - wheeled * 1.2) < 0.001 && stillUnder())
    let pinched = board.model.scale
    let offset = board.model.camera.value.offset
    #expect(try board.scroll(CGSize(width: -30, height: 12), trackpad: true, at: pointer))
    #expect(board.model.scale == pinched)
    #expect(board.model.camera.value.offset.width == offset.width - 30)
    #expect(board.model.camera.value.offset.height == offset.height + 12)
    // Outside the board, over the top bar, it is left for whatever else is there.
    #expect(try board.scroll(CGSize(width: 0, height: 3), at: CGPoint(x: 300, y: -20)) == false)
  }

  @Test("Undo, typing notes with Tab, and copy and paste answer the usual keys")
  func editingKeys() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle(300)
    try await board.click(board.place(CGPoint(x: 90, y: 60)))
    try await board.key("\u{F703}", code: 124, [.function, .numericPad])
    #expect(try board.board.item("a")?.x == 4)
    try await board.key("z", code: 6, .command)
    #expect(try board.board.item("a")?.x == 0)
    // What the Edit menu's Copy, Cut and Paste look for. Not run: they use the real clipboard.
    let responder = try #require(board.window.firstResponder)
    for action in ["copy:", "cut:", "paste:"] {
      var next: NSResponder? = responder
      while let current = next, !current.responds(to: Selector(action)) {
        next = current.nextResponder
      }
      #expect(next != nil, "\(action)")
    }

    try await board.key("\r", code: 36)
    try await board.settle(150)
    #expect(board.model.editingID == "a")
    try await board.key("\t", code: 48)
    try await board.settle(150)
    #expect(try board.board.items.count == 3)
    #expect(board.model.editingID == (try board.board.items.last?.id))
    // The new note has the keyboard, so typing goes straight into it, and Return keeps it.
    let field = try #require(board.window.firstResponder as? NSTextView)
    field.insertText("Next", replacementRange: field.selectedRange())
    try await board.key("\r", code: 36)
    #expect(try board.board.items.last?.text == "Next")
    #expect(board.model.editingID == nil)
  }

  @Test("Quick typing after Tab all lands in the right note", arguments: [0, 10, 30], [2, 150])
  func quickTyping(gap: Int, notes: Int) async throws {
    var start = two()
    for index in 2..<notes {
      start.items.append(
        BoardItem(
          id: start.issueID(), kind: .note, text: "Idea \(index)",
          x: Double(index % 20) * 200, y: 400 + Double(index / 20) * 140))
    }
    let board = try BoardHarness(start)
    defer { board.close() }
    try await board.settle(300)
    try await board.click(board.place(CGPoint(x: 90, y: 60)))
    try await board.type("\rquick\tbrown fox\tjumps", gap: gap)
    try await board.waitForTyping("jumps")
    #expect(board.model.draft == "jumps")
    try await board.type("\r", gap: 0)
    try await board.settle(50)
    let words = try board.board.items.map(\.text)
    #expect(words.first?.hasSuffix("quick") == true)
    #expect(words.suffix(2) == ["brown fox", "jumps"])
    #expect(words.count == notes + 2)
  }

  @Test("Typing a letter redraws the note, not the whole board")
  func typingIsLight() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle(300)
    board.model.beginEditing("a")
    var redraws = 0
    let watching = board.model.objectWillChange.sink { redraws += 1 }
    defer { watching.cancel() }
    board.model.draft = "Short"
    #expect(redraws == 0)
    board.model.draft = String(repeating: "Plenty of words to fit on here. ", count: 14)
    #expect(redraws == 1)
  }

  @Test("Choosing Edit text on an open note keeps what was typed")
  func editingAgain() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle()
    board.model.beginEditing("a")
    board.model.draft = "New words"
    board.model.beginEditing("a")
    #expect(board.model.draft == "New words")
    board.model.commitEditing()
    #expect(try board.board.item("a")?.text == "New words")
  }

  @Test("A long note grows to hold its words and an untouched one keeps its size")
  func growing() async throws {
    let board = try BoardHarness(two())
    defer { board.close() }
    try await board.settle()
    board.model.beginEditing("a")
    board.model.draft = String(repeating: "Plenty of words to fit on here. ", count: 14)
    board.model.commitEditing()
    let grown = try #require(try board.board.item("a"))
    #expect(grown.h > 200 && grown.w == 180)
    board.model.beginEditing("b")
    board.model.commitEditing()
    #expect(try board.board.item("b")?.h == 120)
  }

  @Test("The selection bar stays on screen and off the tool rail")
  func selectionBarPlace() {
    let view = CGSize(width: 700, height: 500)
    let size = CGSize(width: 380, height: 40)
    for rect in [
      CGRect(x: -400, y: -300, width: 100, height: 100),
      CGRect(x: 650, y: 10, width: 90, height: 60),
      CGRect(x: 300, y: 460, width: 90, height: 60),
      CGRect(x: -50, y: -50, width: 900, height: 900),
    ] {
      let centre = BoardSelectionBar.place(size, beside: rect, in: view)
      let bar = CGRect(
        x: centre.x - 190, y: centre.y - 20, width: size.width, height: size.height)
      #expect(CGRect(x: 90, y: 0, width: 610, height: 500).contains(bar))
    }
  }

  @Test("Zooming a busy board stays quick")
  func zoomTiming() async throws {
    var busy = Whiteboard()
    for index in 0..<300 {
      busy.items.append(
        BoardItem(
          id: busy.issueID(), kind: .note, text: "Idea number \(index) to think about",
          x: Double(index % 20) * 200, y: Double(index / 20) * 140))
    }
    let board = try BoardHarness(busy)
    defer { board.close() }
    try await board.settle(500)
    let clock = ContinuousClock()
    var slowest = Duration.zero
    let start = clock.now
    for step in 0..<40 {
      let tick = clock.now
      board.model.zoom(
        to: board.model.scale * (step < 20 ? 1.05 : 1 / 1.05), around: CGPoint(x: 300, y: 300))
      try await Task.sleep(for: .milliseconds(1))
      board.host.layoutSubtreeIfNeeded()
      board.host.displayIfNeeded()
      slowest = max(slowest, clock.now - tick)
    }
    // Loose on purpose: it catches laying everything out again on every tick, not a busy machine.
    #expect(clock.now - start < .seconds(2))
    print("board zoom: 40 ticks in \(clock.now - start), slowest \(slowest)")
  }
}
