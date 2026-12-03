import Foundation

struct Album: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let date: String?
    let artwork: URL?
    let trackCount: Int?
    let restriction: String?

    var spotifyURL: URL { URL(string: "https://open.spotify.com/album")!.appendingPathComponent(id) }
    var spotifyURI: String { "spotify:album:\(id)" }
}

struct Track: Hashable, Sendable {
    let uri: String?
    let name: String
    let disc: Int
    let number: Int
    let unavailable: String?
    var alternateURI: String?

    var spotifyURL: URL? {
        let prefix = "spotify:track:"
        guard let uri, uri.hasPrefix(prefix) else { return nil }
        let id = String(uri.dropFirst(prefix.count))
        guard id.isSpotifyID else { return nil }
        return URL(string: "https://open.spotify.com/track")!.appendingPathComponent(id)
    }
}

struct ReleaseGroup: Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let date: String?
    var creditedArtists: [String] = []
    var sourceURL: URL { URL(string: "https://musicbrainz.org/release-group")!.appendingPathComponent(id) }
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
    let snapshot: String?

    var spotifyURI: String { "spotify:playlist:\(id)" }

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
    let contextURI: String?
    let trackURI: String
    let originalTrackURI: String?
    let isPlaying: Bool
    var albumID: String?

    func isFromAlbum(_ album: Album) -> Bool {
        contextURI == album.spotifyURI || (contextURI == nil && albumID == album.id)
    }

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
            let sameContext = playback.contextURI == playlist.spotifyURI || item.album.map(playback.isFromAlbum) == true
            return sameContext && playback.matches(uri: item.uri, alternateURI: item.alternateURI)
        }
        return matches.count == 1 ? matches.first : nil
    }

    var groups: [QueuedAlbum] {
        var groups: [QueuedAlbum] = []
        for (position, item) in items.enumerated() {
            guard let album = item.album else { continue }
            if let last = groups.last, last.album.id == album.id, last.positions.upperBound == position {
                groups[groups.count - 1].positions = last.positions.lowerBound..<(position + 1)
            } else {
                groups.append(QueuedAlbum(album: album, positions: position..<(position + 1), snapshot: snapshot))
            }
        }
        return groups
    }
}

struct QueuedAlbum: Hashable, Identifiable, Sendable {
    let album: Album
    var positions: Range<Int>
    let snapshot: String
    var id: Int { positions.lowerBound }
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
        case .unavailable(let tracks):
            "全曲を追加できません。\n" + tracks.joined(separator: "\n")
        }
    }
}

protocol SpotifyServing: Sendable {
    func account() async throws -> SpotifyAccount
    func search(_ query: String, offset: Int) async throws -> CatalogPage<Album>
    func savedAlbums() async throws -> [Album]
    func album(id: String) async throws -> Album
    func tracks(albumID: String) async throws -> [Track]
    func playlists() async throws -> [Playlist]
    func playlist(id: String) async throws -> Playlist
    func playlistItems(id: String) async throws -> [PlaylistItem]
    func createPlaylist(marker: String) async throws -> Playlist
    func append(_ uris: [String], to id: String) async throws
    func remove(_ uris: [String], from id: String, snapshot: String) async throws
    func allowManualRetry() async
}

protocol SpotifyPlaybackServing: Sendable {
    func play(album: Album) async throws
    func playback() async throws -> SpotifyPlayback?
}

protocol MusicBrainzServing: Sendable {
    func newReleases(offset: Int) async throws -> CatalogPage<ReleaseGroup>
    func tracks(groupID: String) async throws -> ReleaseTracks?
    func spotifyIDs(groupID: String) async throws -> [String]
    func allowManualRetry() async
}

protocol SpotifySigningIn: Sendable {
    @MainActor func signIn() async throws -> Bool
    func signOut() async throws
}

extension String {
    var isSpotifyID: Bool {
        !isEmpty && utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }
}
