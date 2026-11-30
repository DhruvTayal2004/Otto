import Testing

@testable import OttoApp

@MainActor
@Suite("Automation groups")
struct AutomationGroupingTests {
  private func group(_ name: String, _ instruction: String = "") -> String {
    AutomationsView.purpose(name: name, instruction: instruction)
  }

  @Test("Automations land in the group that matches what they do")
  func groupsByPurpose() {
    #expect(group("Morning news", "Summarise the top headlines") == "Daily briefings")
    #expect(group("Reply to inbox") == "Email and inbox")
    #expect(group("Weekly SEO report", "Check keyword rankings") == "Content and marketing")
    #expect(group("Drink water", "Remind me to stretch") == "Health and routine")
    #expect(group("Invoice reminder") == "Money and business")
    #expect(group("Weekly review") == "Planning and reviews")
  }

  @Test("The name is checked before the task, and the earlier group wins a tie")
  func nameFirst() {
    #expect(group("Email me the news") == "Email and inbox")
    #expect(group("Weekly note", "Send the invoice summary") == "Money and business")
  }

  @Test("Plural words match and part-of-a-word matches do not")
  func wholeWordsOnly() {
    #expect(group("Check emails") == "Email and inbox")
    #expect(group("Postgres backup", "Dump the database") == "Other")
    #expect(group("Explanation drafts", "Write notes") == "Other")
  }

  @Test("Everything else goes to Other")
  func fallback() {
    #expect(group("Backup photos", "Copy files to the drive") == "Other")
    #expect(group("") == "Other")
  }

  @Test("The fixed group order has no repeats and ends with Other")
  func fixedOrder() {
    #expect(AutomationsView.purposeOrder.last == "Other")
    #expect(Set(AutomationsView.purposeOrder).count == AutomationsView.purposeOrder.count)
  }
}
