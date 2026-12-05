import Foundation

/// Whether Otto can actually read a space's folder.
///
/// A space keeps its bots, their channels, routines and brain in `<workspace>/.otto`, while its
/// sessions live in a database under Application Support. When macOS blocks the folder (the
/// Documents permission is asked again after an update, because the grant belongs to the old
/// build's signature) every store in it sees "no file" and starts empty, but the sessions still
/// load. Bots then show up as plain sessions and look deleted. Checking the folder before any
/// store opens turns that silent state into something Otto can explain.
public enum WorkspaceAccess: Equatable, Sendable {
  case readable
  /// The folder is there but the system refuses to list it (privacy permission or file modes).
  case blocked(reason: String)
  /// The folder is not there and could not be created (an unmounted drive, a moved folder).
  case missing(reason: String)

  public var isReadable: Bool { self == .readable }

  /// A short sentence for errors raised away from the launch alert, such as switching space.
  public var explanation: String? {
    switch self {
    case .readable: nil
    case .blocked:
      "macOS is blocking Otto from reading this folder. Allow it in System Settings → Privacy & Security → Files and Folders → Otto, then try again."
    case .missing(let reason): "Otto could not find or create this folder: \(reason)"
    }
  }

  public static func probe(_ workspacePath: String, fileManager: FileManager = .default)
    -> WorkspaceAccess
  {
    let folder = URL(fileURLWithPath: workspacePath, isDirectory: true)
    do {
      _ = try fileManager.contentsOfDirectory(atPath: folder.path)
    } catch {
      guard isMissing(error) else { return .blocked(reason: error.localizedDescription) }
      do {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        return .readable
      } catch {
        return isDenied(error)
          ? .blocked(reason: error.localizedDescription)
          : .missing(reason: error.localizedDescription)
      }
    }
    // Listing the folder can succeed while its state folder is closed off on its own.
    let state = folder.appending(path: ".otto", directoryHint: .isDirectory)
    do {
      _ = try fileManager.contentsOfDirectory(atPath: state.path)
    } catch {
      if !isMissing(error) { return .blocked(reason: error.localizedDescription) }
    }
    return .readable
  }

  private static func isMissing(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain {
      return error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError
    }
    return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
  }

  private static func isDenied(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain {
      return error.code == NSFileReadNoPermissionError
        || error.code == NSFileWriteNoPermissionError
    }
    return error.domain == NSPOSIXErrorDomain
      && (error.code == Int(EPERM) || error.code == Int(EACCES))
  }
}
