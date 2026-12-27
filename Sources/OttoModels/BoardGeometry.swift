import Foundation

// The sums behind the whiteboard: where the camera looks, how things line up and where new
// things go. Kept apart from the view so each rule can be tested on its own.

/// Where the person is looking. Screen point = board point × scale + offset.
public struct BoardCamera: Equatable, Sendable {
  public var scale: Double
  public var offset: CGSize

  public static let scaleRange: ClosedRange<Double> = 0.1...4

  /// Where an empty board starts.
  public static let start = BoardCamera(scale: 1, offset: CGSize(width: 120, height: 90))

  public init(scale: Double, offset: CGSize) {
    self.scale = scale
    self.offset = offset
  }

  public func boardPoint(_ screen: CGPoint) -> CGPoint {
    CGPoint(x: (screen.x - offset.width) / scale, y: (screen.y - offset.height) / scale)
  }

  public func screenPoint(_ point: CGPoint) -> CGPoint {
    CGPoint(x: point.x * scale + offset.width, y: point.y * scale + offset.height)
  }

  public func boardRect(_ screen: CGRect) -> CGRect {
    let origin = boardPoint(screen.origin)
    return CGRect(
      x: origin.x, y: origin.y, width: screen.width / scale, height: screen.height / scale)
  }

  public func screenRect(_ rect: CGRect) -> CGRect {
    let origin = screenPoint(rect.origin)
    return CGRect(
      x: origin.x, y: origin.y, width: rect.width * scale, height: rect.height * scale)
  }

  public func panned(by delta: CGSize) -> BoardCamera {
    BoardCamera(
      scale: scale,
      offset: CGSize(width: offset.width + delta.width, height: offset.height + delta.height))
  }

  /// Zooms so that whatever is under `anchor` (a screen point) stays under it.
  public func zoomed(to target: Double, around anchor: CGPoint) -> BoardCamera {
    let next = min(max(target, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
    let fixed = boardPoint(anchor)
    return BoardCamera(
      scale: next,
      offset: CGSize(width: anchor.x - fixed.x * next, height: anchor.y - fixed.y * next))
  }

  /// Puts a board point in the middle of the view.
  public func centred(on point: CGPoint, in view: CGSize) -> BoardCamera {
    BoardCamera(
      scale: scale,
      offset: CGSize(
        width: view.width / 2 - point.x * scale, height: view.height / 2 - point.y * scale))
  }

  /// The camera that shows all of `bounds` in the part of the view the controls leave free.
  public static func fitting(
    _ bounds: CGRect, in view: CGSize, insets: BoardInsets = .controls, upTo limit: Double = 1,
    downTo floor: Double = scaleRange.lowerBound
  ) -> BoardCamera {
    let free = CGRect(
      x: insets.left, y: insets.top, width: max(view.width - insets.left - insets.right, 40),
      height: max(view.height - insets.top - insets.bottom, 40))
    let fitted = min(free.width / max(bounds.width, 1), free.height / max(bounds.height, 1))
    let scale = min(max(fitted, floor), limit)
    return BoardCamera(
      scale: scale,
      offset: CGSize(
        width: free.midX - bounds.midX * scale, height: free.midY - bounds.midY * scale))
  }
}

/// Room kept clear around a fitted board so nothing hides behind the floating controls.
public struct BoardInsets: Equatable, Sendable {
  public var top, left, bottom, right: Double

  public init(top: Double, left: Double, bottom: Double, right: Double) {
    self.top = top
    self.left = left
    self.bottom = bottom
    self.right = right
  }

  /// The tool rail on the left and the zoom bar at the bottom.
  public static let controls = BoardInsets(top: 36, left: 104, bottom: 72, right: 36)
}

/// What a turn of the wheel or a two-finger swipe does.
public enum BoardScroll: Equatable, Sendable {
  case pan(CGSize)
  case zoom(Double)

  /// A trackpad moves the board and a mouse wheel zooms it, as people expect from maps and
  /// other canvases. ⌘ always zooms; Shift turns a wheel sideways.
  public static func reading(
    dx: Double, dy: Double, precise: Bool, command: Bool, shift: Bool, wheelZooms: Bool = true
  ) -> BoardScroll {
    if command || (!precise && wheelZooms && !shift) {
      // A fast spin arrives as one large step, so each step is capped to stay followable.
      let amount = precise ? dy * 0.01 : min(max(dy, -4), 4) * 0.09
      return .zoom(exp(amount))
    }
    let factor = precise ? 1.0 : 10.0
    if shift, !precise, dx == 0 { return .pan(CGSize(width: dy * factor, height: 0)) }
    return .pan(CGSize(width: dx * factor, height: dy * factor))
  }
}

/// A line shown while dragging, where edges or middles line up. In board points.
public struct BoardGuide: Equatable, Sendable {
  public enum Axis: Sendable { case vertical, horizontal }
  public var axis: Axis
  /// The x of a vertical guide or the y of a horizontal one.
  public var position: Double
  public var start: Double
  public var end: Double
}

public enum BoardSnap {
  /// Nudges a dragged rectangle onto the edges and middles of its neighbours when it is within
  /// `tolerance`, and says which lines to draw.
  public static func settle(_ rect: CGRect, among others: [CGRect], tolerance: Double) -> (
    nudge: CGSize, guides: [BoardGuide]
  ) {
    let x = closest(
      [rect.minX, rect.midX, rect.maxX], others.map { [$0.minX, $0.midX, $0.maxX] }, tolerance)
    let y = closest(
      [rect.minY, rect.midY, rect.maxY], others.map { [$0.minY, $0.midY, $0.maxY] }, tolerance)
    let nudge = CGSize(width: x?.nudge ?? 0, height: y?.nudge ?? 0)
    let settled = rect.offsetBy(dx: nudge.width, dy: nudge.height)
    var guides: [BoardGuide] = []
    if let x {
      let lined = others.filter { (other: CGRect) -> Bool in
        let edges: [Double] = [other.minX, other.midX, other.maxX]
        return edges.contains { abs($0 - x.line) < 0.01 }
      }
      guides.append(
        BoardGuide(
          axis: .vertical, position: x.line,
          start: lined.reduce(settled.minY) { min($0, $1.minY) },
          end: lined.reduce(settled.maxY) { max($0, $1.maxY) }))
    }
    if let y {
      let lined = others.filter { (other: CGRect) -> Bool in
        let edges: [Double] = [other.minY, other.midY, other.maxY]
        return edges.contains { abs($0 - y.line) < 0.01 }
      }
      guides.append(
        BoardGuide(
          axis: .horizontal, position: y.line,
          start: lined.reduce(settled.minX) { min($0, $1.minX) },
          end: lined.reduce(settled.maxX) { max($0, $1.maxX) }))
    }
    return (nudge, guides)
  }

  private static func closest(
    _ mine: [Double], _ theirs: [[Double]], _ tolerance: Double
  ) -> (nudge: Double, line: Double)? {
    var best: (nudge: Double, line: Double)?
    for line in theirs.joined() {
      for edge in mine where abs(line - edge) <= tolerance {
        if best == nil || abs(line - edge) < abs(best!.nudge) { best = (line - edge, line) }
      }
    }
    return best
  }
}

/// The four sides something can grow or join from.
public enum BoardSide: String, CaseIterable, Sendable {
  case top, right, bottom, left

  public func middle(of rect: CGRect) -> CGPoint {
    switch self {
    case .top: CGPoint(x: rect.midX, y: rect.minY)
    case .right: CGPoint(x: rect.maxX, y: rect.midY)
    case .bottom: CGPoint(x: rect.midX, y: rect.maxY)
    case .left: CGPoint(x: rect.minX, y: rect.midY)
    }
  }

  /// One step outwards.
  public var direction: CGSize {
    switch self {
    case .top: CGSize(width: 0, height: -1)
    case .right: CGSize(width: 1, height: 0)
    case .bottom: CGSize(width: 0, height: 1)
    case .left: CGSize(width: -1, height: 0)
    }
  }
}

public enum BoardCorner: String, CaseIterable, Sendable {
  case topLeft, topRight, bottomLeft, bottomRight

  public func point(of rect: CGRect) -> CGPoint {
    CGPoint(
      x: self == .topLeft || self == .bottomLeft ? rect.minX : rect.maxX,
      y: self == .topLeft || self == .topRight ? rect.minY : rect.maxY)
  }

  /// The rectangle after this corner moves by `delta`, with the opposite corner held still.
  public func resizing(_ rect: CGRect, by delta: CGSize, minimum: CGSize) -> CGRect {
    let fromLeft = self == .topLeft || self == .bottomLeft
    let fromTop = self == .topLeft || self == .topRight
    let width = max(minimum.width, rect.width + (fromLeft ? -delta.width : delta.width))
    let height = max(minimum.height, rect.height + (fromTop ? -delta.height : delta.height))
    return CGRect(
      x: fromLeft ? rect.maxX - width : rect.minX, y: fromTop ? rect.maxY - height : rect.minY,
      width: width, height: height)
  }
}

public enum BoardAlignment: String, CaseIterable, Sendable {
  case left, centre, right, top, middle, bottom, spreadAcross, spreadDown

  public var label: String {
    switch self {
    case .left: "Line up left edges"
    case .centre: "Line up centres"
    case .right: "Line up right edges"
    case .top: "Line up top edges"
    case .middle: "Line up middles"
    case .bottom: "Line up bottom edges"
    case .spreadAcross: "Space out evenly across"
    case .spreadDown: "Space out evenly down"
    }
  }

  public var symbol: String {
    switch self {
    case .left: "align.horizontal.left"
    case .centre: "align.horizontal.center"
    case .right: "align.horizontal.right"
    case .top: "align.vertical.top"
    case .middle: "align.vertical.center"
    case .bottom: "align.vertical.bottom"
    case .spreadAcross: "distribute.horizontal.center"
    case .spreadDown: "distribute.vertical.center"
    }
  }
}

extension Whiteboard {
  /// What moves when these are dragged: themselves, plus whatever sits in a chosen frame.
  public func carried(by ids: Set<String>) -> Set<String> {
    let frames = Set(ids.filter { item($0)?.kind == .frame })
    guard !frames.isEmpty else { return ids }
    return items.reduce(into: ids) { all, item in
      if let frame = frame(containing: item), frames.contains(frame.id) { all.insert(item.id) }
    }
  }

  /// The smallest rectangle around some items.
  public func bounds(of ids: Set<String>) -> CGRect? {
    items.filter { ids.contains($0.id) }.map(rect(of:))
      .reduce(nil as CGRect?) { $0?.union($1) ?? $1 }
  }

  /// Lines items up or spaces them evenly. A frame takes its contents with it.
  public mutating func align(_ ids: Set<String>, _ alignment: BoardAlignment) {
    let chosen = items.filter { ids.contains($0.id) && $0.kind != .arrow }
    // Something inside a chosen frame moves with the frame, not on its own.
    let inside = carried(by: Set(chosen.filter { $0.kind == .frame }.map(\.id)))
    let movers = chosen.filter { $0.kind == .frame || !inside.contains($0.id) }
    guard movers.count > 1, let box = bounds(of: Set(movers.map(\.id))) else { return }
    var shifts: [String: CGSize] = [:]
    switch alignment {
    case .left: for item in movers { shifts[item.id] = CGSize(width: box.minX - item.x, height: 0) }
    case .centre:
      for item in movers { shifts[item.id] = CGSize(width: box.midX - item.rect.midX, height: 0) }
    case .right:
      for item in movers { shifts[item.id] = CGSize(width: box.maxX - item.rect.maxX, height: 0) }
    case .top: for item in movers { shifts[item.id] = CGSize(width: 0, height: box.minY - item.y) }
    case .middle:
      for item in movers { shifts[item.id] = CGSize(width: 0, height: box.midY - item.rect.midY) }
    case .bottom:
      for item in movers { shifts[item.id] = CGSize(width: 0, height: box.maxY - item.rect.maxY) }
    case .spreadAcross:
      let row = movers.sorted { $0.rect.midX < $1.rect.midX }
      let gap = (box.width - row.reduce(0) { $0 + $1.w }) / Double(row.count - 1)
      var x = box.minX
      for item in row {
        shifts[item.id] = CGSize(width: x - item.x, height: 0)
        x += item.w + gap
      }
    case .spreadDown:
      let column = movers.sorted { $0.rect.midY < $1.rect.midY }
      let gap = (box.height - column.reduce(0) { $0 + $1.h }) / Double(column.count - 1)
      var y = box.minY
      for item in column {
        shifts[item.id] = CGSize(width: 0, height: y - item.y)
        y += item.h + gap
      }
    }
    let before = self
    for (id, shift) in shifts {
      let group = before.item(id)?.kind == .frame ? before.carried(by: [id]) : [id]
      for index in items.indices where group.contains(items[index].id) {
        items[index].x = (items[index].x + shift.width).rounded()
        items[index].y = (items[index].y + shift.height).rounded()
      }
    }
  }

  /// A clear place for a copy-sized neighbour on one side of an item, stepping along that side
  /// until nothing is in the way.
  public func freeSpot(beside item: BoardItem, side: BoardSide, gap: Double = 60) -> CGRect {
    let step = side.direction
    var spot = item.rect.offsetBy(
      dx: step.width * (item.w + gap), dy: step.height * (item.h + gap))
    let taken = items.filter { $0.kind != .arrow && $0.kind != .frame }.map(\.rect)
    // Go sideways along the edge, so a second branch lands beside the first one.
    let slide =
      side == .left || side == .right
      ? CGSize(width: 0, height: item.h + 20) : CGSize(width: item.w + 20, height: 0)
    for _ in 0..<200 {
      guard taken.contains(where: { $0.insetBy(dx: 1, dy: 1).intersects(spot) }) else { break }
      spot = spot.offsetBy(dx: slide.width, dy: slide.height)
    }
    return spot
  }

  /// Adds copies of some items, with fresh ids, moved by `shift`. An arrow comes along only when
  /// everything it joins came too. Returns the new ids.
  @discardableResult
  public mutating func paste(_ copied: [BoardItem], shift: CGSize) -> Set<String> {
    var renamed: [String: String] = [:]
    var fresh: Set<String> = []
    for item in copied.filter({ $0.kind != .arrow }) + copied.filter({ $0.kind == .arrow }) {
      guard items.count < Self.itemLimit else { break }
      var copy = item
      if let from = item.from {
        guard let mapped = renamed[from] else { continue }
        copy.from = mapped
      }
      if let to = item.to {
        guard let mapped = renamed[to] else { continue }
        copy.to = mapped
      }
      copy.id = issueID()
      copy.x += shift.width
      copy.y += shift.height
      // Work handed to an agent stays with the original; a copy is just a note.
      copy.task = nil
      renamed[item.id] = copy.id
      items.append(copy)
      fresh.insert(copy.id)
    }
    return fresh
  }
}
