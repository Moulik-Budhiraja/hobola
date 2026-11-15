import Foundation
import SQLite3

/// An in-memory SQLite FTS5 table, built fresh each time the `hobola` command
/// runs, and kept by the app's search while what it indexed hasn't changed.
/// Rows are keyed by the caller's own integer IDs.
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

    /// bm25 with the columns' weights, as an expression for `rows`: it's
    /// negative, and lower is better.
    var bm25: String { "bm25(entries, \(weights.map { String($0) }.joined(separator: ", ")))" }

    /// Rows matching an FTS5 query, best first, with any FTS5 expressions for
    /// each, such as `highlight(entries, 0, '<', '>')`. `order` replaces
    /// bm25 as what's best, lowest first. `among` keeps only those rows, in no
    /// particular order. Throws when FTS5 can't parse the query.
    func rows(
        matching query: String, expressions: [String], limit: Int, order: String? = nil, among ids: [Int64]? = nil
    ) throws -> [(id: Int64, values: [String])] {
        if sqlite3_get_autocommit(db) == 0 { try execute("COMMIT") }
        let selected = (["rowid"] + expressions).joined(separator: ", ")
        // Rows asked for by ID go in the caller's own order, so they aren't ranked.
        let filter = ids.map { " AND rowid IN (\($0.map(String.init).joined(separator: ", ")))" } ?? " ORDER BY \(order ?? bm25)"
        let statement = try prepare("SELECT \(selected) FROM entries WHERE entries MATCH ?\(filter) LIMIT \(limit)")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, query, -1, Self.transient)
        var rows: [(id: Int64, values: [String])] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure("Couldn't search for \"\(query)\"") }
            let values = expressions.indices.map { index in
                sqlite3_column_text(statement, Int32(index + 1)).map { String(cString: $0) } ?? ""
            }
            rows.append((sqlite3_column_int64(statement, 0), values))
        }
        return rows
    }

    /// Every row matching an FTS5 query, unranked.
    func ids(matching query: String) throws -> Set<Int64> {
        if sqlite3_get_autocommit(db) == 0 { try execute("COMMIT") }
        let statement = try prepare("SELECT rowid FROM entries WHERE entries MATCH ?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, query, -1, Self.transient)
        var ids = Set<Int64>()
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure("Couldn't search for \"\(query)\"") }
            ids.insert(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    private func run(_ query: String) throws -> [Hit] {
        let statement = try prepare(
            "SELECT rowid, snippet(entries, -1, '', '', '…', 24) FROM entries WHERE entries MATCH ? ORDER BY \(bm25)")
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
