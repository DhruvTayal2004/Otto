import Foundation
import OttoModels
import OttoRuntime
import Testing

@testable import OttoServices

/// "Auto" automations: Otto picks the provider and a model sized to the task, routes around
/// providers that are out of quota or signed out, and moves a run to the next provider when its
/// provider gives out mid-run.
struct AutomationProviderRoutingTests {
  private func routine(
    _ instruction: String, target: String = Routine.autoProvider,
    delivery: RoutineDelivery = .canvas, model: String? = nil, permissionMode: String? = nil
  ) -> Routine {
    var routine = Routine(
      name: "Test", instruction: instruction,
      trigger: .schedule(cron: "0 8 * * *", intervalSeconds: nil),
      target: .spawnProvider(provider: target), permissionMode: permissionMode,
      delivery: delivery, model: model)
    routine.enabled = true
    return routine
  }

  // MARK: Judging the task

  @Test(arguments: [
    ("Summarise today's top three headlines", AutomationTaskTier.light),
    ("Check the weather in Delhi and give a short status", .light),
    ("Report how many unread emails I have", .light),
    ("Refactor the login code in the repo and open a pull request", .heavy),
    ("Research the top AEO agencies in India and write a report", .heavy),
    ("Open the website, log in to the dashboard and copy the numbers", .heavy),
    ("Draft a friendly reply to the latest customer email", .standard),
  ])
  func tierFollowsWhatTheTaskAsks(instruction: String, expected: AutomationTaskTier) {
    #expect(AutomationRouter.tier(for: routine(instruction)) == expected)
  }

  @Test func cardAndBriefRefreshesAreLightButLongOrPowerfulTasksAreNot() {
    #expect(
      AutomationRouter.tier(
        for: routine("What changed with my orders", delivery: .brief(profileID: nil)))
        == .light)
    #expect(
      AutomationRouter.tier(
        for: routine("Tell me what is new", delivery: .homeCard(cardID: UUID())))
        == .light)
    let long = String(repeating: "Look at each item carefully and note anything odd. ", count: 40)
    #expect(AutomationRouter.tier(for: routine(long, delivery: .brief(profileID: nil))) == .heavy)
    #expect(
      AutomationRouter.tier(
        for: routine("Give me a summary", permissionMode: RoutinePermissionPreflight.unrestricted))
        == .heavy)
  }

  @Test func wordsAreMatchedWholeSoReportIsNotRepo() {
    #expect(AutomationRouter.containsWord(of: ["repo"], in: "send the weekly report") == false)
    #expect(AutomationRouter.containsWord(of: ["code"], in: "decode the qr") == false)
    #expect(AutomationRouter.containsWord(of: ["repo"], in: "check the repo, then") == true)
  }

  @Test func lightTasksGetTheCheaperModelAndHeavyTheStronger() {
    #expect(AutomationRouter.model(for: .claudeCode, tier: .light) == ("haiku", "low"))
    #expect(AutomationRouter.model(for: .claudeCode, tier: .heavy).model == "opus")
    #expect(AutomationRouter.model(for: .codex, tier: .light).model == "gpt-5.4-mini")
    // Providers whose catalog depends on the account keep their own default.
    #expect(AutomationRouter.model(for: .openAI, tier: .light) == (nil, nil))
  }

  // MARK: Choosing providers

  @Test func autoFollowsTheGlobalOrderAndSkipsWhatIsNotInstalled() {
    let settings = AutomationRoutingSettings(providerOrder: [.codex, .claudeCode, .openCode])
    let plan = AutomationRouter.plan(
      for: routine("Summarise my inbox"), settings: settings,
      installed: [.claudeCode, .codex], health: [:])
    #expect(plan.map(\.provider) == [.codex, .claudeCode])
    #expect(plan.first?.model == "gpt-5.4-mini")
    #expect(plan.first?.note == "Light task · Codex · gpt-5.4-mini")
  }

  @Test func switchingThePrimaryProviderIsOneChange() {
    let base = AutomationRoutingSettings()
    let job = routine("Summarise my inbox")
    let installed: Set<AgentProvider> = [.claudeCode, .codex]
    #expect(
      AutomationRouter.plan(for: job, settings: base, installed: installed, health: [:])
        .first?.provider == .claudeCode)
    #expect(
      AutomationRouter.plan(
        for: job, settings: base.preferring(.codex), installed: installed, health: [:]
      ).first?.provider == .codex)
  }

  @Test func unhealthyProvidersGoLastAndTriedProvidersAreLeftOut() {
    let now = Date()
    let health: [AgentProvider: ProviderHealth] = [
      .claudeCode: ProviderHealth(
        provider: .claudeCode, problem: .outOfQuota, message: "limit", since: now,
        until: now.addingTimeInterval(3_600))
    ]
    let installed: Set<AgentProvider> = [.claudeCode, .codex, .openAI]
    var plan = AutomationRouter.plan(
      for: routine("Do it"), settings: AutomationRoutingSettings(), installed: installed,
      health: health, now: now)
    #expect(plan.map(\.provider) == [.codex, .openAI, .claudeCode])
    // Once the reset passes, it is first again.
    plan = AutomationRouter.plan(
      for: routine("Do it"), settings: AutomationRoutingSettings(), installed: installed,
      health: health, now: now.addingTimeInterval(7_200))
    #expect(plan.first?.provider == .claudeCode)
    plan = AutomationRouter.plan(
      for: routine("Do it"), settings: AutomationRoutingSettings(), installed: installed,
      health: [:], excluding: [.claudeCode, .codex])
    #expect(plan.map(\.provider) == [.openAI])
  }

  @Test func pinnedProviderKeepsItsModelAndFailsOverOnlyWhenAllowed() {
    let pinned = routine(
      "Fix the failing unit tests in the repo", target: "Codex", model: "gpt-5.6-sol")
    var settings = AutomationRoutingSettings()
    let installed: Set<AgentProvider> = [.claudeCode, .codex]
    let plan = AutomationRouter.plan(
      for: pinned, settings: settings, installed: installed, health: [:])
    #expect(plan.map(\.provider) == [.codex, .claudeCode])
    #expect(plan[0].model == "gpt-5.6-sol")
    // Without a pinned model it keeps the provider's default, exactly as before Auto existed.
    var unset = pinned
    unset.model = nil
    let first = AutomationRouter.plan(
      for: unset, settings: settings, installed: installed, health: [:])[0]
    #expect(first.provider == .codex && first.model == nil && first.effort == nil)
    // The pinned model belongs to Codex; Claude Code gets its own choice for a heavy task.
    #expect(plan[1].model == "opus")

    settings.failoverFixedProviders = false
    #expect(
      AutomationRouter.plan(for: pinned, settings: settings, installed: installed, health: [:])
        .map(\.provider) == [.codex])
  }

  @Test func smartModelsOffKeepsEachProvidersDefault() {
    let settings = AutomationRoutingSettings(smartModels: false)
    let plan = AutomationRouter.plan(
      for: routine("Summarise"), settings: settings, installed: [.claudeCode], health: [:])
    #expect(plan.first?.model == nil)
    #expect(plan.first?.effort == nil)
  }

  @Test func botsAndUnknownProvidersAreNotRouted() {
    var bot = routine("Summarise")
    bot.target = .spawnProfile(profileID: UUID())
    #expect(
      AutomationRouter.plan(
        for: bot, settings: AutomationRoutingSettings(), installed: [.claudeCode], health: [:]
      ).isEmpty)
    #expect(
      AutomationRouter.plan(
        for: routine("Summarise", target: "Nonsense"), settings: AutomationRoutingSettings(),
        installed: [.claudeCode], health: [:]
      ).isEmpty)
  }

  // MARK: Settings and records

  @Test func settingsRoundTripAndTolerateUnknownProviders() throws {
    let suite = "otto-routing-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(AutomationRoutingSettings.load(from: defaults) == AutomationRoutingSettings())

    let custom = AutomationRoutingSettings(
      providerOrder: [.codex, .codex, .shell, .claudeCode], smartModels: false)
    #expect(custom.providerOrder == [.codex, .claudeCode])
    custom.save(to: defaults)
    #expect(AutomationRoutingSettings.load(from: defaults) == custom)

    let future = #"{"providerOrder":["Codex","Some Future Tool","Claude Code"]}"#
    let decoded = try JSONDecoder().decode(
      AutomationRoutingSettings.self, from: Data(future.utf8))
    #expect(decoded.providerOrder == [.codex, .claudeCode])
    #expect(decoded.smartModels && decoded.failoverFixedProviders)
  }

  @Test func autoTargetAndOldRunHistoryDecode() throws {
    let auto = routine("Summarise")
    let data = try JSONEncoder().encode(auto)
    let decoded = try JSONDecoder().decode(Routine.self, from: data)
    #expect(decoded.usesAutoProvider)
    #expect(routine("x", target: "auto").usesAutoProvider)
    #expect(!routine("x", target: "Codex").usesAutoProvider)

    let json = """
      {"runID":"\(UUID())","routineID":"\(UUID())","triggerSummary":"every 60s",
      "firedAt":0,"outcome":"failed","collapsedMissedRuns":false}
      """
    let record = try JSONDecoder().decode(RoutineRunRecord.self, from: Data(json.utf8))
    #expect(record.provider == nil && record.model == nil)
    #expect(record.failoverOfRunID == nil && record.routingNote == nil)
  }

  // MARK: Spotting provider trouble

  @Test func providerProblemsAreToldApartFromOrdinaryFailures() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let quota = try #require(
      ProviderHealthCenter.problem(
        in: "Claude AI usage limit reached|\(Int(now.timeIntervalSince1970) + 3_600)",
        provider: .claudeCode, now: now))
    #expect(quota.problem == .outOfQuota)
    #expect(quota.until == now.addingTimeInterval(3_600))

    let rate = try #require(
      ProviderHealthCenter.problem(
        in: "Error: 429 Too Many Requests", provider: .openAI, now: now))
    #expect(rate.problem == .rateLimited)
    #expect(rate.until == now.addingTimeInterval(ProviderHealthCenter.rateLimitCooldown))

    let signedOut = try #require(
      ProviderHealthCenter.problem(
        in: "Invalid API key · Please run /login", provider: .claudeCode, now: now))
    #expect(signedOut.problem == .signedOut)
    #expect(signedOut.until == now.addingTimeInterval(ProviderHealthCenter.quotaCooldown))
    #expect(!signedOut.isActive(at: now.addingTimeInterval(86_400)))

    #expect(
      ProviderHealthCenter.problem(in: "The file was not found", provider: .codex) == nil)
    #expect(
      ProviderSignInProblem.detect(in: "Here is your summary of 3 emails.", provider: .codex)
        == nil)
  }

  @MainActor @Test func healthCenterClearsWhenARunWorks() {
    let center = ProviderHealthCenter()
    center.recordProblem(in: "You've hit your usage limit", provider: .claudeCode)
    #expect(center.activeProblems().map(\.provider) == [.claudeCode])
    center.clear(.claudeCode)
    #expect(center.activeProblems().isEmpty)
  }
}

/// The routine engine moves a run to the next provider when its provider gives out.
@Suite(.serialized)
struct AutomationFailoverEngineTests {
  @MainActor private final class Harness {
    let root: URL
    let store: RoutineStore
    let bus = OttoEventBus()
    /// Providers the launcher will refuse, as if every one of them had run out.
    var providers: [String] = ["Claude Code", "Codex", "OpenAI API"]
    var launches: [(node: UUID, provider: String, excluded: [String])] = []
    /// Agent nodes whose run ended because of their provider.
    var providerFailures: [UUID: RoutineProviderFailure] = [:]
    var results: [UUID: String] = [:]
    var delivered: [String] = []
    var engine: RoutineEngine!

    init() {
      root = FileManager.default.temporaryDirectory
        .appending(path: "otto-failover-\(UUID().uuidString)")
      store = RoutineStore(workspacePath: root.path)
      engine = RoutineEngine(
        store: store, eventBus: bus, tickSeconds: 3_600,
        launcher: { [unowned self] _, _, hints in
          guard
            let provider = self.providers.first(where: { !hints.excludedProviders.contains($0) })
          else { throw RoutineStoreError.invalid("No other provider could take this run") }
          let node = UUID()
          self.launches.append((node, provider, hints.excludedProviders))
          return RoutineLaunch(
            nodeID: node, provider: provider, model: "m-\(provider)",
            note: "Light task · \(provider)")
        },
        providerFailureProbe: { [unowned self] _, node, _ in self.providerFailures[node] },
        resultProvider: { [unowned self] node in self.results[node] },
        deliveryHandler: { [unowned self] _, _, result in self.delivered.append(result) },
        retryDelaySeconds: 0.05)
      engine.start()
    }

    func routine(_ name: String, after parent: Routine? = nil) throws -> Routine {
      var routine = Routine(
        name: name, instruction: "Do \(name)",
        trigger: .schedule(cron: "0 8 * * 1-5", intervalSeconds: nil),
        target: .spawnProvider(provider: Routine.autoProvider), enabled: true)
      if let parent { routine.chain(after: parent.id, when: .failed) }
      return try store.save(routine)
    }

    /// Ends the latest launch, as its provider running out.
    func providerGivesOut(completed: Bool = false, reason: String = "usage limit reached")
      async throws
    {
      let launch = try #require(launches.last)
      providerFailures[launch.node] = RoutineProviderFailure(
        provider: launch.provider, reason: reason, failOver: true)
      results[launch.node] = completed ? "You've hit your usage limit" : nil
      bus.publish(
        OttoEvent(type: completed ? .agentRunCompleted : .agentRunFailed, nodeID: launch.node))
      try await settle()
    }

    func finish(_ answer: String) async throws {
      let launch = try #require(launches.last)
      results[launch.node] = answer
      bus.publish(OttoEvent(type: .agentRunCompleted, nodeID: launch.node))
      try await settle()
    }

    func settle(_ milliseconds: Int = 300) async throws {
      for _ in 0..<(milliseconds / 10) {
        await Task.yield()
        try await Task.sleep(for: .milliseconds(10))
      }
    }

    func runs(_ routine: Routine) -> [RoutineRunRecord] {
      store.recentRuns(routineID: routine.id).filter { $0.outcome != .running }.reversed()
    }

    deinit { try? FileManager.default.removeItem(at: root) }
  }

  @MainActor @Test func runMovesToTheNextProviderAndRecordsWhy() async throws {
    let harness = Harness()
    defer { harness.engine.stop() }
    let routine = try harness.routine("Morning card")
    try await Task.sleep(for: .milliseconds(30))
    _ = try await harness.engine.fire(routine)
    // Claude Code ends "successfully" with its limit message as the answer.
    try await harness.providerGivesOut(completed: true)
    #expect(harness.launches.map(\.provider) == ["Claude Code", "Codex"])
    #expect(harness.launches[1].excluded == ["Claude Code"])
    #expect(harness.delivered.isEmpty)

    try await harness.finish("Three things need you today.")
    #expect(harness.delivered == ["Three things need you today."])
    let runs = harness.runs(routine)
    #expect(runs.count == 2)
    let first = try #require(runs.first)
    #expect(first.outcome == .failed)
    #expect(first.provider == "Claude Code")
    #expect(first.error == "Claude Code: usage limit reached")
    let second = try #require(runs.last)
    #expect(second.outcome == .completed)
    #expect(second.provider == "Codex" && second.model == "m-Codex")
    #expect(second.failoverOfRunID == first.runID)
    #expect(second.routingNote == "Claude Code hit its usage limit → Light task · Codex")
    // The attempt that moved on does not count against the automation.
    let saved = try #require(harness.store.routine(id: routine.id))
    #expect(saved.consecutiveFailures == 0)
    #expect(saved.lastSuccessfulRunAt != nil)
  }

  @MainActor @Test func whenEveryProviderIsSpentTheRunFailsOnceAndFailureStepsRun() async throws {
    let harness = Harness()
    defer { harness.engine.stop() }
    harness.providers = ["Claude Code", "Codex"]
    let routine = try harness.routine("Digest")
    let alert = try harness.routine("Alert me", after: routine)
    try await Task.sleep(for: .milliseconds(30))
    _ = try await harness.engine.fire(routine)
    try await harness.providerGivesOut()
    try await harness.providerGivesOut(reason: "Not logged in · Please run /login")
    // No third provider: the run ends, and nothing loops.
    #expect(harness.launches.prefix(2).map(\.provider) == ["Claude Code", "Codex"])
    let runs = harness.runs(routine)
    #expect(runs.last?.outcome == .failed)
    #expect(runs.last?.error?.contains("No other provider") == true)
    #expect(runs.last?.routingNote == "Codex is signed out")
    // Its on-failure step started once, as the third and last launch.
    #expect(harness.launches.count == 3)
    #expect(harness.store.recentRuns(routineID: alert.id).count == 1)
    let saved = try #require(harness.store.routine(id: routine.id))
    #expect(saved.consecutiveFailures == 1)
  }

  @MainActor @Test func ordinaryTaskFailuresDoNotChangeProvider() async throws {
    let harness = Harness()
    defer { harness.engine.stop() }
    let routine = try harness.routine("Poster")
    try await Task.sleep(for: .milliseconds(30))
    _ = try await harness.engine.fire(routine)
    let launch = try #require(harness.launches.last)
    harness.bus.publish(OttoEvent(type: .agentRunFailed, nodeID: launch.node))
    try await harness.settle()
    #expect(harness.launches.count == 1)
    #expect(harness.runs(routine).last?.outcome == .failed)
  }

  @MainActor @Test func providerFailureThatMayNotMoveIsNeverDelivered() async throws {
    let harness = Harness()
    defer { harness.engine.stop() }
    let routine = try harness.routine("Pinned")
    try await Task.sleep(for: .milliseconds(30))
    _ = try await harness.engine.fire(routine)
    let launch = try #require(harness.launches.last)
    harness.providerFailures[launch.node] = RoutineProviderFailure(
      provider: launch.provider, reason: "You've hit your usage limit", failOver: false)
    harness.results[launch.node] = "You've hit your usage limit"
    harness.bus.publish(OttoEvent(type: .agentRunCompleted, nodeID: launch.node))
    try await harness.settle()
    #expect(harness.launches.count == 1)
    #expect(harness.delivered.isEmpty)
    let run = try #require(harness.runs(routine).last)
    #expect(run.outcome == .failed)
    #expect(run.error == "Claude Code: You've hit your usage limit")
  }
}

/// Only the agent's own words decide that its provider is out or signed out.
struct ProviderProblemEvidenceTests {
  @Test func failedRunsIgnoreRawStreamLines() {
    var snapshot = AgentRuntimeSnapshot(
      id: UUID(), provider: .claudeCode, executionMode: .oneShotProvider, state: .failed,
      confidence: 1,
      output: #"{"type":"tool_result","content":"HTTP 401 Unauthorized: token expired"}"# + "\n")
    let evidence = ApplicationServices.providerProblemEvidence(snapshot) ?? ""
    #expect(ProviderHealthCenter.problem(in: evidence, provider: .claudeCode) == nil)

    snapshot.result = "Invalid API key · Please run /login"
    let signedOut = ApplicationServices.providerProblemEvidence(snapshot) ?? ""
    #expect(
      ProviderHealthCenter.problem(in: signedOut, provider: .claudeCode)?.problem == .signedOut)
  }
}
