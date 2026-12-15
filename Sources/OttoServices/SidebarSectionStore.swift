import Combine
import Foundation
import OttoModels

/// User-defined sidebar category/folder for organizing bots and team channels
/// (e.g. "Launch", "Research", "Engineering"). Persisted to `.otto/sidebar-sections.json`.
public struct SidebarSection: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var name: String
  public var isCollapsed: Bool
  public var createdAt: Date

  public init(
    id: UUID = UUID(),
    name: String,
    isCollapsed: Bool = false,
    createdAt: Date = .now
  ) {
    self.id = id
    self.name = name
    self.isCollapsed = isCollapsed
    self.createdAt = createdAt
  }
}

private struct PersistedSidebarSections: Codable {
  var schemaVersion: Int
  var sections: [SidebarSection]
  /// Maps item key ("bot:<uuid>" or "team:<uuid>") -> section UUID.
  var assignments: [String: UUID]
}

@MainActor
public final class SidebarSectionStore: ObservableObject {
  public static let currentSchemaVersion = 1

  @Published public private(set) var sections: [SidebarSection] = []
  /// Maps item key ("bot:<uuid>" or "team:<uuid>") -> section UUID.
  @Published public private(set) var assignments: [String: UUID] = [:]
  @Published public private(set) var persistenceError: String?

  private let fileURL: URL
  private let fileManager: FileManager

  public init(workspacePath: String, fileManager: FileManager = .default) {
    self.fileManager = fileManager
    self.fileURL = URL(fileURLWithPath: workspacePath)
      .appending(path: ".otto/sidebar-sections.json")
    load()
  }

  public static func botKey(_ profileID: UUID) -> String { "bot:\(profileID.uuidString)" }
  public static func teamKey(_ channelID: UUID) -> String { "team:\(channelID.uuidString)" }

  public func section(id: UUID) -> SidebarSection? {
    sections.first { $0.id == id }
  }

  public func section(named name: String) -> SidebarSection? {
    let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !target.isEmpty else { return nil }
    return sections.first {
      $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target
    }
  }

  public func sectionID(forBot profileID: UUID) -> UUID? {
    guard let id = assignments[Self.botKey(profileID)], section(id: id) != nil else { return nil }
    return id
  }

  public func sectionID(forTeam channelID: UUID) -> UUID? {
    guard let id = assignments[Self.teamKey(channelID)], section(id: id) != nil else { return nil }
    return id
  }

  @discardableResult
  public func createSection(name: String) throws -> SidebarSection {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw NSError(
        domain: "OttoSidebarSections", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Folder name cannot be empty."])
    }
    if let existing = section(named: trimmed) {
      return existing
    }
    let created = SidebarSection(name: String(trimmed.prefix(48)))
    sections.append(created)
    try persist()
    return created
  }

  public func renameSection(id: UUID, name: String) throws {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let index = sections.firstIndex(where: { $0.id == id }) else { return }
    sections[index].name = String(trimmed.prefix(48))
    try persist()
  }

  public func toggleCollapsed(id: UUID) {
    guard let index = sections.firstIndex(where: { $0.id == id }) else { return }
    sections[index].isCollapsed.toggle()
    try? persist()
  }

  public func deleteSection(id: UUID) throws {
    sections.removeAll { $0.id == id }
    assignments = assignments.filter { $0.value != id }
    try persist()
  }

  public func assignBot(_ profileID: UUID, toSection sectionID: UUID?) throws {
    let key = Self.botKey(profileID)
    if let sectionID, section(id: sectionID) != nil {
      assignments[key] = sectionID
    } else {
      assignments.removeValue(forKey: key)
    }
    try persist()
  }

  public func assignTeam(_ channelID: UUID, toSection sectionID: UUID?) throws {
    let key = Self.teamKey(channelID)
    if let sectionID, section(id: sectionID) != nil {
      assignments[key] = sectionID
    } else {
      assignments.removeValue(forKey: key)
    }
    try persist()
  }

  private func load() {
    do {
      if let persisted = try WorkspaceJSONFile.load(
        PersistedSidebarSections.self, from: fileURL, fileManager: fileManager)
      {
        sections = persisted.sections
        let validIDs = Set(persisted.sections.map(\.id))
        assignments = persisted.assignments.filter { validIDs.contains($0.value) }
      }
      persistenceError = nil
    } catch {
      persistenceError = "Could not load sidebar folders: \(error.localizedDescription)"
    }
  }

  private func persist() throws {
    do {
      try WorkspaceJSONFile.save(
        PersistedSidebarSections(
          schemaVersion: Self.currentSchemaVersion,
          sections: sections,
          assignments: assignments
        ),
        to: fileURL,
        fileManager: fileManager
      )
      persistenceError = nil
    } catch {
      persistenceError = "Could not save sidebar folders: \(error.localizedDescription)"
      throw error
    }
  }
}
