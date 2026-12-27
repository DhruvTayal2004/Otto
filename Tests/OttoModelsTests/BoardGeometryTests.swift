import Foundation
import OttoModels
import Testing

@Suite("Whiteboard geometry")
struct BoardGeometryTests {
  private func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
    abs(a.x - b.x) < 0.001 && abs(a.y - b.y) < 0.001
  }

  @Test("Zooming keeps what is under the pointer still, even at the limits")
  func zoomAnchor() {
    let camera = BoardCamera(scale: 0.8, offset: CGSize(width: 37, height: -210))
    let anchor = CGPoint(x: 412, y: 96)
    let under = camera.boardPoint(anchor)
    for target in [0.0001, 0.1, 0.5, 1, 2.7, 4, 900] {
      let zoomed = camera.zoomed(to: target, around: anchor)
      #expect(BoardCamera.scaleRange.contains(zoomed.scale))
      #expect(near(zoomed.boardPoint(anchor), under))
    }
  }

  @Test("Screen and board points convert both ways")
  func conversions() {
    let camera = BoardCamera(scale: 1.7, offset: CGSize(width: -40, height: 12))
    let point = CGPoint(x: 55, y: -310)
    #expect(near(camera.boardPoint(camera.screenPoint(point)), point))
    let rect = CGRect(x: 10, y: 20, width: 180, height: 120)
    let back = camera.boardRect(camera.screenRect(rect))
    #expect(near(back.origin, rect.origin) && abs(back.width - rect.width) < 0.001)
  }

  @Test("Fitting shows everything clear of the controls and never enlarges past actual size")
  func fitting() {
    let view = CGSize(width: 1000, height: 700)
    let insets = BoardInsets.controls
    for bounds in [
      CGRect(x: -900, y: 400, width: 5000, height: 900),
      CGRect(x: 0, y: 0, width: 300, height: 3000), CGRect(x: 40, y: 40, width: 50, height: 50),
    ] {
      let camera = BoardCamera.fitting(bounds, in: view)
      let shown = camera.screenRect(bounds)
      #expect(shown.minX >= insets.left - 0.01 && shown.maxX <= view.width - insets.right + 0.01)
      #expect(shown.minY >= insets.top - 0.01 && shown.maxY <= view.height - insets.bottom + 0.01)
      #expect(camera.scale <= 1)
    }
  }

  @Test("A mouse wheel zooms, a trackpad moves, and ⌘ always zooms")
  func scrolling() {
    func read(
      _ dx: Double, _ dy: Double, precise: Bool, command: Bool = false, shift: Bool = false,
      wheelZooms: Bool = true
    ) -> BoardScroll {
      .reading(
        dx: dx, dy: dy, precise: precise, command: command, shift: shift, wheelZooms: wheelZooms)
    }
    guard case .zoom(let closer) = read(0, 1, precise: false) else {
      Issue.record("A wheel should zoom")
      return
    }
    #expect(closer > 1)
    // One violent spin cannot throw the person across the board.
    if case .zoom(let spin) = read(0, 90, precise: false) { #expect(spin < 1.5) }
    #expect(read(3, -8, precise: true) == .pan(CGSize(width: 3, height: -8)))
    if case .pan = read(0, 5, precise: true, command: true) { Issue.record("⌘ should zoom") }
    #expect(read(0, 2, precise: false, shift: true) == .pan(CGSize(width: 20, height: 0)))
    #expect(read(0, 2, precise: false, wheelZooms: false) == .pan(CGSize(width: 0, height: 20)))
  }

  @Test("Dragging near a neighbour's edge lines up with it and draws the line")
  func snapping() {
    let other = CGRect(x: 100, y: 100, width: 180, height: 120)
    let near = CGRect(x: 104, y: 300, width: 180, height: 120)
    let result = BoardSnap.settle(near, among: [other], tolerance: 6)
    #expect(result.nudge == CGSize(width: -4, height: 0))
    #expect(result.guides.count == 1)
    #expect(result.guides.first?.axis == .vertical)
    #expect(result.guides.first?.start == 100 && result.guides.first?.end == 420)
    let far = BoardSnap.settle(near.offsetBy(dx: 30, dy: 0), among: [other], tolerance: 6)
    #expect(far.nudge == .zero && far.guides.isEmpty)
  }

  @Test("Any corner resizes while the opposite corner stays put")
  func corners() {
    let rect = CGRect(x: 100, y: 100, width: 200, height: 100)
    let minimum = CGSize(width: 90, height: 60)
    for corner in BoardCorner.allCases {
      let opposite: BoardCorner =
        switch corner {
        case .topLeft: .bottomRight
        case .topRight: .bottomLeft
        case .bottomLeft: .topRight
        case .bottomRight: .topLeft
        }
      for delta in [CGSize(width: 30, height: -20), CGSize(width: -900, height: 900)] {
        let after = corner.resizing(rect, by: delta, minimum: minimum)
        #expect(near(opposite.point(of: after), opposite.point(of: rect)))
        #expect(after.width >= 90 && after.height >= 60)
      }
    }
  }

  @Test("Lining up and spacing out, with frames keeping their contents")
  func aligning() {
    var board = Whiteboard(items: [
      BoardItem(id: "a", kind: .note, x: 0, y: 0, w: 100, h: 100),
      BoardItem(id: "b", kind: .note, x: 130, y: 40, w: 100, h: 100),
      BoardItem(id: "c", kind: .note, x: 500, y: 90, w: 100, h: 100),
    ])
    board.align(["a", "b", "c"], .top)
    #expect(board.items.map(\.y) == [0, 0, 0])
    board.align(["a", "b", "c"], .spreadAcross)
    #expect(board.items.map(\.x) == [0, 250, 500])

    var framed = Whiteboard(items: [
      BoardItem(id: "f", kind: .frame, x: 0, y: 200, w: 400, h: 300),
      BoardItem(id: "in", kind: .note, x: 20, y: 260),
      BoardItem(id: "out", kind: .note, x: 600, y: 0),
    ])
    framed.align(["f", "in", "out"], .top)
    #expect(framed.item("f")?.y == 0)
    #expect(framed.item("in")?.y == 60)
    #expect(framed.item("out")?.y == 0)
  }

  @Test("New neighbours never land on something")
  func freeSpots() {
    var board = Whiteboard(items: [BoardItem(id: "a", kind: .note, x: 0, y: 0)])
    for index in 0..<4 {
      let spot = board.freeSpot(beside: board.item("a")!, side: .right)
      #expect(!board.items.contains { $0.rect.intersects(spot) })
      board.items.append(
        BoardItem(
          id: "n\(index)", kind: .note, x: spot.minX, y: spot.minY, w: spot.width, h: spot.height))
    }
  }

  @Test("Copies get fresh ids and keep only arrows whose ends came along")
  func pasting() {
    var board = Whiteboard(items: [
      BoardItem(id: "a", kind: .note, text: "A"),
      BoardItem(id: "b", kind: .note, text: "B", x: 300),
      BoardItem(id: "ab", kind: .arrow, from: "a", to: "b"),
      BoardItem(id: "c", kind: .note, x: 600),
      BoardItem(id: "bc", kind: .arrow, from: "b", to: "c"),
    ])
    let copied = board.items.filter { ["a", "b", "ab", "bc"].contains($0.id) }
    let fresh = board.paste(copied, shift: CGSize(width: 24, height: 24))
    #expect(fresh.count == 3)
    #expect(board.items.count == 8)
    #expect(Set(board.items.map(\.id)).count == 8)
    let arrow = board.items.first { fresh.contains($0.id) && $0.kind == .arrow }
    #expect(arrow?.from.map(fresh.contains) == true && arrow?.to.map(fresh.contains) == true)
  }

  @Test("Boards saved by earlier versions open unchanged and still save what those versions read")
  func fileFormat() throws {
    let saved = """
      {"schemaVersion":1,"counter":4,"items":[
      {"id":"i1","kind":"frame","text":"Now","x":0,"y":0,"w":420,"h":480},
      {"id":"i2","kind":"note","text":"Ship","x":20,"y":50,"w":180,"h":120,"tint":"green","status":"doing"},
      {"id":"i3","kind":"shape","shape":"diamond","text":"?","x":500,"y":50,"w":180,"h":96},
      {"id":"i4","kind":"arrow","text":"","x":0,"y":0,"w":160,"h":0,"from":"i2","to":"i3"}]}
      """
    let board = try JSONDecoder().decode(Whiteboard.self, from: Data(saved.utf8))
    #expect(board.items.map(\.kind) == [.frame, .note, .shape, .arrow])
    #expect(board.item("i2")?.status == .doing && board.item("i2")?.tint == .green)
    let written = try JSONEncoder().encode(board)
    #expect(try JSONDecoder().decode(Whiteboard.self, from: written) == board)
    // Earlier versions refuse a whole board over one unknown word, so nothing new may appear.
    let object = try #require(JSONSerialization.jsonObject(with: written) as? [String: Any])
    let items = try #require(object["items"] as? [[String: Any]])
    let known: Set<String> = [
      "id", "kind", "text", "x", "y", "w", "h", "tint", "shape", "from", "to", "status", "task",
    ]
    #expect(items.allSatisfy { Set($0.keys).isSubset(of: known) })
  }
}
