import OttoModels
import OttoServices
import SwiftUI

/// Re-renders its content whenever Home's New updates model publishes, so the merged list,
/// the Watching pill and the feedback line stay live without polling.
struct HomeNewUpdatesObserver<Content: View>: View {
  @ObservedObject var model: HomeNewUpdatesModel
  @ViewBuilder let content: () -> Content

  var body: some View { content() }
}

/// The quiet `Watching · N` / `Paused` pill in the New updates header, and its popover.
struct HomeWatchingControl: View {
  @ObservedObject var model: HomeNewUpdatesModel
  @State private var open = false
  @State private var hovering = false
  @Environment(\.ottoPalette) private var palette

  var body: some View {
    let summary = model.summary
    Button {
      open.toggle()
    } label: {
      HStack(spacing: 6) {
        Circle()
          .fill(summary.isActive ? palette.signal : palette.muted.opacity(0.6))
          .frame(width: 6, height: 6)
        Text(summary.label.uppercased())
          .font(.ottoMicro).tracking(1.2)
          .foregroundStyle(summary.isActive ? palette.paper.opacity(0.85) : palette.muted)
        if model.checking {
          ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
        }
      }
      .padding(.horizontal, 9).padding(.vertical, 4)
      .background(palette.paper.opacity(hovering ? 0.1 : 0.06), in: Capsule())
      .overlay(Capsule().strokeBorder(palette.paper.opacity(0.08), lineWidth: 1))
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("What Otto watches for New updates")
    .accessibilityLabel(summary.label)
    .accessibilityHint("Shows what Otto watches and lets you pause it")
    .popover(isPresented: $open, arrowEdge: .bottom) {
      HomeWatchingPopover(model: model)
        .environment(\.ottoPalette, palette)
    }
    .onChange(of: open) { _, isOpen in
      if isOpen { Task { await model.refreshSources() } }
    }
  }
}

private struct HomeWatchingPopover: View {
  @ObservedObject var model: HomeNewUpdatesModel
  @State private var showsOther = false
  /// The source list's laid-out height; nil until SwiftUI has measured it.
  @State private var measuredListHeight: CGFloat?
  @Environment(\.ottoPalette) private var palette

  var body: some View {
    let summary = model.summary
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Toggle(
          isOn: Binding(
            get: { model.policy.proactiveEnabled },
            set: { value in Task { await model.setWatching(value) } })
        ) {
          Text("Proactive watching").font(.ottoDisplay(14).weight(.semibold))
            .foregroundStyle(palette.paper.opacity(0.94))
        }
        .toggleStyle(.ottoSwitch)
        Text(statusLine(summary)).font(.ottoDisplay(12)).foregroundStyle(palette.muted)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack(spacing: 8) {
        if model.policy.proactiveEnabled {
          pill(
            isPaused(summary) ? "Resume" : "Pause 2h",
            symbol: isPaused(summary) ? "play" : "pause"
          ) {
            Task { await model.togglePause() }
          }
        }
        pill(model.checking ? "Checking…" : "Check now", symbol: "arrow.clockwise") {
          Task { await model.checkNow() }
        }
        .disabled(model.checking || !summary.isActive)
      }

      checkStatus(summary)

      sourcesBox(model.sourceGroups)
        .disabled(!model.policy.proactiveEnabled)
        .opacity(model.policy.proactiveEnabled ? 1 : 0.55)

      Text(
        "Otto watches the feeds it finds. Turn one off and it stays off. Otto only reads; it never sends or changes anything."
      )
      .font(.ottoDisplay(11)).foregroundStyle(palette.muted.opacity(0.85))
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(18)
    .frame(width: 340)
    .background(palette.ink)
    .foregroundStyle(palette.paper)
  }

  /// The source list at its natural height, scrolling only past `sourcesListMaxHeight`.
  /// NSPopover gives a bare `ScrollView` no intrinsic height (it collapses to ~90pt and clips
  /// every row), so the list is measured and the scroll view gets an explicit height. Until
  /// the first measurement, a row-count estimate keeps the popover from opening collapsed.
  private func sourcesBox(_ groups: HomeNewUpdates.SourceGroups) -> some View {
    let estimate = HomeNewUpdates.estimatedSourcesListHeight(groups, showsOther: showsOther)
    let measured = measuredListHeight.map(Double.init)
    let height = HomeNewUpdates.sourcesListHeight(measured: measured, estimate: estimate)
    let overflows = (measured ?? estimate) > HomeNewUpdates.sourcesListMaxHeight
    return ScrollView(.vertical) {
      sourcesList(groups)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) {
          $0.size.height
        } action: {
          measuredListHeight = $0
        }
        .padding(.bottom, overflows ? 14 : 0)
    }
    .scrollBounceBehavior(.basedOnSize)
    .scrollIndicators(overflows ? .visible : .hidden)
    .frame(height: CGFloat(height))
    .mask {
      // A soft fade at the bottom says there is more below.
      LinearGradient(
        stops: [
          .init(color: .black, location: 0),
          .init(color: .black, location: overflows ? 0.9 : 1),
          .init(color: .black.opacity(overflows ? 0.15 : 1), location: 1),
        ],
        startPoint: .top, endPoint: .bottom)
    }
  }

  private func sourcesList(_ groups: HomeNewUpdates.SourceGroups) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      sourceSection("On this Mac", rows: groups.local)
      sourceSection("Connected feeds", rows: groups.connected)
      otherSection(groups.other)
      if groups.local.isEmpty && groups.connected.isEmpty && groups.other.isEmpty {
        Text("Otto hasn’t found anything to watch yet.")
          .font(.ottoDisplay(12)).foregroundStyle(palette.muted)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// While checking: a spinner and how many sources are being read. Afterwards: the last
  /// result, which stays here until the next check (it never fades behind the popover).
  @ViewBuilder
  private func checkStatus(_ summary: HomeNewUpdates.Summary) -> some View {
    if model.checking {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text(HomeNewUpdates.checkingLine(sources: summary.watchingCount))
          .font(.ottoDisplay(12)).foregroundStyle(palette.paper.opacity(0.85))
      }
      .accessibilityElement(children: .combine)
    } else if let check = model.lastCheck {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Image(systemName: check.needsAttention ? "exclamationmark.circle" : "checkmark.circle")
          .font(.system(size: 11))
          .foregroundStyle(check.needsAttention ? palette.amber : palette.signal)
        Text(check.message()).font(.ottoDisplay(12))
          .foregroundStyle(palette.paper.opacity(0.85))
          .fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityElement(children: .combine)
    }
  }

  private func isPaused(_ summary: HomeNewUpdates.Summary) -> Bool {
    if case .paused = summary.state { return true }
    return false
  }

  private func statusLine(_ summary: HomeNewUpdates.Summary) -> String {
    switch summary.state {
    case .watching:
      let count = summary.watchingCount
      return count == 1
        ? "Watching 1 source for New updates." : "Watching \(count) sources for New updates."
    case .paused(let until):
      return "Paused until \(until.formatted(date: .omitted, time: .shortened))."
    case .off:
      return "Off. Otto isn’t checking anything until you turn this back on."
    }
  }

  @ViewBuilder
  private func sourceSection(_ title: String, rows: [HomeNewUpdates.SourceRow]) -> some View {
    if !rows.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        Text(title.uppercased()).font(.ottoMicro).tracking(1.4).foregroundStyle(palette.muted)
        ForEach(rows) { row in sourceRow(row) }
      }
    }
  }

  /// Tools that are not feeds, tucked away so the main list is only things worth watching.
  @ViewBuilder
  private func otherSection(_ rows: [HomeNewUpdates.SourceRow]) -> some View {
    if !rows.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        Button {
          withAnimation(.easeOut(duration: 0.15)) { showsOther.toggle() }
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "chevron.right")
              .font(.system(size: 9, weight: .semibold))
              .rotationEffect(.degrees(showsOther ? 90 : 0))
            Text("OTHER TOOLS (NOT FEEDS) · \(rows.count)").font(.ottoMicro).tracking(1.4)
            Spacer(minLength: 0)
          }
          .foregroundStyle(palette.muted)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Other tools, not feeds, \(rows.count)")
        .accessibilityHint(showsOther ? "Hides them" : "Shows them")
        if showsOther {
          ForEach(rows) { row in sourceRow(row) }
        }
      }
    }
  }

  private func sourceRow(_ row: HomeNewUpdates.SourceRow) -> some View {
    let label = VStack(alignment: .leading, spacing: 2) {
      Text(row.name).font(.ottoDisplay(13)).lineLimit(1)
        .foregroundStyle(palette.paper.opacity(row.isToggleable ? 0.92 : 0.6))
      if let detail = row.detail {
        Text(detail).font(.ottoDisplay(11))
          .foregroundStyle(row.isToggleable ? palette.amber : palette.muted)
          .lineLimit(2).fixedSize(horizontal: false, vertical: true)
      } else if row.isOn, let checked = row.lastCheckedAt {
        Text("Checked \(checked.formatted(.relative(presentation: .named)))")
          .font(.ottoDisplay(11)).foregroundStyle(palette.muted)
      }
    }
    return Group {
      if row.isToggleable {
        Toggle(
          isOn: Binding(
            get: { row.isOn },
            set: { value in Task { await model.setSource(row.id, on: value) } })
        ) { label }
        .toggleStyle(.ottoSwitch)
        .disabled(model.busySources.contains(row.id))
        .accessibilityLabel("Watch \(row.name)")
      } else {
        HStack(alignment: .top, spacing: 8) {
          label
          Spacer(minLength: 8)
          Text("NOT WATCHED").font(.ottoMicro).tracking(1.2)
            .foregroundStyle(palette.muted.opacity(0.8))
        }
        .accessibilityElement(children: .combine)
      }
    }
  }

  private func pill(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: symbol)
        .font(.ottoDisplay(12).weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(palette.raised.opacity(0.9), in: RoundedRectangle(cornerRadius: 7))
        .foregroundStyle(palette.paper.opacity(0.9))
        .contentShape(RoundedRectangle(cornerRadius: 7))
    }
    .buttonStyle(.plain)
  }
}

/// One quiet line under New updates after an action.
struct HomeNewUpdatesFeedbackLine: View {
  let feedback: HomeNewUpdatesFeedback
  let dismiss: () -> Void
  @Environment(\.ottoPalette) private var palette

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(tint)
      Text(feedback.message).font(.ottoDisplay(12)).foregroundStyle(palette.paper.opacity(0.85))
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      Button(action: dismiss) {
        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
          .foregroundStyle(palette.muted)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss")
    }
    .task(id: feedback) {
      // Good news fades on its own; problems wait to be read.
      guard feedback.tone == .done else { return }
      try? await Task.sleep(for: .seconds(6))
      if !Task.isCancelled { dismiss() }
    }
  }

  private var symbol: String {
    switch feedback.tone {
    case .done: "checkmark.circle"
    case .attention: "pause.circle"
    case .failed: "exclamationmark.triangle"
    }
  }

  private var tint: Color {
    switch feedback.tone {
    case .done: palette.signal
    case .attention: palette.amber
    case .failed: palette.red
    }
  }
}
