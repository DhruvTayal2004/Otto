import Foundation
import OttoVoice
import Testing

@testable import OttoApp

@Suite("Voice space switch handoff (#184)")
struct VoiceSpaceSwitchTests {
  @Test("resumes listening across space switch when previous space was actively conversing")
  func resumesListeningWhenPreviousWasConversing() {
    #expect(
      VoiceController.shouldResumeListeningAfterSpaceSwitch(
        previousWasConversing: true,
        operatingMode: .pushToTalk,
        billsWhileConnected: false
      ) == true
    )
    #expect(
      VoiceController.shouldResumeListeningAfterSpaceSwitch(
        previousWasConversing: true,
        operatingMode: .alwaysListening,
        billsWhileConnected: true
      ) == true
    )
    #expect(
      VoiceController.shouldResumeListeningAfterSpaceSwitch(
        previousWasConversing: true,
        operatingMode: .off,
        billsWhileConnected: true
      ) == true
    )
  }

  @Test("does not unexpectedly wake microphone when previous space was not conversing")
  func respectsOperatingModeWhenIdle() {
    #expect(
      VoiceController.shouldResumeListeningAfterSpaceSwitch(
        previousWasConversing: false,
        operatingMode: .pushToTalk,
        billsWhileConnected: false
      ) == false
    )
    #expect(
      VoiceController.shouldResumeListeningAfterSpaceSwitch(
        previousWasConversing: false,
        operatingMode: .alwaysListening,
        billsWhileConnected: true
      ) == false
    )
    #expect(
      VoiceController.shouldResumeListeningAfterSpaceSwitch(
        previousWasConversing: false,
        operatingMode: .alwaysListening,
        billsWhileConnected: false
      ) == true
    )
  }
}
