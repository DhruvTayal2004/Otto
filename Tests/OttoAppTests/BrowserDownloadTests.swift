import Foundation
import Testing

@testable import OttoApp

@Suite("Browser downloads")
struct BrowserDownloadTests {
  @Test func filesWebKitCannotShowAndAttachmentsBecomeDownloads() {
    #expect(BrowserDownloadPolicy.shouldDownload(canShowMIMEType: false, contentDisposition: nil))
    #expect(
      BrowserDownloadPolicy.shouldDownload(
        canShowMIMEType: true, contentDisposition: #" Attachment; filename="report.pdf""#))
    #expect(
      !BrowserDownloadPolicy.shouldDownload(
        canShowMIMEType: true, contentDisposition: #"inline; filename="report.pdf""#))
    #expect(!BrowserDownloadPolicy.shouldDownload(canShowMIMEType: true, contentDisposition: nil))
  }

  @Test func downloadsNeverOverwriteAndStayInTheDownloadsFolder() {
    let folder = URL(fileURLWithPath: "/Users/me/Downloads", isDirectory: true)
    let taken: Set<String> = ["Spotify.dmg", "Spotify (1).dmg", "notes"]
    let exists = { (url: URL) in taken.contains(url.lastPathComponent) }
    #expect(
      BrowserDownloadDestination.url(
        suggestedFilename: "Spotify.dmg", in: folder, fileExists: exists
      )
      .path == "/Users/me/Downloads/Spotify (2).dmg")
    #expect(
      BrowserDownloadDestination.url(suggestedFilename: "notes", in: folder, fileExists: exists)
        .lastPathComponent == "notes (1)")
    // A hostile page cannot write outside the folder or pick an empty name.
    #expect(
      BrowserDownloadDestination.url(
        suggestedFilename: "../../Library/LaunchAgents/evil.plist", in: folder,
        fileExists: { _ in false }
      ).path == "/Users/me/Downloads/evil.plist")
    #expect(
      BrowserDownloadDestination.url(
        suggestedFilename: "  ", in: folder, fileExists: { _ in false }
      )
      .lastPathComponent == "Download")
    #expect(
      BrowserDownloadDestination.url(
        suggestedFilename: "..", in: folder, fileExists: { _ in false }
      )
      .lastPathComponent == "Download")
  }

  @Test func progressNoticesRoundTripToTheirBrowserNode() throws {
    let node = UUID()
    let posted = BrowserDownloadNotice(
      nodeID: node, phase: .finished, fileName: "Spotify.dmg", detail: "Saved to Downloads")
    var received: BrowserDownloadNotice?
    let observer = NotificationCenter.default.addObserver(
      forName: BrowserDownloadNotice.name, object: nil, queue: nil
    ) { received = BrowserDownloadNotice(notification: $0) }
    defer { NotificationCenter.default.removeObserver(observer) }
    posted.post()
    let notice = try #require(received)
    #expect(notice.nodeID == node)
    #expect(notice.phase == .finished)
    #expect(notice.fileName == "Spotify.dmg")
    #expect(notice.detail == "Saved to Downloads")
  }
}
