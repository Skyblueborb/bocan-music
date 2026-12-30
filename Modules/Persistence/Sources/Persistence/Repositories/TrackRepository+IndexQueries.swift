import Foundation
import GRDB
import SQLite3

// MARK: - Seed & resolver projections

/// Lightweight scan-seeding and playlist-resolution index projections on ``TrackRepository``.
public extension TrackRepository {
    /// Lightweight projection returned by ``fetchEnabledSeedInfo()`` for
    /// change-detector seeding without hydrating full `Track` records,
    /// `file_bookmark` BLOBs, or `extended_tags` JSON payloads.
    struct SeedInfo: Sendable, Equatable {
        public let fileURL: String
        public let fileMtime: Int64
        public let fileSize: Int64
        public let hasTagMap: Bool

        public init(fileURL: String, fileMtime: Int64, fileSize: Int64, hasTagMap: Bool) {
            self.fileURL = fileURL
            self.fileMtime = fileMtime
            self.fileSize = fileSize
            self.hasTagMap = hasTagMap
        }
    }

    /// Lightweight projection returned by ``fetchResolverIndex()`` for
    /// O(N + M) batch playlist resolution.
    struct ResolverEntry: Sendable, Equatable {
        public let id: Int64
        public let fileURL: String
        public let title: String?
        public let artistName: String?
        public let duration: Double
        public let disabled: Bool

        public init(
            id: Int64,
            fileURL: String,
            title: String?,
            artistName: String?,
            duration: Double,
            disabled: Bool
        ) {
            self.id = id
            self.fileURL = fileURL
            self.title = title
            self.artistName = artistName
            self.duration = duration
            self.disabled = disabled
        }
    }

    /// Fetches minimal change-detection fields for all enabled tracks using
    /// direct `sqlite3_step` column reads to avoid per-row GRDB `Row` boxing.
    func fetchEnabledSeedInfo() async throws -> [SeedInfo] {
        try await self.database.read { db in
            let sql = "SELECT file_url, file_mtime, file_size, extended_tags IS NOT NULL FROM tracks WHERE disabled = 0"
            guard let conn = db.sqliteConnection else {
                let rows = try Row.fetchCursor(db, sql: sql)
                var result: [SeedInfo] = []
                while let row = try rows.next() {
                    result.append(SeedInfo(
                        fileURL: row[0],
                        fileMtime: row[1],
                        fileSize: row[2],
                        hasTagMap: (row[3] as Int64) != 0
                    ))
                }
                return result
            }
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(conn, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                throw DatabaseError(resultCode: ResultCode(rawValue: rc), message: String(cString: sqlite3_errmsg(conn)))
            }
            defer { sqlite3_finalize(stmt) }
            var result: [SeedInfo] = []
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_ROW {
                    let urlPtr = sqlite3_column_text(stmt, 0)
                    let urlLen = Int(sqlite3_column_bytes(stmt, 0))
                    let url = urlPtr.map {
                        String(bytes: UnsafeBufferPointer(start: $0, count: urlLen), encoding: .utf8) ?? ""
                    } ?? ""
                    let mtime = sqlite3_column_int64(stmt, 1)
                    let size = sqlite3_column_int64(stmt, 2)
                    let hasTagMap = sqlite3_column_int64(stmt, 3) != 0
                    result.append(SeedInfo(fileURL: url, fileMtime: mtime, fileSize: size, hasTagMap: hasTagMap))
                } else if step == SQLITE_DONE {
                    break
                } else {
                    throw DatabaseError(resultCode: ResultCode(rawValue: step), message: String(cString: sqlite3_errmsg(conn)))
                }
            }
            return result
        }
    }

    /// Fetches the lightweight track index used by batch playlist resolution.
    /// Includes disabled tracks so exact `file_url` lookups match
    /// ``fetchOne(fileURL:)`` while filename and metadata lookups filter to
    /// enabled rows.
    func fetchResolverIndex() async throws -> [ResolverEntry] {
        try await self.database.read { db in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT tracks.id, tracks.file_url, tracks.title, artists.name, tracks.duration, tracks.disabled
                FROM tracks
                LEFT JOIN artists ON artists.id = tracks.artist_id
                ORDER BY tracks.id
                """
            )
            var result: [ResolverEntry] = []
            while let row = try rows.next() {
                let id: Int64 = row[0]
                let fileURL: String = row[1]
                let title: String? = row[2]
                let artistName: String? = row[3]
                let duration: Double = row[4]
                let disabled: Bool = (row[5] as Int64) != 0
                result.append(ResolverEntry(
                    id: id,
                    fileURL: fileURL,
                    title: title,
                    artistName: artistName,
                    duration: duration,
                    disabled: disabled
                ))
            }
            return result
        }
    }
}
