import Testing

@testable import omp_bridge

@Suite struct BuiltBehindTests {
    @Test func aCheckoutCommittedPastTheBuildOffersAnUpdate() {
        #expect(OmpVersion.builtBehind(stamped: "738b29f", checkout: "bb15d2f"))
    }

    @Test func theCommitTheProgramWasBuiltFromOffersNothing() {
        #expect(!OmpVersion.builtBehind(stamped: "bb15d2f", checkout: "bb15d2f"))
        #expect(!OmpVersion.builtBehind(stamped: "bb15d2f", checkout: "bb15d2fa"))
        #expect(!OmpVersion.builtBehind(stamped: "bb15d2fa91", checkout: "bb15d2f"))
    }

    @Test func anUnknownBuildOrCheckoutOffersNothing() {
        #expect(!OmpVersion.builtBehind(stamped: nil, checkout: "bb15d2f"))
        #expect(!OmpVersion.builtBehind(stamped: "738b29f", checkout: nil))
        #expect(!OmpVersion.builtBehind(stamped: "", checkout: "bb15d2f"))
    }
}
