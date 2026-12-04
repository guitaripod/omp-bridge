import Foundation
import Testing

@testable import omp_bridge

@Suite struct CatalogFreshnessTests {
    private let stamp = Date(timeIntervalSince1970: 1_000_000)

    @Test func aCatalogRewrittenSinceLaunchMakesTheEngineStale() {
        #expect(CatalogFreshness.isStale(seen: stamp, current: stamp.addingTimeInterval(1)))
        #expect(CatalogFreshness.isStale(seen: nil, current: stamp))
    }

    @Test func theCatalogTheEngineSawKeepsIt() {
        #expect(!CatalogFreshness.isStale(seen: stamp, current: stamp))
    }

    @Test func aClockThatMovedBackStillRetiresOnceAndThenSettles() {
        let older = stamp.addingTimeInterval(-3600)
        #expect(CatalogFreshness.isStale(seen: stamp, current: older))
        #expect(!CatalogFreshness.isStale(seen: older, current: older))
    }

    @Test func aMissingCatalogNeverRetiresAnEngine() {
        #expect(!CatalogFreshness.isStale(seen: stamp, current: nil))
        #expect(!CatalogFreshness.isStale(seen: nil, current: nil))
        #expect(CatalogFreshness.changedAt("/nonexistent/models.yml") == nil)
    }

    @Test func theCatalogFollowsTheAgentDirectoryOmpIsGiven() {
        #expect(CatalogFreshness.modelsFile(environment: ["PI_CODING_AGENT_DIR": "/tmp/agent"]) == "/tmp/agent/models.yml")
        #expect(CatalogFreshness.modelsFile(environment: ["PI_CODING_AGENT_DIR": ""]).hasSuffix("/.omp/agent/models.yml"))
        #expect(CatalogFreshness.modelsFile(environment: [:]).hasSuffix("/.omp/agent/models.yml"))
    }

    @Test func aRewrittenCatalogReadsAsChanged() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString).yml")
        defer { try? FileManager.default.removeItem(at: file) }
        try "providers: {}\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        let seen = CatalogFreshness.changedAt(file.path)
        #expect(!CatalogFreshness.isStale(seen: seen, current: CatalogFreshness.changedAt(file.path)))
        try "providers: {changed: true}\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(CatalogFreshness.isStale(seen: seen, current: CatalogFreshness.changedAt(file.path)))
    }
}
