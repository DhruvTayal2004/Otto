import Foundation
import OttoCore
import OttoSecurity
import OttoTools
import Testing

@testable import OttoServices

@MainActor
@Suite("Switching spaces and opening Settings by tool", .serialized)
struct ProfileSwitchTests {
  private func makeServices() throws -> (ApplicationServices, OttoProfileRegistry, URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: "switch-\(UUID())")
    let work = root.appending(path: "Work")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    let registry = OttoProfileRegistry(
      applicationSupport: root.appending(path: "support"), originalWorkspacePath: work.path)
    _ = try registry.create(
      name: "Yourfitnesshommie", symbol: "heart", folder: root.appending(path: "Fitness"))
    let services = ApplicationServices(
      store: CanvasStore(), secrets: InMemorySecretStore(), workspacePath: work.path,
      profiles: registry)
    return (services, registry, root)
  }

  private func call(
    _ services: ApplicationServices, _ name: String, _ input: JSONValue, _ context: ToolContext
  ) async throws -> JSONValue {
    try await services.registry.call(name: name, input: input, context: context)
  }

  @Test("Voice switches straight away, answers before the switch, and loose names match")
  func voiceSwitches() async throws {
    let (services, _, root) = try makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    await services.start()
    defer { services.stop() }
    var switched: [String] = []
    ApplicationServices.spaceSwitchHandler = { profile in switched.append(profile.name) }
    defer { ApplicationServices.spaceSwitchHandler = nil }

    let voice = ToolContext(actorID: "otto-voice", scopes: Set(ToolScope.allCases), source: .voice)
    let output = try await call(
      services, "profile.switch", try JSONValue.encode(ProfileSwitchInput(profile: "fitness")),
      voice
    ).decode(ProfileSwitchOutput.self)
    #expect(output.profile == "Yourfitnesshommie")
    #expect(!output.alreadyShowing)
    // The tool answered before the space changed, so a voice session running it hears back.
    #expect(switched.isEmpty)
    for _ in 0..<100 where switched.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    #expect(switched == ["Yourfitnesshommie"])

    let here = try await call(
      services, "profile.switch", try JSONValue.encode(ProfileSwitchInput(profile: "work")), voice
    ).decode(ProfileSwitchOutput.self)
    #expect(here.alreadyShowing)

    await #expect(throws: ToolRegistryError.self) {
      _ = try await call(
        services, "profile.switch", try JSONValue.encode(ProfileSwitchInput(profile: "Garden")),
        voice)
    }
  }

  @Test("An agent or automation needs the person's approval to switch spaces")
  func agentsAsk() async throws {
    let (services, _, root) = try makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    await services.start()
    defer { services.stop() }
    ApplicationServices.spaceSwitchHandler = { _ in }
    defer { ApplicationServices.spaceSwitchHandler = nil }
    let input = try JSONValue.encode(ProfileSwitchInput(profile: "Yourfitnesshommie"))

    for source in [ToolInvocationSource.agent, .automation] {
      let context = ToolContext(actorID: "bot", scopes: Set(ToolScope.allCases), source: source)
      await #expect(throws: ToolRegistryError.confirmationRequired("profile.switch")) {
        _ = try await call(services, "profile.switch", input, context)
      }
      var approved = context
      approved.confirmed = true
      let output = try await call(services, "profile.switch", input, approved)
        .decode(ProfileSwitchOutput.self)
      #expect(output.profile == "Yourfitnesshommie")
    }
  }

  @Test("Without the app's switcher the tool says so instead of pretending")
  func noSwitcher() async throws {
    let (services, _, root) = try makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    await services.start()
    defer { services.stop() }
    ApplicationServices.spaceSwitchHandler = nil
    let voice = ToolContext(actorID: "otto-voice", scopes: Set(ToolScope.allCases), source: .voice)
    await #expect(throws: ToolRegistryError.invalidInput("Otto cannot switch spaces from here.")) {
      _ = try await call(
        services, "profile.switch",
        try JSONValue.encode(ProfileSwitchInput(profile: "Yourfitnesshommie")), voice)
    }
  }

  @Test("Name matching prefers exact names and refuses ambiguous loose ones")
  func matching() throws {
    let (_, registry, root) = try makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try registry.create(name: "Fitness Clients", symbol: "star")
    let all = registry.profiles
    #expect(ApplicationServices.matchProfile("WORK", in: all)?.name == "Work")
    #expect(ApplicationServices.matchProfile("hommie", in: all)?.name == "Yourfitnesshommie")
    #expect(ApplicationServices.matchProfile("fitness", in: all) == nil)
    #expect(ApplicationServices.matchProfile("  ", in: all) == nil)
  }

  @Test("app.open shows a Settings page and rejects unknown ones")
  func openSettings() async throws {
    let (services, _, root) = try makeServices()
    defer { try? FileManager.default.removeItem(at: root) }
    await services.start()
    defer { services.stop() }
    let voice = ToolContext(actorID: "otto-voice", scopes: Set(ToolScope.allCases), source: .voice)
    let output = try await call(
      services, "app.open",
      try JSONValue.encode(AppOpenInput(place: "settings", section: "Desktop")), voice
    ).decode(AppOpenOutput.self)
    #expect(output.showing == "settings: desktop")
    #expect(services.placeNavigationRequest?.place == "settings")
    #expect(services.placeNavigationRequest?.settingsSection == "desktop")

    await #expect(throws: ToolRegistryError.self) {
      _ = try await call(
        services, "app.open",
        try JSONValue.encode(AppOpenInput(place: "settings", section: "Wallpaper")), voice)
    }
  }
}
