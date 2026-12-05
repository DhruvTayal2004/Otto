import Foundation
import OttoModels
import OttoServices
import Testing

@MainActor
@Suite("Workspace folder access and durable bot files")
struct WorkspaceAccessTests {
  @Test("A readable folder passes, and a missing one is created like a first launch")
  func readableAndMissing() throws {
    let root = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(WorkspaceAccess.probe(root.path) == .readable)
    let fresh = root.appending(path: "Not yet", directoryHint: .isDirectory)
    #expect(WorkspaceAccess.probe(fresh.path) == .readable)
    #expect(FileManager.default.fileExists(atPath: fresh.path))
  }

  @Test("A folder the system will not list is reported as blocked, not as empty")
  func blockedFolder() throws {
    let root = temporaryFolder()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
      try? FileManager.default.removeItem(at: root)
    }
    let saved = try AgentProfileStore(workspacePath: root.path).save(
      AgentProfile(name: "Lyric", instructions: "Write.", provider: .claudeCode))
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)

    // This is the state that used to turn bots into sessions: the store sees no file at all.
    let blind = AgentProfileStore(workspacePath: root.path)
    #expect(blind.profiles.isEmpty)
    #expect(blind.persistenceError == nil)

    guard case .blocked = WorkspaceAccess.probe(root.path) else {
      Issue.record("An unreadable workspace must be reported as blocked")
      return
    }
    #expect(WorkspaceAccess.probe(root.path).explanation != nil)

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    #expect(WorkspaceAccess.probe(root.path) == .readable)
    #expect(AgentProfileStore(workspacePath: root.path).profile(id: saved.id)?.name == "Lyric")
  }

  @Test("A closed-off state folder is blocked even when the workspace itself lists")
  func blockedStateFolder() throws {
    let root = temporaryFolder()
    let state = root.appending(path: ".otto", directoryHint: .isDirectory)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: state.path)
    guard case .blocked = WorkspaceAccess.probe(root.path) else {
      Issue.record("An unreadable .otto folder must be reported as blocked")
      return
    }
  }

  @Test("A damaged bots file is kept aside and never overwritten by the next save")
  func damagedProfilesAreKept() throws {
    let root = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: ".otto/agent-profiles.json")
    let store = AgentProfileStore(workspacePath: root.path)
    let lyric = try store.save(
      AgentProfile(name: "Lyric", instructions: "Write.", provider: .claudeCode))
    let beck = try store.save(
      AgentProfile(name: "Beck", instructions: "Review.", provider: .codex))
    #expect(store.recoveryNotice == nil)

    try Data(#"{"schemaVersion":2,"profiles":[{"name":"half"#.utf8).write(to: file)
    let recovered = AgentProfileStore(workspacePath: root.path)
    // The last good copy holds everything up to the save before the damage.
    #expect(recovered.profile(id: lyric.id) != nil)
    #expect(recovered.recoveryNotice != nil)
    let kept = try FileManager.default.contentsOfDirectory(
      atPath: file.deletingLastPathComponent().path
    )
    .filter { $0.hasPrefix("agent-profiles.json.corrupt-") }
    #expect(kept.count == 1)

    // Hiring a bot afterwards must not wipe what was recovered.
    _ = try recovered.save(
      AgentProfile(name: "New hire", instructions: "Help.", provider: .codex))
    let reopened = AgentProfileStore(workspacePath: root.path)
    #expect(reopened.profile(id: lyric.id) != nil)
    #expect(reopened.exactMatch(name: "New hire") != nil)
    #expect(reopened.recoveryNotice == nil)
    _ = beck
  }

  @Test("A damaged bots file with no good copy starts empty but keeps the damaged file")
  func damagedProfilesWithoutBackup() throws {
    let root = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appending(path: ".otto", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let damaged = Data(#"{"profiles":[{"name":"Ada","provider":"Something new"}]}"#.utf8)
    try damaged.write(to: folder.appending(path: "agent-profiles.json"))

    let store = AgentProfileStore(workspacePath: root.path)
    #expect(store.profiles.isEmpty)
    #expect(store.recoveryNotice != nil)
    _ = try store.save(AgentProfile(name: "New", instructions: "Help.", provider: .codex))
    let aside = try #require(
      try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .first { $0.hasPrefix("agent-profiles.json.corrupt-") })
    #expect(try Data(contentsOf: folder.appending(path: aside)) == damaged)
  }

  @Test("Damaged bot channels fall back to the last good copy")
  func damagedChannelsRecover() throws {
    let root = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: ".otto/bot-channels.json")
    let profileID = UUID()
    let nodeID = UUID()
    let store = BotChannelStore(workspacePath: root.path)
    _ = try store.bindNode(profileID: profileID, nodeID: nodeID)
    _ = try store.recordProviderSession(profileID: profileID, nodeID: nodeID, sessionID: "abc")

    try Data("not json".utf8).write(to: file)
    let recovered = BotChannelStore(workspacePath: root.path)
    #expect(recovered.canonicalChannel(for: profileID)?.nodeID == nodeID)
  }

  private func temporaryFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(
      path: "otto-workspace-access-\(UUID().uuidString)", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
