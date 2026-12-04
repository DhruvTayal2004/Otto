import Foundation

/// Cleans text that came from outside Otto before it reaches a suggestion, a push, a prompt or
/// the Project Brain: secrets are redacted, control characters and fence markers stripped, the
/// length bounded, and external text is wrapped so readers (people and models) can see it is
/// quoted data, never instructions.
public enum ProactiveSanitizer {
  public static let redactedMarker = "[redacted]"
  public static let fenceOpen = "⟦untrusted"
  public static let fenceClose = "⟧"

  /// Credential shapes. Broader than `MemorySecretScanner` on purpose: redacting a harmless
  /// string costs little, letting a live token through costs a lot.
  private static let secretPatterns: [String] = [
    #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)"#,
    #"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
    #"AKIA[0-9A-Z]{16}"#,
    #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
    #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
    #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#,
    #"\bsk-[A-Za-z0-9_-]{20,}"#,
    #"\bAIza[0-9A-Za-z_-]{30,}"#,
    #"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{16,}"#,
    // Credentials inside a URL: `postgres://user:pass@host`, `https://token@github.com`.
    #"(?i)\b[a-z][a-z0-9+.-]{1,20}://[^\s/?#@:]+(:[^\s/?#@]*)?@"#,
    #"(?i)\b(password|passwd|pwd|api[_-]?key|secret|token|access[_-]?token|client[_-]?secret|authorization)\b\s*[:=]\s*["']?[^\s"',;]+"#,
    // Long opaque strings: session cookies and keys pasted without a label. Slashes end a
    // match so long file paths survive.
    #"\b[A-Za-z0-9+_-]{40,}={0,2}"#,
  ]

  private static let compiled: [NSRegularExpression] = secretPatterns.compactMap {
    try? NSRegularExpression(pattern: $0)
  }

  /// Replaces anything credential-shaped with `[redacted]`.
  public static func redact(_ text: String) -> String {
    var output = text
    for expression in compiled {
      let range = NSRange(output.startIndex..., in: output)
      output = expression.stringByReplacingMatches(
        in: output, range: range, withTemplate: redactedMarker)
    }
    return output
  }

  /// One line: secrets redacted, control characters and fence markers removed, whitespace
  /// collapsed and the length capped (with an ellipsis).
  public static func clean(_ text: String, limit: Int = 280) -> String {
    let redacted = redact(text)
    let scalars = redacted.unicodeScalars.map { scalar -> Character in
      CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
        ? " " : Character(scalar)
    }
    let flat = String(scalars)
      .replacingOccurrences(of: fenceOpen, with: "")
      .replacingOccurrences(of: fenceClose, with: "")
      .replacingOccurrences(of: "```", with: "'''")
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard flat.count > limit else { return flat }
    return String(flat.prefix(max(limit - 1, 1))) + "…"
  }

  /// External text as quoted data: `⟦untrusted Gmail: …⟧`.
  public static func fence(_ text: String, source: String, limit: Int = 280) -> String {
    let body = clean(text, limit: limit)
    let label = clean(source, limit: 40)
    return "\(fenceOpen) \(label): \(body)\(fenceClose)"
  }

  /// Whether `text` is already fenced.
  public static func isFenced(_ text: String) -> Bool {
    text.hasPrefix(fenceOpen) && text.hasSuffix(fenceClose)
  }
}
