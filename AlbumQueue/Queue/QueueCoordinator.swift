import Foundation

enum AddResult: Sendable {
    case added, alreadyQueued
}

struct QueueStatus: Sendable {
    let state: PlaylistState?
    enum Operation: Sendable { case creation, change }

    let operation: Operation?
    let recoveryMessage: String?
    var pending: Bool { operation != nil }
}

actor QueueCoordinator {
    private let api: any SpotifyServing
    private let file: URL?
    private let uncertaintyDelay: TimeInterval
    private var records: [String: QueueRecord]?
    private var busy = false

    init(api: any SpotifyServing, file: URL?, uncertaintyDelay: TimeInterval = 30) {
        self.api = api
        self.file = file
        self.uncertaintyDelay = uncertaintyDelay
    }

    func refresh(account: SpotifyAccount, resume: Bool = true) async throws -> QueueStatus {
        try begin()
        defer { busy = false }
        var record = try load(account)
        var message: String?
        if resume && (record.creation != nil || record.change != nil) {
            do {
                try await recoverCreation(&record, account: account)
                if record.change != nil { _ = try await resumeChange(&record, account: account) }
            } catch AppError.signInRequired {
                throw AppError.signInRequired
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                message = error.localizedDescription
            }
        }
        let operation: QueueStatus.Operation? = record.creation != nil ? .creation
            : record.change != nil ? .change : nil
        if operation != nil && message == nil {
            message = "更新が保留中です。「次に聴く」を更新してSpotifyの反映状況を確認してください。"
        }
        guard let id = record.playlistID else {
            return QueueStatus(state: nil, operation: operation, recoveryMessage: message)
        }
        do {
            let state = try await stableState(id, account: account)
            return QueueStatus(state: state, operation: operation, recoveryMessage: message)
        } catch AppError.notFound where operation == nil {
            record.playlistID = nil
            try save(record, account)
            return QueueStatus(state: nil, operation: nil,
                               recoveryMessage: "接続していたプレイリストが見つかりません。既存のリストに再接続できます。")
        } catch AppError.playlistIneligible {
            return QueueStatus(state: nil, operation: operation, recoveryMessage: AppError.playlistIneligible.localizedDescription)
        } catch AppError.signInRequired {
            throw AppError.signInRequired
        } catch where operation != nil && !Task.isCancelled {
            return QueueStatus(state: nil, operation: operation, recoveryMessage: message)
        }
    }

    func reconnectOptions(account: SpotifyAccount) async throws -> [Playlist] {
        try await api.playlists().filter { $0.isOwned(by: account) }
    }

    func reconnect(to id: String, account: SpotifyAccount) async throws -> PlaylistState {
        try begin()
        defer { busy = false }
        var record = try load(account)
        guard record.change == nil else { throw unresolved }
        let state = try await stableState(id, account: account)
        record.playlistID = id
        record.creation = nil
        try save(record, account)
        return state
    }

    func discardPending(account: SpotifyAccount) async throws {
        try begin()
        defer { busy = false }
        var record = try load(account)
        if let creation = record.creation {
            try waitForPossibleWrite(since: creation.sentAt)
            let matches = try await matchingPlaylists(marker: creation.marker, account: account)
            guard matches.count <= 1 else { throw unresolved }
            if let match = matches.first { record.playlistID = match.id }
            record.creation = nil
        }
        if let attempt = record.change?.attempt { try waitForPossibleWrite(since: attempt.sentAt) }
        record.change = nil
        try save(record, account)
    }

    func add(_ album: Album, account: SpotifyAccount) async throws -> AddResult {
        try begin()
        defer { busy = false }
        var record = try load(account)
        try await recoverCreation(&record, account: account)
        if let previous = record.change {
            _ = try await resumeChange(&record, account: account)
            if previous.kind == .append && previous.albumID == album.id { return .added }
        }

        let existing: PlaylistState?
        if let id = record.playlistID {
            let state = try await stableState(id, account: account)
            if state.items.contains(where: { $0.album?.id == album.id }) { return .alreadyQueued }
            existing = state
        } else {
            existing = nil
        }

        let tracks = try await api.tracks(albumID: album.id).sorted { ($0.disc, $0.number) < ($1.disc, $1.number) }
        var unavailable = tracks.compactMap { track -> String? in
            if let reason = track.unavailable { return "\(track.name) — \(reason)" }
            return track.uri == nil ? "\(track.name) — Spotifyの曲URIを取得できません" : nil
        }
        if let restriction = album.restriction { unavailable.append(restriction) }
        if tracks.isEmpty || (album.trackCount.map { $0 != tracks.count } ?? false) {
            unavailable.append("Spotifyから全曲の情報を取得できませんでした。")
        }
        guard unavailable.isEmpty else { throw AppError.unavailable(unavailable) }

        let state: PlaylistState
        if let existing {
            state = try await stableState(existing.playlist.id, account: account)
            if state.items.contains(where: { $0.album?.id == album.id }) { return .alreadyQueued }
        } else {
            state = try await create(&record, account: account)
        }
        let before = try entries(state)
        let uris = tracks.compactMap(\.uri)
        let after = before + uris.map { Entry(uri: $0, albumID: album.id) }
        record.change = QueueChange(kind: .append, playlistID: state.playlist.id, albumID: album.id,
                                    before: before, after: after, uris: uris, initialSnapshot: state.snapshot)
        try save(record, account)
        _ = try await resumeChange(&record, account: account)
        return .added
    }

    func remove(_ selection: QueueRemoval, account: SpotifyAccount) async throws {
        try begin()
        defer { busy = false }
        var record = try load(account)
        guard record.change == nil, record.creation == nil else { throw unresolved }
        guard let id = record.playlistID, id == selection.playlistID else { throw changed }
        let state = try await stableState(id, account: account)
        let positions = Set(selection.positions)
        guard selection.snapshot == state.snapshot, !positions.isEmpty,
              positions.isSubset(of: Set(state.groups.flatMap(\.positions))),
              let last = selection.positions.last, let albumID = state.items[last].album?.id else { throw changed }
        let before = try entries(state)
        let target = selection.positions.map { state.items[$0] }
        let otherItems = state.items.enumerated().filter { !positions.contains($0.offset) }.map(\.element)
        let matchingURIs = Set(target.flatMap { [$0.uri, $0.alternateURI].compactMap { $0 } })
        guard otherItems.allSatisfy({ item in
            [item.uri, item.alternateURI].compactMap { $0 }.allSatisfy { !matchingURIs.contains($0) }
        }) else {
            throw AppError.queue("選んだ曲がプレイリスト内の別の位置にもあります。Spotifyで対象の曲を外してください。")
        }

        var seen: Set<String> = []
        let uris = target.compactMap(\.uri).filter { seen.insert($0).inserted }
        let after = before.enumerated().compactMap { positions.contains($0.offset) ? nil : $0.element }
        record.change = QueueChange(kind: .remove, playlistID: id, albumID: albumID,
                                    before: before, after: after, uris: uris, initialSnapshot: state.snapshot)
        try save(record, account)
        _ = try await resumeChange(&record, account: account)
    }

    private func begin() throws {
        guard !busy else { throw AppError.queue("プレイリストを更新しています。処理が終わってから再試行してください。") }
        busy = true
    }

    private func stableState(_ id: String, account: SpotifyAccount) async throws -> PlaylistState {
        for _ in 0..<3 {
            let before = try await api.playlist(id: id)
            let initialSnapshot = try validate(before, account: account)
            let items = try await api.playlistItems(id: id)
            let after = try await api.playlist(id: id)
            let snapshot = try validate(after, account: account)
            if initialSnapshot == snapshot {
                return PlaylistState(playlist: after, snapshot: snapshot, items: items)
            }
        }
        throw changed
    }

    private func validate(_ playlist: Playlist, account: SpotifyAccount) throws -> String {
        guard playlist.isOwned(by: account) else {
            throw AppError.playlistIneligible
        }
        guard let snapshot = playlist.snapshot, !snapshot.isEmpty else { throw AppError.invalidResponse }
        return snapshot
    }

    private func entries(_ state: PlaylistState) throws -> [Entry] {
        try state.items.map { item in
            guard let uri = item.uri, !uri.isEmpty else {
                throw AppError.queue("Spotifyが識別情報を返さない項目があります。プレイリストをSpotifyで確認してください。")
            }
            return Entry(uri: uri, albumID: item.album?.id)
        }
    }

    private func create(_ record: inout QueueRecord, account: SpotifyAccount) async throws -> PlaylistState {
        let marker = "AlbumQueue: \(UUID().uuidString)"
        record.creation = PlaylistCreation(marker: marker, sentAt: .now)
        try save(record, account)
        let playlist: Playlist
        do {
            playlist = try await api.createPlaylist(marker: marker)
        } catch {
            if wasRejected(error) {
                record.creation = nil
                try save(record, account)
                throw error
            }
            // A lost POST response may still have created a playlist. Only the unique marker can link it automatically.
            try await recoverCreation(&record, account: account)
            guard let id = record.playlistID else { throw error }
            return try await stableState(id, account: account)
        }
        _ = try validate(playlist, account: account)
        record.playlistID = playlist.id
        record.creation = nil
        try save(record, account)
        return try await stableState(playlist.id, account: account)
    }

    private func recoverCreation(_ record: inout QueueRecord, account: SpotifyAccount) async throws {
        guard let creation = record.creation else { return }
        let matches = try await matchingPlaylists(marker: creation.marker, account: account)
        guard matches.count == 1, let playlist = matches.first else {
            throw AppError.queue("専用プレイリストの作成結果を確認できません。Spotifyで一覧を確認し、更新するか、本人所有のリストを選んで再接続してください。")
        }
        record.playlistID = playlist.id
        record.creation = nil
        try save(record, account)
    }

    private func matchingPlaylists(marker: String, account: SpotifyAccount) async throws -> [Playlist] {
        try await api.playlists().filter {
            $0.description == marker && $0.isOwned(by: account)
        }
    }

    private func resumeChange(_ record: inout QueueRecord, account: SpotifyAccount) async throws -> PlaylistState {
        guard var change = record.change, record.playlistID == change.playlistID else { throw unresolved }
        var state = try await stableState(change.playlistID, account: account)
        while true {
            let current = try entries(state)
            let expected = change.expected(after: change.completed)
            if change.completed == change.uris.count {
                guard current == change.after else { throw changed }
                record.change = nil
                try save(record, account)
                return state
            }

            let end = min(change.completed + 100, change.uris.count)
            let next = change.expected(after: end)
            if change.attempt != nil, current == next {
                change.completed = end
                change.snapshot = state.snapshot
                change.attempt = nil
                record.change = change
                try save(record, account)
                continue
            }
            guard current == expected, change.snapshot == state.snapshot else { throw changed }
            try checkUncertain(change.attempt)
            try Task.checkCancellation()
            let batch = Array(change.uris[change.completed..<end])
            change.attempt = WriteAttempt(sentAt: .now, acknowledged: false)
            record.change = change
            try save(record, account)
            do {
                switch change.kind {
                case .append: try await api.append(batch, to: change.playlistID)
                case .remove: try await api.remove(batch, from: change.playlistID, snapshot: change.snapshot)
                }
            } catch {
                if wasRejected(error) {
                    change.attempt = nil
                    record.change = change
                    try save(record, account)
                    throw error
                }
                if Task.isCancelled { throw error }
                state = try await stableState(change.playlistID, account: account)
                if try entries(state) == next { continue }
                if try entries(state) != expected || state.snapshot != change.snapshot { throw changed }
                throw AppError.queue("Spotifyへの更新結果を確認できません。少し待ってから「次に聴く」を更新してください。")
            }

            change.attempt?.acknowledged = true
            record.change = change
            try save(record, account)
            state = try await stableState(change.playlistID, account: account)
        }
    }

    private func checkUncertain(_ attempt: WriteAttempt?) throws {
        guard let attempt else { return }
        if attempt.acknowledged {
            throw AppError.queue("Spotifyが更新を受け付けました。反映を確認できるまで更新を保留します。")
        }
        try waitForPossibleWrite(since: attempt.sentAt)
    }

    private func waitForPossibleWrite(since date: Date) throws {
        guard Date().timeIntervalSince(date) >= uncertaintyDelay else {
            throw AppError.queue("Spotifyへの更新結果を確認中です。少し待ってから手動で更新してください。")
        }
    }

    private func wasRejected(_ error: any Error) -> Bool {
        switch error as? AppError {
        case .signInRequired, .forbidden, .notFound, .rateLimited: true
        case .http(let status): (400..<500).contains(status) && status != 408
        default: false
        }
    }

    private var changed: AppError {
        .queue("Spotify側の曲順または構成が変わりました。「次に聴く」を更新し、内容を確認してください。")
    }

    private var unresolved: AppError {
        .queue("前の更新が保留中です。「次に聴く」で内容を確認してください。")
    }

    private func load(_ account: SpotifyAccount) throws -> QueueRecord {
        if records == nil {
            if let file, FileManager.default.fileExists(atPath: file.path) {
                records = try JSONDecoder().decode([String: QueueRecord].self, from: Data(contentsOf: file))
            } else {
                records = [:]
            }
        }
        return records?[account.id] ?? QueueRecord()
    }

    private func save(_ record: QueueRecord, _ account: SpotifyAccount) throws {
        var updated = records ?? [:]
        updated[account.id] = record
        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        records = updated
    }
}

private struct QueueRecord: Codable {
    var playlistID: String?
    var creation: PlaylistCreation?
    var change: QueueChange?
}

private struct PlaylistCreation: Codable {
    let marker: String
    let sentAt: Date
}

private struct Entry: Codable, Equatable {
    let uri: String
    let albumID: String?
}

private struct WriteAttempt: Codable {
    let sentAt: Date
    var acknowledged: Bool
}

private struct QueueChange: Codable {
    enum Kind: String, Codable { case append, remove }
    let kind: Kind
    let playlistID: String
    let albumID: String
    let before: [Entry]
    let after: [Entry]
    let uris: [String]
    var completed = 0
    var snapshot: String
    var attempt: WriteAttempt?

    init(kind: Kind, playlistID: String, albumID: String, before: [Entry], after: [Entry],
         uris: [String], initialSnapshot: String) {
        self.kind = kind
        self.playlistID = playlistID
        self.albumID = albumID
        self.before = before
        self.after = after
        self.uris = uris
        snapshot = initialSnapshot
    }

    func expected(after count: Int) -> [Entry] {
        switch kind {
        case .append: return before + uris.prefix(count).map { Entry(uri: $0, albumID: albumID) }
        case .remove:
            let removed = Set(uris.prefix(count))
            return before.filter { !removed.contains($0.uri) }
        }
    }
}
