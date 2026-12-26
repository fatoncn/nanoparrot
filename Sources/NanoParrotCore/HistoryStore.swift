import Foundation
import SQLite3

public enum HistoryWindow: Int, CaseIterable, Sendable {
    case quarter = 900, hour = 3600, day = 86400, week = 604800

    public var name: String {
        switch self {
        case .quarter: "15分"
        case .hour: "1小时"
        case .day: "24小时"
        case .week: "7天"
        }
    }

    var step: Int { self == .quarter ? 15 : rawValue / 96 }
}

public struct Bucket: Sendable {
    public let date: Date
    public let average: Double?
    public let maximum: Double?
    public let loss: Double
    public let samples: Int
    public let responses: Int
}

public actor HistoryStore {
    private let db: OpaquePointer
    private enum Failure: Error { case database }

    public init(path: String? = nil, now: Date = Date()) throws {
        let location: String
        if let path {
            location = path
        } else {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
                .appendingPathComponent("NanoParrot", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            location = directory.appendingPathComponent("history.sqlite3").path
        }
        var handle: OpaquePointer?
        guard sqlite3_open(location, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.database
        }
        sqlite3_busy_timeout(handle, 1000)
        do {
            try Self.run(handle, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS history(
                  time REAL NOT NULL, layer INTEGER NOT NULL, latency REAL, jitter REAL, loss REAL,
                  PRIMARY KEY(time, layer)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS layer_time ON history(layer, time);
                """)
            try Self.prune(handle, now)
        } catch {
            sqlite3_close(handle)
            throw error
        }
        db = handle
    }

    deinit { sqlite3_close(db) }

    private static func run(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
    }

    private static func prune(_ db: OpaquePointer, _ now: Date) throws {
        let cutoff = now.timeIntervalSince1970 - 30 * 86400
        try run(db, "DELETE FROM history WHERE time < \(cutoff)")
    }

    public func prune(now: Date = Date()) throws { try Self.prune(db, now) }

    public func record(_ readings: Samples, at date: Date = Date()) throws {
        var statement: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO history VALUES (?,?,?,?,?),(?,?,?,?,?),(?,?,?,?,?)"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(statement) }
        for layer in Layer.allCases {
            let index = Int32(layer.rawValue * 5 + 1)
            sqlite3_bind_double(statement, index, date.timeIntervalSince1970)
            sqlite3_bind_int(statement, index + 1, Int32(layer.rawValue))
            // Unbound values are NULL. Inactive layers never dilute loss or latency.
            guard let m = readings[layer]?.measurement else { continue }
            if let avg = m.avgLatencyMs { sqlite3_bind_double(statement, index + 2, avg) }
            if let jitter = m.jitterMs { sqlite3_bind_double(statement, index + 3, jitter) }
            sqlite3_bind_double(statement, index + 4, m.loss)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.database }
    }

    public func buckets(layer: Layer, window: HistoryWindow, now: Date = Date()) throws -> [Bucket] {
        let sql = """
            SELECT CAST((time - ?1) / ?2 AS INTEGER), avg(latency), max(latency),
                   avg(loss), count(*), count(latency)
            FROM history WHERE layer = ?3 AND time > ?1 AND time <= ?4 AND loss IS NOT NULL
            GROUP BY 1 ORDER BY 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure.database }
        defer { sqlite3_finalize(statement) }
        let start = now.timeIntervalSince1970 - Double(window.rawValue)
        sqlite3_bind_double(statement, 1, start)
        sqlite3_bind_double(statement, 2, Double(window.step))
        sqlite3_bind_int(statement, 3, Int32(layer.rawValue))
        sqlite3_bind_double(statement, 4, now.timeIntervalSince1970)
        var output: [Bucket] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return output
            case SQLITE_ROW:
                let time = start + sqlite3_column_double(statement, 0) * Double(window.step)
                let count = Int(sqlite3_column_int(statement, 5))
                output.append(Bucket(date: Date(timeIntervalSince1970: time),
                                     average: count > 0 ? sqlite3_column_double(statement, 1) : nil,
                                     maximum: count > 0 ? sqlite3_column_double(statement, 2) : nil,
                                     loss: sqlite3_column_double(statement, 3),
                                     samples: Int(sqlite3_column_int(statement, 4)), responses: count))
            default: throw Failure.database
            }
        }
    }
}
