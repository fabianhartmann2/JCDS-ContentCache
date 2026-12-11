import Foundation
import SQLite3

enum TelemetryDatabaseError: Error {
    case sqlite(Int32)
    case invalidDirectory
}

final class TelemetryDatabase {
    enum Value {
        case text(String), integer(Int64), real(Double), blob(Data), null
    }

    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        var database: OpaquePointer?
        let code = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil)
        guard code == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw TelemetryDatabaseError.sqlite(code)
        }
        handle = database
        sqlite3_busy_timeout(handle, 1_000)
    }

    deinit { sqlite3_close(handle) }

    func script(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw TelemetryDatabaseError.sqlite(code) }
    }

    func statement(_ sql: String, _ arguments: [Value] = []) throws -> Statement {
        var pointer: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &pointer, nil)
        guard code == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_finalize(pointer) }
            throw TelemetryDatabaseError.sqlite(code)
        }
        let statement = Statement(pointer)
        for (index, value) in arguments.enumerated() { try statement.bind(value, at: Int32(index + 1)) }
        return statement
    }

    func execute(_ sql: String, _ arguments: [Value] = []) throws {
        _ = try statement(sql, arguments).step()
    }

    final class Statement {
        private let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { sqlite3_finalize(pointer) }

        func bind(_ value: Value, at index: Int32) throws {
            let code: Int32
            switch value {
            case .null: code = sqlite3_bind_null(pointer, index)
            case .text(let string): code = sqlite3_bind_text(pointer, index, string, -1, TelemetryDatabase.transient)
            case .integer(let int): code = sqlite3_bind_int64(pointer, index, int)
            case .real(let number): code = sqlite3_bind_double(pointer, index, number)
            case .blob(let data):
                code = data.withUnsafeBytes {
                    sqlite3_bind_blob(pointer, index, $0.baseAddress, Int32($0.count), TelemetryDatabase.transient)
                }
            }
            guard code == SQLITE_OK else { throw TelemetryDatabaseError.sqlite(code) }
        }

        func step() throws -> Bool {
            let code = sqlite3_step(pointer)
            if code == SQLITE_ROW { return true }
            if code == SQLITE_DONE { return false }
            throw TelemetryDatabaseError.sqlite(code)
        }

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(pointer, column) }

        func optionalInt(_ column: Int32) -> Int64? {
            sqlite3_column_type(pointer, column) == SQLITE_NULL ? nil : int(column)
        }
        func double(_ column: Int32) -> Double { sqlite3_column_double(pointer, column) }
        func optionalDouble(_ column: Int32) -> Double? {
            sqlite3_column_type(pointer, column) == SQLITE_NULL ? nil : double(column)
        }
        func text(_ column: Int32) -> String { sqlite3_column_text(pointer, column).map { String(cString: $0) } ?? "" }
        func data(_ column: Int32) -> Data {
            guard let blob = sqlite3_column_blob(pointer, column) else { return Data() }
            return Data(bytes: blob, count: Int(sqlite3_column_bytes(pointer, column)))
        }
    }
}
