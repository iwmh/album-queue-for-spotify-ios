import Foundation

protocol SpotifyAccess: Sendable {
    func accessToken(rejecting: String?) async throws -> String
    func invalidate(rejected: String) async throws
    func allowManualRetry() async
}

struct SpotifyClient: SpotifyServing, SpotifyPlaybackServing {
    private static let base = URL(string: "https://api.spotify.com/v1")!
    private let transport: any HTTPTransport
    private let access: any SpotifyAccess
    private let rateLimit = RateLimit()

    init(transport: any HTTPTransport, access: any SpotifyAccess) {
        self.transport = transport
        self.access = access
    }

    func allowManualRetry() async {
        await rateLimit.allowManualRetry()
        await access.allowManualRetry()
    }

    func account() async throws -> SpotifyAccount {
        let dto: ProfileDTO = try await get(url("me"))
        return SpotifyAccount(id: dto.account_id ?? dto.id, userID: dto.id, name: dto.display_name ?? dto.id)
    }

    func search(_ query: String, offset: Int, genre: String) async throws -> CatalogPage<Album> {
        let type = genre.isEmpty ? "album" : "track"
        let terms = genre.isEmpty ? query : [query, "genre:\(genre.quotedSearchTerm)"]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let endpoint = url("search", [
            .init(name: "type", value: type), .init(name: "q", value: terms),
            .init(name: "limit", value: "10"), .init(name: "offset", value: String(offset))
        ])
        let dto: SearchDTO = try await get(endpoint)
        let page: PageDTO<AlbumDTO?>
        if type == "track" {
            guard let tracks = dto.tracks else { throw AppError.invalidResponse }
            page = PageDTO(items: tracks.items.map { $0?.album }, next: tracks.next, offset: tracks.offset)
        } else {
            guard let albums = dto.albums else { throw AppError.invalidResponse }
            page = albums
        }
        let next = try page.next.map {
            let next = try validatedPageURL($0, for: endpoint)
            guard let nextOffset = URLComponents(url: next, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "offset" })?.value.flatMap(Int.init),
                  nextOffset > max(offset, page.offset) else { throw AppError.invalidResponse }
            return nextOffset
        }
        var ids = Set<String>()
        return CatalogPage(items: page.items.compactMap { entry in
            guard let entry, !entry.id.isEmpty, ids.insert(entry.id).inserted else { return nil }
            return entry.album
        }, nextOffset: next.flatMap { $0 <= 1000 ? $0 : nil })
    }

    func savedAlbums() async throws -> [Album] {
        let items: [SavedAlbumDTO] = try await allPages(url("me/albums", limit: 50))
        return items.map { $0.album.album }
    }

    func album(id: String) async throws -> Album {
        guard id.isSpotifyID else { throw AppError.invalidResponse }
        let dto: AlbumDTO = try await get(url("albums/\(id)"))
        return dto.album
    }

    func tracks(albumID: String) async throws -> [Track] {
        guard albumID.isSpotifyID else { throw AppError.invalidResponse }
        let items: [TrackDTO] = try await allPages(url("albums/\(albumID)/tracks", limit: 50))
        return items.map(\.track).sorted { ($0.disc, $0.number) < ($1.disc, $1.number) }
    }

    func playlists() async throws -> [Playlist] {
        let items: [PlaylistDTO?] = try await allPages(url("me/playlists", limit: 50))
        return items.compactMap { $0?.playlist }
    }

    func playlist(id: String) async throws -> Playlist {
        guard id.isSpotifyID else { throw AppError.invalidResponse }
        let dto: PlaylistDTO = try await get(url("playlists/\(id)", [
            .init(name: "fields", value: "id,name,description,owner(id),public,collaborative,snapshot_id")
        ]))
        return dto.playlist
    }

    func playlistItems(id: String) async throws -> [PlaylistItem] {
        guard id.isSpotifyID else { throw AppError.invalidResponse }
        let items: [PlaylistItemDTO?] = try await allPages(url("playlists/\(id)/items", limit: 50))
        return items.map { wrapper in
            let item = wrapper?.item ?? wrapper?.track
            let isAlbumTrack = item?.type == "track" && wrapper?.is_local != true && item?.is_local != true
            let original = item?.linked_from?.uri ?? item?.uri
            return PlaylistItem(uri: original, alternateURI: original == item?.uri ? nil : item?.uri,
                                album: isAlbumTrack ? item?.album?.album : nil,
                                track: isAlbumTrack ? item?.playlistTrack : nil)
        }
    }

    func createPlaylist(marker: String) async throws -> Playlist {
        let result: PlaylistDTO = try await write("POST", to: url("me/playlists"),
                                                   body: CreatePlaylistDTO(name: "次に聴く", description: marker))
        return result.playlist
    }

    func append(_ uris: [String], to id: String) async throws -> String {
        guard id.isSpotifyID, (1...100).contains(uris.count) else { throw AppError.invalidResponse }
        let result: SnapshotDTO = try await write("POST", to: url("playlists/\(id)/items"), body: AppendDTO(uris: uris))
        guard !result.snapshot_id.isEmpty else { throw AppError.invalidResponse }
        return result.snapshot_id
    }

    func remove(_ uris: [String], from id: String, snapshot: String) async throws -> String {
        guard id.isSpotifyID, (1...100).contains(uris.count) else { throw AppError.invalidResponse }
        let body = RemoveDTO(items: uris.map { .init(uri: $0) }, snapshot_id: snapshot)
        let result: SnapshotDTO = try await write("DELETE", to: url("playlists/\(id)/items"), body: body)
        guard !result.snapshot_id.isEmpty else { throw AppError.invalidResponse }
        return result.snapshot_id
    }

    func play(trackURIs: [String]) async throws {
        guard !trackURIs.isEmpty, trackURIs.allSatisfy(\.isSpotifyTrackURI) else { throw AppError.invalidResponse }
        let body = PlayDTO(uris: trackURIs)
        do {
            do {
                try await startPlayback(body)
            } catch AppError.notFound {
                let deviceID = try await activePlaybackDeviceID()
                do {
                    try await startPlayback(body, deviceID: deviceID)
                } catch AppError.notFound {
                    throw AppError.service("Spotifyは現在の再生先を認識しましたが、再生を開始できませんでした（HTTP 404）。")
                }
            }
        } catch AppError.forbidden {
            throw AppError.service("Spotifyで再生を開始できません。Spotify Premiumと、再生先の端末やアプリの権限を確認してください。")
        }
    }

    func playback() async throws -> SpotifyPlayback? {
        try await playbackState()?.playback
    }

    private func startPlayback(_ body: PlayDTO, deviceID: String? = nil) async throws {
        let parameters = deviceID.map { [URLQueryItem(name: "device_id", value: $0)] } ?? []
        let request = try jsonRequest("PUT", to: url("me/player/play", parameters), body: body)
        _ = try await response(for: request)
    }

    private func activePlaybackDeviceID() async throws -> String {
        let activeDevice = try await playbackState()?.device
        if let activeDevice, activeDevice.isActive, let id = try activeDevice.controllableID() { return id }

        let devices: PlaybackDevicesDTO = try await get(url("me/player/devices"))
        let active = devices.devices.filter(\.isActive)
        if active.count == 1, let id = try active.first?.controllableID() { return id }
        throw AppError.service("Spotifyはアクティブな再生先を報告していません。デスクトップのSpotifyとAlbumQueueが同じSpotifyアカウントか確認してください。")
    }

    private func playbackState() async throws -> PlaybackDTO? {
        let (data, status) = try await response(for: URLRequest(url: url("me/player")))
        guard status != 204 else { return nil }
        return try decode(data)
    }

    private func url(_ path: String, _ parameters: [URLQueryItem] = []) -> URL {
        var parts = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        parts.queryItems = parameters.isEmpty ? nil : parameters
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    private func url(_ path: String, limit: Int) -> URL {
        url(path, [.init(name: "limit", value: String(limit))])
    }

    private func validatedPageURL(_ next: String, for endpoint: URL) throws -> URL {
        guard let url = URL(string: next), url.scheme == "https", url.host == "api.spotify.com",
              url.port == nil, url.user == nil, url.password == nil, url.path == endpoint.path
        else { throw AppError.invalidResponse }
        return url
    }

    private func allPages<Item: Decodable>(_ first: URL) async throws -> [Item] {
        var results: [Item] = []
        var next: URL? = first
        var visited: Set<URL> = []
        while let endpoint = next {
            guard visited.insert(endpoint).inserted else { throw AppError.invalidResponse }
            let page: PageDTO<Item> = try await get(endpoint)
            results += page.items
            next = try page.next.map { try validatedPageURL($0, for: first) }
        }
        return results
    }

    private func get<Value: Decodable>(_ url: URL) async throws -> Value {
        try await send(URLRequest(url: url))
    }

    private func write<Body: Encodable, Value: Decodable>(_ method: String, to url: URL, body: Body) async throws -> Value {
        try await send(jsonRequest(method, to: url, body: body))
    }

    private func jsonRequest(_ method: String, to url: URL, body: some Encodable) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func send<Value: Decodable>(_ original: URLRequest) async throws -> Value {
        let (data, _) = try await response(for: original)
        return try decode(data)
    }

    private func decode<Value: Decodable>(_ data: Data) throws -> Value {
        do { return try JSONDecoder().decode(Value.self, from: data) }
        catch { throw AppError.invalidResponse }
    }

    private func response(for original: URLRequest) async throws -> (Data, Int) {
        try await rateLimit.check()
        var request = original
        request.timeoutInterval = 20
        var token = try await access.accessToken(rejecting: nil)
        var refreshed = false
        var waited = false
        while true {
            try await rateLimit.check()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await transport.send(request)
            switch response.statusCode {
            case 200...299:
                return (data, response.statusCode)
            case 401 where !refreshed:
                token = try await access.accessToken(rejecting: token)
                refreshed = true
            case 401:
                try await access.invalidate(rejected: token)
                throw AppError.signInRequired
            case 403: throw AppError.forbidden
            case 404: throw AppError.notFound
            case 429:
                let seconds = retryAfter(response)
                if let seconds, seconds <= 5, !waited {
                    _ = await rateLimit.limited(seconds: seconds)
                    try await Task.sleep(for: .seconds(seconds))
                    await rateLimit.allowManualRetry()
                    waited = true
                } else {
                    throw await rateLimit.limited(seconds: seconds)
                }
            default: throw AppError.http(response.statusCode)
            }
        }
    }
}

private struct PageDTO<Item: Decodable>: Decodable {
    let items: [Item]
    let next: String?
    let offset: Int
}

private struct SearchDTO: Decodable {
    struct Track: Decodable { let album: AlbumDTO? }
    let albums: PageDTO<AlbumDTO?>?
    let tracks: PageDTO<Track?>?
}
private struct SavedAlbumDTO: Decodable { let album: AlbumDTO }
private struct ProfileDTO: Decodable {
    let id: String
    let account_id: String?
    let display_name: String?
}

private struct RestrictionDTO: Decodable {
    let reason: String?
    var message: String {
        switch reason {
        case "market": "この地域では配信されていません"
        case "product": "現在のSpotifyプランでは再生できません"
        case "explicit": "露骨な表現を含むコンテンツの設定で制限されています"
        case let reason?: "Spotifyで再生制限があります（\(reason)）"
        case nil: "Spotifyで再生制限があります"
        }
    }
}

private struct AlbumDTO: Decodable {
    struct Artist: Decodable { let name: String }
    struct Image: Decodable { let url: String }
    let id: String
    let name: String
    let artists: [Artist]?
    let release_date: String?
    let images: [Image]?
    let total_tracks: Int?
    let album_type: String?
    let restrictions: RestrictionDTO?

    var album: Album {
        Album(id: id, title: name, artist: (artists ?? []).map(\.name).joined(separator: "、"),
              date: release_date, artwork: (images ?? []).compactMap { URL(string: $0.url) }
                .first { $0.scheme == "https" }, trackCount: total_tracks, restriction: restrictions?.message,
              releaseKind: album_type.flatMap(SpotifyReleaseKind.init(rawValue:)))
    }
}

private struct TrackDTO: Decodable {
    struct Link: Decodable { let uri: String? }
    let uri: String?
    let linked_from: Link?
    let name: String
    let disc_number: Int
    let track_number: Int
    let duration_ms: Int?
    let is_playable: Bool?
    let is_local: Bool?
    let restrictions: RestrictionDTO?

    var track: Track {
        let original = linked_from?.uri ?? uri
        var reason = restrictions?.message
        if reason == nil {
            if is_playable == false { reason = "このアカウントでは再生できません" }
            else if is_local == true || original?.hasPrefix("spotify:track:") != true { reason = "Spotifyの曲URIを取得できません" }
        }
        return Track(uri: original, name: name, disc: disc_number, number: track_number,
                     unavailable: reason, alternateURI: original == uri ? nil : uri, durationMilliseconds: duration_ms)
    }
}

private struct PlaylistDTO: Decodable {
    struct Owner: Decodable { let id: String }
    let id: String
    let name: String
    let description: String?
    let owner: Owner
    let `public`: Bool?
    let collaborative: Bool?
    let snapshot_id: String?

    var playlist: Playlist {
        Playlist(id: id, name: name, description: description, ownerID: owner.id,
                 isPublic: `public`, collaborative: collaborative, snapshot: snapshot_id)
    }
}

private struct PlaylistItemDTO: Decodable {
    struct Item: Decodable {
        let type: String?
        let uri: String?
        let name: String?
        let disc_number: Int?
        let track_number: Int?
        let duration_ms: Int?
        let is_local: Bool?
        let is_playable: Bool?
        let restrictions: RestrictionDTO?
        let linked_from: TrackDTO.Link?
        let album: AlbumDTO?

        var playlistTrack: Track? {
            guard let name else { return nil }
            let unavailable = restrictions?.message ?? (is_playable == false ? "このアカウントでは再生できません" : nil)
            let original = linked_from?.uri ?? uri
            return Track(uri: original, name: name, disc: disc_number ?? 1, number: track_number ?? 0,
                         unavailable: unavailable, alternateURI: original == uri ? nil : uri, durationMilliseconds: duration_ms)
        }
    }
    let is_local: Bool?
    let item: Item?
    let track: Item?
}

private struct CreatePlaylistDTO: Encodable {
    let name: String
    let description: String
    let `public` = false
    let collaborative = false
}
private struct AppendDTO: Encodable { let uris: [String] }
private struct RemoveDTO: Encodable {
    struct Item: Encodable { let uri: String }
    let items: [Item]
    let snapshot_id: String
}
private struct SnapshotDTO: Decodable { let snapshot_id: String }

private struct PlayDTO: Encodable {
    let uris: [String]
    let position_ms = 0
}

private struct PlaybackDevicesDTO: Decodable {
    let devices: [PlaybackDeviceDTO]
}

private struct PlaybackDeviceDTO: Decodable {
    let id: String?
    let is_active: Bool?
    let is_restricted: Bool?

    var isActive: Bool { is_active == true }

    func controllableID() throws -> String? {
        if is_restricted == true {
            throw AppError.service("Spotifyは現在の再生先を操作できない状態と報告しています。デスクトップのSpotifyで再生設定を確認してください。")
        }
        guard let id, !id.isEmpty else { return nil }
        return id
    }
}

private struct PlaybackDTO: Decodable {
    struct Item: Decodable {
        struct Album: Decodable { let id: String? }
        let type: String?
        let uri: String?
        let linked_from: TrackDTO.Link?
        let album: Album?
    }

    let item: Item?
    let is_playing: Bool?
    let device: PlaybackDeviceDTO?

    var playback: SpotifyPlayback? {
        guard let item, item.type == "track", let uri = item.uri, let is_playing else { return nil }
        return SpotifyPlayback(trackURI: uri,
                               originalTrackURI: item.linked_from?.uri, isPlaying: is_playing, albumID: item.album?.id)
    }
}
