import Foundation

/// Which of the engine's models a client's word for one means.
///
/// The same model id can stand behind two doors (Grok through an xAI sign-in and through an
/// OpenCode Go plan), and they are two accounts. A client that names the door is taken at its
/// word. One that names only the id is asking for the model the conversation already runs when
/// the id is the same, never for whichever door the catalog happens to list first: that moved a
/// conversation onto another account's plan the moment a second door appeared.
enum ModelPin {
    struct Offer: Equatable {
        let provider: String
        let id: String
        var name: String?

        init(provider: String, id: String, name: String? = nil) {
            self.provider = provider
            self.id = id
            self.name = name
        }

        /// A `provider/id` word split at its first slash, or nothing for a bare id.
        init?(qualified word: String) {
            let parts = word.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            self.init(provider: parts[0], id: parts[1])
        }

        var qualified: String { provider + "/" + id }
    }

    /// Whether the conversation already runs what the client asked for, so nothing is set: the
    /// same word, or a bare id that is the id of the model in hand.
    static func isHeld(_ wanted: String, by current: String) -> Bool {
        if wanted.isEmpty || wanted == current { return true }
        guard let held = Offer(qualified: current) else { return false }
        return held.id == wanted
    }

    /// The offer a word means: the door it names when the catalog has it, else the id (the whole
    /// word, which may itself hold a slash, or what follows a door the catalog does not know)
    /// through the door the conversation is on, else through the only or the first door offering it.
    static func choose(_ wanted: String, among offers: [Offer], current: String) -> Offer? {
        let named = Offer(qualified: wanted)
        if let named, let exact = offers.first(where: { $0.provider == named.provider && $0.id == named.id }) {
            return exact
        }
        for word in [wanted, named?.id].compactMap({ $0 }) {
            let matches = offers.filter { $0.id == word || $0.name == word }
            guard !matches.isEmpty else { continue }
            let door = Offer(qualified: current)?.provider
            return matches.first { $0.provider == door } ?? matches[0]
        }
        return nil
    }
}
