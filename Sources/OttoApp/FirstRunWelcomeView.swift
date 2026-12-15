import AppKit
import OttoApplicationTools
import OttoMemory
import OttoModels
import OttoRuntime
import OttoServices
import SwiftUI

/// UserDefaults keys for the first-run welcome, Home's Getting started card and the tour.
enum FirstRunPreferences {
  /// What the user asked to be called on the welcome screen; Home greets them with it.
  static let preferredName = "otto.user.preferredName"
  /// Set when someone finishes the new welcome, so the Getting started card only appears for
  /// people who came through it, not for everyone already using Otto.
  static let gettingStartedActive = "otto.gettingStarted.active"
  static let gettingStartedDismissed = "otto.gettingStarted.dismissed"
  /// The starter agent hired on the welcome screen, named in the checklist.
  static let starterBotID = "otto.gettingStarted.botID"
  /// Preferred default provider picked during "Connect your plan".
  static let defaultProvider = "otto.onboarding.defaultProvider"
  /// Saved onboarding step so macOS Quit & Reopen (after granting Screen Recording) resumes here.
  static let resumeStep = "otto.onboarding.resumeStep"
  static let voiceCommandUsed = "otto.onboarding.voiceCommandUsed"
  static let tourCompleted = "otto.tour.home.completed"

  static var preferredFirstName: String? {
    let saved = UserDefaults.standard.string(forKey: preferredName)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let saved, !saved.isEmpty { return saved }
    return nil
  }
}

/// What the welcome flow hands back to Home when it finishes.
struct FirstRunResult {
  var hiredBot: AgentProfile?
  var firstTask: String?
}

/// 3-step first-run onboarding inspired by OpenBot's calm, high-contrast flow:
/// 1. Welcome -> 2. Connect your plan -> 3. Computer Use permissions.
struct FirstRunWelcomeView: View {
  @Environment(\.ottoPalette) private var palette
  @Environment(\.openSettings) private var openSettings
  @Environment(\.ottoMotion) private var motion
  @ObservedObject var services: ApplicationServices
  let complete: (FirstRunResult) -> Void

  private enum Step: Int, CaseIterable {
    case welcome, plan, computerUse
  }

  @State private var step: Step = .welcome
  @State private var availability: [AgentProviderInfo] = []
  @State private var loadingProviders = true
  @State private var selectedProvider: AgentProvider = .codex
  @State private var showingMoreProviders = false
  @State private var copiedProvider: AgentProvider?
  @State private var errorMessage: String?
  @StateObject private var desktopControl = DesktopControlSetupModel()

  private let useSnapshotProviders: Bool

  /// `startStep` and `knownProviders` let snapshot tests render a step without a live runtime.
  init(
    services: ApplicationServices, startStep: Int? = nil,
    knownProviders: [AgentProviderInfo]? = nil,
    complete: @escaping (FirstRunResult) -> Void
  ) {
    self.services = services
    self.complete = complete
    let initialRaw: Int
    if let startStep {
      initialRaw = startStep
    } else if knownProviders == nil,
      let saved = UserDefaults.standard.object(forKey: FirstRunPreferences.resumeStep) as? Int
    {
      initialRaw = saved
    } else {
      initialRaw = 0
    }
    let resolvedStep = Step(rawValue: initialRaw) ?? .welcome
    _step = State(initialValue: resolvedStep)
    if let knownProviders {
      _availability = State(initialValue: knownProviders)
      _loadingProviders = State(initialValue: false)
      self.useSnapshotProviders = true
      if let initial = Self.defaultSelection(from: knownProviders) {
        _selectedProvider = State(initialValue: initial)
      }
    } else {
      self.useSnapshotProviders = false
    }
  }

  var body: some View {
    ZStack {
      Color(red: 0.085, green: 0.088, blue: 0.095)
        .opacity(0.96)
        .ignoresSafeArea()
      ScrollView {
        VStack(spacing: 0) {
          progressDots
            .padding(.bottom, 26)

          Group {
            switch step {
            case .welcome: welcomeStep
            case .plan: planStep
            case .computerUse: computerUseStep
            }
          }
          .transition(.opacity)

          if let errorMessage {
            Text(errorMessage)
              .font(.ottoDisplay(12))
              .foregroundStyle(palette.red)
              .padding(.top, 14)
          }
        }
        .frame(maxWidth: 740)
        .padding(.horizontal, 36)
        .padding(.vertical, 52)
        .frame(maxWidth: .infinity, minHeight: 0)
      }
      .scrollIndicators(.hidden)
    }
    .foregroundStyle(.white)
    .preferredColorScheme(.dark)
    .animation(motion.enter(.moderate), value: step)
    .accessibilityIdentifier("onboarding.sheet")
    .task {
      if loadingProviders { await loadProviders() }
      await desktopControl.refresh()
    }
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in
      guard !useSnapshotProviders else { return }
      Task {
        if step == .plan { await loadProviders() }
        if step == .computerUse { await desktopControl.refresh() }
      }
    }
    .sheet(isPresented: $showingMoreProviders) {
      moreProvidersSheet
    }
  }

  // MARK: - Progress Dots

  private var progressDots: some View {
    HStack(spacing: 8) {
      ForEach(Step.allCases, id: \.self) { item in
        let active = item == step
        Capsule()
          .fill(active ? Color.white : Color.white.opacity(0.28))
          .frame(width: active ? 22 : 6, height: 6)
          .animation(.easeInOut(duration: 0.2), value: step)
      }
    }
    .accessibilityElement()
    .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
  }

  // MARK: - Step 1: Welcome

  private var welcomeStep: some View {
    VStack(spacing: 0) {
      OttoFace(size: 64)
        .padding(.bottom, 18)

      Text("Welcome to Otto")
        .font(.ottoDisplay(34).weight(.semibold))
        .tracking(-0.5)
        .accessibilityIdentifier("onboarding.title")

      Text("A team of AI agents that works for you.")
        .font(.ottoDisplay(15))
        .foregroundStyle(Color.white.opacity(0.62))
        .padding(.top, 8)

      HStack(alignment: .top, spacing: 12) {
        welcomeCard(
          number: 1, title: "Ask", symbol: "text.cursor",
          detail: "Type or say what you need from Home. Talk to Otto anytime with ⌃⌥Space.")
        welcomeCard(
          number: 2, title: "Agents do the work", symbol: "person.2",
          detail:
            "Hire agents for ongoing jobs. They run on a schedule and remember what they learn."
        )
        welcomeCard(
          number: 3, title: "Hear back on Home", symbol: "sunrise",
          detail:
            "Results, your morning brief, and anything that needs a decision come back to Home.")
      }
      .frame(maxWidth: 640)
      .padding(.top, 28)

      VStack(spacing: 12) {
        primaryPillButton("Get started") { go(.plan) }
          .accessibilityIdentifier("onboarding.get-started")

        Label(
          "Everything stays on this Mac unless you choose a cloud service.", systemImage: "lock"
        )
        .font(.ottoDisplay(12))
        .foregroundStyle(Color.white.opacity(0.45))
        .padding(.top, 6)
      }
      .padding(.top, 32)
    }
  }

  private func welcomeCard(number: Int, title: String, symbol: String, detail: String) -> some View
  {
    VStack(alignment: .leading, spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(palette.signal)
        .frame(width: 34, height: 34)
        .background(palette.signal.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
      Text("\(number) · \(title)")
        .font(.ottoDisplay(14).weight(.semibold))
        .foregroundStyle(.white)
      Text(detail)
        .font(.ottoDisplay(12))
        .foregroundStyle(Color.white.opacity(0.58))
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
    .overlay(
      RoundedRectangle(cornerRadius: 14)
        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
    )
  }

  // MARK: - Step 2: Connect your plan

  private var planStep: some View {
    VStack(spacing: 0) {
      Text("Pick your AI plan")
        .font(.ottoDisplay(34).weight(.semibold))
        .tracking(-0.5)
        .accessibilityIdentifier("onboarding.plan-title")

      Text("Connect once and every Otto agent can use it.")
        .font(.ottoDisplay(15))
        .foregroundStyle(Color.white.opacity(0.62))
        .padding(.top, 8)

      VStack(alignment: .leading, spacing: 10) {
        Text("Your AI providers")
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(Color.white.opacity(0.88))

        if loadingProviders {
          HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(services.isOnline ? "Scanning installed AI plans…" : "Starting Otto…")
              .font(.ottoDisplay(13))
              .foregroundStyle(Color.white.opacity(0.6))
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(18)
          .background(cardBackground, in: RoundedRectangle(cornerRadius: 14))
          .overlay(
            RoundedRectangle(cornerRadius: 14)
              .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
          )
        } else {
          VStack(spacing: 0) {
            ForEach(Array(visiblePlanProviders.enumerated()), id: \.element.provider) {
              index, info in
              planProviderRow(info)
              if index < visiblePlanProviders.count - 1 {
                Divider()
                  .overlay(Color.white.opacity(0.07))
                  .padding(.horizontal, 14)
              }
            }
          }
          .background(cardBackground, in: RoundedRectangle(cornerRadius: 14))
          .overlay(
            RoundedRectangle(cornerRadius: 14)
              .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
          )
        }

        HStack(alignment: .center, spacing: 10) {
          Text("Each agent can use a different model later.")
            .font(.ottoDisplay(12))
            .foregroundStyle(Color.white.opacity(0.5))

          Spacer(minLength: 8)

          if !hiddenPlanProviders.isEmpty {
            Button {
              showingMoreProviders = true
            } label: {
              HStack(spacing: 6) {
                HStack(spacing: -4) {
                  ForEach(hiddenPlanProviders.prefix(2), id: \.provider) { info in
                    AgentProviderLogo(provider: info.provider, size: 12, color: .white)
                      .frame(width: 20, height: 20)
                      .background(Color.white.opacity(0.12), in: Circle())
                      .overlay(Circle().strokeBorder(Color.black.opacity(0.5), lineWidth: 1))
                  }
                }
                Text("More providers")
                  .font(.ottoDisplay(13).weight(.medium))
                  .foregroundStyle(Color.white.opacity(0.84))
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("onboarding.more-providers")
          }
        }
        .padding(.top, 2)
      }
      .frame(width: 500)
      .overlay(alignment: .bottomTrailing) {
        if !hiddenPlanProviders.isEmpty {
          moreProvidersCallout
            .offset(x: 162, y: 12)
        }
      }
      .padding(.top, 28)

      VStack(spacing: 12) {
        primaryPillButton("Next") {
          saveSelectedProvider()
          go(.computerUse)
        }
        .accessibilityIdentifier("onboarding.plan-next")

        secondaryPillButton("Back") { go(.welcome) }

        Button("Start with free local models") {
          selectedProvider = .openCode
          saveSelectedProvider()
          go(.computerUse)
        }
        .buttonStyle(.plain)
        .font(.ottoDisplay(13).weight(.medium))
        .foregroundStyle(Color.white.opacity(0.55))
        .padding(.top, 8)
        .accessibilityIdentifier("onboarding.use-free-models")
      }
      .padding(.top, 30)
    }
  }

  private var moreProvidersCallout: some View {
    VStack(alignment: .trailing, spacing: 4) {
      VStack(alignment: .center, spacing: 1) {
        Text("Using another tool?")
          .font(.ottoDisplay(12).weight(.semibold))
          .foregroundStyle(Color(red: 0.48, green: 0.56, blue: 0.98))
        Text("Browse all providers")
          .font(.ottoDisplay(11.5))
          .foregroundStyle(Color.white.opacity(0.55))
      }
      CurvedPointerArrow()
        .stroke(
          Color(red: 0.48, green: 0.56, blue: 0.98).opacity(0.85),
          style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
        )
        .frame(width: 78, height: 34)
        .offset(x: -36)
    }
    .allowsHitTesting(false)
  }

  private func planProviderRow(_ info: AgentProviderInfo) -> some View {
    let selected = selectedProvider == info.provider
    let status = providerStatus(for: info)
    return HStack(spacing: 12) {
      Button {
        selectedProvider = info.provider
      } label: {
        HStack(spacing: 12) {
          ZStack {
            Circle()
              .strokeBorder(
                selected ? Color.white : Color.white.opacity(0.32),
                lineWidth: 1.5
              )
              .frame(width: 17, height: 17)
            if selected {
              Circle()
                .fill(Color.white)
                .frame(width: 8, height: 8)
            }
          }

          AgentProviderLogo(provider: info.provider, size: 20, color: .white)
            .frame(width: 26, height: 26)

          VStack(alignment: .leading, spacing: 2) {
            Text(Self.planDisplayName(for: info.provider))
              .font(.ottoDisplay(14).weight(.semibold))
              .foregroundStyle(.white)
            Text(providerSubtitle(for: info))
              .font(.ottoDisplay(12))
              .foregroundStyle(Color.white.opacity(0.5))
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Spacer(minLength: 8)

      statusBadge(status)

      Button(status.actionLabel) {
        selectedProvider = info.provider
        openSettings()
      }
      .buttonStyle(.plain)
      .font(.ottoDisplay(12.5).weight(.medium))
      .foregroundStyle(.white)
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
      .overlay(
        RoundedRectangle(cornerRadius: 8)
          .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
      )

      Menu {
        Button("Refresh status") {
          Task { await loadProviders() }
        }
        Button("Manage accounts in Settings…") {
          openSettings()
        }
        if let remediation = info.remediation, !remediation.isEmpty {
          Divider()
          Button(copiedProvider == info.provider ? "Copied setup instructions" : "Copy setup note")
          {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(remediation, forType: .string)
            copiedProvider = info.provider
          }
        }
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Color.white.opacity(0.55))
          .frame(width: 24, height: 24)
          .contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 13)
    .background(selected ? Color.white.opacity(0.03) : Color.clear)
  }

  private enum PlanStatus {
    case connected
    case updateAvailable
    case notInstalled

    var label: String {
      switch self {
      case .connected: "Connected"
      case .updateAvailable: "Update available"
      case .notInstalled: "Not installed"
      }
    }

    var actionLabel: String {
      switch self {
      case .connected, .updateAvailable: "Reconnect"
      case .notInstalled: "Connect"
      }
    }

    var foreground: Color {
      switch self {
      case .connected: Color(red: 0.31, green: 0.85, blue: 0.55)
      case .updateAvailable: Color(red: 0.96, green: 0.67, blue: 0.25)
      case .notInstalled: Color.white.opacity(0.55)
      }
    }

    var background: Color {
      switch self {
      case .connected: Color(red: 0.12, green: 0.34, blue: 0.22).opacity(0.75)
      case .updateAvailable: Color(red: 0.42, green: 0.26, blue: 0.08).opacity(0.78)
      case .notInstalled: Color.white.opacity(0.08)
      }
    }
  }

  private func providerStatus(for info: AgentProviderInfo) -> PlanStatus {
    if info.installed, info.compatibility == .supported { return .connected }
    if info.installed { return .updateAvailable }
    return .notInstalled
  }

  private func statusBadge(_ status: PlanStatus) -> some View {
    Text(status.label)
      .font(.ottoDisplay(12).weight(.medium))
      .foregroundStyle(status.foreground)
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(status.background, in: Capsule())
  }

  private func providerSubtitle(for info: AgentProviderInfo) -> String {
    if info.provider.supportsProviderAccounts,
      let account = services.providerAccounts.account(
        id: services.providerAccounts.defaultAccountID)
    {
      return account.name
    }
    if let version = info.version, !version.isEmpty {
      return version.hasPrefix("v") ? version : "v\(version)"
    }
    if info.installed, info.compatibility == .supported {
      return "Ready on this Mac"
    }
    if info.installed {
      return info.compatibilityDetail ?? "Update recommended"
    }
    return "Not set up yet"
  }

  static func rankProviders(_ availability: [AgentProviderInfo]) -> [AgentProviderInfo] {
    let popularOrder: [AgentProvider] = [
      .codex, .claudeCode, .pi, .antigravity, .cursor, .openCode, .grok, .kimi, .hermes, .openAI,
    ]
    let filtered = availability.filter { $0.provider != .shell }
    return filtered.sorted { lhs, rhs in
      let lRank = providerTierRank(lhs)
      let rRank = providerTierRank(rhs)
      if lRank != rRank { return lRank < rRank }
      let lPop = popularOrder.firstIndex(of: lhs.provider) ?? popularOrder.count
      let rPop = popularOrder.firstIndex(of: rhs.provider) ?? popularOrder.count
      return lPop < rPop
    }
  }

  private static func providerTierRank(_ info: AgentProviderInfo) -> Int {
    if info.installed, info.compatibility == .supported { return 0 }
    if info.installed { return 1 }
    if [.codex, .claudeCode, .pi].contains(info.provider) { return 2 }
    return 3
  }

  private var rankedProviders: [AgentProviderInfo] {
    Self.rankProviders(availability)
  }

  private var visiblePlanProviders: [AgentProviderInfo] {
    let topThree = Array(rankedProviders.prefix(3))
    if topThree.contains(where: { $0.provider == selectedProvider }) {
      return topThree
    }
    if let selected = rankedProviders.first(where: { $0.provider == selectedProvider }) {
      return [selected] + topThree.prefix(2)
    }
    return topThree
  }

  private var hiddenPlanProviders: [AgentProviderInfo] {
    let visibleIDs = Set(visiblePlanProviders.map(\.provider))
    return rankedProviders.filter { !visibleIDs.contains($0.provider) }
  }

  private var moreProvidersSheet: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("More AI providers")
            .font(.ottoDisplay(18).weight(.semibold))
          Text("Pick any provider installed on this Mac or set one up in Settings.")
            .font(.ottoDisplay(12.5))
            .foregroundStyle(Color.white.opacity(0.6))
        }
        Spacer()
        Button("Done") { showingMoreProviders = false }
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .padding(.horizontal, 14)
          .padding(.vertical, 6)
          .background(Color.white.opacity(0.12), in: Capsule())
      }

      ScrollView {
        VStack(spacing: 0) {
          ForEach(Array(hiddenPlanProviders.enumerated()), id: \.element.provider) { index, info in
            planProviderRow(info)
            if index < hiddenPlanProviders.count - 1 {
              Divider()
                .overlay(Color.white.opacity(0.07))
                .padding(.horizontal, 14)
            }
          }
        }
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
          RoundedRectangle(cornerRadius: 14)
            .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
        )

        if !desktopControl.screenRecording {
          Text(
            "macOS will ask to reopen Otto after Screen Recording — you’ll land right back here."
          )
          .font(.ottoDisplay(12))
          .foregroundStyle(Color.white.opacity(0.48))
          .padding(.top, 2)
        }
      }
      .frame(maxHeight: 360)
    }
    .padding(22)
    .frame(width: 540)
    .background(Color(red: 0.1, green: 0.105, blue: 0.115))
    .foregroundStyle(.white)
  }

  // MARK: - Step 3: Computer Use Permissions

  private var computerUseStep: some View {
    VStack(spacing: 0) {
      Text("Let Otto work in your apps")
        .font(.ottoDisplay(34).weight(.semibold))
        .tracking(-0.5)
        .multilineTextAlignment(.center)
        .accessibilityIdentifier("onboarding.computer-title")

      ComputerUseIllustrationView()
        .padding(.top, 26)

      VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .center, spacing: 12) {
          VStack(alignment: .leading, spacing: 3) {
            Text("Desktop access")
              .font(.ottoDisplay(14).weight(.semibold))
              .foregroundStyle(.white)
            Text("Give Otto permission to view windows and act when you approve.")
              .font(.ottoDisplay(12.5))
              .foregroundStyle(Color.white.opacity(0.55))
          }
          Spacer()
          Button {
            Task { await desktopControl.refresh() }
          } label: {
            Label("Check again", systemImage: "arrow.clockwise")
              .font(.ottoDisplay(12.5).weight(.medium))
              .foregroundStyle(Color.white.opacity(0.88))
              .padding(.horizontal, 12)
              .padding(.vertical, 7)
              .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
              .overlay(
                RoundedRectangle(cornerRadius: 9)
                  .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
              )
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("onboarding.check-permissions")
        }

        VStack(spacing: 0) {
          permissionRow(
            symbol: "display",
            title: "Screen Recording",
            detail: "Lets Otto see open windows when needed.",
            granted: desktopControl.screenRecording
          ) {
            Task { await desktopControl.requestScreenRecording() }
          }

          Divider()
            .overlay(Color.white.opacity(0.07))
            .padding(.horizontal, 16)

          permissionRow(
            symbol: "cursorarrow",
            title: "Accessibility",
            detail: "Lets Otto click buttons and type in apps.",
            granted: desktopControl.accessibility
          ) {
            Task { await desktopControl.requestAccessibility() }
          }
        }
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
          RoundedRectangle(cornerRadius: 14)
            .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
        )

        if !desktopControl.screenRecording {
          Text(
            "macOS will ask to reopen Otto after Screen Recording — you’ll land right back here."
          )
          .font(.ottoDisplay(12))
          .foregroundStyle(Color.white.opacity(0.48))
          .padding(.top, 2)
        }
      }
      .frame(width: 520)
      .padding(.top, 24)

      VStack(spacing: 12) {
        primaryPillButton("Open Otto") {
          finishOnboarding()
        }
        .accessibilityIdentifier("onboarding.enter-workspace")

        secondaryPillButton("Back") { go(.plan) }
      }
      .padding(.top, 28)
    }
  }

  private func permissionRow(
    symbol: String, title: String, detail: String, granted: Bool, action: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 14) {
      Image(systemName: symbol)
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(Color(red: 0.34, green: 0.62, blue: 1.0))
        .frame(width: 36, height: 36)
        .background(
          Color(red: 0.14, green: 0.28, blue: 0.48).opacity(0.55),
          in: RoundedRectangle(cornerRadius: 9))

      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.ottoDisplay(14).weight(.semibold))
          .foregroundStyle(.white)
        Text(detail)
          .font(.ottoDisplay(12.5))
          .foregroundStyle(Color.white.opacity(0.52))
      }

      Spacer(minLength: 12)

      if granted {
        Label("Granted", systemImage: "checkmark")
          .font(.ottoDisplay(12.5).weight(.semibold))
          .foregroundStyle(Color(red: 0.31, green: 0.85, blue: 0.55))
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(
            Color(red: 0.12, green: 0.34, blue: 0.22).opacity(0.75),
            in: RoundedRectangle(cornerRadius: 8))
      } else {
        Button("Grant", action: action)
          .buttonStyle(.plain)
          .font(.ottoDisplay(13).weight(.semibold))
          .foregroundStyle(.white)
          .padding(.horizontal, 18)
          .padding(.vertical, 7)
          .background(
            Color(red: 0.16, green: 0.48, blue: 0.98),
            in: RoundedRectangle(cornerRadius: 9))
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
  }

  // MARK: - Shared Controls

  private var cardBackground: Color {
    Color.white.opacity(0.045)
  }

  private func primaryPillButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.ottoDisplay(15).weight(.semibold))
        .foregroundStyle(Color(red: 0.08, green: 0.085, blue: 0.095))
        .frame(width: 320, height: 46)
        .background(Color.white.opacity(0.95), in: Capsule())
    }
    .buttonStyle(.plain)
    .keyboardShortcut(.defaultAction)
  }

  private func secondaryPillButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .font(.ottoDisplay(15).weight(.medium))
        .foregroundStyle(Color.white.opacity(0.86))
        .frame(width: 320, height: 46)
        .background(Color.white.opacity(0.065), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }
    .buttonStyle(.plain)
  }

  // MARK: - Actions & Helpers

  private func go(_ target: Step) {
    errorMessage = nil
    step = target
    if !useSnapshotProviders {
      UserDefaults.standard.set(target.rawValue, forKey: FirstRunPreferences.resumeStep)
    }
  }

  private func saveSelectedProvider() {
    UserDefaults.standard.set(
      selectedProvider.rawValue, forKey: FirstRunPreferences.defaultProvider)
  }

  private func finishOnboarding() {
    saveSelectedProvider()
    UserDefaults.standard.removeObject(forKey: FirstRunPreferences.resumeStep)
    complete(FirstRunResult(hiredBot: nil, firstTask: nil))
  }

  private func loadProviders() async {
    let deadline = ContinuousClock.now + .seconds(8)
    while !services.isOnline, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    do {
      let fetched = try await services.providerAvailability()
      availability = fetched
      if loadingProviders, let initial = Self.defaultSelection(from: fetched) {
        selectedProvider = initial
      }
    } catch {
      availability = []
    }
    loadingProviders = false
  }

  static func defaultSelection(from providers: [AgentProviderInfo]) -> AgentProvider? {
    let ready = providers.filter { $0.installed && $0.compatibility == .supported }
    for preferred in [AgentProvider.codex, .claudeCode, .pi] {
      if ready.contains(where: { $0.provider == preferred }) { return preferred }
    }
    if let firstReady = ready.first { return firstReady.provider }
    if let firstInstalled = providers.first(where: { $0.installed && $0.provider != .shell }) {
      return firstInstalled.provider
    }
    return .codex
  }

  private static func planDisplayName(for provider: AgentProvider) -> String {
    switch provider {
    case .codex: "ChatGPT"
    case .claudeCode: "Claude"
    default: provider.rawValue
    }
  }
}

// MARK: - Illustrations & Shapes

private struct CurvedPointerArrow: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    let start = CGPoint(x: rect.maxX - 4, y: rect.minY + 4)
    let end = CGPoint(x: rect.minX + 6, y: rect.maxY - 6)
    path.move(to: start)
    path.addQuadCurve(
      to: end,
      control: CGPoint(x: rect.midX + 12, y: rect.maxY + 4))
    // Arrowhead
    path.move(to: CGPoint(x: end.x + 7, y: end.y - 4))
    path.addLine(to: end)
    path.addLine(to: CGPoint(x: end.x + 5, y: end.y + 6))
    return path
  }
}

/// Soft sky-blue macOS window preview showing Otto hovering with a cursor over an app window.
private struct ComputerUseIllustrationView: View {
  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .fill(
          LinearGradient(
            colors: [
              Color(red: 0.77, green: 0.87, blue: 0.99),
              Color(red: 0.45, green: 0.70, blue: 0.98),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing)
        )
        .overlay(
          LinearGradient(
            colors: [Color.white.opacity(0.28), Color.clear],
            startPoint: .topTrailing,
            endPoint: .bottomLeading
          )
          .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        )

      // Stylized macOS app window
      VStack(spacing: 0) {
        HStack(spacing: 6) {
          Circle().fill(Color(red: 0.99, green: 0.37, blue: 0.34)).frame(width: 9, height: 9)
          Circle().fill(Color(red: 0.99, green: 0.74, blue: 0.24)).frame(width: 9, height: 9)
          Circle().fill(Color(red: 0.18, green: 0.79, blue: 0.33)).frame(width: 9, height: 9)
          Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Color(red: 0.88, green: 0.89, blue: 0.91))

        HStack(spacing: 14) {
          RoundedRectangle(cornerRadius: 8)
            .fill(Color(red: 0.87, green: 0.88, blue: 0.90))
            .frame(width: 68, height: 84)

          VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 4)
              .fill(Color(red: 0.87, green: 0.88, blue: 0.90))
              .frame(height: 11)
            RoundedRectangle(cornerRadius: 4)
              .fill(Color(red: 0.83, green: 0.84, blue: 0.86))
              .frame(width: 112, height: 9)
            RoundedRectangle(cornerRadius: 4)
              .fill(Color(red: 0.83, green: 0.84, blue: 0.86))
              .frame(width: 132, height: 9)
            RoundedRectangle(cornerRadius: 4)
              .fill(Color(red: 0.87, green: 0.88, blue: 0.90))
              .frame(width: 92, height: 9)
          }
          Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.96, green: 0.965, blue: 0.975))
      }
      .frame(width: 256, height: 150)
      .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
      .shadow(color: Color.black.opacity(0.16), radius: 14, y: 8)

      // Otto mascot badge + crisp macOS cursor arrow floating over the top-right of the window
      ZStack(alignment: .topLeading) {
        OttoFace(size: 32)
          .padding(5)
          .background(
            Color(red: 0.95, green: 0.31, blue: 0.25),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
          )
          .shadow(color: Color.black.opacity(0.24), radius: 8, y: 4)
          .offset(x: 12, y: 18)

        Image(systemName: "cursorarrow")
          .font(.system(size: 22, weight: .bold))
          .foregroundStyle(.black)
          .shadow(color: .white.opacity(0.95), radius: 1.5)
      }
      .offset(x: 82, y: -34)
    }
    .frame(width: 374, height: 214)
  }
}
