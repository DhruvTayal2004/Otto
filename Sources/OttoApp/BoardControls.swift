import AppKit
import OttoModels
import SwiftUI

// The whiteboard's floating controls: the tool rail on the left, the zoom bar in the corner and
// the bar that follows a selection.

extension View {
  /// The one surface every floating board control sits on.
  fileprivate func boardPanel(_ palette: OttoPalette, radius: CGFloat = 12) -> some View {
    background(palette.raised.opacity(0.94), in: RoundedRectangle(cornerRadius: radius))
      .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(palette.paper.opacity(0.1)))
      .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
  }
}

// MARK: - Tool rail

/// What can be put on the board, always in sight. Click a tool and then the board, or drag the
/// tool straight onto the board.
struct BoardToolRail: View {
  @ObservedObject var model: BoardModel
  let palette: OttoPalette
  let place: (BoardTool, CGPoint) -> Void
  let focus: () -> Void
  @State private var showsTemplates = false
  /// A tool being dragged out onto the board, and where it is.
  @State private var carrying: (tool: BoardTool, at: CGPoint)?

  /// Anything let go further right than this has left the rail.
  private static let edge: CGFloat = 92

  var body: some View {
    ViewThatFits(in: .vertical) {
      rail(labelled: true)
      rail(labelled: false)
    }
    .overlay(alignment: .topLeading) { carried }
  }

  private func rail(labelled: Bool) -> some View {
    HStack(alignment: .center, spacing: 8) {
      VStack(spacing: 2) {
        button(.select, labelled)
        button(.hand, labelled)
        line
        button(.note, labelled)
        button(.text, labelled)
        button(model.lastShape, labelled, title: "Shape", id: "shape")
        button(.arrow, labelled)
        button(.frame, labelled)
        line
        templates(labelled)
      }
      .padding(5)
      .boardPanel(palette)
      if model.tool == .note { colours } else if model.tool.isShape { shapes }
    }
  }

  private var line: some View {
    Rectangle().fill(palette.paper.opacity(0.1)).frame(width: 30, height: 1).padding(.vertical, 3)
  }

  private func face(_ symbol: String, _ title: String, active: Bool, labelled: Bool) -> some View {
    VStack(spacing: 3) {
      Image(systemName: symbol).font(.system(size: 16, weight: .medium)).frame(height: 18)
      if labelled { Text(title).font(.ottoDisplay(9.5).weight(.medium)) }
    }
    .foregroundStyle(active ? palette.onSignal : palette.paper.opacity(0.85))
    .frame(width: labelled ? 54 : 40, height: labelled ? 44 : 34)
    .background(active ? palette.signal : .clear, in: RoundedRectangle(cornerRadius: 8))
    .contentShape(Rectangle())
  }

  private func button(
    _ tool: BoardTool, _ labelled: Bool, title: String? = nil, id: String? = nil
  ) -> some View {
    Button {
      model.commitEditing()
      model.tool = tool
      focus()
    } label: {
      face(tool.symbol, title ?? tool.label, active: model.tool == tool, labelled: labelled)
    }
    .buttonStyle(.plain)
    .simultaneousGesture(
      DragGesture(minimumDistance: 6, coordinateSpace: .named("board"))
        .onChanged { value in
          if tool.makes != nil { carrying = (tool, value.location) }
        }
        .onEnded { value in
          carrying = nil
          if tool.makes != nil, value.location.x > Self.edge { place(tool, value.location) }
        }
    )
    .help(tool.help + (tool.makes == nil ? "" : ". Click, or drag onto the board."))
    .accessibilityLabel(tool.help)
    .accessibilityIdentifier("board.tool.\(id ?? tool.rawValue)")
  }

  /// The item under the pointer while a tool is dragged out of the rail.
  @ViewBuilder private var carried: some View {
    if let carrying, let makes = carrying.tool.makes {
      let item = BoardItem(
        id: "carried", kind: makes.kind, tint: makes.kind == .note ? model.noteTint : nil,
        shape: makes.shape)
      GeometryReader { geometry in
        let origin = geometry.frame(in: .named("board")).origin
        BoardItemBody(item: item, scale: model.scale, palette: palette)
          .frame(width: item.w * model.scale, height: item.h * model.scale)
          .opacity(0.7)
          .position(x: carrying.at.x - origin.x, y: carrying.at.y - origin.y)
      }
      .allowsHitTesting(false)
    }
  }

  private var colours: some View {
    LazyVGrid(columns: [GridItem(.fixed(34)), GridItem(.fixed(34))], spacing: 8) {
      ForEach(BoardItem.Tint.allCases, id: \.self) { tint in
        let chosen = model.noteTint == tint
        Button {
          model.noteTint = tint
          focus()
        } label: {
          RoundedRectangle(cornerRadius: 5).fill(tint.paper)
            .frame(width: 32, height: 28)
            .overlay(
              RoundedRectangle(cornerRadius: 7)
                .strokeBorder(palette.signal, lineWidth: chosen ? 2 : 0).padding(-3))
        }
        .buttonStyle(.plain)
        .help("\(tint.rawValue.capitalized) note")
        .accessibilityLabel("\(tint.rawValue.capitalized) note")
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("board.note.\(tint.rawValue)")
      }
    }
    .frame(width: 80)
    .padding(10)
    .boardPanel(palette)
  }

  private var shapes: some View {
    VStack(spacing: 2) {
      ForEach([BoardTool.rectangle, .ellipse, .diamond]) { shape in
        Button {
          model.lastShape = shape
          model.tool = shape
          focus()
        } label: {
          face(shape.symbol, shape.label, active: model.tool == shape, labelled: true)
        }
        .buttonStyle(.plain)
        .help(shape.help)
        .accessibilityLabel(shape.help)
        .accessibilityIdentifier("board.tool.\(shape.rawValue)")
      }
    }
    .padding(5)
    .boardPanel(palette)
  }

  private func templates(_ labelled: Bool) -> some View {
    Button {
      showsTemplates.toggle()
    } label: {
      face("square.grid.2x2", "Layouts", active: showsTemplates, labelled: labelled)
    }
    .buttonStyle(.plain)
    .help("Add a ready-made layout")
    .accessibilityIdentifier("board.layouts")
    .popover(isPresented: $showsTemplates, arrowEdge: .trailing) {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(BoardTemplate.allCases) { template in
          Button {
            showsTemplates = false
            model.insert(template)
          } label: {
            HStack(spacing: 12) {
              BoardThumbnail(board: template.board, palette: palette)
              Text(template.title).font(.ottoDisplay(13).weight(.medium))
              Spacer(minLength: 0)
            }
            .padding(6)
            .frame(width: 230)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("board.layout.\(template.rawValue)")
        }
      }
      .padding(8)
      .foregroundStyle(palette.paper)
      .background(palette.surface)
    }
  }
}

/// A small picture of a layout, so it can be chosen by eye.
struct BoardThumbnail: View {
  let board: Whiteboard
  let palette: OttoPalette

  var body: some View {
    let size = CGSize(width: 84, height: 52)
    let map = BoardCamera.fitting(
      board.bounds ?? .zero, in: size, insets: BoardInsets(top: 5, left: 5, bottom: 5, right: 5),
      upTo: 1, downTo: 0.0001)
    Canvas { context, _ in
      for item in board.items where item.kind == .arrow {
        guard let ends = board.arrowEnds(item) else { continue }
        var path = Path()
        path.move(to: map.screenPoint(ends.start))
        path.addLine(to: map.screenPoint(ends.end))
        context.stroke(path, with: .color(palette.paper.opacity(0.4)), lineWidth: 0.8)
      }
      for item in board.items where item.kind != .arrow {
        let rect = map.screenRect(item.rect)
        let shape = item.shape == .ellipse ? Path(ellipseIn: rect) : Path(rect)
        context.fill(
          shape,
          with: .color(
            item.kind == .frame
              ? palette.paper.opacity(0.10) : item.tint?.paper ?? palette.paper.opacity(0.5)))
      }
    }
    .frame(width: size.width, height: size.height)
    .background(palette.ink.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    .accessibilityHidden(true)
  }
}

// MARK: - Zoom bar

/// How close the person is looking, and every way to change it.
struct BoardZoomBar: View {
  let model: BoardModel
  @ObservedObject var camera: BoardCameraStore
  @Binding var showsMinimap: Bool
  let palette: OttoPalette
  @AppStorage(BoardScrollCatcher.CatcherView.wheelZoomsKey) private var wheelZooms = true
  @State private var showsHelp = false

  var body: some View {
    HStack(spacing: 2) {
      icon("minus", "Zoom out (−)", id: "out") {
        model.zoom(to: model.scale / 1.25, animated: true)
      }
      Menu {
        ForEach([50, 100, 150, 200], id: \.self) { percent in
          Button("\(percent)%") { model.zoom(to: CGFloat(percent) / 100, animated: true) }
        }
        Divider()
        Button("Fit the whole board (1)") { model.fit(animated: true) }
        Button("Zoom to what is selected (2)") { model.zoom(toItems: model.selection) }
          .disabled(model.selection.isEmpty)
        let frames = model.board.items.filter { $0.kind == .frame }
        if !frames.isEmpty {
          Menu("Go to a frame") {
            ForEach(frames) { frame in
              Button(frame.text.isEmpty ? "Untitled frame" : frame.text) {
                model.zoom(toItems: [frame.id])
              }
            }
          }
        }
        Divider()
        Toggle("Mouse wheel zooms", isOn: $wheelZooms)
      } label: {
        HStack(spacing: 3) {
          Text("\(Int((camera.value.scale * 100).rounded()))%")
            .font(.ottoMono(11.5, weight: .medium)).monospacedDigit()
          Image(systemName: "chevron.up").font(.system(size: 7, weight: .bold))
        }
        .frame(width: 58, height: 32)
        .contentShape(Rectangle())
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Choose a zoom level")
      .accessibilityLabel("Zoom level")
      .accessibilityIdentifier("board.zoom.level")
      icon("plus", "Zoom in (+)", id: "in") {
        model.zoom(to: model.scale * 1.25, animated: true)
      }
      Button {
        model.fit(animated: true)
      } label: {
        Label("Fit", systemImage: "arrow.up.left.and.arrow.down.right")
          .font(.ottoDisplay(12).weight(.medium))
          .padding(.horizontal, 9)
          .frame(height: 32)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Fit the whole board (1)")
      .accessibilityLabel("Fit the whole board")
      .accessibilityIdentifier("board.zoom.fit")
      Rectangle().fill(palette.paper.opacity(0.1)).frame(width: 1, height: 18)
        .padding(.horizontal, 3)
      icon(showsMinimap ? "map.fill" : "map", "Map of the board (M)", id: "map") {
        showsMinimap.toggle()
      }
      icon("questionmark.circle", "How to get around", id: "help") { showsHelp.toggle() }
        .popover(isPresented: $showsHelp, arrowEdge: .top) { BoardHelp(palette: palette) }
    }
    .foregroundStyle(palette.paper.opacity(0.88))
    .padding(4)
    .boardPanel(palette)
  }

  private func icon(_ symbol: String, _ help: String, id: String, action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 14, weight: .medium))
        .frame(width: 34, height: 32)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
    .accessibilityIdentifier("board.zoom.\(id)")
  }
}

/// The few things worth knowing, in one place.
struct BoardHelp: View {
  let palette: OttoPalette

  private static let rows: [(String, String)] = [
    ("Zoom", "Pinch, turn the mouse wheel, or ⌘ and scroll"),
    ("Move around", "Two fingers, middle button, or hold Space and drag"),
    ("See everything", "1, or the Fit button"),
    ("See what is selected", "2"),
    ("Add a note", "Double-click, or N and click"),
    ("Another note", "Tab while typing"),
    ("Change words", "Double-click it, or Return"),
    ("Join things", "Select one and drag a + to another"),
    ("Copy as you drag", "Hold Option"),
    ("Drag freely", "Hold ⌘ to stop lining up"),
    ("Tools", "V move · H hand · N note · T text · S shape · A arrow · F frame"),
  ]

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Text("Getting around").font(.ottoDisplay(15).weight(.semibold))
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 7) {
        ForEach(Self.rows, id: \.0) { row in
          GridRow {
            Text(row.0).foregroundStyle(palette.muted)
            Text(row.1).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .font(.ottoDisplay(12.5))
    }
    .padding(16)
    .frame(width: 400, alignment: .leading)
    .foregroundStyle(palette.paper)
    .background(palette.surface)
  }
}

// MARK: - Selection

/// Pulled out of an item's edge to join it to something, or clicked to add another.
struct BoardJoinButton: View {
  let palette: OttoPalette
  @State private var hovering = false

  var body: some View {
    Image(systemName: "plus")
      .font(.system(size: 9, weight: .bold))
      .foregroundStyle(hovering ? palette.onSignal : palette.signal)
      .frame(width: 18, height: 18)
      .background(hovering ? palette.signal : palette.raised, in: Circle())
      .overlay(Circle().strokeBorder(palette.signal, lineWidth: 1.2))
      .frame(width: 28, height: 28)
      .contentShape(Circle())
      .onHover { hovering = $0 }
      .pointerStyle(.link)
  }
}

/// The actions for what is selected, right above it.
struct BoardSelectionBar: View {
  @ObservedObject var model: BoardModel
  let palette: OttoPalette
  /// Where the selection is on screen.
  let rect: CGRect
  let edit: (String) -> Void
  let setStatus: (BoardItem.Status?) -> Void
  let askAI: () -> Void
  let more: AnyView
  @State private var size = CGSize(width: 380, height: 40)

  /// Above the selection, below it when there is no room, and never under the tool rail.
  static func place(_ size: CGSize, beside rect: CGRect, in view: CGSize) -> CGPoint {
    let reach: CGFloat = 46
    let above = rect.minY - reach - size.height / 2
    let below = rect.maxY + reach + size.height / 2
    let top = size.height / 2 + 8
    let bottom = view.height - size.height / 2 - 60
    let y = above >= top ? above : below <= bottom ? below : top
    let left = 92 + size.width / 2
    let right = max(left, view.width - size.width / 2 - 10)
    return CGPoint(x: min(max(rect.midX, left), right), y: min(max(y, top), max(top, bottom)))
  }

  private var items: [BoardItem] {
    model.board.items.filter { model.selection.contains($0.id) }
  }

  var body: some View {
    let items = items
    let solid = items.filter { $0.kind != .arrow }
    HStack(spacing: 2) {
      if solid.contains(where: { $0.kind == .note || $0.kind == .shape }) {
        ForEach(BoardItem.Tint.allCases, id: \.self) { tint in swatch(tint, solid) }
        line
      }
      if items.count == 1, let item = items.first {
        icon("pencil", item.kind == .arrow ? "Edit label" : "Edit text (Return)", id: "edit") {
          edit(item.id)
        }
      }
      if solid.count > 1 {
        menu("align.horizontal.left", "Line up and space out", id: "align") {
          ForEach(BoardAlignment.allCases, id: \.self) { alignment in
            Button(alignment.label, systemImage: alignment.symbol) { model.align(alignment) }
              .disabled(
                solid.count < 3 && (alignment == .spreadAcross || alignment == .spreadDown))
          }
        }
      }
      if !solid.isEmpty {
        menu("checkmark.circle", "Status", id: "status") {
          ForEach(BoardItem.Status.allCases, id: \.self) { status in
            Button(status.label) { setStatus(status) }
          }
          Divider()
          Button("None") { setStatus(nil) }
        }
      }
      icon("square.on.square", "Duplicate (⌘D)", id: "duplicate") { model.duplicateSelection() }
      icon("trash", "Delete", id: "delete") { model.deleteSelection() }
      line
      icon("sparkles", "Ask AI about this", id: "ask", action: askAI)
        .foregroundStyle(palette.signal)
      menu("ellipsis", "More", id: "more") { more }
    }
    .foregroundStyle(palette.paper.opacity(0.88))
    .padding(4)
    .boardPanel(palette, radius: 10)
    .fixedSize()
    .onGeometryChange(for: CGSize.self) {
      $0.size
    } action: {
      size = $0
    }
    .position(Self.place(size, beside: rect, in: model.viewSize))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("board.selection")
  }

  private var line: some View {
    Rectangle().fill(palette.paper.opacity(0.1)).frame(width: 1, height: 18)
      .padding(.horizontal, 3)
  }

  private func swatch(_ tint: BoardItem.Tint, _ items: [BoardItem]) -> some View {
    let chosen = !items.isEmpty && items.allSatisfy { $0.tint == tint }
    return Button {
      model.recolour(model.selection, tint)
      if items.contains(where: { $0.kind == .note }) { model.noteTint = tint }
    } label: {
      Circle().fill(tint.paper).frame(width: 16, height: 16)
        .overlay(Circle().strokeBorder(palette.paper.opacity(0.25), lineWidth: 0.5))
        .overlay(Circle().strokeBorder(palette.signal, lineWidth: chosen ? 2 : 0).padding(-3))
        .frame(width: 24, height: 30)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(tint.rawValue.capitalized)
    .accessibilityLabel("Colour \(tint.rawValue)")
    .accessibilityIdentifier("board.colour.\(tint.rawValue)")
  }

  private func face(_ symbol: String) -> some View {
    Image(systemName: symbol).font(.system(size: 13, weight: .medium))
      .frame(width: 30, height: 30)
      .contentShape(Rectangle())
  }

  private func icon(_ symbol: String, _ help: String, id: String, action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) { face(symbol) }
      .buttonStyle(.plain)
      .help(help)
      .accessibilityLabel(help)
      .accessibilityIdentifier("board.selection.\(id)")
  }

  private func menu<Items: View>(
    _ symbol: String, _ help: String, id: String, @ViewBuilder items: () -> Items
  ) -> some View {
    Menu(content: items) { face(symbol) }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .help(help)
      .accessibilityLabel(help)
      .accessibilityIdentifier("board.selection.\(id)")
  }
}

// MARK: - Helpers

/// How much paper an item's words need. Items only ever grow to fit; they never shrink, so a
/// size the person chose is kept.
@MainActor
enum BoardTextFit {
  static func size(for item: BoardItem) -> CGSize {
    let size = CGSize(width: item.w, height: item.h)
    guard !item.text.isEmpty else { return size }
    switch item.kind {
    case .note:
      // Room for the status label along the bottom edge.
      let label: CGFloat = item.status == nil && item.task == nil ? 0 : 26
      let words = measure(item.text, 13, .medium, width: item.w - 24)
      return CGSize(width: item.w, height: max(item.h, (words.height + 26 + label).rounded(.up)))
    case .shape:
      let round = item.shape == .ellipse || item.shape == .diamond
      let words = measure(item.text, 13, .medium, width: item.w - (round ? 44 : 20))
      return CGSize(
        width: item.w,
        height: max(item.h, (words.height * (round ? 1.4 : 1) + (round ? 46 : 22)).rounded(.up)))
    case .text:
      let font = min(max(item.h * 0.45, 12), 72)
      let words = measure(item.text, font, .semibold, width: .greatestFiniteMagnitude)
      return CGSize(width: max(item.w, min(words.width + 14, 1_200)).rounded(.up), height: item.h)
    case .frame, .arrow: return size
    }
  }

  private static func measure(
    _ text: String, _ size: CGFloat, _ weight: NSFont.Weight, width: CGFloat
  ) -> CGSize {
    _ = OttoFonts.registered
    let descriptor = NSFontDescriptor(fontAttributes: [
      .family: "Inter Variable", .traits: [NSFontDescriptor.TraitKey.weight: weight],
    ])
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 2
    return NSAttributedString(
      string: text,
      attributes: [
        .font: NSFont(descriptor: descriptor, size: size)
          ?? NSFont.systemFont(ofSize: size, weight: weight),
        .paragraphStyle: paragraph,
      ]
    ).boundingRect(
      with: CGSize(width: max(width, 20), height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading]
    ).size
  }
}

/// Items copied from a board, kept for pasting into this one or another. The system clipboard
/// holds their words, so they paste as text everywhere else.
@MainActor
enum BoardClipboard {
  private static var kept: (items: [BoardItem], words: String)?

  static func keep(_ items: [BoardItem], words: String) { kept = (items, words) }

  /// The copied items, unless something else has been copied since.
  static func items(matching words: String) -> [BoardItem]? {
    guard let kept, kept.words == words else { return nil }
    return kept.items
  }
}
