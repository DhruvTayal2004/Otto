import Foundation
import OttoCore
import OttoModels
import OttoTools
import Testing

@testable import OttoServices

@MainActor
@Suite("Apps tools")
struct AppToolsTests {
  private let agent = ToolContext(
    actorID: "agent", scopes: [.canvasWrite, .canvasRead, .agentRead], source: .agent)

  private func makeServices(_ workspace: AppWorkspace) async -> ApplicationServices {
    let services = ApplicationServices(
      store: CanvasStore(), appLibrary: workspace.store(), workspacePath: workspace.root.path)
    await services.start()
    return services
  }

  private func call<Output: Decodable & Sendable>(
    _ services: ApplicationServices, _ name: String, _ input: some Encodable & Sendable,
    confirmed: Bool = false, as: Output.Type = AppDetailOutput.self
  ) async throws -> Output {
    var context = agent
    context.confirmed = confirmed
    return try await services.registry.call(
      name: name, input: try JSONValue.encode(input), context: context
    ).decode(Output.self)
  }

  @Test("Agents discover the apps tools, with read tools needing no confirmation")
  func definitions() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let services = await makeServices(workspace)
    defer { services.stop() }
    let definitions = await services.registry.definitions(for: agent)
    let byName = Dictionary(uniqueKeysWithValues: definitions.map { ($0.name, $0) })
    for name in ["apps.list", "apps.get", "apps.explore"] {
      let definition = try #require(byName[name])
      #expect(definition.riskLevel == .read)
      #expect(!definition.requiresConfirmation)
    }
    for name in ["apps.add", "apps.approve_run"] {
      #expect(try #require(byName[name]).requiresConfirmation)
    }
  }

  @Test("Adding asks the person first, then downloads and reports it as not approved to run")
  func addNeedsConfirmation() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let services = await makeServices(workspace)
    defer { services.stop() }

    await #expect(throws: ToolRegistryError.confirmationRequired("apps.add")) {
      try await call(services, "apps.add", AppAddInput(link: "https://github.com/acme/painter"))
    }
    #expect(services.appLibrary.apps.isEmpty)

    let added = try await call(
      services, "apps.add", AppAddInput(link: "https://github.com/acme/painter"), confirmed: true)
    #expect(added.status == "ready")
    #expect(added.runApproved == false)
    #expect(added.run == "npm start")
    #expect(added.guidance.contains("Do not run"))
    #expect(added.folder.hasSuffix(".otto/apps/github-acme-painter/repo"))

    let list = try await call(services, "apps.list", AppListInput(), as: AppListOutput.self)
    #expect(list.apps.map(\.app) == ["github-acme-painter"])
    #expect(list.apps.first?.capability == "imageGeneration")
    let videos = try await call(
      services, "apps.list", AppListInput(capability: "videoGeneration"), as: AppListOutput.self)
    #expect(videos.apps.isEmpty)
    await #expect(throws: ToolRegistryError.self) {
      try await call(
        services, "apps.list", AppListInput(capability: "games"), as: AppListOutput.self)
    }
  }

  @Test("Approval to run goes through the person, and apps.get reflects it")
  func approveRun() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let services = await makeServices(workspace)
    defer { services.stop() }
    try await services.appLibrary.add(link: "acme/painter")

    await #expect(throws: ToolRegistryError.confirmationRequired("apps.approve_run")) {
      try await call(services, "apps.approve_run", AppGetInput(app: "painter"))
    }
    #expect(try await call(services, "apps.get", AppGetInput(app: "painter")).runApproved == false)

    let approved = try await call(
      services, "apps.approve_run", AppGetInput(app: "acme/painter"), confirmed: true)
    #expect(approved.runApproved)
    #expect(approved.guidance.hasPrefix("Approved to run"))

    await #expect(throws: ToolRegistryError.self) {
      try await call(services, "apps.get", AppGetInput(app: "missing"))
    }
  }

  @Test("Launch prompts list downloaded apps with their approval")
  func promptLines() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let services = await makeServices(workspace)
    defer { services.stop() }
    #expect(services.appPromptLines().isEmpty)
    let app = try await services.appLibrary.add(link: "acme/painter")
    #expect(
      services.appPromptLines() == [
        "painter (github-acme-painter, image, not approved to run) — Paints pictures"
      ])
    try services.appLibrary.setRunApproved(true, for: app.id)
    #expect(services.appPromptLines().first?.contains("approved to run") == true)
    #expect(services.appPromptLines().first?.contains("not approved") == false)
  }

  @Test("Bad links come back as a plain explanation")
  func badLink() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let services = await makeServices(workspace)
    defer { services.stop() }
    await #expect(throws: ToolRegistryError.self) {
      try await call(
        services, "apps.add", AppAddInput(link: "https://gitlab.com/a/b"), confirmed: true)
    }
  }
}
