#if DEBUG
import Foundation

actor FixtureSpotify: SpotifyServing, SpotifySigningIn, SpotifyPlaybackServing {
    static let saved = Album(id: "saveda", title: "夜明けのレコード", artist: "海辺のスタジオ",
                             date: "2026-11-20", artwork: nil, trackCount: 3, restriction: nil, releaseKind: .album)
    static let recent = Album(id: "newb", title: "窓辺の音楽", artist: "凪の楽団",
                              date: "2026-11-28", artwork: nil, trackCount: 2, restriction: nil, releaseKind: .single)
    static let catalogFirstPage = [recent] + (1...12).map { number in
        Album(id: "release\(number)", title: "新譜 \(number)", artist: "凪の楽団",
              date: "2026-11-27", artwork: nil, trackCount: 3, restriction: nil, releaseKind: .album)
    }
    static let profile = SpotifyAccount(id: "fixtureAccount", userID: "fixtureUser", name: "テストアカウント")

    private var connected: Bool
    private var hasPublicPlaylist: Bool
    private var discoveryItems: [String: [PlaylistItem]] = [:]
    private var discoveryVersions: [String: Int] = [:]
    private var description: String?
    private var items: [PlaylistItem] = []
    private var version = 0
    private var currentPlayback: SpotifyPlayback?
    private let delaysAppendConfirmation = ProcessInfo.processInfo.arguments.contains("-fixture-delayed-append-confirmation")
    private var laggingPlaylistVersion: Int?

    init(connected: Bool = true, hasPublicPlaylist: Bool = false, hasDiscoveryPlaylist: Bool = false) {
        self.connected = connected
        self.hasPublicPlaylist = hasPublicPlaylist
        if hasDiscoveryPlaylist {
            let samples = [(Self.saved, 1), (Self.recent, 2), (Self.saved, 3), (Self.saved, 1)].map { album, number in
                let uri = "spotify:track:\(album.id)\(number)"
                let track = Track(uri: uri, name: "トラック \(number)", disc: 1, number: number, unavailable: nil,
                                  durationMilliseconds: Self.duration(for: number))
                return PlaylistItem(uri: uri, alternateURI: nil, album: album, track: track)
            }
            discoveryItems = ["fixtureDiscovery": samples, "fixtureOtherDiscovery": [samples[0]]]
        }
        if hasPublicPlaylist {
            let track = Track(uri: "spotify:track:\(Self.recent.id)2", name: "トラック 2",
                              disc: 1, number: 2, unavailable: nil)
            items = [PlaylistItem(uri: track.uri, alternateURI: nil, album: Self.recent, track: track)]
        }
    }

    func signIn() async throws -> Bool {
        connected = true
        return true
    }

    func signOut() async throws {
        connected = false
        currentPlayback = nil
    }

    func account() throws -> SpotifyAccount {
        guard connected else { throw AppError.signInRequired }
        return Self.profile
    }

    func search(_ query: String, offset: Int, genre: String) -> CatalogPage<Album> {
        if query == "tag:new", ProcessInfo.processInfo.arguments.contains("-fixture-catalog-album-gaps") {
            switch offset {
            case 0: return CatalogPage(items: Self.catalogFirstPage, nextOffset: 10)
            case 10..<70:
                let single = Album(id: "single\(offset)", title: "シングル \(offset)", artist: Self.recent.artist,
                                   date: Self.recent.date, artwork: nil, trackCount: 1, restriction: nil, releaseKind: .single)
                return CatalogPage(items: [single], nextOffset: offset + 10)
            default: return CatalogPage(items: [Self.saved], nextOffset: nil)
            }
        }
        if query == "tag:new", ProcessInfo.processInfo.arguments.contains("-fixture-paginated-catalog") {
            switch offset {
            case 0: return CatalogPage(items: [], nextOffset: 10)
            case 10: return CatalogPage(items: Self.catalogFirstPage, nextOffset: 20)
            default: return CatalogPage(items: [Self.saved], nextOffset: nil)
            }
        }
        let search = ReleaseSearch(query: query == "tag:new" ? "" : query, genre: genre)
        let items = Self.catalogMatches(search)
        return CatalogPage(items: offset == 0 ? items : [], nextOffset: nil)
    }

    static func catalogMatches(_ search: ReleaseSearch) -> [Album] {
        let genres = [saved.id: "jazz", recent.id: "indie pop"]
        return [recent, saved].filter { album in
            (search.query.isEmpty || album.title.contains(search.query) || album.artist.contains(search.query)) &&
                (search.genre.isEmpty || genres[album.id] == search.genre.lowercased())
        }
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
                  disc: 1, number: $0, unavailable: nil, durationMilliseconds: Self.duration(for: $0))
        }
    }

    private static func duration(for trackNumber: Int) -> Int { 200_000 + trackNumber * 10_000 }

    func playlists() -> [Playlist] {
        let queue = hasPublicPlaylist || description != nil ? [currentPlaylist] : []
        return discoveryItems.keys.sorted().map { id in
            Playlist(id: id, name: id == "fixtureDiscovery" ? "発掘候補" : "別の発掘候補", description: nil,
                     ownerID: Self.profile.userID, isPublic: false, collaborative: false,
                     snapshot: "source-\(discoveryVersions[id, default: 0])")
        } + queue
    }

    func playlist(id: String) throws -> Playlist {
        guard let playlist = playlists().first(where: { $0.id == id }) else { throw AppError.notFound }
        return playlist
    }

    func playlistItems(id: String) throws -> [PlaylistItem] {
        _ = try playlist(id: id)
        return discoveryItems[id] ?? items
    }

    func createPlaylist(marker: String) -> Playlist {
        description = marker
        hasPublicPlaylist = false
        return currentPlaylist
    }

    func append(_ uris: [String], to id: String) async throws -> String {
        guard id == currentPlaylist.id else { throw AppError.forbidden }
        _ = try playlist(id: id)
        if version == 0, delaysAppendConfirmation {
            try await Task.sleep(for: .seconds(3))
            laggingPlaylistVersion = version
        }
        let albums = [Self.saved, Self.recent]
        items += uris.map { uri in
            let album = albums.first { uri.hasPrefix("spotify:track:" + $0.id) }
            let track = album.flatMap { try? tracks(albumID: $0.id).first { $0.uri == uri } }
            return PlaylistItem(uri: uri, alternateURI: nil, album: album, track: track)
        }
        version += 1
        return String(version)
    }

    func remove(_ uris: [String], from id: String, snapshot: String) throws -> String {
        _ = try playlist(id: id)
        if discoveryItems[id] != nil {
            let sourceVersion = discoveryVersions[id, default: 0]
            guard snapshot == "source-\(sourceVersion)" else { throw AppError.invalidResponse }
            discoveryItems[id]?.removeAll { $0.uri.map(uris.contains) == true }
            discoveryVersions[id] = sourceVersion + 1
            return "source-\(sourceVersion + 1)"
        }
        guard snapshot == String(version) else { throw AppError.invalidResponse }
        items.removeAll { $0.uri.map(uris.contains) == true }
        version += 1
        return String(version)
    }

    func allowManualRetry() { laggingPlaylistVersion = nil }

    func play(trackURIs: [String]) throws {
        guard let uri = trackURIs.first, let item = items.first(where: { $0.uri == uri }) else { throw AppError.notFound }
        currentPlayback = SpotifyPlayback(trackURI: uri,
                                          originalTrackURI: nil, isPlaying: true, albumID: item.album?.id)
    }

    func playback() -> SpotifyPlayback? { currentPlayback }

    private var currentPlaylist: Playlist {
        Playlist(id: "fixturePlaylist", name: hasPublicPlaylist ? "公開プレイリスト" : "次に聴く",
                 description: description, ownerID: Self.profile.userID, isPublic: hasPublicPlaylist,
                 collaborative: false, snapshot: "\(laggingPlaylistVersion ?? version)")
    }

}

struct FixtureMusicBrainz: MusicBrainzServing {
    func searchReleases(_ search: ReleaseSearch, filter: ReleaseFilter, offset: Int) async throws -> CatalogPage<ReleaseGroup> {
        let paginated = search.isEmpty && ProcessInfo.processInfo.arguments.contains("-fixture-paginated-catalog")
        let albums: [Album]
        switch (paginated, offset) {
        case (true, 0): albums = FixtureSpotify.catalogFirstPage
        case (true, _): albums = [FixtureSpotify.saved]
        default: albums = FixtureSpotify.catalogMatches(search)
        }
        let groups = albums.filter { filter == .all || $0.releaseKind == .album }.map { album in
            ReleaseGroup(id: album.id, title: album.title, artist: album.artist,
                         date: album.date, trackCount: album.trackCount,
                         releaseKind: album.releaseKind == .album ? .album : .single)
        }
        return CatalogPage(items: groups, nextOffset: paginated && offset == 0 ? 50 : nil)
    }

    func tracks(groupID: String) async throws -> ReleaseTracks? {
        let tracks = try await FixtureSpotify().tracks(albumID: groupID)
        return ReleaseTracks(edition: FixtureSpotify.recent.title, tracks: tracks)
    }

    func spotifyIDs(groupID: String) async throws -> [String] {
        if ProcessInfo.processInfo.arguments.contains("-fixture-spotify-editions") {
            return [groupID, FixtureSpotify.saved.id]
        }
        return [groupID]
    }
    func allowManualRetry() async {}
}
#endif
