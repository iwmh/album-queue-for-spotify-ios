import Foundation

enum AddResult: Sendable {
    case added, alreadyQueued
}

struct QueueStatus: Sendable {
    let state: PlaylistState?
    enum Operation: Sendable { case creation, change, synchronizing }

    let operation: Operation?
    let recoveryMessage: String?
    var pending: Bool { operation != nil }
}

enum PlaylistSlot: Hashable, Sendable {
    case queue, discovery

    var title: String { self == .queue ? "次に聴く" : "発掘" }
    fileprivate var id: WritableKeyPath<QueueRecord, String?> { self == .queue ? \.playlistID : \.discoveryPlaylistID }
    fileprivate var change: WritableKeyPath<QueueRecord, QueueChange?> { self == .queue ? \.change : \.discoveryChange }
    fileprivate var other: Self { self == .queue ? .discovery : .queue }
}

actor QueueCoordinator {
    private struct CachedPlaylist {
        let state: PlaylistState
        var supersededSnapshots: Set<String> = []
    }

    private let api: any SpotifyServing
    private let discoveryTracks: DiscoveryTrackCache
    private let file: URL?
    private let uncertaintyDelay: TimeInterval
    private var records: [String: QueueRecord]?
    private var cachedStates: [String: [PlaylistSlot: CachedPlaylist]] = [:]
    private var busy = false

    init(api: any SpotifyServing, file: URL?, uncertaintyDelay: TimeInterval = 30) {
        self.api = api
        discoveryTracks = DiscoveryTrackCache(api: api)
        self.file = file
        self.uncertaintyDelay = uncertaintyDelay
    }

    nonisolated func discoveryTrackDetails(for album: Album, accountID: String) async throws -> AlbumTrackDetails? {
        let tracks = try await discoveryTracks.tracks(for: album, accountID: accountID, background: true)
        return AlbumTrackDetails(tracks: tracks, expectedCount: album.trackCount)
    }

    func refresh(account: SpotifyAccount, resume: Bool = true, slot: PlaylistSlot = .queue,
                 preferConfirmedState: Bool = false) async throws -> QueueStatus {
        try begin()
        defer { busy = false }
        var record = try load(account)
        var message: String?
        if resume && ((slot == .queue && record.creation != nil) || record.hasPendingChange(in: slot)) {
            do {
                if slot == .queue { try await recoverCreation(&record, account: account) }
                var recoveredState: PlaylistState?
                if record[keyPath: slot.change] != nil {
                    recoveredState = try await resumeChange(&record, account: account, slot: slot)
                }
                if slot == .discovery, let state = try await cleanUpDiscoveredAlbums(&record, account: account) {
                    recoveredState = state
                }
                if let recoveredState {
                    return QueueStatus(state: recoveredState, operation: nil, recoveryMessage: nil)
                }
            } catch AppError.signInRequired {
                throw AppError.signInRequired
            } catch AppError.playlistSyncPending {
                record = try load(account)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                record = try load(account)
                message = error.localizedDescription
            }
        }
        let operation: QueueStatus.Operation?
        if slot == .queue && record.creation != nil {
            operation = .creation
        } else if record.hasPendingChange(in: slot) {
            operation = message == nil && record[keyPath: slot.change]?.attempt?.acknowledged == true ? .synchronizing : .change
        } else {
            operation = nil
        }
        if operation != nil && operation != .synchronizing && message == nil {
            message = "更新が保留中です。「\(slot.title)」を更新してSpotifyの反映状況を確認してください。"
        }
        guard let id = record[keyPath: slot.id] else {
            return QueueStatus(state: nil, operation: operation, recoveryMessage: message)
        }
        if operation == .synchronizing || (operation == nil && preferConfirmedState),
           let cached = cachedStates[account.id]?[slot]?.state, cached.playlist.id == id {
            return QueueStatus(state: cached, operation: operation, recoveryMessage: message)
        }
        do {
            let state = try await stableState(id, account: account, slot: slot)
            return QueueStatus(state: state, operation: operation, recoveryMessage: message)
        } catch AppError.notFound where operation == nil {
            record[keyPath: slot.id] = nil
            try save(record, account)
            cachedStates[account.id]?[slot] = nil
            return QueueStatus(state: nil, operation: nil,
                               recoveryMessage: "接続していたプレイリストが見つかりません。別のリストを選んでください。")
        } catch AppError.playlistIneligible {
            return QueueStatus(state: nil, operation: operation, recoveryMessage: AppError.playlistIneligible.localizedDescription)
        } catch AppError.signInRequired {
            throw AppError.signInRequired
        } catch where operation != nil && !Task.isCancelled {
            return QueueStatus(state: nil, operation: operation, recoveryMessage: message)
        }
    }

    func ownedPlaylists(account: SpotifyAccount, slot: PlaylistSlot = .queue) async throws -> [Playlist] {
        let playlists = try await api.playlists()
        let otherID = try load(account)[keyPath: slot.other.id]
        return playlists.filter { $0.isOwned(by: account) && $0.id != otherID }
    }

    func reconnect(to id: String, account: SpotifyAccount, slot: PlaylistSlot = .queue) async throws -> PlaylistState {
        try begin()
        defer { busy = false }
        var record = try load(account)
        guard !record.hasPendingChange(in: slot) else { throw unresolved(for: slot) }
        if slot == .discovery, record.change?.discoverySourceID != nil { throw unresolved(for: .queue) }
        guard record[keyPath: slot.other.id] != id else {
            throw AppError.queue("そのプレイリストは「\(slot.other.title)」で使っています。別のリストを選んでください。")
        }
        let state = try await stableState(id, account: account, slot: slot)
        record[keyPath: slot.id] = id
        if slot == .queue { record.creation = nil }
        try save(record, account)
        return state
    }

    func discardPending(account: SpotifyAccount, slot: PlaylistSlot = .queue) async throws {
        try begin()
        defer { busy = false }
        var record = try load(account)
        if slot == .queue, let creation = record.creation {
            try waitForPossibleWrite(since: creation.sentAt)
            let matches = try await matchingPlaylists(marker: creation.marker, account: account)
            guard matches.count <= 1 else { throw unresolved(for: slot) }
            if let match = matches.first, match.id != record.discoveryPlaylistID { record.playlistID = match.id }
            record.creation = nil
        }
        if let attempt = record[keyPath: slot.change]?.attempt { try waitForPossibleWrite(since: attempt.sentAt) }
        record[keyPath: slot.change] = nil
        if slot == .discovery { record.discoveredAlbumsToRemove = nil }
        try save(record, account)
    }

    func add(_ album: Album, account: SpotifyAccount, discoverySourceID: String? = nil) async throws -> AddResult {
        try begin()
        defer { busy = false }
        var record = try load(account)
        if let discoverySourceID {
            guard record.discoveryPlaylistID == discoverySourceID,
                  record.playlistID != discoverySourceID else { throw changed(for: .discovery) }
            guard record.discoveryChange == nil else { throw unresolved(for: .discovery) }
        }
        try await recoverCreation(&record, account: account)
        if let previous = record.change {
            _ = try await resumeChange(&record, account: account)
            if previous.kind == .append && previous.albumID == album.id { return .added }
        }

        let existingID = record.playlistID
        if let id = existingID {
            let state = try await stableState(id, account: account)
            if state.items.contains(where: { $0.album?.id == album.id }) { return .alreadyQueued }
        }

        let albumTracks: [Track]
        if discoverySourceID != nil {
            albumTracks = try await discoveryTracks.tracks(for: album, accountID: account.id)
        } else {
            albumTracks = try await api.tracks(albumID: album.id)
        }
        let tracks = albumTracks.sorted { ($0.disc, $0.number) < ($1.disc, $1.number) }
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
        if let id = existingID {
            state = try await stableState(id, account: account)
            if state.items.contains(where: { $0.album?.id == album.id }) { return .alreadyQueued }
        } else {
            state = try await create(&record, account: account)
        }
        let before = try entries(state)
        let uris = tracks.compactMap(\.uri)
        let after = before + uris.map { Entry(uri: $0, albumID: album.id) }
        record.change = QueueChange(kind: .append, playlistID: state.playlist.id, albumID: album.id,
                                    before: before, after: after, uris: uris, initialSnapshot: state.snapshot,
                                    discoverySourceID: discoverySourceID)
        try save(record, account)
        _ = try await resumeChange(&record, account: account, initialState: state)
        return .added
    }

    func remove(_ selection: QueueRemoval, account: SpotifyAccount, slot: PlaylistSlot = .queue) async throws {
        try begin()
        defer { busy = false }
        var record = try load(account)
        guard !record.hasPendingChange(in: slot), slot != .queue || record.creation == nil else {
            throw unresolved(for: slot)
        }
        guard let id = record[keyPath: slot.id], id == selection.playlistID,
              id != record[keyPath: slot.other.id] else { throw changed(for: slot) }
        let state = try await stableState(id, account: account, slot: slot)
        let positions = Set(selection.positions)
        guard selection.snapshot == state.snapshot, !positions.isEmpty,
              positions.isSubset(of: Set(state.groups.flatMap(\.positions))) else { throw changed(for: slot) }
        record[keyPath: slot.change] = try removalChange(positions: selection.positions, from: state)
        try save(record, account)
        _ = try await resumeChange(&record, account: account, slot: slot, initialState: state)
    }

    private func cleanUpDiscoveredAlbums(_ record: inout QueueRecord, account: SpotifyAccount) async throws -> PlaylistState? {
        guard let albums = record.discoveredAlbumsToRemove, !albums.isEmpty else { return nil }
        guard let id = record.discoveryPlaylistID, id != record.playlistID else { throw changed(for: .discovery) }
        let state = try await stableState(id, account: account, slot: .discovery)
        let positions = state.items.indices.filter { index in
            state.items[index].album.map { albums.contains($0.id) } ?? false
        }
        if !positions.isEmpty {
            record.discoveryChange = try removalChange(positions: positions, from: state)
        }
        // Transfer the confirmed albums to the removal journal in the same write.
        record.discoveredAlbumsToRemove = nil
        try save(record, account)
        guard record.discoveryChange != nil else { return state }
        return try await resumeChange(&record, account: account, slot: .discovery, initialState: state)
    }

    private func removalChange(positions selectedPositions: [Int], from state: PlaylistState) throws -> QueueChange {
        let positions = Set(selectedPositions)
        let before = try entries(state)
        let target = selectedPositions.map { state.items[$0] }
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
        return QueueChange(kind: .remove, playlistID: state.playlist.id, albumID: nil,
                           before: before, after: after, uris: uris, initialSnapshot: state.snapshot)
    }

    private func begin() throws {
        guard !busy else { throw AppError.queue("プレイリストを更新しています。処理が終わってから再試行してください。") }
        busy = true
    }

    private func stableState(_ id: String, account: SpotifyAccount, slot: PlaylistSlot = .queue,
                             useCache: Bool = true) async throws -> PlaylistState {
        let cached = useCache ? cachedStates[account.id]?[slot] : nil
        var playlist = try await api.playlist(id: id)
        var snapshot = try validate(playlist, account: account)
        for _ in 0..<3 {
            if let cached, cached.state.playlist.id == id {
                if cached.state.snapshot == snapshot {
                    return PlaylistState(playlist: playlist, snapshot: snapshot, items: cached.state.items)
                }
                if cached.supersededSnapshots.contains(snapshot) { return cached.state }
            }
            let items = try await api.playlistItems(id: id)
            let after = try await api.playlist(id: id)
            let afterSnapshot = try validate(after, account: account)
            if snapshot == afterSnapshot {
                let state = PlaylistState(playlist: after, snapshot: snapshot, items: items)
                if useCache { cachedStates[account.id, default: [:]][slot] = CachedPlaylist(state: state) }
                return state
            }
            playlist = after
            snapshot = afterSnapshot
        }
        throw changed(for: slot)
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
        guard playlist.id != record.discoveryPlaylistID else { throw unresolved(for: .queue) }
        record.playlistID = playlist.id
        record.creation = nil
        try save(record, account)
        return try await stableState(playlist.id, account: account)
    }

    private func recoverCreation(_ record: inout QueueRecord, account: SpotifyAccount) async throws {
        guard let creation = record.creation else { return }
        let matches = try await matchingPlaylists(marker: creation.marker, account: account)
        guard matches.count == 1, let playlist = matches.first, playlist.id != record.discoveryPlaylistID else {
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

    private func resumeChange(_ record: inout QueueRecord, account: SpotifyAccount,
                              slot: PlaylistSlot = .queue, initialState: PlaylistState? = nil) async throws -> PlaylistState {
        let changeKey = slot.change
        guard var change = record[keyPath: changeKey], record[keyPath: slot.id] == change.playlistID,
              record[keyPath: slot.other.id] != change.playlistID else { throw unresolved(for: slot) }
        var state: PlaylistState
        if let initialState, initialState.playlist.id == change.playlistID {
            state = initialState
        } else if change.attempt?.acknowledged == true {
            state = try await confirmWrite(change, account: account, slot: slot)
        } else {
            state = try await stableState(change.playlistID, account: account, slot: slot)
        }
        while true {
            let current = try entries(state)
            let expected = change.expected(after: change.completed)
            if change.completed == change.uris.count {
                guard current == change.after else { throw changed(for: slot) }
                if let sourceID = change.discoverySourceID, sourceID == record.discoveryPlaylistID,
                   let albumID = change.albumID {
                    record.discoveredAlbumsToRemove = (record.discoveredAlbumsToRemove ?? []).union([albumID])
                }
                record[keyPath: changeKey] = nil
                try save(record, account)
                return state
            }

            let end = min(change.completed + 100, change.uris.count)
            let next = change.expected(after: end)
            if change.attempt != nil, current == next {
                change.completed = end
                change.snapshot = state.snapshot
                change.attempt = nil
                record[keyPath: changeKey] = change
                try save(record, account)
                continue
            }
            guard current == expected, change.snapshot == state.snapshot else { throw changed(for: slot) }
            try checkUncertain(change.attempt)
            try Task.checkCancellation()
            let batch = Array(change.uris[change.completed..<end])
            change.attempt = WriteAttempt(sentAt: .now, acknowledged: false)
            record[keyPath: changeKey] = change
            try save(record, account)
            let snapshot: String
            do {
                switch change.kind {
                case .append: snapshot = try await api.append(batch, to: change.playlistID)
                case .remove: snapshot = try await api.remove(batch, from: change.playlistID, snapshot: change.snapshot)
                }
            } catch {
                if wasRejected(error) {
                    change.attempt = nil
                    record[keyPath: changeKey] = change
                    try save(record, account)
                    throw error
                }
                if Task.isCancelled { throw error }
                state = try await stableState(change.playlistID, account: account, slot: slot)
                if try entries(state) == next { continue }
                if try entries(state) != expected || state.snapshot != change.snapshot { throw changed(for: slot) }
                throw AppError.queue("Spotifyへの更新結果を確認できません。少し待ってから「\(slot.title)」を更新してください。")
            }

            change.attempt?.acknowledged = true
            change.attempt?.snapshot = snapshot
            record[keyPath: changeKey] = change
            try save(record, account)
            state = try await confirmWrite(change, account: account, slot: slot)
        }
    }

    private func confirmWrite(_ change: QueueChange, account: SpotifyAccount, slot: PlaylistSlot) async throws -> PlaylistState {
        let before = change.expected(after: change.completed)
        let next = change.expected(after: min(change.completed + 100, change.uris.count))
        let receipt = change.attempt?.snapshot
        let cached = cachedStates[account.id]?[slot]
        let superseded = cached?.state.playlist.id == change.playlistID ? cached?.supersededSnapshots ?? [] : []
        for delay in [0, 350, 900] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let state = try await stableState(change.playlistID, account: account, slot: slot, useCache: false)
            let current = try entries(state)
            let metadataLags = state.snapshot == change.snapshot || superseded.contains(state.snapshot)
            if current == next, let snapshot = metadataLags ? receipt : state.snapshot {
                // The items endpoint can reflect the write before the playlist metadata has its new snapshot.
                var playlist = state.playlist
                playlist.snapshot = snapshot
                let verified = PlaylistState(playlist: playlist, snapshot: snapshot, items: state.items)
                var previous = superseded
                previous.insert(change.snapshot)
                if metadataLags { previous.insert(state.snapshot) }
                previous.remove(snapshot)
                if previous.count > 8 { previous = Set([change.snapshot, state.snapshot]).subtracting([snapshot]) }
                cachedStates[account.id, default: [:]][slot] = CachedPlaylist(state: verified, supersededSnapshots: previous)
                return verified
            }
            guard current == next || (current == before && (metadataLags || state.snapshot == receipt)) else {
                throw changed(for: slot)
            }
        }
        throw AppError.playlistSyncPending
    }

    private func checkUncertain(_ attempt: WriteAttempt?) throws {
        guard let attempt else { return }
        if attempt.acknowledged {
            throw AppError.playlistSyncPending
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

    private func changed(for slot: PlaylistSlot) -> AppError {
        .queue("Spotify側の曲順または構成が変わりました。「\(slot.title)」を更新し、内容を確認してください。")
    }

    private func unresolved(for slot: PlaylistSlot) -> AppError {
        .queue("前の更新が保留中です。「\(slot.title)」で内容を確認してください。")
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
    var discoveryPlaylistID: String?
    var discoveryChange: QueueChange?
    var discoveredAlbumsToRemove: Set<String>?

    func hasPendingChange(in slot: PlaylistSlot) -> Bool {
        self[keyPath: slot.change] != nil || (slot == .discovery && discoveredAlbumsToRemove?.isEmpty == false)
    }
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
    var snapshot: String?
}

private struct QueueChange: Codable {
    enum Kind: String, Codable { case append, remove }
    let kind: Kind
    let playlistID: String
    let albumID: String?
    let before: [Entry]
    let after: [Entry]
    let uris: [String]
    var completed = 0
    var snapshot: String
    var attempt: WriteAttempt?
    let discoverySourceID: String?

    init(kind: Kind, playlistID: String, albumID: String?, before: [Entry], after: [Entry],
         uris: [String], initialSnapshot: String, discoverySourceID: String? = nil) {
        self.kind = kind
        self.playlistID = playlistID
        self.albumID = albumID
        self.before = before
        self.after = after
        self.uris = uris
        self.discoverySourceID = discoverySourceID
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
