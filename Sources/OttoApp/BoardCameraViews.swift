import AppKit
import OttoModels
import SwiftUI

// Everything on the whiteboard that depends on where the person is looking. The camera is its
// own object, so moving or zooming redraws only these small views and never the items.

@MainActor
final class BoardCameraStore: ObservableObject {
  @Published var value = BoardCamera.start
  /// Where the pointer is while a new item is about to be placed, for the preview under it.
  @Published var pointer: CGPoint?
}

/// Rebuilds its content when the camera moves, without its parent rebuilding.
struct BoardCameraReader<Content: View>: View {
  @ObservedObject var store: BoardCameraStore
  @ViewBuilder let content: (BoardCamera) -> Content

  var body: some View { content(store.value) }
}

/// The words being typed. Its own object for the same reason: a letter redraws only its field.
@MainActor
final class BoardDraftStore: ObservableObject {
  @Published var text = ""
}

/// Rebuilds its field when the words change, without the board rebuilding.
struct BoardDraftReader<Content: View>: View {
  @ObservedObject var store: BoardDraftStore
  @ViewBuilder let content: () -> Content

  var body: some View { content() }
}

/// Moves the drawn items as one picture. They are laid out at `renderScale`; between that and
/// the live zoom the picture is stretched, which is what keeps a pinch smooth.
struct BoardWorld<Content: View>: View {
  @ObservedObject var store: BoardCameraStore
  let renderScale: CGFloat
  let content: Content

  var body: some View {
    content
      .scaleEffect(store.value.scale / renderScale, anchor: .topLeading)
      .offset(store.value.offset)
  }
}

/// The dot grid behind the board. It thins out when zoomed far away so it never turns to noise.
struct BoardDots: View, Animatable {
  var scale: CGFloat
  var offset: CGSize
  let colour: Color

  nonisolated var animatableData: AnimatablePair<CGFloat, CGSize.AnimatableData> {
    get { AnimatablePair(scale, offset.animatableData) }
    set {
      scale = newValue.first
      offset.animatableData = newValue.second
    }
  }

  var body: some View {
    Canvas { context, size in
      var step = 24 * max(scale, 0.01)
      while step < 14 { step *= 2 }
      while step > 56 { step /= 2 }
      let startX = offset.width.truncatingRemainder(dividingBy: step)
      let startY = offset.height.truncatingRemainder(dividingBy: step)
      var path = Path()
      var y = startY - step
      while y < size.height + step {
        var x = startX - step
        while x < size.width + step {
          path.addEllipse(in: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8))
          x += step
        }
        y += step
      }
      context.fill(path, with: .color(colour))
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// A faint copy of the item about to be placed, under the pointer.
struct BoardPlacementPreview: View {
  @ObservedObject var store: BoardCameraStore
  let item: BoardItem
  let palette: OttoPalette

  var body: some View {
    if let pointer = store.pointer {
      let scale = store.value.scale
      BoardItemBody(item: item, scale: scale, palette: palette)
        .frame(width: item.w * scale, height: item.h * scale)
        .opacity(0.55)
        .position(pointer)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }
}

/// The whole board in miniature, with a box for what is on screen. Drag it to move around.
struct BoardMinimap: View {
  @ObservedObject var store: BoardCameraStore
  let board: Whiteboard
  let viewSize: CGSize
  let palette: OttoPalette
  let move: (CGPoint) -> Void

  static let size = CGSize(width: 184, height: 120)

  /// Board points to map points: everything there is, plus where the person is looking.
  static func camera(board: Whiteboard, visible: CGRect) -> BoardCamera {
    let area = (board.bounds ?? visible).union(visible)
    return .fitting(
      area, in: size, insets: BoardInsets(top: 8, left: 8, bottom: 8, right: 8), upTo: 1,
      downTo: 0.0001)
  }

  var body: some View {
    let visible = store.value.boardRect(CGRect(origin: .zero, size: viewSize))
    let map = Self.camera(board: board, visible: visible)
    Canvas { context, _ in
      for item in board.items where item.kind == .frame {
        context.fill(
          Path(roundedRect: map.screenRect(item.rect), cornerRadius: 2),
          with: .color(palette.paper.opacity(0.10)))
      }
      for item in board.items where item.kind != .frame && item.kind != .arrow {
        context.fill(
          Path(roundedRect: map.screenRect(item.rect), cornerRadius: 1),
          with: .color(item.tint?.paper ?? palette.paper.opacity(0.45)))
      }
      context.stroke(
        Path(roundedRect: map.screenRect(visible), cornerRadius: 3), with: .color(palette.signal),
        lineWidth: 1.5)
    }
    .frame(width: Self.size.width, height: Self.size.height)
    .contentShape(Rectangle())
    .gesture(
      DragGesture(minimumDistance: 0)
        .onChanged { value in move(map.boardPoint(value.location)) }
    )
    .background(palette.raised.opacity(0.94), in: RoundedRectangle(cornerRadius: 10))
    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.paper.opacity(0.1)))
    .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
    .help("Drag to move around the board")
    .accessibilityLabel("Map of the board")
    .accessibilityIdentifier("board.minimap")
  }
}

/// Lets the board keep what is typed in the moment before a note it opened has the keyboard.
@MainActor
final class BoardKeyHold {
  fileprivate(set) weak var view: BoardScrollCatcher.CatcherView?

  func start() { view?.holdKeys() }
}

/// Watches the wheel, trackpad and middle button over the board. SwiftUI has no handler for
/// them, so a quiet AppKit view listens to the events that land on it.
struct BoardScrollCatcher: NSViewRepresentable {
  let keys: BoardKeyHold
  let onScroll: (BoardScroll, CGPoint) -> Void
  /// A two-finger double tap.
  let onSmartZoom: (CGPoint) -> Void

  func makeNSView(context: Context) -> CatcherView {
    let view = CatcherView()
    keys.view = view
    updateNSView(view, context: context)
    return view
  }

  func updateNSView(_ view: CatcherView, context: Context) {
    view.onScroll = onScroll
    view.onSmartZoom = onSmartZoom
  }

  static func dismantleNSView(_ view: CatcherView, coordinator: ()) { view.stop() }

  final class CatcherView: NSView {
    var onScroll: ((BoardScroll, CGPoint) -> Void)?
    var onSmartZoom: ((CGPoint) -> Void)?
    private var monitor: Any?
    private var middleDragging = false

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      stop()
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: [
        .scrollWheel, .magnify, .smartMagnify, .otherMouseDown, .otherMouseDragged, .otherMouseUp,
      ]) { [weak self] event in
        guard let self else { return event }
        return self.take(event) ? nil : event
      }
    }

    /// Acts on an event over the board. False leaves it to whatever else is there.
    func take(_ event: NSEvent) -> Bool {
      if event.type == .otherMouseUp, middleDragging {
        middleDragging = false
        NSCursor.pop()
        return true
      }
      if event.type == .otherMouseDragged, middleDragging {
        onScroll?(.pan(CGSize(width: event.deltaX, height: event.deltaY)), .zero)
        return true
      }
      guard let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
      let point = convert(event.locationInWindow, from: nil)
      guard bounds.contains(point) else { return false }
      switch event.type {
      case .magnify: onScroll?(.zoom(1 + event.magnification), point)
      case .smartMagnify: onSmartZoom?(point)
      case .otherMouseDown:
        guard event.buttonNumber == 2 else { return false }
        middleDragging = true
        NSCursor.closedHand.push()
      case .scrollWheel:
        onScroll?(
          .reading(
            dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas,
            command: event.modifierFlags.contains(.command),
            shift: event.modifierFlags.contains(.shift),
            wheelZooms: UserDefaults.standard.object(forKey: Self.wheelZoomsKey) as? Bool ?? true),
          point)
      default: return false
      }
      return true
    }

    static let wheelZoomsKey = "board.wheelZooms"

    // MARK: Keys typed while a note opens

    private var held: [NSEvent]?
    private var givingUp: Task<Void, Never>?

    override var acceptsFirstResponder: Bool { held != nil }

    /// Takes the keyboard until the note being opened asks for it, then types what came meanwhile.
    func holdKeys() {
      guard let window, held == nil else { return }
      held = []
      guard window.makeFirstResponder(self) else {
        held = nil
        return
      }
      // Never keep the keyboard if the note went away before it could take it.
      givingUp = Task { [weak self] in
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, let self, self.window?.firstResponder === self else { return }
        self.window?.makeFirstResponder(nil)
      }
    }

    override func keyDown(with event: NSEvent) {
      if held != nil { held?.append(event) } else { super.keyDown(with: event) }
    }

    override func resignFirstResponder() -> Bool {
      givingUp?.cancel()
      let typed = held ?? []
      held = nil
      if !typed.isEmpty {
        DispatchQueue.main.async { [weak self] in
          guard let self, let window = self.window else { return }
          for event in typed {
            // Words only: never let them reach the board, where letters and Delete do things.
            // A Tab among them opens another note, and the rest wait for that one.
            guard window.firstResponder is NSTextView || window.firstResponder === self else {
              return
            }
            window.sendEvent(event)
          }
        }
      }
      return super.resignFirstResponder()
    }

    func stop() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      if middleDragging { NSCursor.pop() }
      middleDragging = false
    }
  }
}
