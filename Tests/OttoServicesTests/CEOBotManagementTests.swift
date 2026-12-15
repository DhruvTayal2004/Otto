import Foundation
import OttoCore
import OttoModels
import OttoRuntime
import OttoSecurity
import Testing

@testable import OttoServices

@Suite("CEO bot management, roster awareness, and sidebar folders")
@MainActor
struct CEOBotManagementTests {
  private func makeServices() -> (ApplicationServices, URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let accounts = ProviderAccountStore(
      rootDirectory: root.appending(path: "accounts"),
      userHome: root.appending(path: "home"),
      secrets: InMemorySecretStore()
    )
    let store = CanvasStore()
    let services = ApplicationServices(
      store: store, providerAccounts: accounts, workspacePath: root.path
    )
    return (services, root)
  }

  @Test("bot.list exposes isCEO, role, folder, and provider/model; 'ceo' alias resolves to CEO")
  func botListAndCEOAlias() throws {
    let (services, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }

    let atlas = try services.createBot(
      BotCreationRequest(
        name: "Atlas",
        role: "CEO",
        responsibility: "Coordinate team and delegate goals",
        provider: .claudeCode,
        model: "claude-opus-4-6"
      )
    )
    try services.setCEO(profileID: atlas.id)

    let forge = try services.createBot(
      BotCreationRequest(
        name: "Forge",
        role: "Builder",
        responsibility: "Ship Swift features and fix bugs",
        provider: .codex,
        model: "gpt-5.3-codex"
      )
    )
    let devFolder = try services.sidebarSections.createSection(name: "Engineering")
    try services.sidebarSections.assignBot(forge.id, toSection: devFolder.id)

    let list = services.controlBotList()
    let atlasRow = try #require(list.bots.first { $0.profileID == atlas.id })
    let forgeRow = try #require(list.bots.first { $0.profileID == forge.id })

    #expect(atlasRow.isCEO == true)
    #expect(atlasRow.provider == AgentProvider.claudeCode.rawValue)
    #expect(atlasRow.model == "claude-opus-4-6")

    #expect(forgeRow.isCEO == false)
    #expect(forgeRow.role == "Builder")
    #expect(forgeRow.jobTitle == "Ship Swift features and fix bugs")
    #expect(forgeRow.folder == "Engineering")

    // Both "ceo" and "@ceo" resolve directly to Atlas across active profile lookup and bot.resolve_mention.
    #expect(try services.resolveActiveProfile(target: "ceo").id == atlas.id)
    #expect(try services.resolveActiveProfile(target: "@CEO").id == atlas.id)
    #expect(services.resolveMention("CEO").profileID == atlas.id)
    #expect(services.resolveMention("@ceo").profileID == atlas.id)
  }

  @Test("CEO brief includes every specialist's handle, role, folder, model, and management tools")
  func ceoBriefIncludesRosterAndTools() throws {
    let (services, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }

    let atlas = try services.createBot(
      BotCreationRequest(name: "Atlas", role: "CEO", responsibility: "Lead the team")
    )
    try services.setCEO(profileID: atlas.id)

    let scout = try services.createBot(
      BotCreationRequest(
        name: "Scout",
        role: "Research",
        responsibility: "Analyze competitors and summarize briefs",
        provider: .antigravity,
        model: "gemini-2.5-pro"
      )
    )
    let researchFolder = try services.sidebarSections.createSection(name: "Research")
    try services.sidebarSections.assignBot(scout.id, toSection: researchFolder.id)

    let brief = services.ceoBrief(profileID: atlas.id)
    #expect(brief.contains("Scout"))
    #expect(brief.contains("@\(scout.handle)"))
    #expect(brief.contains("role: Research"))
    #expect(brief.contains("folder: Research"))
    #expect(brief.contains("Analyze competitors and summarize briefs"))
    #expect(brief.contains("bot.create"))
    #expect(brief.contains("bot.assign_section"))
  }

  @Test("CEO can create, update, organize into folders, and archive a bot")
  func ceoFullLifecycleSimulation() async throws {
    let (services, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. Create specialist directly into a new folder
    let created = try services.controlCreateBot(
      BotCreateInput(
        name: "Pulse",
        responsibility: "Draft launch copy and newsletters",
        instructions: nil,
        provider: "claude",
        model: "claude-sonnet-4-6",
        effort: "medium",
        sectionName: "Launch"
      )
    )
    #expect(created.name == "Pulse")
    #expect(created.permissionMode == "workspaceWrite")
    #expect(created.sectionName == "Launch")
    #expect(services.controlListSections().sections.map(\.name) == ["Launch"])

    // 2. Update profile model and move to a different folder
    let updated = try services.controlUpdateBot(
      BotUpdateProfileInput(
        target: created.handle,
        name: nil,
        responsibility: "Own GTM and social launches",
        instructions: nil,
        provider: "codex",
        model: "gpt-5.3-codex",
        effort: "high",
        sectionName: "Growth"
      )
    )
    #expect(updated.provider == AgentProvider.codex.rawValue)
    #expect(updated.model == "gpt-5.3-codex")
    #expect(updated.sectionName == "Growth")

    // Verify persistence across a fresh SidebarSectionStore instance
    let reloadedStore = SidebarSectionStore(workspacePath: root.path)
    let growthSection = try #require(reloadedStore.sections.first { $0.name == "Growth" })
    #expect(reloadedStore.sectionID(forBot: created.profileID) == growthSection.id)

    // 3. Archive bot and confirm removal from active roster & folder assignment
    let archived = try await services.controlArchiveBot(BotArchiveInput(target: created.handle))
    #expect(archived.archived == true)
    #expect(services.agentProfiles.activeProfiles.contains { $0.id == created.profileID } == false)
    #expect(services.sidebarSections.sectionID(forBot: created.profileID) == nil)
  }

  @Test(
    "Bot reply to user after receiving a teammate message stays visible in DM even with team history"
  )
  func teammateReplyRelayedToUserStaysVisibleInDM() async throws {
    let (services, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }

    let ceo = try services.createBot(
      BotCreationRequest(name: "Atlas", role: "CEO", responsibility: "Lead")
    )
    let worker = try services.createBot(
      BotCreationRequest(name: "Forge", role: "Builder", responsibility: "Build")
    )
    // Seed team room history so `hasRoomHistory` is true for `worker`.
    let session = try services.botGroups.startNewSession(
      members: [ceo.id, worker.id], channelID: UUID()
    )
    _ = try services.botGroups.recordUserMessage(
      sessionID: session.id, text: "Team room prompt"
    )

    let nodeID = try #require(
      services.store.dispatch(.createNode(kind: .agent, at: WorldPoint(x: 0, y: 0)))
        .affectedNodeIDs.first
    )
    services.store.dispatch(
      .setAgentDefinition(
        id: nodeID,
        definition: AgentDefinition(
          provider: .claudeCode,
          workingDirectory: root.path,
          launchCommand: "claude",
          permissionMode: "workspaceWrite",
          profileID: worker.id
        )
      )
    )
    let snapshot = AgentRuntimeSnapshot(
      id: nodeID,
      provider: .claudeCode,
      state: .idle,
      confidence: 1,
      transcript: [
        AgentTranscriptEntry(role: .user, kind: .text, text: "ask the CEO what the time is"),
        AgentTranscriptEntry(
          role: .assistant, kind: .text, text: "I asked Atlas — waiting for their reply."),
        AgentTranscriptEntry(
          role: .user, kind: .text,
          text: BotMessaging.attributedEnvelope(sender: ceo, body: "It is 13:33 GMT.")
        ),
        AgentTranscriptEntry(
          role: .assistant, kind: .text,
          text: "Atlas (CEO) says it is 13:33 GMT."
        ),
      ]
    )

    let filtered = try #require(services.privateConversationSnapshot(snapshot, nodeID: nodeID))
    let texts = filtered.transcript.map(\.text)
    #expect(texts.contains("ask the CEO what the time is"))
    #expect(texts.contains("I asked Atlas — waiting for their reply."))
    #expect(texts.contains("Atlas (CEO) says it is 13:33 GMT."))
    #expect(!texts.contains { $0.hasPrefix("Message from 🤖") })
  }

  @Test("bot.create accepts valid permissionMode values and rejects invalid ones")
  func botCreatePermissionMode() throws {
    let (services, root) = makeServices()
    defer { try? FileManager.default.removeItem(at: root) }

    let designer = try services.controlCreateBot(
      BotCreateInput(
        name: "Web Designer",
        responsibility: "Design web pages",
        provider: "Claude Code",
        permissionMode: "unrestricted"
      )
    )
    #expect(designer.permissionMode == "unrestricted")
    #expect(
      services.agentProfiles.profile(id: designer.profileID)?.permissionMode == "unrestricted")

    let auditor = try services.controlCreateBot(
      BotCreateInput(
        name: "Auditor",
        responsibility: "Audit logs",
        permissionMode: "read_only"
      )
    )
    #expect(auditor.permissionMode == "readOnly")
    #expect(services.agentProfiles.profile(id: auditor.profileID)?.permissionMode == "readOnly")

    #expect(throws: (any Error).self) {
      _ = try services.controlCreateBot(
        BotCreateInput(
          name: "Bad",
          responsibility: "Nope",
          permissionMode: "superadmin"
        )
      )
    }
  }
}
