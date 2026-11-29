import Testing

@testable import omp_bridge

@Suite struct ModelPinTests {
    private let offers = [
        ModelPin.Offer(provider: "opencode-go", id: "grok-4.7", name: "Grok 4.7"),
        ModelPin.Offer(provider: "xai-oauth", id: "grok-4.7", name: "Grok 4.7"),
        ModelPin.Offer(provider: "xai-oauth", id: "grok-4.3", name: "Grok 4.3"),
        ModelPin.Offer(provider: "openrouter", id: "anthropic/claude-x", name: "Claude X"),
    ]

    @Test func aBareIdThatIsTheModelInHandChangesNothing() {
        #expect(ModelPin.isHeld("grok-4.7", by: "xai-oauth/grok-4.7"))
        #expect(ModelPin.isHeld("xai-oauth/grok-4.7", by: "xai-oauth/grok-4.7"))
        #expect(ModelPin.isHeld("", by: "xai-oauth/grok-4.7"))
        #expect(!ModelPin.isHeld("opencode-go/grok-4.7", by: "xai-oauth/grok-4.7"))
        #expect(!ModelPin.isHeld("grok-4.3", by: "xai-oauth/grok-4.7"))
        #expect(!ModelPin.isHeld("grok-4.7", by: ""))
    }

    @Test func aNamedDoorIsTakenAtItsWord() {
        #expect(
            ModelPin.choose("opencode-go/grok-4.7", among: offers, current: "xai-oauth/grok-4.7")?
                .qualified == "opencode-go/grok-4.7")
    }

    @Test func aBareIdStaysOnTheDoorTheConversationIsOn() {
        #expect(
            ModelPin.choose("grok-4.7", among: offers, current: "xai-oauth/grok-4.3")?.qualified
                == "xai-oauth/grok-4.7")
        #expect(
            ModelPin.choose("server/grok-4.7", among: offers, current: "xai-oauth/grok-4.3")?
                .qualified == "xai-oauth/grok-4.7")
        #expect(
            ModelPin.choose("grok-4.7", among: offers, current: "")?.qualified
                == "opencode-go/grok-4.7")
    }

    @Test func anIdWithASlashAndANameAreFoundAndAStrangerIsNot() {
        #expect(
            ModelPin.choose("anthropic/claude-x", among: offers, current: "")?.qualified
                == "openrouter/anthropic/claude-x")
        #expect(ModelPin.choose("Grok 4.3", among: offers, current: "")?.id == "grok-4.3")
        #expect(ModelPin.choose("ghost", among: offers, current: "xai-oauth/grok-4.7") == nil)
    }
}
