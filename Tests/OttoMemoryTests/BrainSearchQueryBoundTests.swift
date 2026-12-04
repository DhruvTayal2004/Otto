import Foundation
import Testing

@testable import OttoMemory

@Suite("Brain search query bounds")
struct BrainSearchQueryBoundTests {
  @Test("A pasted transcript contributes nothing to the memory query")
  func pastedBlocksAreSetAside() {
    let transcript = (0..<4_000).map { "transcriptword\($0)" }.joined(separator: " ")
    let prompt = """
      Summarise the pricing decision from this call
      <pasted_text index="1" lines="900">\(transcript)</pasted_text>
      """
    let expression = BrainSearchIndex.matchExpression(for: prompt)
    #expect(expression == #""Summarise" OR "pricing" OR "decision" OR "call""#)
  }

  @Test("A prompt that is only a paste searches on the opening of the pasted text")
  func pasteOnlyPromptStillSearches() {
    let body = (0..<4_000).map { "word\($0)" }.joined(separator: " ")
    let expression = BrainSearchIndex.matchExpression(
      for: "<pasted_text index=\"1\">\(body)</pasted_text>")
    let terms = expression.components(separatedBy: " OR ")
    #expect(terms.first == "\"word0\"")
    #expect(terms.count == BrainSearchIndex.maximumQueryTerms)
    #expect(!expression.contains("pasted_text"))
  }

  @Test("Long typed text is capped to a few distinct terms")
  func longQueriesAreCapped() {
    let text = (0..<5_000).map { "term\($0 % 40)" }.joined(separator: " ")
    let terms = BrainSearchIndex.matchExpression(for: text).components(separatedBy: " OR ")
    #expect(terms.count == BrainSearchIndex.maximumQueryTerms)
    #expect(Set(terms).count == terms.count)
  }

  @Test("Common words are dropped unless they are all there is")
  func stopwordsYieldToMeaningfulTerms() {
    #expect(
      BrainSearchIndex.matchExpression(for: "what did we decide about the sessions?")
        == #""decide" OR "sessions?""#)
    #expect(BrainSearchIndex.matchExpression(for: "what is this") == #""what" OR "is" OR "this""#)
    #expect(BrainSearchIndex.matchExpression(for: "  -- \"\" ").isEmpty)
  }

  @Test("A 40 KB pasted prompt returns from a populated brain promptly")
  func largePasteSearchIsFast() async throws {
    let root = FileManager.default.temporaryDirectory.appending(
      path: "otto-brain-bound-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let store = try ProjectBrainStore(rootPath: root, project: "fixture")
    // Short enough that a record fits the context budget, so the pack shows the search matched.
    let filler = (0..<40).map { "filler\($0) roadmap notes" }.joined(separator: " ")
    for index in 0..<60 {
      _ = try await store.write(
        MemoryRecord(
          id: "note-\(index)", type: .wiki, project: "fixture", title: "Note \(index)",
          body: "Pricing decision \(index). \(filler)", author: "user"), expectedRevision: nil)
    }
    let paste = String(
      repeating: "pricing roadmap notes filler1 filler2 and the rest of it. ", count: 700)
    #expect(paste.utf8.count > 40_000)
    let clock = ContinuousClock()
    let started = clock.now
    let pack = try await store.contextPack(
      query: "What did we decide on pricing?\n<pasted_text index=\"1\">\(paste)</pasted_text>")
    #expect(clock.now - started < .seconds(3))
    #expect(!pack.recordIDs.isEmpty)
  }
}
