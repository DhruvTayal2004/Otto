import AppKit
import OttoServices

/// Holds launch until the space's folder can be read, and says why when it cannot.
///
/// Released builds are not signed with a Developer ID, so macOS ties the Documents permission
/// to one exact build and asks again after every update. Answering "Don't Allow" used to open
/// Otto with every bot missing and its conversations listed as plain sessions.
@MainActor
enum WorkspaceAccessGate {
  static let privacySettingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")

  static func waitUntilReadable(_ workspacePath: String) {
    var access = WorkspaceAccess.probe(workspacePath)
    guard !access.isReadable else { return }
    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    while !access.isReadable {
      application.activate()
      switch alert(for: access, workspacePath: workspacePath).runModal() {
      case .alertFirstButtonReturn:
        break
      case .alertSecondButtonReturn:
        if case .blocked = access, let privacySettingsURL {
          NSWorkspace.shared.open(privacySettingsURL)
        } else {
          exit(0)
        }
      default:
        exit(0)
      }
      access = WorkspaceAccess.probe(workspacePath)
    }
  }

  private static func alert(for access: WorkspaceAccess, workspacePath: String) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    let folder = (workspacePath as NSString).abbreviatingWithTildeInPath
    switch access {
    case .blocked:
      alert.messageText = "Otto can't open your workspace folder"
      alert.informativeText = """
        macOS is not letting Otto read \(folder).

        Your bots, chats and files are safe. Otto just can't show them until it has access. \
        macOS asks for this again after an update.

        Open System Settings → Privacy & Security → Files and Folders → Otto, switch the \
        folder on, then choose Try Again. If that doesn't work, quit and reopen Otto.
        """
      alert.addButton(withTitle: "Try Again")
      alert.addButton(withTitle: "Open Privacy Settings")
      alert.addButton(withTitle: "Quit Otto")
    case .missing(let reason):
      alert.messageText = "Otto can't find your workspace folder"
      alert.informativeText = """
        \(folder) is missing and Otto could not create it (\(reason)).

        If it is on an external drive, connect the drive. If you moved or renamed the folder, \
        put it back. Then choose Try Again.
        """
      alert.addButton(withTitle: "Try Again")
      alert.addButton(withTitle: "Quit Otto")
    case .readable:
      break
    }
    return alert
  }
}
