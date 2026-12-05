import Foundation
import WebKit

/// When a page response should be saved as a file rather than shown.
enum BrowserDownloadPolicy {
  /// Responses WebKit cannot render (a .dmg, a .zip) used to fail silently; those, and any
  /// response the server marks as an attachment, become downloads.
  static func shouldDownload(canShowMIMEType: Bool, contentDisposition: String?) -> Bool {
    if !canShowMIMEType { return true }
    guard let disposition = contentDisposition?.trimmingCharacters(in: .whitespaces) else {
      return false
    }
    return disposition.lowercased().hasPrefix("attachment")
  }
}

/// Where a download is saved: the Downloads folder, never overwriting an existing file.
enum BrowserDownloadDestination {
  static func url(
    suggestedFilename: String, in directory: URL, fileExists: (URL) -> Bool
  ) -> URL {
    // The page chooses the suggested name, so keep only a plain file name inside `directory`.
    let name = (suggestedFilename as NSString).lastPathComponent
      .replacingOccurrences(of: ":", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let safeName = name.isEmpty || name == "." || name == ".." ? "Download" : name
    let base = (safeName as NSString).deletingPathExtension
    let pathExtension = (safeName as NSString).pathExtension
    var candidate = directory.appending(path: safeName, directoryHint: .notDirectory)
    var copy = 1
    while fileExists(candidate) {
      // Finder's own convention: "Spotify (1).dmg", "Spotify (2).dmg", ...
      let numbered =
        pathExtension.isEmpty ? "\(base) (\(copy))" : "\(base) (\(copy)).\(pathExtension)"
      candidate = directory.appending(path: numbered, directoryHint: .notDirectory)
      copy += 1
    }
    return candidate
  }
}

/// A download's progress, delivered to the browser node that started it.
struct BrowserDownloadNotice {
  enum Phase: String { case started, finished, failed }
  static let name = Notification.Name("OttoBrowserDownloadNotice")
  let nodeID: UUID
  let phase: Phase
  let fileName: String
  let detail: String?

  func post() {
    var info: [String: Any] = ["nodeID": nodeID, "phase": phase.rawValue, "fileName": fileName]
    if let detail { info["detail"] = detail }
    NotificationCenter.default.post(name: Self.name, object: nil, userInfo: info)
  }

  init(nodeID: UUID, phase: Phase, fileName: String, detail: String? = nil) {
    self.nodeID = nodeID
    self.phase = phase
    self.fileName = fileName
    self.detail = detail
  }

  init?(notification: Notification) {
    guard let info = notification.userInfo, let nodeID = info["nodeID"] as? UUID,
      let phase = (info["phase"] as? String).flatMap(Phase.init(rawValue:)),
      let fileName = info["fileName"] as? String
    else { return nil }
    self.init(nodeID: nodeID, phase: phase, fileName: fileName, detail: info["detail"] as? String)
  }
}

/// Saves a browser node's downloads to ~/Downloads and reports each one's progress.
@MainActor
final class BrowserDownloadCoordinator: NSObject, WKDownloadDelegate {
  let nodeID: UUID
  private let directory: () -> URL
  private var destinations: [ObjectIdentifier: URL] = [:]

  init(
    nodeID: UUID,
    directory: @escaping () -> URL = {
      FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads")
    }
  ) {
    self.nodeID = nodeID
    self.directory = directory
  }

  func download(
    _ download: WKDownload, decideDestinationUsing response: URLResponse,
    suggestedFilename: String
  ) async -> URL? {
    let folder = directory()
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let destination = BrowserDownloadDestination.url(
      suggestedFilename: suggestedFilename, in: folder,
      fileExists: { FileManager.default.fileExists(atPath: $0.path) })
    destinations[ObjectIdentifier(download)] = destination
    BrowserDownloadNotice(
      nodeID: nodeID, phase: .started, fileName: destination.lastPathComponent
    ).post()
    return destination
  }

  func downloadDidFinish(_ download: WKDownload) {
    guard let destination = destinations.removeValue(forKey: ObjectIdentifier(download)) else {
      return
    }
    BrowserDownloadNotice(
      nodeID: nodeID, phase: .finished, fileName: destination.lastPathComponent,
      detail: "Saved to \(destination.deletingLastPathComponent().lastPathComponent)"
    ).post()
  }

  func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
    let destination = destinations.removeValue(forKey: ObjectIdentifier(download))
    BrowserDownloadNotice(
      nodeID: nodeID, phase: .failed,
      fileName: destination?.lastPathComponent ?? download.originalRequest?.url?.lastPathComponent
        ?? "Download",
      detail: error.localizedDescription
    ).post()
  }
}
