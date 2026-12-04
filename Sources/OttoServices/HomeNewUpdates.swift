import Combine
import Foundation
import OttoModels

// Home's "New updates" box: the daily brief's updates and the Proactive Engine's ranked
// "Otto noticed…" suggestions in one list, plus the Watching pill's status and sources.
// The pure parts (merging, badges, the header summary, source rows) are static so they can be
// tested without a view; `HomeNewUpdatesModel` is the live, observable side for SwiftUI.

public enum HomeNewUpdates {
  /// Brief item IDs that stand for a proactive suggestion carry this prefix.
  public static let idPrefix = "proactive:"
  /// The origin proactive rows carry, so menus can tell them from brief items.
  public static let origin = BriefItemOrigin.agent("otto-proactive")

  /// The row a suggestion becomes. Urgent maps to NEEDS YOU; normal and low to FYI.
  public static func item(for suggestion: ProactiveSuggestion) -> BriefItem {
    var action: BriefAction?
    if case .openURL(let url) = suggestion.proposedAction { action = .openURL(url) }
    let reason = suggestion.reason.trimmingCharacters(in: .whitespacesAndNewlines)
    return BriefItem(
      id: idPrefix + suggestion.id.uuidString, kind: .update, title: suggestion.title,
      reason: reason.isEmpty ? nil : reason, source: sourceLabel(suggestion),
      time: suggestion.createdAt, needsYou: needsYou(suggestion), projectID: suggestion.projectID,
      origin: origin, action: action, createdAt: suggestion.createdAt)
  }

  public static func needsYou(_ suggestion: ProactiveSuggestion) -> Bool {
    suggestion.urgency == .urgent
  }

  /// "GitHub · acme/api", with the project in front when the source does not already name it.
  static func sourceLabel(_ suggestion: ProactiveSuggestion) -> String {
    let source = suggestion.source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let project = suggestion.projectName?.trimmingCharacters(in: .whitespacesAndNewlines),
      !project.isEmpty, !source.localizedCaseInsensitiveContains(project)
    else { return source.isEmpty ? "Otto noticed" : source }
    return source.isEmpty ? project : "\(project) · \(source)"
  }

  /// The suggestion a row stands for, or nil for an ordinary brief item.
  public static func suggestionID(for item: BriefItem) -> UUID? {
    guard item.id.hasPrefix(idPrefix) else { return nil }
    return UUID(uuidString: String(item.id.dropFirst(idPrefix.count)))
  }

  /// Brief updates and pending suggestions as one list. The same thing never shows twice: a
  /// suggestion whose title or link matches a brief update replaces it (it carries the
  /// learning actions), keeping NEEDS YOU if either side had it. NEEDS YOU rows come first;
  /// otherwise brief order, then the engine's ranking, is kept.
  public static func merge(briefUpdates: [BriefItem], suggestions: [ProactiveSuggestion])
    -> [BriefItem]
  {
    var seenSuggestions = Set<UUID>()
    var proactive: [BriefItem] = []
    for suggestion in suggestions where suggestion.status == .pending {
      guard seenSuggestions.insert(suggestion.id).inserted else { continue }
      let row = item(for: suggestion)
      guard !proactive.contains(where: { sameThing($0, row) }) else { continue }
      proactive.append(row)
    }
    var brief: [BriefItem] = []
    for update in briefUpdates {
      if let index = proactive.firstIndex(where: { sameThing($0, update) }) {
        proactive[index].needsYou = proactive[index].needsYou || update.needsYou
        continue
      }
      guard !brief.contains(where: { $0.id == update.id || sameThing($0, update) }) else {
        continue
      }
      brief.append(update)
    }
    let all = brief + proactive
    return all.filter(\.needsYou) + all.filter { !$0.needsYou }
  }

  static func sameThing(_ lhs: BriefItem, _ rhs: BriefItem) -> Bool {
    if case .openURL(let left) = lhs.action, case .openURL(let right) = rhs.action,
      normalizedURL(left) == normalizedURL(right)
    {
      return true
    }
    let left = normalizedTitle(lhs.title)
    let right = normalizedTitle(rhs.title)
    if !left.isEmpty && left == right { return true }
    // An urgent suggestion pushed through notify.user also lands on Home as
    // "Otto noticed: <title>" (cut to the notification's length): the same thing.
    let (leftPush, leftCore) = pushTitle(left)
    let (rightPush, rightCore) = pushTitle(right)
    guard leftPush != rightPush else { return false }
    let pushed = leftPush ? leftCore : rightCore
    let plain = leftPush ? right : left
    return pushed.count >= 12 && (plain == pushed || plain.hasPrefix(pushed))
  }

  static let pushTitlePrefix = "otto noticed "

  /// Whether a normalized title is a pushed one, and the title without the prefix.
  static func pushTitle(_ normalized: String) -> (Bool, String) {
    guard normalized.hasPrefix(pushTitlePrefix) else { return (false, normalized) }
    return (true, String(normalized.dropFirst(pushTitlePrefix.count)))
  }

  static func normalizedTitle(_ title: String) -> String {
    title.lowercased().unicodeScalars
      .split { !CharacterSet.alphanumerics.contains($0) }
      .map { String(String.UnicodeScalarView($0)) }
      .joined(separator: " ")
  }

  static func normalizedURL(_ url: String) -> String {
    var value = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    while value.hasSuffix("/") { value.removeLast() }
    return value
  }

  // MARK: Header

  /// What the Watching pill says.
  public struct Summary: Equatable, Sendable {
    public enum State: Equatable, Sendable {
      case watching
      case paused(until: Date)
      case off
    }

    public var state: State
    /// Sources Otto is reading right now.
    public var watchingCount: Int

    public var isActive: Bool { state == .watching }
    /// `Watching · 3`, or `Paused` when snoozed or switched off.
    public var label: String {
      isActive ? "Watching · \(watchingCount)" : "Paused"
    }
  }

  /// What the Watching popover says while "Check now" runs.
  public static func checkingLine(sources: Int) -> String {
    switch sources {
    case 0: return "Checking…"
    case 1: return "Checking 1 source…"
    default: return "Checking \(sources) sources…"
    }
  }

  public static func summary(
    policy: ProactiveWatchPolicy, sources: [ProactiveSourceStatus], now: Date
  ) -> Summary {
    let count = sources.filter { $0.state == .enabled }.count
    if !policy.proactiveEnabled { return Summary(state: .off, watchingCount: count) }
    if let until = policy.pausedUntil, until > now {
      return Summary(state: .paused(until: until), watchingCount: count)
    }
    return Summary(state: .watching, watchingCount: count)
  }

  // MARK: Sources

  /// One row of the popover's source list.
  public struct SourceRow: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var kind: String
    public var isOn: Bool
    /// False for sources Otto cannot read: they show their reason instead of a switch.
    public var isToggleable: Bool
    /// The short reason a source is unavailable or failing, if any.
    public var detail: String?
    public var lastCheckedAt: Date?
  }

  public struct SourceGroups: Equatable, Sendable {
    /// On this Mac and the projects' own repositories: watched by default.
    public var local: [SourceRow]
    /// Mail, calendar, chat and other feeds: watched by default (v2.2), each can be turned off.
    public var connected: [SourceRow]
    /// Tools that are not feeds, and connections Otto cannot read: informational only, kept
    /// out of the main list (a collapsed "Other tools" section).
    public var other: [SourceRow]

    public init(local: [SourceRow], connected: [SourceRow], other: [SourceRow] = []) {
      self.local = local
      self.connected = connected
      self.other = other
    }
  }

  /// `problems` are plain-English notes from a toggle that did not work, by source key; they
  /// show on that row only, never in New updates.
  public static func sourceGroups(
    _ statuses: [ProactiveSourceStatus], problems: [String: String] = [:]
  ) -> SourceGroups {
    var local: [SourceRow] = []
    var connected: [SourceRow] = []
    var other: [SourceRow] = []
    for status in statuses {
      let toggleable = status.state != .unavailable && status.state != .notAFeed
      let detail: String? =
        if let problem = problems[status.sourceKey] {
          problem
        } else if toggleable {
          status.state == .enabled ? plainSourceProblem(status.lastError) : nil
        } else {
          status.note.map { ProactiveSanitizer.clean($0, limit: 120) }
            ?? (status.state == .notAFeed
              ? "A tool, not a feed, so there’s nothing to watch." : "Otto can’t read this yet.")
        }
      let row = SourceRow(
        id: status.sourceKey, name: status.name, kind: status.kind,
        isOn: status.state == .enabled, isToggleable: toggleable, detail: detail,
        lastCheckedAt: status.lastCheckedAt)
      if status.category != .external {
        local.append(row)
      } else if toggleable {
        connected.append(row)
      } else {
        other.append(row)
      }
    }
    func ordered(_ rows: [SourceRow]) -> [SourceRow] {
      rows.sorted {
        if $0.isToggleable != $1.isToggleable { return $0.isToggleable }
        return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    }
    return SourceGroups(local: ordered(local), connected: ordered(connected), other: ordered(other))
  }

  /// The tallest the Watching popover's source list grows before it scrolls.
  public static let sourcesListMaxHeight: Double = 380

  /// A first guess at the source list's height, used before SwiftUI has measured it so the
  /// popover opens near its real size instead of collapsing. `other` rows count only when
  /// that section is expanded; its header always shows.
  public static func estimatedSourcesListHeight(_ groups: SourceGroups, showsOther: Bool) -> Double
  {
    let sections = [groups.local, groups.connected, groups.other].filter { !$0.isEmpty }.count
    guard sections > 0 else { return 24 }
    let rows = groups.local.count + groups.connected.count + (showsOther ? groups.other.count : 0)
    return max(120, Double(rows) * 44 + Double(sections) * 34)
  }

  /// The height the popover gives its source list: the measured content height when known,
  /// otherwise the estimate, never more than `sourcesListMaxHeight` (beyond that it scrolls).
  public static func sourcesListHeight(measured: Double?, estimate: Double) -> Double {
    let natural = measured.flatMap { $0 > 0 ? $0 : nil } ?? estimate
    return min(natural, sourcesListMaxHeight)
  }

  /// A watcher's last error as one calm, plain-English line, or nil when there is none.
  /// Technical text (codes, tool names, argument lists) never reaches the person.
  public static func plainSourceProblem(_ raw: String?) -> String? {
    guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    // Otto's own line for a failed MCP read already names the source in plain English.
    if ProactiveMCPErrorPayload.isPlainMessage(raw) {
      return ProactiveSanitizer.clean(raw, limit: 120)
    }
    let error = raw.lowercased()
    if (error.contains("rate") && error.contains("limit")) || error.contains("429") {
      return "Busy right now. Otto will try again later."
    }
    if [
      "token", "expired", "reconnect", "unauthor", "401", "403", "sign in", "sign-in",
      "permission", "inactive", "invalid_auth", "not_authed", "revoked", "forbidden",
    ].contains(where: error.contains) {
      return "Needs reconnecting before Otto can check it."
    }
    if error.contains("no longer configured") || error.contains("no longer available") {
      return "This isn’t set up anymore."
    }
    if error.contains("in time") || error.contains("timed out") {
      return "Didn’t answer in time. Otto will try again."
    }
    return "Otto couldn’t check this last time. It will try again."
  }

  /// What a failed toggle says on its row: plain English, never the raw error.
  public static func plainToggleProblem(_ error: Error, turningOn: Bool) -> String {
    if let check = error as? ProactiveCheckError {
      let message = check.message
      // Otto's own sentences for this case are already written for people.
      if message.contains("not a feed") || message.contains("couldn’t open") {
        return ProactiveSanitizer.clean(message, limit: 160)
      }
    }
    if let mcp = error as? ProactiveMCPError {
      switch mcp {
      case .timedOut, .launchFailed, .transport, .insecureURL:
        return "Otto couldn’t reach this tool. It will try again later."
      default:
        break
      }
    }
    return turningOn
      ? "Otto couldn’t turn this on just now. Try again in a moment."
      : "Otto couldn’t turn this off just now. Try again in a moment."
  }

  /// The prompt a new session starts with when a suggestion has no agent of its own.
  public static func handoffPrompt(for suggestion: ProactiveSuggestion, actionPrompt: String)
    -> String
  {
    var lines = ["From Otto’s New updates: \(suggestion.title)"]
    let reason = suggestion.reason.trimmingCharacters(in: .whitespacesAndNewlines)
    if !reason.isEmpty { lines.append("Why: \(reason)") }
    lines.append("Source: \(sourceLabel(suggestion))")
    lines.append("")
    lines.append(actionPrompt)
    lines.append("")
    lines.append("Ask me before sending, replying, posting or changing anything.")
    return lines.joined(separator: "\n")
  }
}

/// Short feedback shown under New updates after an action.
public struct HomeNewUpdatesFeedback: Equatable, Sendable {
  public enum Tone: Equatable, Sendable {
    case done
    case attention
    case failed
  }

  public var message: String
  public var tone: Tone

  public init(_ message: String, tone: Tone) {
    self.message = message
    self.tone = tone
  }
}

/// The result of the last "Check now", shown inside the Watching popover until the next check.
public struct HomeCheckSummary: Equatable, Sendable {
  public enum Outcome: Equatable, Sendable {
    /// Sources were read: how many, how many updates were new, how many could not be read.
    case checked(sources: Int, new: Int, failed: Int)
    /// Watching is paused or switched off, so nothing was read.
    case paused
    /// Watching is on but no source is turned on.
    case noSources
  }

  public var outcome: Outcome
  public var checkedAt: Date
  /// Sources still reading when Check now's deadline passed. They are tried again later.
  public var unfinished: Int

  public init(outcome: Outcome, checkedAt: Date, unfinished: Int = 0) {
    self.outcome = outcome
    self.checkedAt = checkedAt
    self.unfinished = unfinished
  }

  public init(report: ProactiveCycleReport) {
    let at = report.checkedAt ?? report.ranAt
    if !report.active {
      self.init(outcome: .paused, checkedAt: at)
    } else if report.watchersChecked == 0, report.watchersSkipped == 0 {
      self.init(outcome: .noSources, checkedAt: at)
    } else {
      self.init(
        outcome: .checked(
          sources: report.watchersChecked, new: report.suggestionsAdded + report.merged,
          failed: report.watchersFailed),
        checkedAt: at, unfinished: report.watchersSkipped)
    }
  }

  /// One plain line: `Checked 4 sources · 2 new · 16:24 · 1 couldn’t be read`.
  public func message(timeZone: TimeZone = .current, locale: Locale = .current) -> String {
    switch outcome {
    case .paused:
      return "Watching is paused"
    case .noSources:
      return "No sources turned on to check"
    case .checked(let sources, let new, let failed):
      var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
      style.timeZone = timeZone
      var parts = [
        "Checked \(sources) \(sources == 1 ? "source" : "sources")", "\(new) new",
        checkedAt.formatted(style),
      ]
      if failed > 0 { parts.append("\(failed) couldn’t be read") }
      if unfinished > 0 { parts.append("\(unfinished) took too long") }
      return parts.joined(separator: " · ")
    }
  }

  /// True when something needs a look (a source failed, or nothing could be checked).
  public var needsAttention: Bool {
    switch outcome {
    case .paused, .noSources: return true
    case .checked(_, _, let failed): return failed > 0
    }
  }
}

/// What the view should do after "Work on this".
public enum HomeProactiveHandoff: Equatable, Sendable {
  /// The prompt went to a running agent; open it.
  case openAgent(UUID)
  /// Start a session (or ask the chosen bot) with this prompt.
  case startSession(prompt: String)
  /// Nothing more to do (for example, a routine was created instead).
  case none
}

/// The live New updates state for Home: pending suggestions, the watch policy and sources.
/// It refreshes whenever the Proactive runtime reports a change and after every action.
@MainActor
public final class HomeNewUpdatesModel: ObservableObject {
  @Published public private(set) var suggestions: [ProactiveSuggestion] = []
  @Published public private(set) var policy = ProactiveWatchPolicy()
  @Published public private(set) var sources: [ProactiveSourceStatus] = []
  @Published public private(set) var checking = false
  /// The last "Check now" result. It stays in the Watching popover until the next check.
  @Published public private(set) var lastCheck: HomeCheckSummary?
  /// Source keys with a toggle in flight.
  @Published public private(set) var busySources: Set<String> = []
  /// Plain-English notes from toggles that did not work, shown on their row in Watching only.
  @Published public private(set) var sourceProblems: [String: String] = [:]
  @Published public var feedback: HomeNewUpdatesFeedback?

  public var clock: () -> Date = { .now }
  private weak var services: ApplicationServices?
  private var subscription: AnyCancellable?
  private var refreshTask: Task<Void, Never>?

  init(services: ApplicationServices) {
    self.services = services
  }

  /// Starts listening for Proactive changes and loads once. Safe to call repeatedly.
  public func start() {
    guard subscription == nil, let services else { return }
    subscription = services.proactive.changes
      .sink { [weak self] in self?.scheduleRefresh() }
    Task { await refresh(includingSources: true) }
  }

  private func scheduleRefresh() {
    refreshTask?.cancel()
    refreshTask = Task { [weak self] in
      // Coalesce bursts (a cycle plus a policy write) into one read.
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled else { return }
      await self?.refresh(includingSources: false)
    }
  }

  /// Re-reads suggestions and the policy; sources too when asked (they list connections).
  public func refresh(includingSources: Bool = false) async {
    guard let services else { return }
    let now = clock()
    let ranked = await services.rankedProactiveSuggestions(now: now)
    let policy = await services.proactive.policy.policy
    if ranked != suggestions { suggestions = ranked }
    if policy != self.policy { self.policy = policy }
    if includingSources { await refreshSources() }
  }

  public func refreshSources() async {
    guard let services else { return }
    let statuses = await services.proactiveSourcesStatus()
    if statuses != sources { sources = statuses }
  }

  /// Brief updates and suggestions as the rows New updates shows.
  public func updates(merging briefUpdates: [BriefItem]) -> [BriefItem] {
    HomeNewUpdates.merge(briefUpdates: briefUpdates, suggestions: suggestions)
  }

  public var summary: HomeNewUpdates.Summary {
    HomeNewUpdates.summary(policy: policy, sources: sources, now: clock())
  }

  public var sourceGroups: HomeNewUpdates.SourceGroups {
    HomeNewUpdates.sourceGroups(sources, problems: sourceProblems)
  }

  public func suggestion(for item: BriefItem) -> ProactiveSuggestion? {
    guard let id = HomeNewUpdates.suggestionID(for: item) else { return nil }
    return suggestions.first { $0.id == id }
  }

  // MARK: Row actions

  /// "Work on this": accepts the suggestion and says how to hand it on. A suggestion that
  /// proposes a routine becomes one instead.
  public func workOn(_ item: BriefItem) async -> HomeProactiveHandoff {
    guard let services, let id = HomeNewUpdates.suggestionID(for: item) else { return .none }
    let suggestion = suggestions.first { $0.id == id }
    if case .createRoutine = suggestion?.proposedAction {
      await makeRoutine(item)
      return .none
    }
    do {
      let outcome = try await services.acceptProactiveSuggestion(id: id, now: clock())
      await refresh()
      switch outcome {
      case .dispatched(let agentID):
        feedback = HomeNewUpdatesFeedback("Handed to the agent it named.", tone: .done)
        return .openAgent(agentID)
      case .readyToRun(let prompt, _):
        guard let suggestion else { return .startSession(prompt: prompt) }
        return .startSession(
          prompt: HomeNewUpdates.handoffPrompt(for: suggestion, actionPrompt: prompt))
      case .openURL(let url):
        let base =
          suggestion
          ?? ProactiveSuggestion(
            title: item.title, reason: item.reason ?? "", source: item.source ?? "",
            proposedAction: .openURL(url))
        return .startSession(
          prompt: HomeNewUpdates.handoffPrompt(
            for: base,
            actionPrompt:
              "Link: \(url)\nLook into this, work out what is needed and propose next steps or a draft."
          ))
      case .routineProposed:
        return .none
      }
    } catch {
      fail(error)
      return .none
    }
  }

  /// "Not useful — remove": dismisses it, mutes similar noise and archives an unconfirmed
  /// project pulse it fed.
  public func notUseful(_ item: BriefItem) async {
    guard let services, let id = HomeNewUpdates.suggestionID(for: item) else { return }
    suggestions.removeAll { $0.id == id }
    do {
      try await services.dismissProactiveSuggestion(id: id, suppressSimilar: true, now: clock())
      feedback = HomeNewUpdatesFeedback(
        "Removed. Otto won’t raise things like this again.", tone: .done)
    } catch {
      fail(error)
    }
    await refresh()
  }

  /// "Always do this": turns the suggestion into a routine. Preflight may save it paused.
  public func makeRoutine(_ item: BriefItem) async {
    guard let services, let id = HomeNewUpdates.suggestionID(for: item) else { return }
    do {
      let promotion = try await services.promoteProactiveSuggestionToRoutine(id: id, now: clock())
      feedback = Self.feedback(for: promotion)
    } catch {
      fail(error)
    }
    await refresh()
  }

  static func feedback(for promotion: ProactiveRoutinePromotion) -> HomeNewUpdatesFeedback {
    let name = promotion.routine.name
    if promotion.enabled {
      return HomeNewUpdatesFeedback("Routine “\(name)” created and live.", tone: .done)
    }
    let reason = promotion.preflight.missing.first.map { ": \($0)" } ?? ""
    return HomeNewUpdatesFeedback(
      "Routine “\(name)” saved paused until it’s set up\(reason). Finish it in Automations.",
      tone: .attention)
  }

  // MARK: Watching

  public func setWatching(_ enabled: Bool) async {
    guard let services else { return }
    do {
      policy = try await services.setProactiveGlobalEnabled(enabled)
      if enabled, policy.pausedUntil != nil {
        policy = try await services.pauseProactive(until: nil)
      }
    } catch {
      fail(error)
    }
  }

  /// Pauses for two hours, or resumes when already paused.
  public func togglePause() async {
    guard let services else { return }
    let paused = policy.pausedUntil.map { $0 > clock() } ?? false
    do {
      policy = try await services.pauseProactive(
        until: paused ? nil : clock().addingTimeInterval(2 * 60 * 60))
    } catch {
      fail(error)
    }
  }

  /// "Check now": reads every enabled source without blocking the UI, then refreshes the
  /// suggestions and the popover's source rows and records a summary the popover keeps.
  public func checkNow() async {
    guard let services, !checking else { return }
    checking = true
    defer { checking = false }
    let report = await services.proactive.checkNow()
    await refresh(includingSources: true)
    let check = HomeCheckSummary(report: report)
    lastCheck = check
    feedback = Self.feedback(for: check)
  }

  /// The line under New updates after a check: new updates, or a problem worth a look.
  static func feedback(for check: HomeCheckSummary) -> HomeNewUpdatesFeedback {
    switch check.outcome {
    case .paused:
      return HomeNewUpdatesFeedback("Watching is paused, so nothing was checked.", tone: .attention)
    case .noSources:
      return HomeNewUpdatesFeedback(
        "No sources are turned on, so nothing was checked. Pick some in Watching.",
        tone: .attention)
    case .checked(let sources, let new, let failed):
      let read = "Checked \(sources) \(sources == 1 ? "source" : "sources")"
      if new > 0 {
        let updates = new == 1 ? "1 new update" : "\(new) new updates"
        let problem = failed > 0 ? " \(failed) couldn’t be read." : ""
        return HomeNewUpdatesFeedback("\(updates).\(problem)", tone: .done)
      }
      if failed > 0 {
        let which = failed == 1 ? "1 source couldn’t" : "\(failed) sources couldn’t"
        return HomeNewUpdatesFeedback(
          "\(which) be read. See Watching for details.", tone: .attention)
      }
      return HomeNewUpdatesFeedback("\(read). Nothing new.", tone: .done)
    }
  }

  /// Turns one source on (the person's choice) or off (their permanent opt-out). A problem
  /// stays on that source's row in Watching; New updates only ever shows real updates.
  public func setSource(_ key: String, on: Bool) async {
    guard let services, !busySources.contains(key) else { return }
    busySources.insert(key)
    defer { busySources.remove(key) }
    do {
      if on {
        _ = try await services.enableProactiveSource(sourceKey: key)
      } else {
        _ = try await services.disableProactiveSource(sourceKey: key)
      }
      sourceProblems[key] = nil
    } catch {
      sourceProblems[key] = HomeNewUpdates.plainToggleProblem(error, turningOn: on)
    }
    await refresh(includingSources: true)
  }

  private func fail(_ error: Error) {
    let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
    feedback = HomeNewUpdatesFeedback(
      String(ProactiveSanitizer.clean(message, limit: 200)), tone: .failed)
  }
}

extension ApplicationServices {
  /// Home's New updates model for this workspace, created on first use.
  public var homeNewUpdates: HomeNewUpdatesModel {
    if let homeNewUpdatesStorage { return homeNewUpdatesStorage }
    let model = HomeNewUpdatesModel(services: self)
    homeNewUpdatesStorage = model
    return model
  }
}
