import Foundation

/// Shared atomic JSON envelope used by workspace `.otto/*.json` stores.
enum WorkspaceJSONFile {
  static func load<T: Decodable>(_ type: T.Type, from url: URL, fileManager: FileManager) throws
    -> T?
  {
    guard fileManager.fileExists(atPath: url.path) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(T.self, from: Data(contentsOf: url))
  }

  static func save<T: Encodable>(_ value: T, to url: URL, fileManager: FileManager) throws {
    try fileManager.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(value).write(to: url, options: .atomic)
  }
}

// MARK: - Durable stores

extension WorkspaceJSONFile {
  /// The previous good copy kept next to `url` by `saveKeepingBackup`.
  static func backupURL(for url: URL) -> URL {
    url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".bak")
  }

  /// Loads a store that must survive damage. A file that cannot be read (empty, truncated,
  /// hand-edited, half-synced) is moved aside as `<name>.corrupt-<time>` rather than left to
  /// be overwritten, and the previous good copy is used instead when there is one. Returns
  /// nil when there is nothing usable, so the store starts fresh and keeps working; it never
  /// throws, so one damaged file cannot switch a feature off for good.
  static func loadRecovering<T: Decodable>(
    _ type: T.Type, from url: URL, fileManager: FileManager, now: Date = .now
  ) -> T? {
    guard fileManager.fileExists(atPath: url.path) else { return nil }
    if let value = try? load(type, from: url, fileManager: fileManager) { return value }
    let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "")
    let aside = url.deletingLastPathComponent().appending(
      path: "\(url.lastPathComponent).corrupt-\(stamp)-\(UUID().uuidString.prefix(8))")
    try? fileManager.moveItem(at: url, to: aside)
    let backup = backupURL(for: url)
    return try? load(type, from: backup, fileManager: fileManager)
  }

  /// Saves atomically and keeps the file it replaces as `<name>.bak`, so damage to the live
  /// file (outside Otto: a sync conflict, a truncated copy) costs at most the last change.
  /// The backup is a hard link to the old file, so no data is copied.
  static func saveKeepingBackup<T: Encodable>(_ value: T, to url: URL, fileManager: FileManager)
    throws
  {
    try fileManager.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    if fileManager.fileExists(atPath: url.path) {
      let backup = backupURL(for: url)
      try? fileManager.removeItem(at: backup)
      if (try? fileManager.linkItem(at: url, to: backup)) == nil {
        try? fileManager.copyItem(at: url, to: backup)
      }
    }
    try data.write(to: url, options: .atomic)
  }
}
