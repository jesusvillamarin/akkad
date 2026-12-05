import Testing

@testable import AkkadSession

@Suite("SessionState")
@MainActor
struct SessionStateTests {
  @Test func clearNoticeRemovesTheNotice() {
    let state = SessionState()
    state.assistantNotice = "Check your Anthropic key"
    state.clearNotice()
    #expect(state.assistantNotice == nil)
  }

  @Test func clearNoticeWithoutNoticeIsANoOp() {
    let state = SessionState()
    state.clearNotice()
    #expect(state.assistantNotice == nil)
  }
}
