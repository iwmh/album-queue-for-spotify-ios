import Foundation

struct Album: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let date: String?
    let artwork: URL?
    let trackCount: Int?
    let restriction: String?
    var releaseKind: SpotifyReleaseKind?

    var spotifyURL: URL { URL(string: "https://open.spotify.com/album")!.appendingPathComponent(id) }
}

enum SpotifyReleaseKind: String, Codable, Sendable {
    case album, single, compilation

    var label: String? {
        switch self {
        case .album: nil
        case .single: "シングル・EP"
        case .compilation: "コンピレーション"
        }
    }
}

enum ReleaseFilter: String, CaseIterable, Identifiable, Sendable {
    case all, albums

    var id: Self { self }

    var label: String {
        switch self {
        case .all: "シングル・EPを含む"
        case .albums: "アルバムのみ"
        }
    }
}

enum MusicBrainzReleaseKind: String, Sendable {
    case album = "Album"
    case single = "Single"
    case ep = "EP"
    case compilation = "Compilation"

    var label: String {
        switch self {
        case .album: "アルバム"
        case .single: "シングル"
        case .ep: "EP"
        case .compilation: "コンピレーション"
        }
    }
}

struct ReleaseSearch: Hashable, Sendable {
    var query = ""
    var genre = ""

    var isEmpty: Bool { query.isEmpty && genre.isEmpty }

    var trimmed: Self {
        Self(query: query.trimmingCharacters(in: .whitespacesAndNewlines),
             genre: genre.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct Track: Hashable, Sendable {
    let uri: String?
    let name: String
    let disc: Int
    let number: Int
    let unavailable: String?
    var alternateURI: String?
    var durationMilliseconds: Int?

    var spotifyURL: URL? {
        let prefix = "spotify:track:"
        guard let uri, uri.hasPrefix(prefix) else { return nil }
        let id = String(uri.dropFirst(prefix.count))
        guard id.isSpotifyID else { return nil }
        return URL(string: "https://open.spotify.com/track")!.appendingPathComponent(id)
    }
}

struct AlbumTrackDetails: Sendable {
    let count: Int
    let durationMilliseconds: Int?

    init?(tracks: [Track], expectedCount: Int?) {
        guard !tracks.isEmpty, expectedCount == nil || expectedCount == tracks.count else { return nil }
        count = tracks.count
        let durations = tracks.compactMap(\.durationMilliseconds).filter { $0 > 0 }
        durationMilliseconds = durations.count == count ? durations.reduce(0, +) : nil
    }

    static func fromPlaylistTracks(_ tracks: [Track], expectedCount: Int?) -> Self? {
        guard let expectedCount else { return nil }
        var positions: Set<TrackPosition> = []
        let distinct = tracks.filter { track in
            guard track.disc > 0, track.number > 0, (track.durationMilliseconds ?? 0) > 0 else { return false }
            return positions.insert(TrackPosition(disc: track.disc, number: track.number)).inserted
        }
        return Self(tracks: distinct, expectedCount: expectedCount)
    }

    private struct TrackPosition: Hashable {
        let disc: Int
        let number: Int
    }
}

struct ReleaseGroup: Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let date: String?
    var creditedArtists: [String] = []
    var trackCount: Int?
    var releaseKind: MusicBrainzReleaseKind?
    var sourceURL: URL { URL(string: "https://musicbrainz.org/release-group")!.appendingPathComponent(id) }

    var artwork: URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        return URL(string: "https://coverartarchive.org/release-group")!
            .appending(path: id).appending(path: "front-250")
    }
}

struct ReleaseTracks: Sendable {
    let edition: String
    let tracks: [Track]
}

struct CatalogPage<Item: Sendable>: Sendable {
    let items: [Item]
    let nextOffset: Int?
}

struct SpotifyAccount: Sendable {
    let id: String
    let userID: String
    let name: String
}

struct Playlist: Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String?
    let ownerID: String
    let isPublic: Bool?
    let collaborative: Bool?
    var snapshot: String?

    var spotifyURL: URL { URL(string: "https://open.spotify.com/playlist")!.appendingPathComponent(id) }

    func isOwned(by account: SpotifyAccount) -> Bool {
        ownerID == account.userID
    }
}

struct PlaylistItem: Sendable {
    let uri: String?
    let alternateURI: String?
    let album: Album?
    var track: Track?
}

struct SpotifyPlayback: Sendable {
    let trackURI: String
    let originalTrackURI: String?
    let isPlaying: Bool
    let albumID: String?

    func matches(uri: String?, alternateURI: String?) -> Bool {
        [uri, alternateURI].compactMap { $0 }.contains { $0 == trackURI || $0 == originalTrackURI }
    }
}

struct PlaylistState: Sendable {
    let playlist: Playlist
    let snapshot: String
    let items: [PlaylistItem]

    func position(of playback: SpotifyPlayback?) -> Int? {
        guard let playback else { return nil }
        let matches = items.indices.filter { index in
            let item = items[index]
            return playback.matches(uri: item.uri, alternateURI: item.alternateURI)
        }
        if matches.count == 1 { return matches.first }
        let albumMatches = matches.filter { items[$0].album?.id == playback.albumID }
        return albumMatches.count == 1 ? albumMatches.first : nil
    }

    var groups: [QueuedAlbum] {
        var groups: [QueuedAlbum] = []
        var indexByAlbum: [String: Int] = [:]
        for (position, item) in items.enumerated() {
            guard let album = item.album else { continue }
            if let index = indexByAlbum[album.id] {
                groups[index].positions.append(position)
            } else {
                indexByAlbum[album.id] = groups.count
                groups.append(QueuedAlbum(album: album, positions: [position], playlistID: playlist.id, snapshot: snapshot))
            }
        }
        for index in groups.indices {
            let order = groups[index].positions.compactMap { position -> (disc: Int, track: Int, position: Int)? in
                guard let track = items[position].track, track.disc > 0, track.number > 0 else { return nil }
                return (track.disc, track.number, position)
            }
            if order.count == groups[index].positions.count {
                groups[index].positions = order.sorted { $0 < $1 }.map { $0.position }
            }
        }
        return groups
    }

    func removal(_ target: QueueRemoval.Target, albumIDs: Set<String>? = nil) -> QueueRemoval? {
        let albums = groups.filter { albumIDs?.contains($0.id) ?? true }
        let displayedPositions = albums.flatMap(\.positions)
        let positions: [Int]
        switch target {
        case .onlyTrack(let position):
            guard displayedPositions.contains(position) else { return nil }
            positions = [position]
        case .throughTrack(let position):
            guard let index = displayedPositions.firstIndex(of: position) else { return nil }
            positions = Array(displayedPositions[...index])
        case .throughAlbum(let id):
            guard let index = albums.firstIndex(where: { $0.id == id }) else { return nil }
            positions = albums[...index].flatMap(\.positions)
        }
        return QueueRemoval(playlistID: playlist.id, snapshot: snapshot, positions: positions)
    }
}

struct QueueRemoval: Sendable {
    enum Target {
        case onlyTrack(Int)
        case throughTrack(Int)
        case throughAlbum(String)
    }

    let playlistID: String
    let snapshot: String
    let positions: [Int]
}

struct QueuedAlbum: Hashable, Identifiable, Sendable {
    let album: Album
    var positions: [Int]
    let playlistID: String
    let snapshot: String
    var id: String { album.id }
}

enum AppError: LocalizedError, Sendable {
    case configuration(String)
    case signInRequired
    case authorization(String)
    case forbidden
    case playlistIneligible
    case notFound
    case rateLimited(Date?)
    case http(Int)
    case invalidResponse
    case service(String)
    case queue(String)
    case playlistSyncPending
    case unavailable([String])

    var errorDescription: String? {
        switch self {
        case .configuration(let message), .authorization(let message), .service(let message), .queue(let message):
            message
        case .signInRequired:
            "Spotifyへのログインが必要です。"
        case .forbidden:
            "Spotifyがアクセスを拒否しました。開発者アプリ所有者のPremium、利用者の許可リスト、アプリに許可した権限を確認してください。"
        case .playlistIneligible:
            "ログイン中のSpotifyアカウントが所有するプレイリストを選んでください。"
        case .notFound:
            "Spotifyで対象が見つかりませんでした。"
        case .rateLimited(let date):
            if let date {
                "リクエストが制限されています。\(date.formatted(.dateTime.hour().minute().second()))以降に手動で更新してください。"
            } else {
                "リクエストが制限されています。しばらく待って手動で更新してください。"
            }
        case .http(let status):
            "Spotifyへのリクエストに失敗しました（HTTP \(status)）。"
        case .invalidResponse:
            "サービスから受け取ったデータを確認できませんでした。"
        case .playlistSyncPending:
            "Spotifyのリストを同期中です。"
        case .unavailable(let tracks):
            "全曲を追加できません。\n" + tracks.joined(separator: "\n")
        }
    }
}

protocol SpotifyServing: Sendable {
    func account() async throws -> SpotifyAccount
    func search(_ query: String, offset: Int, genre: String) async throws -> CatalogPage<Album>
    func savedAlbums() async throws -> [Album]
    func album(id: String) async throws -> Album
    func tracks(albumID: String) async throws -> [Track]
    func playlists() async throws -> [Playlist]
    func playlist(id: String) async throws -> Playlist
    func playlistItems(id: String) async throws -> [PlaylistItem]
    func createPlaylist(marker: String) async throws -> Playlist
    @discardableResult func append(_ uris: [String], to id: String) async throws -> String
    @discardableResult func remove(_ uris: [String], from id: String, snapshot: String) async throws -> String
    func allowManualRetry() async
}

extension SpotifyServing {
    func search(_ query: String, offset: Int) async throws -> CatalogPage<Album> {
        try await search(query, offset: offset, genre: "")
    }
}

protocol SpotifyPlaybackServing: Sendable {
    func play(trackURIs: [String]) async throws
    func playback() async throws -> SpotifyPlayback?
}

protocol MusicBrainzServing: Sendable {
    func searchReleases(_ search: ReleaseSearch, filter: ReleaseFilter, offset: Int) async throws -> CatalogPage<ReleaseGroup>
    func tracks(groupID: String) async throws -> ReleaseTracks?
    func spotifyIDs(groupID: String) async throws -> [String]
    func allowManualRetry() async
}

protocol SpotifySigningIn: Sendable {
    @MainActor func signIn() async throws -> Bool
    func signOut() async throws
}

extension String {
    var quotedSearchTerm: String {
        "\"" + replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    var isSpotifyID: Bool {
        !isEmpty && utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    var isSpotifyTrackURI: Bool {
        let prefix = "spotify:track:"
        return hasPrefix(prefix) && String(dropFirst(prefix.count)).isSpotifyID
    }
}
