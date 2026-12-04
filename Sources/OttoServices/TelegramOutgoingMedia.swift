import Foundation

/// A local file Otto may upload to Telegram: a photo, a video or any other document (issue
/// #118). Built only through `validate`, which checks that the path is an absolute, regular,
/// readable file within Telegram's Bot API upload limits and outside places that hold
/// credentials, and picks the Bot API method from its extension.
public struct TelegramOutgoingMedia: Equatable, Sendable {
  public enum Kind: String, Equatable, Sendable {
    case photo, video, document

    /// The Bot API method that uploads this kind, and the form field holding the file.
    public var method: String {
      switch self {
      case .photo: "sendPhoto"
      case .video: "sendVideo"
      case .document: "sendDocument"
      }
    }

    public var field: String { rawValue }

    /// Bot API upload limits: photos up to 10 MB, everything else up to 50 MB.
    public var maxBytes: Int {
      switch self {
      case .photo: 10 * 1_024 * 1_024
      case .video, .document: 50 * 1_024 * 1_024
      }
    }
  }

  public enum ValidationError: Error, LocalizedError, Equatable {
    case notAbsolute
    case missing
    case notRegularFile
    case empty
    case tooLarge(limitMB: Int)
    case sensitiveLocation
    case unreadable

    public var errorDescription: String? {
      switch self {
      case .notAbsolute: "Give the attachment as an absolute path to a local file."
      case .missing: "The attachment file does not exist."
      case .notRegularFile: "The attachment must be a regular file, not a folder or device."
      case .empty: "The attachment file is empty."
      case .tooLarge(let limit): "Telegram accepts this kind of file up to \(limit) MB."
      case .sensitiveLocation:
        "That file is in a place that holds credentials or keys, so Otto won't send it."
      case .unreadable: "Otto can't read the attachment file."
      }
    }
  }

  public let url: URL
  public let kind: Kind
  public let mimeType: String
  public let byteCount: Int

  public var fileName: String { url.lastPathComponent }

  static let photoExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]
  static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
  static let imageExtensions: Set<String> = photoExtensions.union(["gif", "heic", "tiff", "bmp"])

  static let mimeTypes: [String: String] = [
    "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp",
    "gif": "image/gif", "heic": "image/heic", "tiff": "image/tiff", "bmp": "image/bmp",
    "mp4": "video/mp4", "mov": "video/quicktime", "m4v": "video/x-m4v",
    "pdf": "application/pdf", "txt": "text/plain", "md": "text/markdown", "csv": "text/csv",
    "json": "application/json", "zip": "application/zip", "mp3": "audio/mpeg",
    "m4a": "audio/mp4", "wav": "audio/wav",
  ]

  /// Path fragments and file names that hold credentials. Nothing under or named like these is
  /// uploaded, whoever asks: a prompt-injected agent must not be able to post a key to a chat.
  static let sensitiveComponents: Set<String> = [
    ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".netrc", "keychains", ".config/gh",
  ]
  static let sensitiveExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keychain-db"]
  /// Credential files known by name wherever they live.
  static let sensitiveNames: Set<String> = [
    ".git-credentials", ".npmrc", ".pypirc", ".pgpass", ".my.cnf", "credentials",
    "credentials.json",
    "known_hosts", "authorized_keys",
  ]
  /// System folders (accounts, password databases, configuration). Checked on the resolved
  /// path, so `/etc/passwd` is refused whether named directly or through a link.
  static let sensitivePrefixes = ["/etc/", "/private/etc/", "/private/var/db/", "/var/db/"]

  public static func kind(forExtension ext: String) -> Kind {
    let ext = ext.lowercased()
    if photoExtensions.contains(ext) { return .photo }
    if videoExtensions.contains(ext) { return .video }
    return .document
  }

  public static func validate(path: String, fileManager: FileManager = .default) throws -> Self {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("/") else { throw ValidationError.notAbsolute }
    // Judge the file the path really points at, not a symlink's name.
    let url = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath()
    let lowered = url.path.lowercased()
    let name = url.lastPathComponent.lowercased()
    if sensitiveComponents.contains(where: {
      lowered.contains("/\($0)/") || lowered.hasSuffix("/\($0)")
    }) || sensitiveExtensions.contains(url.pathExtension.lowercased())
      || name == ".env" || name.hasPrefix(".env.") || name.hasPrefix("id_rsa")
      || name.hasPrefix("id_ed25519") || name.hasPrefix("id_ecdsa") || name.hasPrefix("id_dsa")
      || sensitiveNames.contains(name)
      || sensitivePrefixes.contains(where: { lowered.hasPrefix($0) })
    {
      throw ValidationError.sensitiveLocation
    }
    guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
      throw ValidationError.missing
    }
    guard attributes[.type] as? FileAttributeType == .typeRegular else {
      throw ValidationError.notRegularFile
    }
    let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
    guard size > 0 else { throw ValidationError.empty }
    let ext = url.pathExtension.lowercased()
    var kind = kind(forExtension: ext)
    // A photo too big for sendPhoto still goes, uncompressed, as a document.
    if kind == .photo, size > Kind.photo.maxBytes { kind = .document }
    guard size <= kind.maxBytes else {
      throw ValidationError.tooLarge(limitMB: kind.maxBytes / (1_024 * 1_024))
    }
    guard fileManager.isReadableFile(atPath: url.path) else { throw ValidationError.unreadable }
    return Self(
      url: url, kind: kind, mimeType: mimeTypes[ext] ?? "application/octet-stream",
      byteCount: size)
  }

  /// The multipart/form-data body for uploading `file` with `fields`. Field values and the
  /// file name are escaped so neither can break out of their part.
  public static func multipartBody(
    boundary: String, fields: [(String, String)], fileField: String, fileName: String,
    mimeType: String, fileData: Data
  ) -> Data {
    func quoted(_ value: String) -> String {
      value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
    }
    var body = Data()
    func append(_ text: String) { body.append(Data(text.utf8)) }
    for (name, value) in fields {
      append("--\(boundary)\r\n")
      append("Content-Disposition: form-data; name=\"\(quoted(name))\"\r\n\r\n")
      append("\(value)\r\n")
    }
    append("--\(boundary)\r\n")
    append(
      "Content-Disposition: form-data; name=\"\(quoted(fileField))\"; filename=\"\(quoted(fileName))\"\r\n"
    )
    append("Content-Type: \(mimeType)\r\n\r\n")
    body.append(fileData)
    append("\r\n--\(boundary)--\r\n")
    return body
  }

  /// Local images and videos an assistant reply shows with Markdown, such as
  /// `![Chart](</Users/me/out/chart.png>)` or `[Recording](/Users/me/demo.mp4)`, and the reply
  /// with those references taken out. Only absolute paths with an image or video extension
  /// count; web links and other files stay in the text.
  public static func extractLocalMedia(from markdown: String) -> (text: String, paths: [String]) {
    let pattern = #"!?\[([^\]\n]*)\]\(\s*(?:<([^>\n]+)>|(/[^)\s]+))\s*\)"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return (markdown, []) }
    let source = markdown as NSString
    let text = NSMutableString(string: markdown)
    var paths: [String] = []
    let matches = regex.matches(in: markdown, range: NSRange(location: 0, length: source.length))
    // From the end, so earlier ranges stay valid as text is replaced.
    for match in matches.reversed() {
      let pathRange =
        match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
      let path = source.substring(with: pathRange).trimmingCharacters(in: .whitespaces)
      let ext = (path as NSString).pathExtension.lowercased()
      guard path.hasPrefix("/"), imageExtensions.contains(ext) || videoExtensions.contains(ext)
      else { continue }
      paths.insert(path, at: 0)
      text.replaceCharacters(in: match.range, with: source.substring(with: match.range(at: 1)))
    }
    var seen = Set<String>()
    return (text as String, paths.filter { seen.insert($0).inserted })
  }
}
