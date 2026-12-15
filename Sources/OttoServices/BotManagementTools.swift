import Foundation
import OttoModels
import OttoRuntime
import OttoTools

// MARK: - bot.create

public struct BotCreateInput: Codable, Sendable {
  public var name: String
  public var responsibility: String
  public var instructions: String?
  public var provider: String?
  public var model: String?
  public var effort: String?
  public var permissionMode: String?
  public var sectionName: String?

  public init(
    name: String,
    responsibility: String,
    instructions: String? = nil,
    provider: String? = nil,
    model: String? = nil,
    effort: String? = nil,
    permissionMode: String? = nil,
    sectionName: String? = nil
  ) {
    self.name = name
    self.responsibility = responsibility
    self.instructions = instructions
    self.provider = provider
    self.model = model
    self.effort = effort
    self.permissionMode = permissionMode
    self.sectionName = sectionName
  }
}

public struct BotCreateOutput: Codable, Sendable, Equatable {
  public var profileID: UUID
  public var name: String
  public var handle: String
  public var provider: String
  public var model: String?
  public var permissionMode: String
  public var sectionName: String?
}

public struct BotCreateTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.create",
    description:
      "Creates a new persistent teammate bot with a name, responsibility/role, optional provider (e.g. Claude Code, Codex, Antigravity, Hermes, Cursor, Grok), model, reasoning effort, permissionMode (readOnly, workspaceWrite, or unrestricted), custom instructions, and optional sidebar folder/category.",
    inputSchema: .objectSchema(
      properties: [
        "name": .stringSchema(description: "Display name for the bot (e.g. 'Forge', 'Scout')."),
        "responsibility": .stringSchema(
          description:
            "Short role/job title shown as a pill (e.g. 'Builder', 'Research', 'Designer')."),
        "instructions": .stringSchema(description: "Optional detailed operating instructions."),
        "provider": .stringSchema(
          description:
            "Optional harness provider name (e.g. 'Claude Code', 'Codex', 'Antigravity', 'Hermes')."
        ),
        "model": .stringSchema(description: "Optional model identifier for the chosen provider."),
        "effort": .stringSchema(
          description: "Optional reasoning effort level (e.g. 'low', 'medium', 'high')."),
        "permissionMode": .stringSchema(
          description:
            "Optional permission mode: readOnly, workspaceWrite (default), or unrestricted."),
        "sectionName": .stringSchema(
          description:
            "Optional sidebar category/folder name to file this bot into (created if missing)."),
      ],
      required: ["name", "responsibility"]
    ),
    outputSchema: .objectSchema(),
    requiredScopes: [.agentControl],
    riskLevel: .reversible
  )

  private let handler: @Sendable (BotCreateInput) async throws -> BotCreateOutput
  public init(handler: @escaping @Sendable (BotCreateInput) async throws -> BotCreateOutput) {
    self.handler = handler
  }
  public func call(_ input: BotCreateInput, context: ToolContext) async throws -> BotCreateOutput {
    try await handler(input)
  }
}

// MARK: - bot.update_profile

public struct BotUpdateProfileInput: Codable, Sendable {
  public var target: String
  public var name: String?
  public var responsibility: String?
  public var instructions: String?
  public var provider: String?
  public var model: String?
  public var effort: String?
  public var sectionName: String?
}

public struct BotUpdateProfileOutput: Codable, Sendable, Equatable {
  public var profileID: UUID
  public var name: String
  public var handle: String
  public var provider: String
  public var model: String?
  public var sectionName: String?
}

public struct BotUpdateProfileTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.update_profile",
    description:
      "Updates an existing bot's name, role/responsibility, instructions, provider, model, reasoning effort, or sidebar folder.",
    inputSchema: .objectSchema(
      properties: [
        "target": .stringSchema(description: "Existing bot name, @handle, or UUID."),
        "name": .stringSchema(description: "Optional new display name."),
        "responsibility": .stringSchema(description: "Optional new role/job title."),
        "instructions": .stringSchema(description: "Optional new operating instructions."),
        "provider": .stringSchema(description: "Optional new provider name."),
        "model": .stringSchema(
          description: "Optional new model id (empty string clears to default)."),
        "effort": .stringSchema(description: "Optional new reasoning effort."),
        "sectionName": .stringSchema(
          description: "Optional sidebar folder name (empty string ungroups the bot)."),
      ],
      required: ["target"]
    ),
    outputSchema: .objectSchema(),
    requiredScopes: [.agentControl],
    riskLevel: .reversible
  )

  private let handler: @Sendable (BotUpdateProfileInput) async throws -> BotUpdateProfileOutput
  public init(
    handler: @escaping @Sendable (BotUpdateProfileInput) async throws -> BotUpdateProfileOutput
  ) {
    self.handler = handler
  }
  public func call(_ input: BotUpdateProfileInput, context: ToolContext) async throws
    -> BotUpdateProfileOutput
  {
    try await handler(input)
  }
}

// MARK: - bot.archive

public struct BotArchiveInput: Codable, Sendable {
  public var target: String
}

public struct BotArchiveOutput: Codable, Sendable, Equatable {
  public var profileID: UUID
  public var name: String
  public var archived: Bool
}

public struct BotArchiveTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.archive",
    description:
      "Archives (soft-deletes) an existing bot by name, @handle, or UUID. Requires user confirmation.",
    inputSchema: .objectSchema(
      properties: [
        "target": .stringSchema(description: "Bot name, @handle, or UUID to archive.")
      ],
      required: ["target"]
    ),
    outputSchema: .objectSchema(),
    requiredScopes: [.agentControl],
    riskLevel: .destructive
  )

  private let handler: @Sendable (BotArchiveInput) async throws -> BotArchiveOutput
  public init(handler: @escaping @Sendable (BotArchiveInput) async throws -> BotArchiveOutput) {
    self.handler = handler
  }
  public func call(_ input: BotArchiveInput, context: ToolContext) async throws -> BotArchiveOutput
  {
    try await handler(input)
  }
}

// MARK: - Sidebar section tools

public struct BotListSectionsInput: Codable, Sendable { public init() {} }
public struct BotSectionSummary: Codable, Sendable, Equatable {
  public var id: UUID
  public var name: String
  public var botHandles: [String]
}
public struct BotListSectionsOutput: Codable, Sendable, Equatable {
  public var sections: [BotSectionSummary]
}

public struct BotListSectionsTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.list_sections",
    description: "Lists all sidebar folders/categories and the bots filed inside each.",
    inputSchema: .objectSchema(),
    outputSchema: .objectSchema(),
    requiredScopes: [.canvasRead],
    riskLevel: .read
  )
  private let handler: @Sendable () async -> BotListSectionsOutput
  public init(handler: @escaping @Sendable () async -> BotListSectionsOutput) {
    self.handler = handler
  }
  public func call(_ input: BotListSectionsInput, context: ToolContext) async throws
    -> BotListSectionsOutput
  {
    await handler()
  }
}

public struct BotCreateSectionInput: Codable, Sendable {
  public var name: String
}
public struct BotCreateSectionOutput: Codable, Sendable, Equatable {
  public var id: UUID
  public var name: String
}

public struct BotCreateSectionTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.create_section",
    description: "Creates a sidebar category/folder (e.g. 'Launch', 'Research', 'Engineering').",
    inputSchema: .objectSchema(
      properties: [
        "name": .stringSchema(description: "Folder name.")
      ],
      required: ["name"]
    ),
    outputSchema: .objectSchema(),
    requiredScopes: [.canvasWrite],
    riskLevel: .reversible
  )
  private let handler: @Sendable (BotCreateSectionInput) async throws -> BotCreateSectionOutput
  public init(
    handler: @escaping @Sendable (BotCreateSectionInput) async throws -> BotCreateSectionOutput
  ) {
    self.handler = handler
  }
  public func call(_ input: BotCreateSectionInput, context: ToolContext) async throws
    -> BotCreateSectionOutput
  {
    try await handler(input)
  }
}

public struct BotAssignSectionInput: Codable, Sendable {
  public var target: String
  public var sectionName: String?
}
public struct BotAssignSectionOutput: Codable, Sendable, Equatable {
  public var profileID: UUID
  public var botName: String
  public var sectionName: String?
}

public struct BotAssignSectionTool: OttoTool {
  public static let definition = ToolDefinition(
    name: "bot.assign_section",
    description:
      "Files a bot into a named sidebar folder/category (creates the folder if needed). Pass an empty or omitted sectionName to ungroup it.",
    inputSchema: .objectSchema(
      properties: [
        "target": .stringSchema(description: "Bot name, @handle, or UUID."),
        "sectionName": .stringSchema(description: "Folder name, or empty to ungroup."),
      ],
      required: ["target"]
    ),
    outputSchema: .objectSchema(),
    requiredScopes: [.canvasWrite],
    riskLevel: .reversible
  )
  private let handler: @Sendable (BotAssignSectionInput) async throws -> BotAssignSectionOutput
  public init(
    handler: @escaping @Sendable (BotAssignSectionInput) async throws -> BotAssignSectionOutput
  ) {
    self.handler = handler
  }
  public func call(_ input: BotAssignSectionInput, context: ToolContext) async throws
    -> BotAssignSectionOutput
  {
    try await handler(input)
  }
}

// MARK: - ApplicationServices handlers

extension ApplicationServices {
  func resolveProviderName(_ raw: String?) -> AgentProvider? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let exact = AgentProvider(rawValue: trimmed) { return exact }
    let lower = trimmed.lowercased()
    return AgentProvider.allCases.first {
      $0.rawValue.lowercased() == lower
        || $0.rawValue.lowercased().replacingOccurrences(of: " ", with: "")
          == lower.replacingOccurrences(of: " ", with: "")
    }
  }

  func resolveActiveProfile(target: String) throws -> AgentProfile {
    let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
    if let id = UUID(uuidString: trimmed),
      let match = agentProfiles.profile(id: id), !match.isArchived
    {
      return match
    }
    let bare = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
    if bare.caseInsensitiveCompare("ceo") == .orderedSame, let chief = ceoProfile {
      return chief
    }
    if case .matched(let profile) = BotMentionResolver.resolve(
      trimmed, in: agentProfiles.activeProfiles)
    {
      return profile
    }
    throw BotStoreError.profileNotFound
  }

  func resolvePermissionMode(_ raw: String?) throws -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let exact = AgentPermissionMode(rawValue: trimmed) { return exact.rawValue }
    let normalized = trimmed.lowercased()
      .replacingOccurrences(of: "_", with: "")
      .replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: " ", with: "")
    switch normalized {
    case "readonly": return AgentPermissionMode.readOnly.rawValue
    case "workspacewrite": return AgentPermissionMode.workspaceWrite.rawValue
    case "unrestricted": return AgentPermissionMode.unrestricted.rawValue
    default:
      throw ToolRegistryError.invalidInput(
        "Invalid permissionMode '\(trimmed)'. Use readOnly, workspaceWrite, or unrestricted.")
    }
  }

  func controlCreateBot(_ input: BotCreateInput) throws -> BotCreateOutput {
    let provider = resolveProviderName(input.provider) ?? .codex
    let permissionMode =
      try resolvePermissionMode(input.permissionMode) ?? AgentPermissionMode.workspaceWrite.rawValue
    let created = try createBot(
      BotCreationRequest(
        name: input.name,
        role: input.responsibility,
        responsibility: input.responsibility,
        instructions: input.instructions,
        provider: provider,
        model: input.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
        effort: input.effort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
        permissionMode: permissionMode
      )
    )
    var assignedSection: String?
    if let rawSection = input.sectionName?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawSection.isEmpty
    {
      let section = try sidebarSections.createSection(name: rawSection)
      try sidebarSections.assignBot(created.id, toSection: section.id)
      assignedSection = section.name
    }
    return BotCreateOutput(
      profileID: created.id,
      name: created.name,
      handle: created.handle,
      provider: created.provider.rawValue,
      model: created.model,
      permissionMode: created.permissionMode,
      sectionName: assignedSection
    )
  }

  func controlUpdateBot(_ input: BotUpdateProfileInput) throws -> BotUpdateProfileOutput {
    let existing = try resolveActiveProfile(target: input.target)
    let appearance = botAppearance.appearance(for: existing.id)
    let nextProvider = resolveProviderName(input.provider) ?? existing.provider
    let nextModel: String? =
      if let raw = input.model {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      } else {
        existing.model
      }
    let nextEffort: String? =
      if let raw = input.effort {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      } else {
        existing.effort
      }
    let updated = try updateBot(
      BotEditRequest(
        profileID: existing.id,
        name: input.name ?? existing.name,
        responsibility: input.responsibility ?? existing.jobTitle ?? existing.role,
        instructions: input.instructions ?? existing.instructions,
        provider: nextProvider,
        accountID: existing.accountID,
        model: nextModel,
        effort: nextEffort,
        permissionMode: existing.permissionMode,
        avatarRef: appearance?.avatarRef,
        shape: appearance?.shape,
        colorHex: appearance?.colorHex,
        existingPhotoPath: appearance?.photoRelativePath
      )
    )
    var sectionName: String? = sidebarSections.sectionID(forBot: updated.id)
      .flatMap { sidebarSections.section(id: $0)?.name }
    if let rawSection = input.sectionName {
      let trimmed = rawSection.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        try sidebarSections.assignBot(updated.id, toSection: nil)
        sectionName = nil
      } else {
        let section = try sidebarSections.createSection(name: trimmed)
        try sidebarSections.assignBot(updated.id, toSection: section.id)
        sectionName = section.name
      }
    }
    return BotUpdateProfileOutput(
      profileID: updated.id,
      name: updated.name,
      handle: updated.handle,
      provider: updated.provider.rawValue,
      model: updated.model,
      sectionName: sectionName
    )
  }

  func controlArchiveBot(_ input: BotArchiveInput) async throws -> BotArchiveOutput {
    let existing = try resolveActiveProfile(target: input.target)
    try archiveAgentProfile(id: existing.id)
    try? sidebarSections.assignBot(existing.id, toSection: nil)
    return BotArchiveOutput(profileID: existing.id, name: existing.name, archived: true)
  }

  func controlListSections() -> BotListSectionsOutput {
    let profiles = agentProfiles.activeProfiles
    return BotListSectionsOutput(
      sections: sidebarSections.sections.map { section in
        let handles = profiles.filter {
          sidebarSections.sectionID(forBot: $0.id) == section.id
        }.map(\.handle)
        return BotSectionSummary(id: section.id, name: section.name, botHandles: handles)
      }
    )
  }

  func controlCreateSection(_ input: BotCreateSectionInput) throws -> BotCreateSectionOutput {
    let section = try sidebarSections.createSection(name: input.name)
    return BotCreateSectionOutput(id: section.id, name: section.name)
  }

  func controlAssignSection(_ input: BotAssignSectionInput) throws -> BotAssignSectionOutput {
    let profile = try resolveActiveProfile(target: input.target)
    let trimmed = input.sectionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty {
      try sidebarSections.assignBot(profile.id, toSection: nil)
      return BotAssignSectionOutput(profileID: profile.id, botName: profile.name, sectionName: nil)
    }
    let section = try sidebarSections.createSection(name: trimmed)
    try sidebarSections.assignBot(profile.id, toSection: section.id)
    return BotAssignSectionOutput(
      profileID: profile.id, botName: profile.name, sectionName: section.name)
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
