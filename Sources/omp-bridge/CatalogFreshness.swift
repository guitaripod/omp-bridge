import Foundation

/// Whether an engine still runs the model catalog on disk.
///
/// oh-my-pi reads `models.yml` once, when it starts, and a conversation's engine lives for as long
/// as the chat stays open. A catalog rewritten under it (a model's efforts narrowed, a reasoning
/// switch turned off) never reached that chat: it went on sending what the old file said, and a
/// template that refuses the old value answered every turn with a 500 until the bridge restarted.
/// An engine is stale once the file's modification time differs from the one it saw at launch;
/// comparing stamps rather than clocks keeps a file dated in the future, or a clock that moved,
/// from retiring the same engine on every turn.
enum CatalogFreshness {
    static func modelsFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let configured = environment["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let agentDir = configured ?? NSString(string: "~/.omp/agent").expandingTildeInPath
        return (agentDir as NSString).appendingPathComponent("models.yml")
    }

    static func changedAt(_ path: String = modelsFile()) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    static func isStale(seen: Date?, current: Date?) -> Bool {
        guard let current else { return false }
        return current != seen
    }
}
