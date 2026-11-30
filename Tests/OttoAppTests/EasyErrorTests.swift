import Testing

@testable import OttoApp

@Suite("Easy-words errors")
struct EasyErrorTests {
  @Test("Ordinary notices are left alone")
  func ordinaryTextIsNotAnError() {
    #expect(EasyError.explain("Saved the report to Documents") == nil)
    #expect(EasyError.explain("Step 2 of 3 finished") == nil)
  }

  @Test("Common failures become plain words with the right button")
  func commonFailures() throws {
    let cases: [(String, String, EasyError.Action)] = [
      ("exit 1: No space left on device", "Couldn't finish", .fixIt),
      ("401 Unauthorized: token expired", "Couldn't sign in", .fixIt),
      ("Error 429: rate limit exceeded", "Too busy right now", .retry),
      ("Request timed out", "Took too long", .retry),
      ("Could not connect: the network is offline", "No connection", .retry),
      ("EACCES: permission denied, open '/tmp/x'", "Not allowed", .fixIt),
      ("No such file or directory: /tmp/report.pdf", "Couldn't find a file", .fixIt),
      ("Command failed with exit code 1", "Something went wrong", .retry),
    ]
    for (raw, title, action) in cases {
      let error = try #require(EasyError.explain(raw), "No explanation for: \(raw)")
      #expect(error.title == title, "Wrong title for: \(raw)")
      #expect(error.action == action, "Wrong button for: \(raw)")
    }
  }

  @Test("The button label follows the action")
  func buttonTitles() throws {
    #expect(try #require(EasyError.explain("Request timed out")).buttonTitle == "Retry")
    #expect(try #require(EasyError.explain("No space left on device")).buttonTitle == "Fix it")
  }
}
