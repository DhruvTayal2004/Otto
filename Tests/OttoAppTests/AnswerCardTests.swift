import Testing

@testable import OttoApp

@Suite("Answer cards")
struct AnswerCardTests {
  private func block(_ json: String) -> MarkdownBlockContent? {
    ChatResult.block(language: "otto-card", source: json)
  }

  @Test("A card with a title and up to three metrics renders as a card")
  func validCard() {
    let json = """
      {"title":"Your page","metrics":[
        {"label":"Followers","value":"1.2K","status":"good"},
        {"label":"Reach","value":"18K"}]}
      """
    guard case .answerCard(let card)? = block(json) else {
      Issue.record("A valid otto-card block should become an answer card")
      return
    }
    #expect(card.title == "Your page")
    #expect(card.metrics.map(\.label) == ["Followers", "Reach"])
    #expect(card.metrics.last?.status == nil)
  }

  @Test("The fence language is not case sensitive")
  func languageIsCaseInsensitive() {
    let source = #"{"title":"T","metrics":[{"label":"A","value":"1"}]}"#
    #expect(ChatResult.block(language: "OTTO-CARD", source: source) != nil)
  }

  @Test("Invalid cards stay ordinary code blocks")
  func invalidCardsAreRejected() {
    #expect(block("not json") == nil)
    #expect(block(#"{"title":"","metrics":[{"label":"A","value":"1"}]}"#) == nil)
    #expect(block(#"{"title":"T","metrics":[]}"#) == nil)
    #expect(block(#"{"title":"T","metrics":[{"label":"","value":"1"}]}"#) == nil)
    #expect(block(#"{"title":"T","metrics":[{"label":"A","value":""}]}"#) == nil)
    let tooMany = (1...4).map { #"{"label":"M\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    #expect(block(#"{"title":"T","metrics":["# + tooMany + "]}") == nil)
  }
}
