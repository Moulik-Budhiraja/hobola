import Foundation

/// A name or term the transcriber gets wrong, and the ways it has written it.
struct VocabularyTerm: Codable, Identifiable, Hashable {
    var term: String
    /// Misheard spellings seen so far, like "Grenal" for "Granola".
    var heard: [String] = []
    var addedAt = Date()
    /// The topics whose notes taught it. Nil for a word the owner added.
    /// Forget removes a word learned only from conversations it deleted.
    var sources: [Int]? = nil

    var id: String { term.lowercased() }
}

/// The words Hobola has learned, saved in `vocabulary.json` next to the
/// recordings. The note writer adds a word when it works out what a garbled
/// name was, and the owner can add and remove them in Settings. Both agents
/// are given the list, so a name worked out once is read right from then on,
/// and search looks for the misheard spellings too.
enum Vocabulary {
    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("vocabulary.json")
    /// The most terms an agent is given, newest first.
    private static let promptLimit = 200

    static func load() -> [VocabularyTerm] {
        guard let data = try? Data(contentsOf: fileURL),
            let terms = try? TopicStore.decoder.decode([VocabularyTerm].self, from: data)
        else { return [] }
        return terms
    }

    static func save(_ terms: [VocabularyTerm]) {
        let sorted = terms.sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? TopicStore.encoder.encode(sorted).write(to: fileURL, options: .atomic)
    }

    /// Adds terms to the saved list, joining the misheard spellings of a term
    /// that's already there. Returns the list as saved.
    @discardableResult
    static func add(_ new: [VocabularyTerm]) -> [VocabularyTerm] {
        var terms = load()
        for item in new {
            guard let cleaned = clean(item) else { continue }
            if let index = terms.firstIndex(where: { $0.id == cleaned.id }) {
                for spelling in cleaned.heard
                where !terms[index].heard.contains(where: { $0.caseInsensitiveCompare(spelling) == .orderedSame }) {
                    terms[index].heard.append(spelling)
                }
                // Added by hand as well as learned, it's the owner's to keep.
                if let sources = cleaned.sources, let known = terms[index].sources {
                    terms[index].sources = Array(Set(known + sources)).sorted()
                } else {
                    terms[index].sources = nil
                }
            } else {
                terms.append(cleaned)
            }
        }
        save(terms)
        return terms
    }

    /// Drops what was learned from these topics' notes: a word learned only
    /// from them goes, with its spellings.
    static func forget(topics: Set<Int>) {
        guard !topics.isEmpty else { return }
        let terms = load()
        let kept = terms.compactMap { term -> VocabularyTerm? in
            guard let sources = term.sources, !topics.isDisjoint(with: sources) else { return term }
            let left = sources.filter { !topics.contains($0) }
            guard !left.isEmpty else { return nil }
            var term = term
            term.sources = left
            return term
        }
        if kept != terms { save(kept) }
    }

    static func remove(_ id: String) -> [VocabularyTerm] {
        let terms = load().filter { $0.id != id }
        save(terms)
        return terms
    }

    /// Trims a term and its spellings, and drops spellings that are the term
    /// itself. Nil when there's no term left, or it's too long to be a name.
    static func clean(_ item: VocabularyTerm) -> VocabularyTerm? {
        let term = item.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.count <= 60, term.split(separator: " ").count <= 5 else { return nil }
        var heard: [String] = []
        for spelling in item.heard.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        where !spelling.isEmpty && spelling.count <= 60 && spelling.caseInsensitiveCompare(term) != .orderedSame
            && !heard.contains(where: { $0.caseInsensitiveCompare(spelling) == .orderedSame })
        {
            heard.append(spelling)
        }
        return VocabularyTerm(term: term, heard: heard, addedAt: item.addedAt, sources: item.sources)
    }

    /// The list as the agents read it: one term per line with its misheard spellings.
    static func listing(_ terms: [VocabularyTerm]) -> String {
        terms.sorted { $0.addedAt > $1.addedAt }.prefix(promptLimit)
            .sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
            .map { term in
                term.heard.isEmpty ? term.term : "\(term.term) (heard as: \(term.heard.joined(separator: ", ")))"
            }
            .joined(separator: "\n")
    }

    /// A section for an agent's prompt, or nothing when no words are saved.
    static func promptSection() -> String {
        let terms = load()
        guard !terms.isEmpty else { return "" }
        return """


            ## Words these people use

            Names and terms the transcriber often gets wrong, with spellings it has produced for them. When a line has one of these spellings, or something that sounds like the word, read it as the word.

            \(listing(terms))
            """
    }

    /// For search: each word of a term or one of its spellings, lowercased,
    /// to everything else it might have been written as.
    static func alternatives(_ terms: [VocabularyTerm]) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for term in terms {
            let spellings = [term.term] + term.heard
            for spelling in spellings {
                let key = spelling.lowercased()
                out[key, default: []].formUnion(spellings.map { $0.lowercased() }.filter { $0 != key })
            }
        }
        return out
    }
}
