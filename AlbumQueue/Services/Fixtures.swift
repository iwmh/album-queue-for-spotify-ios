#if DEBUG
import Foundation

actor FixtureSpotify: SpotifyServing, SpotifySigningIn {
    static let saved = Album(id: "saveda", title: "夜明けのレコード", artist: "海辺のスタジオ",
                             date: "2026-11-10", artwork: nil, trackCount: 3, restriction: nil)
    static let recent = Album(id: "newb", title: "窓辺の音楽", artist: "凪の楽団",
                              date: "2026-11-28", artwork: nil, trackCount: 2, restriction: nil)
    static let profile = SpotifyAccount(id: "fixtureAccount", userID: "fixtureUser", name: "テストアカウント")

    private var connected: Bool
    private var hasPublicPlaylist: Bool
    private var description: String?
    private var items: [PlaylistItem] = []
    private var version = 0

    init(connected: Bool = true, hasPublicPlaylist: Bool = false) {
        self.connected = connected
        self.hasPublicPlaylist = hasPublicPlaylist
    }

    func signIn() async throws -> Bool {
        connected = true
        return true
    }

    func signOut() async throws { connected = false }

    func account() throws -> SpotifyAccount {
        guard connected else { throw AppError.signInRequired }
        return Self.profile
    }

    func search(_ query: String, offset: Int) -> CatalogPage<Album> {
        let items = [Self.recent, Self.saved].filter {
            query == "tag:new" ? $0 == Self.recent : $0.title.contains(query) || $0.artist.contains(query)
        }
        return CatalogPage(items: offset == 0 ? items : [], nextOffset: nil)
    }

    func savedAlbums() -> [Album] { [Self.saved] }

    func album(id: String) throws -> Album {
        guard let album = [Self.saved, Self.recent].first(where: { $0.id == id }) else { throw AppError.notFound }
        return album
    }

    func tracks(albumID: String) throws -> [Track] {
        let album = try album(id: albumID)
        return (1...(album.trackCount ?? 1)).map {
            Track(uri: "spotify:track:\(albumID)\($0)", name: "トラック \($0)",
                  disc: 1, number: $0, unavailable: nil)
        }
    }

    func playlists() -> [Playlist] { hasPublicPlaylist || description != nil ? [currentPlaylist] : [] }

    func playlist(id: String) throws -> Playlist {
        guard let playlist = playlists().first, id == playlist.id else { throw AppError.notFound }
        return playlist
    }

    func playlistItems(id: String) throws -> [PlaylistItem] {
        _ = try playlist(id: id)
        return items
    }

    func createPlaylist(marker: String) -> Playlist {
        description = marker
        hasPublicPlaylist = false
        return currentPlaylist
    }

    func append(_ uris: [String], to id: String) throws {
        _ = try playlist(id: id)
        let albums = [Self.saved, Self.recent]
        items += uris.map { uri in
            PlaylistItem(uri: uri, alternateURI: nil, album: albums.first { uri.hasPrefix("spotify:track:" + $0.id) })
        }
        version += 1
    }

    func remove(_ uris: [String], from id: String, snapshot: String) throws {
        guard try playlist(id: id).snapshot == snapshot else { throw AppError.invalidResponse }
        items.removeAll { item in item.uri.map(uris.contains) == true }
        version += 1
    }

    func allowManualRetry() {}

    private var currentPlaylist: Playlist {
        Playlist(id: "fixturePlaylist", name: hasPublicPlaylist ? "公開プレイリスト" : "次に聴く",
                 description: description, ownerID: Self.profile.userID, isPublic: hasPublicPlaylist,
                 collaborative: false, snapshot: "\(version)")
    }
}

struct FixtureMusicBrainz: MusicBrainzServing {
    func newReleases(offset: Int) async throws -> CatalogPage<ReleaseGroup> {
        let album = FixtureSpotify.recent
        return CatalogPage(items: [ReleaseGroup(id: album.id, title: album.title, artist: album.artist, date: album.date)],
                           nextOffset: nil)
    }

    func tracks(groupID: String) async throws -> ReleaseTracks? {
        let tracks = try await FixtureSpotify().tracks(albumID: groupID)
        return ReleaseTracks(edition: FixtureSpotify.recent.title, tracks: tracks)
    }

    func spotifyIDs(groupID: String) async throws -> [String] { [groupID] }
    func allowManualRetry() async {}
}
#endif
