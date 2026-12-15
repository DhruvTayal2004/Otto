import Foundation
import Testing

@testable import OttoMemory

#if canImport(SQLite3)
  import SQLite3
#else
  import CSQLite
#endif

@Suite("BrainSearchIndex WAL and transactional rebuild")
struct BrainSearchIndexWALAndTransactionTests {
  @Test("BrainSearchIndex enables WAL journal mode and rebuilds atomically")
  func walModeAndTransactionalRebuild() throws {
    let dir = FileManager.default.temporaryDirectory
      .appending(path: "otto-brain-wal-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let dbPath = dir.appending(path: "brain.sqlite").path
    let index = try BrainSearchIndex(databasePath: dbPath)

    // Verify WAL mode is active on the database file.
    var handle: OpaquePointer?
    #expect(sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close_v2(handle) }
    var statement: OpaquePointer?
    #expect(sqlite3_prepare_v2(handle, "PRAGMA journal_mode;", -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    #expect(sqlite3_step(statement) == SQLITE_ROW)
    let mode = sqlite3_column_text(statement, 0).map { String(cString: $0).lowercased() }
    #expect(mode == "wal")

    // Verify rebuild replaces all records atomically and indexes them for search.
    let firstBatch = [
      MemoryRecord(
        id: "rec-1", type: .decision, scope: .project, project: "otto",
        title: "Use WAL mode", body: "SQLite search index runs in WAL mode.",
        author: "test", trustScore: 0.9),
      MemoryRecord(
        id: "rec-2", type: .decision, scope: .project, project: "otto",
        title: "Old entry", body: "Will be replaced on rebuild.",
        author: "test", trustScore: 0.8),
    ]
    try index.rebuild(with: firstBatch)
    #expect(index.indexedIDs() == Set(["rec-1", "rec-2"]))

    let secondBatch = [
      MemoryRecord(
        id: "rec-3", type: .decision, scope: .project, project: "otto",
        title: "Atomic rebuild", body: "Wrapped in BEGIN IMMEDIATE and COMMIT.",
        author: "test", trustScore: 0.95)
    ]
    try index.rebuild(with: secondBatch)
    #expect(index.indexedIDs() == Set(["rec-3"]))

    let hits = try index.search("atomic rebuild", limit: 5, minTrust: 0.5)
    #expect(hits.map(\.id) == ["rec-3"])
  }
}
