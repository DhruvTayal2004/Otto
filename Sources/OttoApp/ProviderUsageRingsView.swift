import AppKit
import CryptoKit
import OttoApplicationTools
import OttoModels
import OttoRuntime
import OttoServices
import SwiftUI

/// A single quota window (e.g. 5-hour or Weekly) rendered on a provider usage ring and popover.
struct ProviderUsageWindow: Identifiable, Equatable, Sendable {
  let id: String
  let label: String
  /// 0.0 (exhausted) ... 1.0 (full quota remaining).
  let remainingFraction: Double
  let resetsAt: Date?
  /// False when the provider has reported no quota reading. Such a window is drawn as an empty
  /// track and labelled as not reported, never as a full ring (issue #223).
  var reported: Bool = true

  /// A provider that is connected but has no quota reading (no usage API, or not fetched yet).
  static func unreported(id: String, label: String) -> ProviderUsageWindow {
    ProviderUsageWindow(
      id: id, label: label, remainingFraction: 0, resetsAt: nil, reported: false)
  }

  var remainingPercent: Int {
    max(0, min(100, Int((remainingFraction * 100).rounded())))
  }

  var ringColor: Color {
    if remainingFraction <= 0.15 { return Color(red: 0.94, green: 0.34, blue: 0.33) }
    if remainingFraction <= 0.35 { return Color(red: 0.96, green: 0.67, blue: 0.25) }
    return Color(red: 0.29, green: 0.85, blue: 0.51)
  }

  func formattedCountdown(now: Date = .now) -> String? {
    guard let resetsAt else { return nil }
    let seconds = max(0, Int(resetsAt.timeIntervalSince(now)))
    if seconds == 0 { return "now" }
    let days = seconds / 86_400
    let hours = (seconds % 86_400) / 3_600
    let minutes = (seconds % 3_600) / 60
    if days > 0 { return "\(days)d \(hours)h" }
    if hours > 0 { return "\(hours)h \(minutes)m" }
    return "\(max(1, minutes))m"
  }
}

struct ProviderUsageSummary: Identifiable, Equatable, Sendable {
  var id: AgentProvider { provider }
  let provider: AgentProvider
  let accountLabel: String?
  let windows: [ProviderUsageWindow]

  var displayName: String {
    switch provider {
    case .claudeCode: "Claude"
    case .codex: "ChatGPT"
    default: provider.rawValue
    }
  }
}

// MARK: - Live Proactive Quota Fetcher (Claude, ChatGPT/Codex, Antigravity)

@MainActor
final class ProviderLiveUsageStore: ObservableObject {
  static let shared = ProviderLiveUsageStore()

  @Published private(set) var readings: [AgentProvider: [ProviderUsageWindow]] = [:]
  private var lastFetchAt: Date = .distantPast
  private var fetchTask: Task<Void, Never>?

  /// `homes` holds the default Otto account's relocated provider homes (`CLAUDE_CONFIG_DIR`,
  /// `CODEX_HOME`). Otto runs the CLIs there, so their live login is there too, not in the
  /// Mac's default `~/.claude` / `~/.codex` (issue #223).
  func refreshIfStale(
    providers: [AgentProvider], homes: [AgentProvider: URL] = [:], force: Bool = false
  ) {
    if !force, Date().timeIntervalSince(lastFetchAt) < 90 { return }
    guard fetchTask == nil else { return }
    lastFetchAt = Date()
    let targets = providers
    fetchTask = Task {
      let fetched = await Self.fetchAll(providers: targets, homes: homes)
      for (provider, windows) in fetched where !windows.isEmpty {
        self.readings[provider] = windows
      }
      self.fetchTask = nil
    }
  }

  private nonisolated static func fetchAll(
    providers: [AgentProvider], homes: [AgentProvider: URL]
  ) async
    -> [AgentProvider: [ProviderUsageWindow]]
  {
    await withTaskGroup(of: (AgentProvider, [ProviderUsageWindow]).self) { group in
      for provider in providers {
        switch provider {
        case .claudeCode:
          group.addTask { (.claudeCode, await fetchClaudeUsage(home: homes[.claudeCode])) }
        case .codex:
          group.addTask { (.codex, await fetchCodexUsage(home: homes[.codex])) }
        case .antigravity:
          group.addTask { (.antigravity, await fetchAntigravityUsage()) }
        default:
          break
        }
      }
      var result: [AgentProvider: [ProviderUsageWindow]] = [:]
      for await (provider, windows) in group where !windows.isEmpty {
        result[provider] = windows
      }
      return result
    }
  }

  // MARK: Claude OAuth Usage

  private nonisolated static func fetchClaudeUsage(home: URL?) async -> [ProviderUsageWindow] {
    for token in readClaudeAccessTokens(home: home) {
      if let windows = await fetchClaudeUsage(token: token), !windows.isEmpty {
        return windows
      }
    }
    return []
  }

  private nonisolated static func fetchClaudeUsage(token: String) async -> [ProviderUsageWindow]? {
    guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else { return nil }
    var req = URLRequest(url: url)
    req.timeoutInterval = 10
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    req.setValue("claude-code/2.1.0", forHTTPHeaderField: "User-Agent")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    guard let (data, resp) = try? await URLSession.shared.data(for: req),
      resp.statusCode == 200,
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }

    var windows: [ProviderUsageWindow] = []
    if let weekly = parseClaudeWindow(
      json["seven_day"] as? [String: Any], id: "claude-weekly", label: "Weekly")
    {
      windows.append(weekly)
    }
    if let fiveHour = parseClaudeWindow(
      json["five_hour"] as? [String: Any], id: "claude-5h", label: "5-hour")
    {
      windows.append(fiveHour)
    }
    return windows
  }

  private nonisolated static func parseClaudeWindow(
    _ dict: [String: Any]?, id: String, label: String
  ) -> ProviderUsageWindow? {
    guard let dict else { return nil }
    let utilization: Double?
    if let num = dict["utilization"] as? Double {
      utilization = num
    } else if let num = dict["utilization"] as? Int {
      utilization = Double(num)
    } else {
      utilization = nil
    }
    guard let utilization else { return nil }
    let remaining = max(0, min(1, (100.0 - utilization) / 100.0))
    let resetsAt = (dict["resets_at"] as? String).flatMap(parseISO8601)
    return ProviderUsageWindow(
      id: id, label: label, remainingFraction: remaining, resetsAt: resetsAt)
  }

  /// Claude Code keeps the login for a relocated `CLAUDE_CONFIG_DIR` in its own keychain item,
  /// named after the first eight hex digits of the directory path's SHA-256.
  nonisolated static func claudeKeychainService(configDirectory path: String) -> String {
    let digest = SHA256.hash(data: Data(path.utf8))
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    return "Claude Code-credentials-" + hex.prefix(8)
  }

  private nonisolated static func readClaudeAccessTokens(home: URL?) -> [String] {
    var tokens: [String] = []
    // 0. The default Otto account's own login, which is what Otto's Claude sessions use.
    if let home {
      let service = claudeKeychainService(configDirectory: home.path)
      if let output = runQuickCommand(
        "/usr/bin/security", ["find-generic-password", "-s", service, "-w"]),
        let data = output.data(using: .utf8),
        let token = extractClaudeToken(from: data)
      {
        tokens.append(token)
      }
      if let data = try? Data(contentsOf: home.appendingPathComponent(".credentials.json")),
        let token = extractClaudeToken(from: data), !tokens.contains(token)
      {
        tokens.append(token)
      }
    }
    // 1. Prefer macOS Keychain ("Claude Code-credentials") — freshest token managed by Claude Code.
    if let output = runQuickCommand(
      "/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    ),
      let data = output.data(using: .utf8),
      let token = extractClaudeToken(from: data), !tokens.contains(token)
    {
      tokens.append(token)
    }
    // 2. Fallback: ~/.claude/.credentials.json
    let credURL = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".claude/.credentials.json")
    if let data = try? Data(contentsOf: credURL),
      let token = extractClaudeToken(from: data),
      !tokens.contains(token)
    {
      tokens.append(token)
    }
    return tokens
  }

  private nonisolated static func extractClaudeToken(from data: Data) -> String? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    if let oauth = root["claudeAiOauth"] as? [String: Any],
      let token = oauth["accessToken"] as? String, !token.isEmpty
    {
      return token
    }
    if let token = root["accessToken"] as? String, !token.isEmpty {
      return token
    }
    return nil
  }

  // MARK: ChatGPT / Codex Usage

  private nonisolated static func fetchCodexUsage(home: URL?) async -> [ProviderUsageWindow] {
    let defaultAuth = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex/auth.json")
    let accountAuth = home?.appendingPathComponent("auth.json")
    guard
      let authData = accountAuth.flatMap({ try? Data(contentsOf: $0) })
        ?? (try? Data(contentsOf: defaultAuth)),
      let authJSON = try? JSONSerialization.jsonObject(with: authData) as? [String: Any],
      let tokens = authJSON["tokens"] as? [String: Any],
      let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty
    else { return [] }

    guard let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") else { return [] }
    var req = URLRequest(url: url)
    req.timeoutInterval = 10
    req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    req.setValue("codex-cli/0.114.0", forHTTPHeaderField: "User-Agent")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let accountID = tokens["account_id"] as? String, !accountID.isEmpty {
      req.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
    }
    guard let (data, resp) = try? await URLSession.shared.data(for: req),
      resp.statusCode == 200,
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let rateLimit = json["rate_limit"] as? [String: Any]
    else { return [] }

    var windows: [ProviderUsageWindow] = []
    if let secondary = parseCodexWindow(
      rateLimit["secondary_window"] as? [String: Any], fallbackID: "codex-weekly",
      fallbackLabel: "Weekly")
    {
      windows.append(secondary)
    }
    if let primary = parseCodexWindow(
      rateLimit["primary_window"] as? [String: Any], fallbackID: "codex-5h", fallbackLabel: "5-hour"
    ) {
      windows.append(primary)
    }
    return windows
  }

  private nonisolated static func parseCodexWindow(
    _ dict: [String: Any]?, fallbackID: String, fallbackLabel: String
  ) -> ProviderUsageWindow? {
    guard let dict else { return nil }
    let used: Double?
    if let num = dict["used_percent"] as? Double {
      used = num
    } else if let num = dict["used_percent"] as? Int {
      used = Double(num)
    } else {
      used = nil
    }
    guard let used else { return nil }
    let remaining = max(0, min(1, (100.0 - used) / 100.0))
    let resetsAt: Date?
    if let ts = dict["reset_at"] as? Double {
      resetsAt = Date(timeIntervalSince1970: ts)
    } else if let ts = dict["reset_at"] as? Int {
      resetsAt = Date(timeIntervalSince1970: Double(ts))
    } else {
      resetsAt = nil
    }
    let windowSecs = (dict["limit_window_seconds"] as? Int) ?? 0
    let label: String
    if windowSecs >= 86_400 * 6 {
      label = "Weekly"
    } else if windowSecs >= 86_400 {
      label = "Daily"
    } else if windowSecs > 0 {
      label = "\(max(1, windowSecs / 3600))-hour"
    } else {
      label = fallbackLabel
    }
    return ProviderUsageWindow(
      id: fallbackID, label: label, remainingFraction: remaining, resetsAt: resetsAt)
  }

  // MARK: Antigravity Usage (`agy usage --json`)

  private nonisolated static func fetchAntigravityUsage() async -> [ProviderUsageWindow] {
    let candidates = [
      "/opt/homebrew/bin/agy",
      "/usr/local/bin/agy",
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
    ]
    guard let exe = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
      let output = runQuickCommand(exe, ["usage", "--json"]),
      let data = output.data(using: .utf8),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let command = root["command"] as? [String: Any],
      let payload = command["data"] as? [String: Any],
      let groups = payload["groups"] as? [[String: Any]]
    else { return [] }

    var windows: [ProviderUsageWindow] = []
    for group in groups {
      guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
      for bucket in buckets {
        if (bucket["disabled"] as? Bool) == true { continue }
        guard let frac = bucket["remaining_fraction"] as? Double else { continue }
        let label =
          (bucket["window"] as? String)?.capitalized
          ?? (group["name"] as? String) ?? "Quota"
        let resetsAt = (bucket["reset_time"] as? String).flatMap(parseISO8601)
        windows.append(
          ProviderUsageWindow(
            id: "agy-\(windows.count)",
            label: label,
            remainingFraction: max(0, min(1, frac)),
            resetsAt: resetsAt
          )
        )
        if windows.count >= 2 { return windows }
      }
    }
    return windows
  }

  private nonisolated static func parseISO8601(_ string: String) -> Date? {
    let withFrac = ISO8601DateFormatter()
    withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFrac.date(from: string) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: string)
  }

  private nonisolated static func runQuickCommand(_ path: String, _ args: [String]) -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    let out = Pipe()
    proc.standardOutput = out
    proc.standardError = FileHandle.nullDevice
    proc.standardInput = FileHandle.nullDevice
    do {
      try proc.run()
    } catch {
      return nil
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// MARK: - Bottom-Left Rail Usage Rings

/// Bottom-left circular provider usage rings with hover-to-open Usage popover, inspired by OpenBot.
struct ProviderUsageRingsStrip: View {
  @ObservedObject var services: ApplicationServices
  @ObservedObject var limits: ProviderUsageLimitCenter
  @ObservedObject private var liveUsage = ProviderLiveUsageStore.shared
  var axis: Axis = .vertical

  @State private var installedProviders: [AgentProvider] = []
  @State private var activePopoverProvider: AgentProvider?
  @State private var hoveredProvider: AgentProvider?
  @State private var hoverTask: Task<Void, Never>?

  var body: some View {
    let entries = usageSummaries
    Group {
      if !entries.isEmpty {
        if axis == .vertical {
          VStack(spacing: 8) {
            ringItems(entries)
          }
        } else {
          HStack(spacing: 8) {
            ringItems(entries)
            Spacer(minLength: 0)
          }
        }
      }
    }
    .task {
      await refreshInstalledProviders()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in
      Task { await refreshInstalledProviders(forceUsage: true) }
    }
  }

  @ViewBuilder
  private func ringItems(_ entries: [ProviderUsageSummary]) -> some View {
    ForEach(entries) { entry in
      ProviderUsageRingButton(
        summary: entry,
        isPresented: Binding(
          get: { activePopoverProvider == entry.provider },
          set: { shown in
            if shown {
              activePopoverProvider = entry.provider
            } else if activePopoverProvider == entry.provider {
              activePopoverProvider = nil
            }
          }
        ),
        isHovered: hoveredProvider == entry.provider
      )
      .onHover { hovering in
        handleHover(provider: entry.provider, hovering: hovering)
      }
    }
  }

  private func handleHover(provider: AgentProvider, hovering: Bool) {
    hoverTask?.cancel()
    if hovering {
      hoveredProvider = provider
      liveUsage.refreshIfStale(providers: usageSummaries.map(\.provider), homes: accountHomes)
      hoverTask = Task {
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled else { return }
        activePopoverProvider = provider
      }
    } else {
      if hoveredProvider == provider { hoveredProvider = nil }
      hoverTask = Task {
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled else { return }
        if hoveredProvider == nil && activePopoverProvider == provider {
          activePopoverProvider = nil
        }
      }
    }
  }

  /// The default account's provider homes that exist on disk; empty when Otto uses the Mac's own
  /// logins.
  private var accountHomes: [AgentProvider: URL] {
    guard let accountID = services.providerAccounts.defaultAccountID else { return [:] }
    var homes: [AgentProvider: URL] = [:]
    for provider in [AgentProvider.claudeCode, .codex] {
      let home = services.providerAccounts.providerHome(accountID: accountID, provider: provider)
      if FileManager.default.fileExists(atPath: home.path) { homes[provider] = home }
    }
    return homes
  }

  private var usageSummaries: [ProviderUsageSummary] {
    let prioritized: [AgentProvider] = [
      .claudeCode, .codex, .antigravity, .pi, .cursor, .openCode, .grok, .kimi, .hermes,
    ]
    let fromProfiles = Set(services.agentProfiles.activeProfiles.map(\.provider))
    let now = Date.now
    let fromLimits = Set(
      limits.notices.values.compactMap { notice -> AgentProvider? in
        if let resetsAt = notice.limit.resetsAt, resetsAt <= now { return nil }
        return notice.limit.provider
      }
    )
    let known = Set(installedProviders).union(fromProfiles).union(fromLimits)
    let candidates = prioritized.filter { known.contains($0) }
    return candidates.prefix(5).map { buildSummary(for: $0) }
  }

  private func buildSummary(for provider: AgentProvider) -> ProviderUsageSummary {
    let matchingNotice = limits.activeNotice(for: provider)
    let accountName =
      matchingNotice?.accountName
      ?? (provider.supportsProviderAccounts
        ? services.providerAccounts.account(id: services.providerAccounts.defaultAccountID)?.name
        : nil)

    if let notice = matchingNotice {
      return ProviderUsageSummary(
        provider: provider,
        accountLabel: accountName,
        windows: [
          ProviderUsageWindow(
            id: "\(provider.rawValue)-limited",
            label: "Limit",
            remainingFraction: 0.0,
            resetsAt: notice.limit.resetsAt
          )
        ]
      )
    }

    if let live = liveUsage.readings[provider], !live.isEmpty {
      return ProviderUsageSummary(
        provider: provider,
        accountLabel: accountName,
        windows: live
      )
    }

    // Connected plan awaiting or without proactive quota API.
    return ProviderUsageSummary(
      provider: provider,
      accountLabel: accountName,
      windows: [
        .unreported(id: "\(provider.rawValue)-weekly", label: "Weekly")
      ]
    )
  }

  private func refreshInstalledProviders(forceUsage: Bool = false) async {
    limits.clearExpired()
    let deadline = ContinuousClock.now + .seconds(10)
    while !services.isOnline, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(150))
    }
    if let infos = try? await services.providerAvailability() {
      installedProviders =
        infos
        .filter { $0.installed && $0.provider != .shell }
        .map(\.provider)
    }
    liveUsage.refreshIfStale(
      providers: usageSummaries.map(\.provider), homes: accountHomes, force: forceUsage)
  }
}

struct ProviderUsageRingButton: View {
  let summary: ProviderUsageSummary
  @Binding var isPresented: Bool
  var isHovered: Bool = false

  var body: some View {
    let outer = summary.windows.first
    let inner = summary.windows.count > 1 ? summary.windows[1] : nil
    Button {
      isPresented.toggle()
    } label: {
      ZStack {
        Circle()
          .fill(Color.white.opacity(isHovered || isPresented ? 0.12 : 0.06))
          .frame(width: 32, height: 32)

        if let outer, !outer.reported {
          Circle()
            .stroke(Color.white.opacity(0.14), lineWidth: 2.4)
            .frame(width: 31, height: 31)
        } else if let outer {
          ringArc(
            fraction: outer.remainingFraction, color: outer.ringColor, diameter: 31, width: 2.4)
        }
        if let inner {
          ringArc(
            fraction: inner.remainingFraction, color: inner.ringColor, diameter: 24, width: 1.8)
        }

        AgentProviderLogo(provider: summary.provider, size: 15, color: .white)
      }
      .frame(width: 34, height: 34)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(summary.displayName) usage")
    .popover(isPresented: $isPresented, arrowEdge: .trailing) {
      ProviderUsagePopoverView(summary: summary)
    }
  }

  private func ringArc(fraction: Double, color: Color, diameter: CGFloat, width: CGFloat)
    -> some View
  {
    let clamped = max(0.02, min(0.97, fraction))
    return ZStack {
      Circle()
        .stroke(Color.white.opacity(0.14), lineWidth: width)
      Circle()
        .trim(from: 0.015, to: clamped)
        .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
        .rotationEffect(.degrees(-90))
    }
    .frame(width: diameter, height: diameter)
  }
}

/// Crisp dark Usage popover matching OpenBot's hover card (`Usage · Claude · Weekly [bar] 96% left 5d 11h`).
struct ProviderUsagePopoverView: View {
  let summary: ProviderUsageSummary
  var now: Date = .now

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 7) {
        Image(systemName: "gauge.with.dots.needle.33percent")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.white)
        Text("Usage")
          .font(.ottoDisplay(14).weight(.semibold))
          .foregroundStyle(.white)
        Spacer(minLength: 8)
        if let accountLabel = summary.accountLabel, !accountLabel.isEmpty {
          Text(accountLabel)
            .font(.ottoDisplay(11.5))
            .foregroundStyle(Color.white.opacity(0.48))
        }
      }

      HStack(spacing: 8) {
        AgentProviderLogo(provider: summary.provider, size: 15, color: .white)
        Text(summary.displayName)
          .font(.ottoDisplay(13.5).weight(.semibold))
          .foregroundStyle(.white)
      }

      VStack(alignment: .leading, spacing: 8) {
        ForEach(summary.windows) { window in
          HStack(spacing: 10) {
            Text(window.label)
              .font(.ottoDisplay(12.5))
              .foregroundStyle(Color.white.opacity(0.55))
              .frame(width: 48, alignment: .leading)

            if !window.reported {
              Text("Usage not reported")
                .font(.ottoDisplay(12.5))
                .foregroundStyle(Color.white.opacity(0.55))
                .fixedSize()
            } else {
              GeometryReader { geo in
                ZStack(alignment: .leading) {
                  Capsule()
                    .fill(Color.white.opacity(0.14))
                  Capsule()
                    .fill(
                      window.remainingFraction <= 0.15
                        ? window.ringColor : Color.white.opacity(0.92)
                    )
                    .frame(width: max(4, geo.size.width * max(0, min(1, window.remainingFraction))))
                }
              }
              .frame(width: 112, height: 5)

              Text("\(window.remainingPercent)% left")
                .font(.ottoDisplay(12.5).weight(.semibold))
                .foregroundStyle(.white)
                .fixedSize()

              if let countdown = window.formattedCountdown(now: now) {
                Text(countdown)
                  .font(.ottoDisplay(12))
                  .foregroundStyle(Color.white.opacity(0.48))
                  .fixedSize()
              }
            }
          }
        }
      }
    }
    .padding(16)
    .frame(minWidth: 296)
    .background(Color(red: 0.10, green: 0.105, blue: 0.115))
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
    )
    .preferredColorScheme(.dark)
  }
}
