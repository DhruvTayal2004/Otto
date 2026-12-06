import OttoModels
import SwiftUI

/// The routing cost table as a form: one row per tool or model, with pickers for the fixed
/// scales and checks in plain English. The JSON stays one toggle away for people who want it.
struct RoutingCostTableEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State private var rows: [Row]
  @State private var showsAdvanced = false
  @State private var rawText = ""
  @State private var rawError: String?
  @State private var saveError: String?
  let save: (RoutingCostTable) throws -> Void
  let openFile: () throws -> Void

  init(
    table: RoutingCostTable, save: @escaping (RoutingCostTable) throws -> Void,
    openFile: @escaping () throws -> Void
  ) {
    _rows = State(initialValue: table.entries.map { Row($0) })
    self.save = save
    self.openFile = openFile
  }

  /// One editable line. Text fields edit plain strings; blanks become "tool default" on save.
  struct Row: Identifiable {
    let id = UUID()
    var provider: AgentProvider
    var model: String
    var cost: Int
    var ability: Int
    var note: String
    /// Rows Otto ships keep their tool and model; only rows the person added can be removed.
    let isBuiltIn: Bool

    init(_ entry: RoutingCostEntry, isBuiltIn: Bool? = nil) {
      self.isBuiltIn = isBuiltIn ?? RoutingCostTable.isBuiltIn(entry)
      provider = entry.provider
      model = entry.model ?? ""
      cost = entry.cost
      ability = entry.ability
      note = entry.note ?? ""
    }

    var entry: RoutingCostEntry {
      let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
      var entry = RoutingCostEntry(
        provider: provider, model: trimmedModel.isEmpty ? nil : trimmedModel, cost: 0, ability: 1,
        note: note)
      entry.cost = cost
      entry.ability = ability
      return entry
    }
  }

  private var table: RoutingCostTable { RoutingCostTable(entries: rows.map(\.entry)) }
  private var problems: [String] {
    table.problems(title: SessionLaunchProviderCatalog.title(for:))
  }
  private static let providers = SessionLaunchProviderCatalog.providers.filter { $0 != .kimi }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      header
      if showsAdvanced { advancedEditor } else { rowsEditor }
      checks
      footer
    }
    .padding(24)
    .frame(minWidth: 820, idealWidth: 880, minHeight: 520, idealHeight: 620)
  }

  private var header: some View {
    HStack(alignment: .top) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Cost table").font(.title2.weight(.semibold))
        Text(
          "When hand-off is set to Automatic, Otto picks the cheapest tool that is able enough for the job. These are starting estimates; change them to match your plans and keys."
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 24)
      Toggle("Advanced", isOn: advancedBinding)
        .toggleStyle(.switch).controlSize(.small)
        .help("Edit the table as JSON")
    }
  }

  // MARK: Form

  private var rowsEditor: some View {
    VStack(spacing: 0) {
      columnHeaders
      Divider()
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(Array($rows.enumerated()), id: \.element.id) { index, $row in
              rowEditor($row, index: index)
                .id(row.id)
                .background(index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.035))
            }
          }
        }
        .onChange(of: rows.count) { old, new in
          if new > old, let last = rows.last {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
          }
        }
      }
      Divider()
      HStack {
        Button {
          rows.append(Row(.init(provider: .openAI, cost: 1, ability: 3), isBuiltIn: false))
        } label: {
          Label("Add row", systemImage: "plus")
        }
        Text(
          "Leave Model empty for the tool's usual model. End it with * to cover a family, like gemini/*."
        )
        .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Restore Otto's estimates") {
          rows = RoutingCostTable.defaults.entries.map { Row($0) }
        }
        .help(
          "Put every row back to Otto's starting values. Nothing is saved until you click Save.")
      }
      .padding(.top, 10)
    }
    .padding(12)
    .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
  }

  private var columnHeaders: some View {
    HStack(spacing: 10) {
      Text("Tool").frame(width: 140, alignment: .leading)
      Text("Model").frame(width: 150, alignment: .leading)
      Text("Cost").frame(width: 130, alignment: .leading)
        .help("0 free, 1 low, 2 medium, 3 high, 4 premium")
      Text("Ability").frame(width: 150, alignment: .leading)
        .help("1 basic, 2 light work, 3 solid, 4 strong, 5 best available")
      Text("Note").frame(maxWidth: .infinity, alignment: .leading)
      Color.clear.frame(width: 24)
    }
    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    .padding(.horizontal, 6).padding(.bottom, 8)
  }

  private func rowEditor(_ row: Binding<Row>, index: Int) -> some View {
    let builtIn = row.wrappedValue.isBuiltIn
    let current = row.wrappedValue.provider
    let tools = Self.providers.contains(current) ? Self.providers : Self.providers + [current]
    return HStack(spacing: 10) {
      Picker("Tool", selection: row.provider) {
        ForEach(tools, id: \.self) {
          Text(SessionLaunchProviderCatalog.title(for: $0)).tag($0)
        }
      }
      .labelsHidden().frame(width: 140).disabled(builtIn)
      TextField("Model", text: row.model, prompt: Text("Tool default"))
        .textFieldStyle(.roundedBorder).frame(width: 150).disabled(builtIn)
      Picker("Cost", selection: row.cost) {
        ForEach(0..<5, id: \.self) { level in
          Label {
            Text("\(level) · \(RoutingCostTable.costNames[level])")
          } icon: {
            Image(systemName: "circle.fill").foregroundStyle(Self.costColor(level))
          }
          .tag(level)
        }
        outOfRangeOption(row.wrappedValue.cost, valid: 0...4)
      }
      .labelsHidden().frame(width: 130)
      Picker("Ability", selection: row.ability) {
        ForEach(1...5, id: \.self) { level in
          Text("\(level) · \(RoutingCostTable.abilityNames[level - 1])").tag(level)
        }
        outOfRangeOption(row.wrappedValue.ability, valid: 1...5)
      }
      .labelsHidden().frame(width: 150)
      TextField("Note", text: row.note, prompt: Text("Optional"))
        .textFieldStyle(.roundedBorder)
      Group {
        if builtIn {
          Image(systemName: "lock")
            .foregroundStyle(.tertiary)
            .help(
              "Built into Otto. You can change its cost, ability and note, but not its tool or model, and it can't be removed."
            )
            .accessibilityLabel("Built-in row")
        } else {
          Button {
            rows.remove(at: index)
          } label: {
            Image(systemName: "minus.circle.fill").foregroundStyle(.red.opacity(0.85))
          }
          .buttonStyle(.plain)
          .help("Remove this row")
          .accessibilityLabel("Remove row \(index + 1)")
        }
      }
      .frame(width: 24)
    }
    .padding(.horizontal, 6).padding(.vertical, 6)
  }

  /// A value typed out of range in the JSON still shows, so the check below can explain it.
  @ViewBuilder private func outOfRangeOption(_ value: Int, valid: ClosedRange<Int>) -> some View {
    if !valid.contains(value) { Text("\(value) · not allowed").tag(value) }
  }

  private static func costColor(_ level: Int) -> Color {
    [Color.green, .mint, .yellow, .orange, .red][min(max(level, 0), 4)]
  }

  // MARK: Advanced

  private var advancedEditor: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("The same table as JSON. Switch Advanced off to go back to the form.")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Open file in editor…") {
          do { try openFile() } catch { saveError = error.localizedDescription }
        }
        .help(
          "Open routing-costs.json in your text editor. Save here first to keep changes made in this window."
        )
      }
      TextEditor(text: $rawText)
        .font(.system(.callout, design: .monospaced))
        .scrollContentBackground(.hidden)
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: rawText) { rawError = nil }
    }
  }

  private var advancedBinding: Binding<Bool> {
    Binding(
      get: { showsAdvanced },
      set: { on in
        saveError = nil
        if on {
          rawText = (try? table.jsonText()) ?? ""
          rawError = nil
          showsAdvanced = true
        } else if let parsed = parseRaw() {
          rows = parsed.entries.map { Row($0) }
          showsAdvanced = false
        }
      })
  }

  private func parseRaw() -> RoutingCostTable? {
    do {
      rawError = nil
      return try RoutingCostTable.parse(jsonText: rawText)
    } catch {
      rawError = error.localizedDescription
      return nil
    }
  }

  // MARK: Checks and actions

  @ViewBuilder private var checks: some View {
    let messages = rawError.map { [$0] } ?? (showsAdvanced ? [] : problems)
    if !messages.isEmpty || saveError != nil {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(messages + [saveError].compactMap { $0 }, id: \.self) { message in
          Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private var footer: some View {
    HStack {
      Text("Saved tables apply to the next hand-off.").font(.caption).foregroundStyle(.secondary)
      Spacer()
      Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
      Button("Save") { commit() }
        .keyboardShortcut(.defaultAction)
        .disabled(!showsAdvanced && !problems.isEmpty)
    }
  }

  private func commit() {
    saveError = nil
    let edited: RoutingCostTable
    if showsAdvanced {
      guard let parsed = parseRaw() else { return }
      edited = parsed
    } else {
      edited = table
    }
    do {
      try save(edited)
      dismiss()
    } catch {
      saveError = error.localizedDescription
    }
  }
}
