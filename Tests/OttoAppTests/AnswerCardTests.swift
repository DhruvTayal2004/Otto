import OttoModels
import Testing

@testable import OttoApp

@Suite("Answer cards")
struct AnswerCardTests {
  private func block(_ json: String, language: String = "otto-card") -> MarkdownBlockContent? {
    ChatResult.block(language: language, source: json)
  }

  @Test("A card with a title, up to three figures and a summary renders as a card")
  func validCard() {
    let json = """
      {"title":"Your page","summary":" Reach is up. ","metrics":[
        {"label":"Followers","value":"1.2K","status":"good"},
        {"label":"Reach","value":"18K"}]}
      """
    guard case .answerCard(let card)? = block(json) else {
      Issue.record("A valid otto-card block should become an answer card")
      return
    }
    #expect(card.title == "Your page")
    #expect(card.metrics.map(\.label) == ["Followers", "Reach"])
    #expect(card.metrics.map(\.tone) == [.good, .neutral])
    #expect(card.summary == "Reach is up.")
  }

  @Test("The fence language is not case sensitive and the legacy name still works")
  func languageAliases() {
    let source = #"{"title":"T","metrics":[{"label":"A","value":"1"}]}"#
    #expect(block(source, language: "OTTO-CARD") != nil)
    #expect(block(source, language: "muse-card") != nil)
  }

  @Test("Invalid cards stay ordinary code blocks")
  func invalidCardsFallBack() {
    #expect(block("not json") == nil)
    #expect(block(#"{"title":"T","metrics":[{"label":"A","value":"1"}"#) == nil)
    #expect(block(#"{"title":"  ","metrics":[{"label":"A","value":"1"}]}"#) == nil)
    #expect(block(#"{"title":"T","metrics":[]}"#) == nil)
    #expect(block(#"{"title":"T"}"#) == nil)
    #expect(block(#"{"title":"T","metrics":[{"label":"","value":"1"}]}"#) == nil)
    #expect(block(#"{"title":"T","metrics":[{"label":"A","value":" "}]}"#) == nil)
    let tooMany = (1...4).map { #"{"label":"M\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    #expect(block(#"{"title":"T","metrics":["# + tooMany + "]}") == nil)

    let parsed = MarkdownBlockParser.parse("```otto-card\nnot json\n```")
    #expect(parsed.map(\.content) == [.code(language: "otto-card", code: "not json")])
  }

  @Test("Statuses map to tones, never to raw colours")
  func tones() {
    func tone(_ status: String?) -> OttoAnswerCard.Tone {
      OttoAnswerCard.Metric(label: "A", value: "1", status: status).tone
    }
    #expect(tone("good") == .good)
    #expect(tone("Watch") == .watch)
    #expect(tone("bad") == .bad)
    #expect(tone("purple") == .neutral)
    #expect(tone(nil) == .neutral)
  }

  @Test("Theme tokens colour judged figures")
  @MainActor
  func paletteTokens() {
    let palette = OttoPalette.fieldNotes
    #expect(AnswerCardView.tint(.good, palette: palette) == palette.signal)
    #expect(AnswerCardView.tint(.watch, palette: palette) == palette.amber)
    #expect(AnswerCardView.tint(.bad, palette: palette) == palette.red)
    #expect(AnswerCardView.tint(.neutral, palette: palette) == nil)
  }

  @Test("An answer card counts as the reply's visual")
  func cardIsVisual() {
    let card =
      "```otto-card\n{\"title\":\"T\",\"metrics\":[{\"label\":\"A\",\"value\":\"1\"}]}\n```"
    let result = AssistantResponsePresentation(
      "Takeaway.\n\n" + card + "\n\n<!-- otto:details -->\n\nSupporting evidence.")
    #expect(result.hasVisual)
    #expect(result.hasDetails)
    #expect(result.supportingBlocks.map(\.content) == [.paragraph("Supporting evidence.")])
    let invalid = AssistantResponsePresentation("```otto-card\nnot json\n```")
    #expect(!invalid.hasVisual)
  }

  @Test("A card below the divider stays in the preview")
  func misplacedCardStaysVisible() {
    let card =
      "```otto-card\n{\"title\":\"T\",\"metrics\":[{\"label\":\"A\",\"value\":\"1\"}]}\n```"
    let result = AssistantResponsePresentation("Takeaway.\n\n<!-- otto:details -->\n\n" + card)
    #expect(!result.hasDetails)
    #expect(result.preview.contains { AssistantResponsePresentation.isVisual($0.content) })
  }

  @Test("VoiceOver reads judgements as words")
  func accessibility() {
    let card = OttoAnswerCard(
      title: "Sales",
      metrics: [.init(label: "Revenue", value: "$4K", status: "bad")],
      summary: "Below plan.")
    #expect(card.accessibilityText == "Sales. Revenue $4K needs attention. Below plan.")
  }
}
