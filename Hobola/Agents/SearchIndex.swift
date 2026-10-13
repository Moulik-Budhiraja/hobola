import Foundation
import SQLite3

/// An in-memory SQLite FTS5 table, built fresh each time the `hobola` command
/// runs. Rows are keyed by the caller's own integer IDs.
final class SearchIndex {
    struct Hit {
        let id: Int64
        let snippet: String
    }

    private var db: OpaquePointer?
    private let columns: [String]
    private let weights: [Double]

    /// `columns` with their bm25 weights, most important first.
    init(columns: [(name: String, weight: Double)]) throws {
        self.columns = columns.map(\.name)
        weights = columns.map(\.weight)
        guard sqlite3_open(":memory:", &db) == SQLITE_OK else { throw failure("Couldn't open the search index") }
        try execute(
            "CREATE VIRTUAL TABLE entries USING fts5(\(self.columns.joined(separator: ", ")), tokenize = 'porter unicode61 remove_diacritics 2')"
        )
        try execute("BEGIN")
    }

    deinit { sqlite3_close(db) }

    func insert(id: Int64, _ values: [String]) throws {
        let placeholders = Array(repeating: "?", count: values.count + 1).joined(separator: ", ")
        let statement = try prepare("INSERT INTO entries (rowid, \(columns.joined(separator: ", "))) VALUES (\(placeholders))")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        for (index, value) in values.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 2), value, -1, Self.transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure("Couldn't index a note") }
    }

    /// Matches for an FTS5 query, best first. A query FTS5 can't parse, like
    /// one with a stray hyphen or colon, is searched as plain words instead.
    func search(_ query: String) throws -> [Hit] {
        if sqlite3_get_autocommit(db) == 0 { try execute("COMMIT") }
        do {
            return try run(query)
        } catch {
            let words = query.split(whereSeparator: \.isWhitespace)
                .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
                .filter { $0 != "\"\"" }
            guard !words.isEmpty else { return [] }
            return try run(words.joined(separator: " "))
        }
    }

    private func run(_ query: String) throws -> [Hit] {
        let ranking = weights.map { String($0) }.joined(separator: ", ")
        let statement = try prepare(
            "SELECT rowid, snippet(entries, -1, '', '', '…', 24) FROM entries WHERE entries MATCH ? ORDER BY bm25(entries, \(ranking))"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, query, -1, Self.transient)
        var hits: [Hit] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure("Couldn't search for \"\(query)\"") }
            let snippet = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            hits.append(Hit(id: sqlite3_column_int64(statement, 0), snippet: snippet))
        }
        return hits
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure("Search index error") }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure("Search index error") }
        return statement
    }

    private func failure(_ message: String) -> RunState.Failure {
        RunState.Failure("\(message): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "no database").")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
