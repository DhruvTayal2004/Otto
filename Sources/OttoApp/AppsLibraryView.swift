import AppKit
import OttoServices
import SwiftUI

/// The Apps place: open-source GitHub and Hugging Face repositories added to Otto, and an explorer
/// for trending ones. Adding downloads a repository into its own folder; nothing from it runs
/// until the person approves it here (or in chat, when an agent asks).
struct AppsLibraryView: View {
  @ObservedObject var library: AppLibraryStore
  @Environment(\.ottoPalette) private var palette
  @State private var mode: Mode = .library
  /// The category shown in the grid; nil is All.
  @State private var categoryFilter: String?
  @State private var naming: CategoryNaming?
  @State private var categoryName = ""
  @State private var deletingCategory: AppCategory?
  @State private var shelf: AppExploreCategory = .trending
  @State private var link = ""
  @State private var selectedID: String?
  @State private var error: String?
  @State private var exploring = false
  @State private var approving: InstalledApp?
  @State private var removing: InstalledApp?
  @State private var swapping: AppReplacement?

  init(library: AppLibraryStore, selected: String? = nil) {
    self.library = library
    _selectedID = State(initialValue: selected)
  }

  /// Making a category (and putting `appID` on it straight away), or renaming one.
  enum CategoryNaming: Equatable {
    case create(appID: String?)
    case rename(AppCategory)
  }

  enum Mode: String, CaseIterable, Identifiable {
    case library = "Library"
    case explore = "Explore"
    var id: String { rawValue }
  }

  private var visible: [InstalledApp] {
    library.apps(in: categoryFilter)
  }

  private var selected: InstalledApp? { selectedID.flatMap(library.app(id:)) }

  var body: some View {
    HStack(spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          header
          addField
          if let error {
            Text(error).font(.ottoDisplay(12)).foregroundStyle(palette.red)
              .fixedSize(horizontal: false, vertical: true)
          }
          switch mode {
          case .library: libraryList
          case .explore: explorer
          }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 28)
        .frame(maxWidth: 1000, alignment: .leading)
        .frame(maxWidth: .infinity)
      }
      .scrollIndicators(.hidden)
      if let selected, mode == .library {
        detail(selected).frame(width: 420)
          .transition(.move(edge: .trailing).combined(with: .opacity))
      }
    }
    .foregroundStyle(palette.paper)
    .confirmationDialog(
      "Let agents run \(approving?.name ?? "this app")?", isPresented: present($approving),
      titleVisibility: .visible
    ) {
      Button("Allow agents to run it") {
        if let app = approving { attempt { try library.setRunApproved(true, for: app.id) } }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "This is third-party code from \(approving?.reference.fullName ?? "the internet"). Agents will be able to install its dependencies and run it on this Mac with your permissions. Only allow apps you trust."
      )
    }
    .confirmationDialog(
      "Remove \(removing?.name ?? "this app")?", isPresented: present($removing),
      titleVisibility: .visible
    ) {
      Button("Remove and delete its folder", role: .destructive) {
        if let app = removing {
          attempt { try library.remove(app.id) }
          if selectedID == app.id { selectedID = nil }
        }
      }
      Button("Cancel", role: .cancel) {}
    }
    .confirmationDialog(
      "Swap in \(swapping?.candidate.metadata.displayName ?? "the suggestion")?",
      isPresented: present($swapping), titleVisibility: .visible
    ) {
      Button("Download it, then remove the old app") {
        if let replacement = swapping { perform { _ = try await library.swap(replacement) } }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The old app stays until the new one has downloaded. The new one starts unapproved.")
    }
    .alert(namingTitle, isPresented: present($naming)) {
      TextField("Category name", text: $categoryName)
      Button(namingAction) { commitNaming() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("For example Marketing, Reels or Client work. An app can be in several categories.")
    }
    .confirmationDialog(
      "Delete the \(deletingCategory?.name ?? "") category?", isPresented: present($deletingCategory),
      titleVisibility: .visible
    ) {
      Button("Delete category", role: .destructive) {
        if let category = deletingCategory {
          attempt { try library.deleteCategory(category.id) }
          if categoryFilter == category.id { categoryFilter = nil }
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The apps in it stay in your library and in their other categories.")
    }
  }

  // MARK: Header and adding

  private var header: some View {
    HStack(alignment: .firstTextBaseline) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Apps").font(.ottoDisplay(26).weight(.semibold))
        Text(
          "Open-source tools and models from GitHub and Hugging Face. Each downloads into its own folder, and nothing runs until you approve it."
        )
        .font(.ottoDisplay(13)).foregroundStyle(palette.muted)
      }
      Spacer()
      HStack(spacing: 4) {
        ForEach(Mode.allCases) { item in
          chipButton(item.rawValue, active: mode == item) {
            mode = item
            if item == .explore, library.explored[shelf] == nil { load(shelf) }
          }
          .accessibilityIdentifier("apps.mode.\(item.rawValue.lowercased())")
        }
      }
    }
  }

  private var addField: some View {
    HStack(spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: "link").font(.system(size: 11)).foregroundStyle(palette.muted)
        TextField("Paste a GitHub or Hugging Face link", text: $link)
          .textFieldStyle(.plain).font(.ottoDisplay(13))
          .onSubmit(addLink)
          .accessibilityIdentifier("apps.link")
      }
      .padding(.horizontal, 10).padding(.vertical, 7)
      .background(
        palette.raised.opacity(0.8), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      Button(action: addLink) {
        Label("Add app", systemImage: "plus")
          .font(.ottoDisplay(12.5).weight(.semibold))
          .padding(.horizontal, 12).padding(.vertical, 6)
      }
      .buttonStyle(.ottoPrimary(cornerRadius: 8))
      .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
      .accessibilityIdentifier("apps.add")
    }
    .frame(maxWidth: 620)
  }

  private func addLink() {
    let text = link
    guard AppReference.parse(text) != nil else {
      error = AppLibraryStore.AppError.unrecognizedLink.localizedDescription
      return
    }
    link = ""
    mode = .library
    perform { _ = try await library.add(link: text) }
  }

  // MARK: Library

  @ViewBuilder private var libraryList: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 6) {
        chipButton("All", count: library.apps.count, active: categoryFilter == nil) {
          categoryFilter = nil
        }
        ForEach(library.categories) { category in
          chipButton(
            category.name, count: library.apps(in: category.id).count,
            active: categoryFilter == category.id
          ) { categoryFilter = category.id }
          .contextMenu {
            if !category.isBuiltIn {
              Button("Rename…") { beginNaming(.rename(category)) }
              Button("Delete…", role: .destructive) { deletingCategory = category }
            }
          }
          .help(category.isBuiltIn ? category.name : "Right-click to rename or delete")
          .accessibilityIdentifier("apps.category.\(category.id)")
        }
        Button {
          beginNaming(.create(appID: nil))
        } label: {
          Label("New category", systemImage: "plus").font(.ottoDisplay(12.5))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.paper.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3])))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("apps.category.new")
      }
    }
    .scrollIndicators(.hidden)
    if visible.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        Text(library.apps.isEmpty ? "No apps yet." : "No apps in this category yet.")
          .font(.ottoDisplay(14).weight(.semibold))
        Text(
          "Paste a repository link above, or open Explore to browse trending image, video and other open-source tools."
        )
        .font(.ottoDisplay(12.5)).foregroundStyle(palette.muted)
      }
      .padding(.top, 8)
    } else {
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 112, maximum: 132), spacing: 8, alignment: .top)],
        alignment: .leading, spacing: 18
      ) {
        ForEach(visible) { app in tile(app) }
      }
    }
  }

  /// One app as a launcher icon: the owner's picture (or a tile for what it does), its name, and a
  /// dot for whether agents may run it. Clicking opens the details beside the grid.
  private func tile(_ app: InstalledApp) -> some View {
    let active = app.id == selectedID
    let upgrade = library.replacements.contains { $0.installed == app.id }
    return Button {
      withAnimation(.easeOut(duration: 0.18)) { selectedID = active ? nil : app.id }
    } label: {
      VStack(spacing: 8) {
        icon(app.reference, capability: app.metadata.capability, size: 72)
          .overlay(alignment: .bottomTrailing) { statusDot(app).offset(x: 4, y: 4) }
          .overlay(alignment: .topTrailing) {
            if upgrade {
              Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 18)).foregroundStyle(palette.onSignal, palette.signal)
                .offset(x: 6, y: -6)
                .help("A more popular app of the same kind is trending")
            }
          }
          .scaleEffect(active ? 1.04 : 1)
        Text(app.name).font(.ottoDisplay(12.5).weight(active ? .semibold : .medium))
          .lineLimit(1).truncationMode(.tail)
          .frame(maxWidth: 112)
          // Names sit straight on the wallpaper, as in Launchpad, so they need a lift to read.
          .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
      }
      .padding(.vertical, 10).padding(.horizontal, 4)
      .frame(maxWidth: .infinity)
      .background(
        active ? palette.raised.opacity(0.9) : .clear,
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
    .buttonStyle(.plain)
    .help("\(app.reference.fullName) · \(status(app).0)")
    .accessibilityLabel("\(app.name), \(status(app).0)")
    .accessibilityIdentifier("apps.tile.\(app.id)")
  }

  /// GitHub apps show their owner's picture; Hugging Face apps, and any picture that fails to
  /// load, show a tile for what the app does.
  @ViewBuilder private func icon(_ reference: AppReference, capability: AppCapability, size: CGFloat)
    -> some View
  {
    let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
    let fallback = capabilityTile(capability, size: size)
    Group {
      if reference.source == .github,
        let url = URL(string: "https://github.com/\(reference.owner).png?size=\(Int(size * 2))")
      {
        AsyncImage(url: url) { phase in
          if case .success(let image) = phase {
            image.resizable().aspectRatio(contentMode: .fill)
          } else {
            fallback
          }
        }
      } else {
        fallback
      }
    }
    .frame(width: size, height: size)
    .clipShape(shape)
    .overlay(shape.strokeBorder(palette.paper.opacity(0.08), lineWidth: 1))
    .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
  }

  private func capabilityTile(_ capability: AppCapability, size: CGFloat) -> some View {
    let tint: Color =
      switch capability {
      case .imageGeneration: palette.signal
      case .videoGeneration: palette.amber
      case .voice: palette.cyan
      case .tool: palette.raised
      }
    return ZStack {
      LinearGradient(
        colors: [tint, tint.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
      Image(systemName: symbol(capability))
        .font(.system(size: size * 0.4, weight: .semibold))
        .foregroundStyle(capability == .tool ? palette.paper : palette.ink)
    }
  }

  @ViewBuilder private func statusDot(_ app: InstalledApp) -> some View {
    if app.status == .downloading || library.inProgress.contains(app.id) {
      ProgressView().controlSize(.mini)
        .padding(3).background(Circle().fill(palette.ink))
    } else {
      Circle().fill(status(app).1).frame(width: 12, height: 12)
        .overlay(Circle().strokeBorder(palette.ink, lineWidth: 2))
    }
  }

  private func statusLabel(_ app: InstalledApp) -> some View {
    let (text, color) = status(app)
    return HStack(spacing: 6) {
      if app.status == .downloading || library.inProgress.contains(app.id) {
        ProgressView().controlSize(.mini)
      } else {
        Circle().fill(color).frame(width: 8, height: 8)
      }
      Text(text).font(.ottoDisplay(11.5).weight(.medium))
    }
    .fixedSize()
  }

  private func status(_ app: InstalledApp) -> (String, Color) {
    switch app.status {
    case .downloading: ("Downloading", palette.muted)
    case .failed: ("Download failed", palette.red)
    case .ready: app.runApproved ? ("Approved to run", palette.cyan) : ("Not approved", palette.amber)
    }
  }

  // MARK: Detail

  private func detail(_ app: InstalledApp) -> some View {
    let folder = library.folder(of: app)
    let replacement = library.replacements.first { $0.installed == app.id }
    return ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        HStack(alignment: .firstTextBaseline) {
          Text(app.name).font(.ottoDisplay(18).weight(.semibold))
          Spacer()
          Button {
            withAnimation(.easeOut(duration: 0.18)) { selectedID = nil }
          } label: {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
          }
          .buttonStyle(.plain).foregroundStyle(palette.muted)
        }
        if !app.metadata.summary.isEmpty {
          Text(app.metadata.summary).font(.ottoDisplay(13)).foregroundStyle(palette.muted)
        }
        Link(destination: app.reference.webURL) {
          Text(app.reference.webURL.absoluteString).font(.ottoDisplay(12))
        }
        facts(app)
        statusLabel(app)
        if let message = app.statusMessage {
          Text(message).font(.ottoDisplay(12)).foregroundStyle(palette.red)
            .fixedSize(horizontal: false, vertical: true)
        }
        categoryPicker(app)
        if app.status == .ready { approval(app) }
        if let recipe = app.recipe, app.status == .ready {
          section("How to run") {
            if !recipe.setup.isEmpty {
              Text("Set up once").font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
              command(recipe.setup.joined(separator: "\n"))
            }
            if let run = recipe.run {
              Text("Run").font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
              command(run)
            }
            if !recipe.notes.isEmpty {
              Text(recipe.notes).font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        section("Folder") {
          Text(abbreviated(folder.path)).font(.system(size: 11, design: .monospaced))
            .foregroundStyle(palette.muted).textSelection(.enabled).lineLimit(3)
          if app.status == .ready {
            pill("Show in Finder", symbol: "folder") {
              NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
          }
        }
        if let replacement {
          section("Possible upgrade") {
            Text(
              "\(replacement.candidate.metadata.displayName) (\(replacement.candidate.reference.fullName)) does the same kind of job and is trending, with \(replacement.candidate.metadata.popularity.formatted()) \(popularityNoun(replacement.candidate.reference.source))."
            )
            .font(.ottoDisplay(12)).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
            pill("Swap it in", symbol: "arrow.triangle.2.circlepath") { swapping = replacement }
          }
        }
        HStack(spacing: 8) {
          if app.status == .failed {
            pill("Try again", symbol: "arrow.clockwise") {
              perform { _ = try await library.add(app.reference, metadata: app.metadata) }
            }
          }
          Button {
            removing = app
          } label: {
            Text("Remove").font(.ottoDisplay(12.5)).foregroundStyle(palette.red)
          }
          .buttonStyle(.plain)
          .disabled(library.inProgress.contains(app.id))
          .accessibilityIdentifier("apps.remove")
        }
      }
      .padding(20)
    }
    .scrollIndicators(.hidden)
    .background(palette.paneSurface)
    .overlay(alignment: .leading) {
      Rectangle().fill(palette.paper.opacity(0.08)).frame(width: 1)
    }
  }

  private func facts(_ app: InstalledApp) -> some View {
    let items: [String] =
      [
        app.reference.source.title,
        app.metadata.popularity > 0
          ? "\(app.metadata.popularity.formatted()) \(popularityNoun(app.reference.source))" : nil,
        app.metadata.license, app.sizeBytes.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil },
      ].compactMap { $0 }
    return Text(items.joined(separator: " · ")).font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
  }

  private func approval(_ app: InstalledApp) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Toggle(
        isOn: Binding(
          get: { app.runApproved },
          set: { on in
            if on { approving = app } else { attempt { try library.setRunApproved(false, for: app.id) } }
          })
      ) {
        Text("Agents may run it").font(.ottoDisplay(12.5).weight(.medium))
      }
      .toggleStyle(.ottoSwitch)
      .accessibilityIdentifier("apps.approve")
      Text(
        app.runApproved
          ? "Bots, sessions and automations can set it up and run it, using the commands below."
          : "Downloaded only. Agents can read its files and see it in apps.list, but won't run anything from it until you turn this on."
      )
      .font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: Categories

  /// Every category as a chip; filled ones hold this app. Tap to add or take it off.
  private func categoryPicker(_ app: InstalledApp) -> some View {
    let assigned = Set(library.categoryIDs(of: app))
    return section("Categories") {
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 84), spacing: 6, alignment: .leading)],
        alignment: .leading, spacing: 6
      ) {
        ForEach(library.categories) { category in
          let on = assigned.contains(category.id)
          Button {
            attempt { try library.setCategory(category.id, assigned: !on, for: app.id) }
          } label: {
            HStack(spacing: 4) {
              Image(systemName: on ? "checkmark" : category.symbol).font(.system(size: 10, weight: .semibold))
              Text(category.name).font(.ottoDisplay(12).weight(on ? .semibold : .regular)).lineLimit(1)
            }
            .foregroundStyle(on ? palette.onSignal : palette.paper)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
              on ? palette.signal : palette.raised,
              in: RoundedRectangle(cornerRadius: 7, style: .continuous))
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(category.name), \(on ? "on" : "off")")
          .accessibilityIdentifier("apps.detail.category.\(category.id)")
        }
        Button {
          beginNaming(.create(appID: app.id))
        } label: {
          Label("New", systemImage: "plus").font(.ottoDisplay(12))
            .padding(.horizontal, 9).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.paper.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3])))
        }
        .buttonStyle(.plain)
      }
      Text("Pick every job you use it for. It shows in each of those categories.")
        .font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
    }
  }

  private var namingTitle: String {
    if case .rename(let category) = naming { return "Rename \(category.name)" }
    return "New category"
  }

  private var namingAction: String {
    if case .rename = naming { return "Rename" }
    return "Create"
  }

  private func beginNaming(_ request: CategoryNaming) {
    if case .rename(let category) = request { categoryName = category.name } else { categoryName = "" }
    naming = request
  }

  private func commitNaming() {
    guard let request = naming else { return }
    attempt {
      switch request {
      case .rename(let category):
        try library.renameCategory(category.id, to: categoryName)
      case .create(let appID):
        let created = try library.createCategory(named: categoryName)
        if let appID { try library.setCategory(created.id, assigned: true, for: appID) }
      }
    }
  }

  // MARK: Explore

  @ViewBuilder private var explorer: some View {
    HStack(spacing: 6) {
      ForEach(AppExploreCategory.allCases) { item in
        chipButton(item.title, active: shelf == item) {
          shelf = item
          if library.explored[item] == nil { load(item) }
        }
      }
      Spacer()
      pill("Refresh", symbol: "arrow.clockwise") { load(shelf) }
        .disabled(exploring)
    }
    let candidates = library.explored[shelf] ?? []
    if exploring, candidates.isEmpty {
      ProgressView().controlSize(.small)
    } else if candidates.isEmpty {
      Text("Nothing to show yet. Refresh to look again.")
        .font(.ottoDisplay(13)).foregroundStyle(palette.muted)
    } else {
      Text("Most-starred new GitHub repositories and Hugging Face's trending models.")
        .font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
      LazyVStack(spacing: 0) {
        ForEach(candidates) { candidate in
          candidateRow(candidate)
          Rectangle().fill(palette.paper.opacity(0.06)).frame(height: 1)
        }
      }
    }
  }

  private func candidateRow(_ candidate: AppCandidate) -> some View {
    let installed = library.isInstalled(candidate.reference)
    let busy = library.inProgress.contains(candidate.id)
    return HStack(alignment: .top, spacing: 12) {
      icon(candidate.reference, capability: candidate.metadata.capability, size: 40)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(candidate.metadata.displayName).font(.ottoDisplay(13.5).weight(.semibold))
          Text(candidate.reference.owner).font(.ottoDisplay(11.5)).foregroundStyle(palette.muted)
        }
        if !candidate.metadata.summary.isEmpty {
          Text(candidate.metadata.summary).font(.ottoDisplay(12)).foregroundStyle(palette.muted)
            .lineLimit(2)
        }
        HStack(spacing: 5) {
          badge(candidate.reference.source.title)
          badge(
            "\(candidate.metadata.popularity.formatted()) \(popularityNoun(candidate.reference.source))"
          )
        }
      }
      Spacer(minLength: 12)
      if busy {
        ProgressView().controlSize(.mini)
      } else if installed {
        Text("Added").font(.ottoDisplay(12)).foregroundStyle(palette.muted)
      } else {
        pill("Add", symbol: "plus") {
          perform { _ = try await library.add(candidate.reference, metadata: candidate.metadata) }
        }
        .accessibilityIdentifier("apps.explore.add.\(candidate.id)")
      }
    }
    .padding(.vertical, 10)
  }

  private func load(_ category: AppExploreCategory) {
    exploring = true
    Task {
      do {
        try await library.explore(category)
        error = nil
      } catch {
        self.error = error.localizedDescription
      }
      exploring = false
    }
  }

  // MARK: Pieces

  private func symbol(_ capability: AppCapability) -> String {
    switch capability {
    case .imageGeneration: "photo"
    case .videoGeneration: "film"
    case .voice: "waveform"
    case .tool: "shippingbox"
    }
  }

  private func popularityNoun(_ source: AppSource) -> String {
    source == .github ? "stars" : "likes"
  }

  private func chipButton(
    _ title: String, count: Int? = nil, active: Bool, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Text(title).font(.ottoDisplay(12.5).weight(active ? .semibold : .regular))
        if let count {
          Text("\(count)").font(.ottoDisplay(11).monospacedDigit()).foregroundStyle(palette.muted)
        }
      }
      .padding(.horizontal, 10).padding(.vertical, 5)
      .background(
        active ? palette.raised : palette.raised.opacity(0.6),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .buttonStyle(.plain)
  }

  private func pill(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: symbol).font(.ottoDisplay(12.5))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
    .buttonStyle(.plain)
  }

  private func badge(_ text: String) -> some View {
    Text(text)
      .font(.ottoDisplay(10.5).weight(.medium))
      .foregroundStyle(palette.paper.opacity(0.8))
      .padding(.horizontal, 6).padding(.vertical, 2)
      .background(Capsule().fill(palette.paper.opacity(0.08)))
  }

  private func command(_ text: String) -> some View {
    Text(text).font(.system(size: 11.5, design: .monospaced))
      .textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(palette.raised.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
  }

  private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: 8) {
      Text(title.uppercased()).font(.ottoDisplay(10.5).weight(.semibold))
        .foregroundStyle(palette.muted).tracking(0.6)
      content()
    }
  }

  private func abbreviated(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
  }

  private func present<Item>(_ item: Binding<Item?>) -> Binding<Bool> {
    Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
  }

  private func attempt(_ work: () throws -> Void) {
    do {
      try work()
      error = nil
    } catch {
      self.error = error.localizedDescription
    }
  }

  private func perform(_ work: @escaping @MainActor () async throws -> Void) {
    Task {
      do {
        try await work()
        error = nil
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}
