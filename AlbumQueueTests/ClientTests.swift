import Foundation
import Testing
@testable import AlbumQueue

struct ClientTests {
    @Test @MainActor func catalogBrowsesWithoutKeywordsAndRetainsPagesAfterRetry() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/search", offset: "0", query: ["q": "tag:new", "type": "album"], body: """
                {"albums":{"offset":0,"next":"https://api.spotify.com/v1/search?offset=10",
                           "items":[null]}}
                """),
            .init("GET", "/v1/search", offset: "10", body: """
                {"albums":{"offset":10,"next":"https://api.spotify.com/v1/search?offset=20",
                           "items":[{"id":"a","name":"青","album_type":"album"}]}}
                """),
            .init("GET", "/v1/search", offset: "20", status: 500, body: "{}"),
            .init("GET", "/v1/search", offset: "20", body: """
                {"albums":{"offset":20,"next":null,
                           "items":[{"id":"b","name":"白","album_type":"album"}]}}
                """)
        ])
        let catalog = ReleaseCatalog(spotify: SpotifyClient(transport: transport, access: AccessFixture()),
                                     musicBrainz: Relations(ids: []))
        let request = ReleaseCatalog.Request(source: .spotify, search: ReleaseSearch(), accountID: "account")
        try await catalog.load(request)
        #expect(catalog.listing(for: request).albums.map(\.id) == ["a"])
        #expect(catalog.listing(for: request).nextOffset == 20)
        try await catalog.load(request, mode: .nextPage)
        #expect(catalog.listing(for: request).albums.map(\.id) == ["a"])
        #expect(catalog.listing(for: request).failedLoad == .nextPage)
        #expect(catalog.listing(for: request).error != nil)

        try await catalog.load(request, mode: .nextPage, manual: true)
        try await catalog.load(request)
        #expect(catalog.listing(for: request).albums.map(\.id) == ["a", "b"])
        #expect(catalog.listing(for: request).error == nil)
        #expect(catalog.listing(for: request).nextOffset == nil)
        #expect(await transport.requests.count == 4)
    }

    @Test @MainActor func catalogRetriesFromTheFailedOffsetAfterSkippingSingles() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/search", offset: "0", body: """
                {"albums":{"offset":0,"next":"https://api.spotify.com/v1/search?offset=10",
                           "items":[{"id":"a","name":"青","album_type":"album"}]}}
                """),
            .init("GET", "/v1/search", offset: "10", body: """
                {"albums":{"offset":10,"next":"https://api.spotify.com/v1/search?offset=20",
                           "items":[{"id":"single","name":"シングル","album_type":"single"}]}}
                """),
            .init("GET", "/v1/search", offset: "20", status: 500, body: "{}"),
            .init("GET", "/v1/search", offset: "20", body: """
                {"albums":{"offset":20,"next":"https://api.spotify.com/v1/search?offset=30",
                           "items":[{"id":"b","name":"白","album_type":"album"}]}}
                """)
        ])
        let catalog = ReleaseCatalog(spotify: SpotifyClient(transport: transport, access: AccessFixture()),
                                     musicBrainz: Relations(ids: []))
        let request = ReleaseCatalog.Request(source: .spotify, search: ReleaseSearch(), accountID: "account")
        try await catalog.load(request)
        try await catalog.load(request, mode: .nextPage, spotifyFilter: .albums)
        #expect(catalog.listing(for: request).albums.map(\.id) == ["a", "single"])
        #expect(catalog.listing(for: request).nextOffset == 20)
        #expect(catalog.listing(for: request).failedLoad == .nextPage)

        try await catalog.load(request, mode: .nextPage, manual: true, spotifyFilter: .albums)
        #expect(catalog.listing(for: request).albums.map(\.id) == ["a", "single", "b"])
        #expect(catalog.listing(for: request).nextOffset == 30)
        #expect(catalog.listing(for: request).error == nil)
        #expect(await transport.requests.count == 4)
    }

    @Test func spotifyPagesTrackOrderAndParsesDevelopmentModeItems() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/albums/a/tracks", body: """
                {"offset":0,"next":"https://api.spotify.com/v1/albums/a/tracks?offset=1","items":[
                 {"uri":"spotify:track:a2","name":"終曲","disc_number":2,"track_number":1,"duration_ms":250000}]}
                """),
            .init("GET", "/v1/albums/a/tracks", offset: "1", body: """
                {"offset":1,"next":null,"items":[
                 {"uri":"spotify:track:a1alt","linked_from":{"uri":"spotify:track:a1"},"name":"序曲",
                  "disc_number":1,"track_number":1,"is_playable":false,"restrictions":{"reason":"market"}}]}
                """),
            .init("GET", "/v1/playlists/queue/items", body: """
                {"offset":0,"next":"https://api.spotify.com/v1/playlists/queue/items?offset=1","items":[
                  {"item":{"type":"track","uri":"spotify:track:a1","name":"序曲","disc_number":2,"track_number":1,
                           "duration_ms":120000,"album":{"id":"a","name":"青","total_tracks":2}}}]}
                """),
            .init("GET", "/v1/playlists/queue/items", offset: "1", body: """
                {"offset":1,"next":null,"items":[{"item":null},
                  {"item":{"type":"episode","uri":"spotify:episode:x"}},
                  {"item":{"type":"track","uri":"spotify:track:b1","album":{"id":"b","name":"白"}}}]}
                """),
            .init("GET", "/v1/me/albums", body: """
                {"offset":0,"next":"https://api.spotify.com/v1/me/albums?offset=1","items":[{"album":{"id":"a","name":"青"}}]}
                """),
            .init("GET", "/v1/me/albums", offset: "1", body: """
                {"offset":1,"next":null,"items":[{"album":{"id":"b","name":"白"}}]}
                """)
        ])
        let client = SpotifyClient(transport: transport, access: AccessFixture())
        let tracks = try await client.tracks(albumID: "a")
        #expect(tracks.map(\.disc) == [1, 2])
        #expect(tracks.first?.uri == "spotify:track:a1")
        #expect(tracks.first?.unavailable?.contains("地域") == true)
        #expect(tracks.last?.durationMilliseconds == 250_000)
        let playlist = try await client.playlistItems(id: "queue")
        #expect(playlist.map { $0.album?.id } == ["a", nil, nil, "b"])
        #expect(playlist.map(\.uri) == ["spotify:track:a1", nil, "spotify:episode:x", "spotify:track:b1"])
        #expect(playlist.first?.track?.name == "序曲")
        #expect(playlist.first?.track?.disc == 2)
        #expect(playlist.first?.track?.number == 1)
        #expect(playlist.first?.track?.durationMilliseconds == 120_000)
        #expect(playlist.first?.album?.trackCount == 2)
        #expect(try await client.savedAlbums().map(\.id) == ["a", "b"])
        #expect(await transport.remaining == 0)
    }

    @Test func searchUsesDevelopmentModeLimitsAndKeepsSinglesForTagNew() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/search", offset: "0", query: ["type": "album", "limit": "10", "q": "tag:new"], body: """
                {"albums":{"offset":0,"next":"https://api.spotify.com/v1/search?offset=10","items":[
                    null,{"id":"a","name":"青","album_type":"album"},{"id":"b","name":"白","album_type":"single"}]}}
                """),
            .init("GET", "/v1/search", offset: "1000", query: ["type": "album", "limit": "10", "q": "青 + 楽団"], body: """
                {"albums":{"offset":1000,"next":"https://api.spotify.com/v1/search?offset=1010","items":[
                    {"id":"b","name":"白","album_type":"single"}]}}
                """)
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        let first = try await api.search("tag:new", offset: 0)
        #expect(first.items.map(\.id) == ["a", "b"])
        #expect(first.items.map(\.releaseKind) == [.album, .single])
        #expect(first.nextOffset == 10)
        let last = try await api.search("青 + 楽団", offset: 1000)
        #expect(last.items.map(\.id) == ["b"])
        #expect(last.nextOffset == nil)
    }

    @Test func spotifyGenreSearchReturnsUniqueReleasesFromTracks() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/search", offset: "0", query: ["type": "track", "q": "genre:\"acid jazz\""], body: """
                {"tracks":{"offset":0,"next":"https://api.spotify.com/v1/search?offset=10","items":[
                  null,{"album":null},{"album":{"id":"a","name":"青","album_type":"album"}},
                  {"album":{"id":"a","name":"青","album_type":"album"}},
                  {"album":{"id":"b","name":"白","album_type":"single"}}]}}
                """)
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        let page = try await api.search("", offset: 0, genre: "acid jazz")
        #expect(page.items.map(\.id) == ["a", "b"])
        #expect(page.nextOffset == 10)
        #expect(await transport.remaining == 0)
    }

    @Test func writeShapesAnd401RetryUseOnlyDedicatedPlaylist() async throws {
        let transport = ScriptedHTTP([
            .init("POST", "/v1/me/playlists", body: """
                {"id":"queue","public":false,"name":"次に聴く","description":"marker","owner":{"id":"owner"},"snapshot_id":"0"}
                """),
            .init("POST", "/v1/playlists/queue/items", status: 401, bearer: "initial", body: "{}"),
            .init("POST", "/v1/playlists/queue/items", bearer: "refreshed", body: #"{"snapshot_id":"1"}"#),
            .init("DELETE", "/v1/playlists/queue/items", bearer: "refreshed", body: #"{"snapshot_id":"2"}"#)
        ])
        let access = AccessFixture()
        let api = SpotifyClient(transport: transport, access: access)
        let playlist = try await api.createPlaylist(marker: "marker")
        #expect(playlist.isPublic == false)
        #expect(try await api.append(["spotify:track:a1"], to: playlist.id) == "1")
        #expect(try await api.remove(["spotify:track:a1"], from: playlist.id, snapshot: "1") == "2")
        #expect(await access.rejected == ["initial"])
        let requests = await transport.requests
        let create = try bodyOf(requests[0])
        #expect(create["public"] as? Bool == false)
        #expect(create["name"] as? String == "次に聴く")
        #expect(create["description"] as? String == "marker")
        let add = try bodyOf(requests[1])
        #expect(add["uris"] as? [String] == ["spotify:track:a1"])
        #expect(requests[1].httpBody == requests[2].httpBody)
        let remove = try bodyOf(requests[3])
        #expect(remove["snapshot_id"] as? String == "1")
        #expect(remove["items"] as? [[String: String]] == [["uri": "spotify:track:a1"]])
    }

    @Test func rateLimitsRetryShortDelaysAndWaitForManualRefresh() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/me", status: 429, headers: ["Retry-After": "0"], body: "{}"),
            .init("GET", "/v1/me", status: 429, body: "{}"),
            .init("GET", "/v1/me", body: #"{"id":"owner","account_id":"stable"}"#)
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        await #expect(throws: AppError.self) { try await api.account() }
        await #expect(throws: AppError.self) { try await api.account() }
        #expect(await transport.remaining == 1)
        await api.allowManualRetry()
        #expect(try await api.account().id == "stable")
    }

    @Test func spotifyCredentialsRequireAndPreservePlaybackAccess() async throws {
        let playlistScopes = "playlist-read-private playlist-read-collaborative playlist-modify-private playlist-modify-public"
        let scopes = playlistScopes + " user-read-playback-state user-modify-playback-state"
        let transport = ScriptedHTTP([
            .init("POST", "/api/token", body: #"{"access_token":"limited","refresh_token":"refresh","expires_in":3600,"scope":"\#(playlistScopes)"}"#),
            .init("POST", "/api/token", body: #"{"access_token":"initial","refresh_token":"refresh","expires_in":1,"scope":"\#(scopes)"}"#),
            .init("POST", "/api/token", body: #"{"access_token":"refreshed","expires_in":3600}"#)
        ])
        let service = "AlbumQueueTests." + UUID().uuidString
        let credentials = SpotifyCredentials(clientID: "fixture", transport: transport, service: service)
        let redirect = URL(string: "https://auth.example.com/spotify/callback")!

        await #expect(throws: AppError.self) {
            try await credentials.exchange(code: "code", verifier: "verifier", redirect: redirect)
        }
        try await credentials.exchange(code: "code", verifier: "verifier", redirect: redirect)
        let relaunched = SpotifyCredentials(clientID: "fixture", transport: transport, service: service)
        #expect(try await relaunched.accessToken(rejecting: nil) == "refreshed")
        #expect(try await relaunched.accessToken(rejecting: nil) == "refreshed")
        try await relaunched.clear()
        #expect(await transport.remaining == 0)
    }

    @Test func spotifyPlaybackSendsOnlyTheRemainingTracksOnTheActiveDevice() async throws {
        let tracks = ["spotify:track:b2", "spotify:track:b4"]
        let transport = ScriptedHTTP([
            .init("PUT", "/v1/me/player/play", status: 204, body: ""),
            .init("GET", "/v1/me/player", body: """
                {"context":null,"item":{"type":"track","uri":"spotify:track:relocated",
                  "album":{"id":"b"},"linked_from":{"uri":"spotify:track:original"}},"is_playing":true}
                """),
            .init("GET", "/v1/me/player", status: 204, body: "")
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        try await api.play(trackURIs: tracks)
        let playback = try #require(await api.playback())
        #expect(playback.isPlaying)
        #expect(playback.albumID == QueueFixture.b.id)
        #expect(playback.matches(uri: "spotify:track:original", alternateURI: nil))
        #expect(try await api.playback() == nil)
        let request = try #require(await transport.requests.first { $0.httpMethod == "PUT" })
        #expect(request.url?.query == nil)
        let body = try bodyOf(request)
        #expect(body["uris"] as? [String] == tracks)
        #expect(body["context_uri"] == nil)
        #expect(body["position_ms"] as? Int == 0)
    }

    @Test func spotifyPlaybackRetriesTheCurrentDesktopDeviceAfterDefaultTargetReturns404() async throws {
        let tracks = ["spotify:track:b2", "spotify:track:b4"]
        let transport = ScriptedHTTP([
            .init("PUT", "/v1/me/player/play", status: 404, body: "{}"),
            .init("GET", "/v1/me/player", body: """
                {"device":{"id":"desktop","type":"computer","is_active":true,"is_restricted":false},"is_playing":true}
                """),
            .init("PUT", "/v1/me/player/play", query: ["device_id": "desktop"], status: 204, body: "")
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        try await api.play(trackURIs: tracks)

        let requests = await transport.requests
        #expect(requests.count == 3)
        #expect(requests.first?.url?.query == nil)
        let first = try bodyOf(try #require(requests.first))
        let retry = try bodyOf(try #require(requests.last))
        #expect(first["uris"] as? [String] == tracks)
        #expect(retry["uris"] as? [String] == tracks)
    }

    @Test func spotifyPlaybackRetriesOnlyAnActiveDeviceFromTheDeviceList() async throws {
        let transport = ScriptedHTTP([
            .init("PUT", "/v1/me/player/play", status: 404, body: "{}"),
            .init("GET", "/v1/me/player", status: 204, body: ""),
            .init("GET", "/v1/me/player/devices", body: """
                {"devices":[{"id":"phone","is_active":false,"is_restricted":false},
                            {"id":"desktop","is_active":true,"is_restricted":false}]}
                """),
            .init("PUT", "/v1/me/player/play", query: ["device_id": "desktop"], status: 204, body: "")
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        try await api.play(trackURIs: ["spotify:track:b2"])
        #expect(await transport.remaining == 0)
    }

    @Test func spotifyPlaybackDoesNotSwitchDevicesWhenThereIsNoActiveDevice() async throws {
        let transport = ScriptedHTTP([
            .init("PUT", "/v1/me/player/play", status: 404, body: "{}"),
            .init("GET", "/v1/me/player", status: 204, body: ""),
            .init("GET", "/v1/me/player/devices", body: """
                {"devices":[{"id":"phone","is_active":false,"is_restricted":false}]}
                """)
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        await #expect {
            try await api.play(trackURIs: ["spotify:track:b2"])
        } throws: {
            guard case AppError.service(let message) = $0 else { return false }
            return message.contains("アクティブな再生先を報告していません")
        }
        let requests = await transport.requests
        #expect(requests.compactMap(\.httpMethod) == ["PUT", "GET", "GET"])
        #expect(requests.first?.url?.query == nil)
    }

    @Test func refusesPaginationToAnotherOrigin() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/v1/me/albums", body: """
                {"offset":0,"next":"https://example.com/v1/me/albums?offset=1","items":[]}
                """)
        ])
        let api = SpotifyClient(transport: transport, access: AccessFixture())
        await #expect(throws: AppError.self) { try await api.savedAlbums() }
        #expect(await transport.requests.count == 1)
    }

    @Test func musicBrainzReleaseRelationsAndTrackListDecoding() async throws {
        let id = "5f8e505e-652d-4f1a-8492-4d71f842e982"
        let release = "26a1c4bf-5896-440e-bac8-97be98c48d8d"
        let alternate = "8e534e53-9a1b-40d5-9cb6-8225ea65cdbe"
        let secondGroup = "35c33a45-f8c3-40af-bf0b-5cb173c80d68"
        let secondRelease = "fdf2c723-2eb4-42ce-9acc-2c00d37a6de6"
        let transport = ScriptedHTTP([
            .init("GET", "/ws/2/release-group", offset: "0", body: """
                {"count":3,"release-groups":[
                  {"id":"\(id)","title":"青","first-release-date":"2026-11-29",
                   "artist-credit":[{"name":"A","joinphrase":" & "},{"name":"B"}],
                   "releases":[{"id":"\(alternate)","title":"青 (Deluxe)","status":"Official"},
                               {"id":"\(release)","title":"青","status":"Official"}]},
                  {"id":"\(secondGroup)","title":"赤",
                   "releases":[{"id":"\(secondRelease)","title":"赤","status":"Official"}]}]}
                """),
            .init("GET", "/ws/2/release", query: ["query": "reid:\(release) OR reid:\(secondRelease)", "limit": "2"],
                  body: """
                {"releases":[{"id":"\(secondRelease)","track-count":5},{"id":"\(release)","track-count":2}]}
                """),
            .init("GET", "/ws/2/release", offset: "0", query: ["release-group": id], body: """
                {"release-count":1,"releases":[{"id":"\(release)","title":"青","country":"JP","date":"2026-11-29",
                   "media":[{"position":1,"track-count":2}],"relations":[
                    {"url":{"resource":"https://open.spotify.com/intl-ja/album/a?si=example"}},
                    {"url":{"resource":"https://open.spotify.com/track/ignored"}},
                    {"url":{"resource":"https://example.com/album/ignored"}}]}]}
                """),
            .init("GET", "/ws/2/release/\(release)", query: ["inc": "recordings"], body: """
                {"id":"\(release)","title":"青","country":"JP","media":[{"position":1,"track-count":2,
                    "tracks":[{"position":2,"title":"終曲"},{"position":1,"title":"序曲"}]}]}
                """)
        ])
        let agent = "AlbumQueue/1.0 (test@example.org)"
        let api = MusicBrainzClient(transport: transport, agent: agent)
        let first = try await api.searchReleases(ReleaseSearch(), filter: .albums, offset: 0)
        #expect(first.items.first?.artist == "A & B")
        #expect(first.items.first?.date == "2026-11-29")
        #expect(first.items.first?.artwork?.absoluteString == "https://coverartarchive.org/release-group/\(id)/front-250")
        #expect(first.items.map(\.trackCount) == [2, 5])
        #expect(first.nextOffset == 2)
        #expect(try await api.spotifyIDs(groupID: id) == ["a"])
        let tracks = try await api.tracks(groupID: id)
        #expect(tracks?.tracks.map(\.name) == ["序曲", "終曲"])
        let requests = await transport.requests
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == agent })
        let search = URLComponents(url: try #require(requests.first?.url), resolvingAgainstBaseURL: false)
        let query = search?.queryItems?.first(where: { $0.name == "query" })?.value
        #expect(query?.contains("primarytype:Album AND firstreleasedate:[") == true)
    }

    @Test func musicBrainzSearchCombinesGenreAndKeywordAndReadsReleaseTypes() async throws {
        let transport = ScriptedHTTP([
            .init("GET", "/ws/2/release-group", offset: "0", query: ["query":
                "(primarytype:Album OR primarytype:Single OR primarytype:EP) AND (releasegroup:\"青 + 白\" OR artist:\"青 + 白\") AND tag:\"jazz\""
            ], body: """
                {"count":4,"release-groups":[
                    {"id":"a","title":"青","primary-type":"Album"},
                    {"id":"b","title":"白","primary-type":"EP"},
                    {"id":"c","title":"赤","primary-type":"Single"},
                    {"id":"d","title":"橙","primary-type":"Album","secondary-types":["Compilation"]}]}
                """)
        ])
        let api = MusicBrainzClient(transport: transport, agent: "AlbumQueue/1.0 (test@example.org)")
        let page = try await api.searchReleases(ReleaseSearch(query: "青 + 白", genre: "jazz"), filter: .all, offset: 0)
        #expect(page.items.map(\.releaseKind) == [.album, .ep, .single, .compilation])
        #expect(page.nextOffset == nil)
        #expect(await transport.remaining == 0)
    }

    @Test func musicBrainzMatchesDirectMultipleAndMissingEditions() async throws {
        let group = ReleaseGroup(id: "x", title: "青", artist: "アーティスト", date: nil)
        let api = QueueFixture()
        let direct = ReleaseMatcher(spotify: api, musicBrainz: Relations(ids: ["a", "absent"]))
        #expect(try await direct.matches(for: group).map(\.id) == ["a"])
        let fallback = ReleaseMatcher(spotify: api, musicBrainz: Relations(ids: []))
        #expect(try await fallback.matches(for: group).map(\.id) == ["a", "deluxe"])
        let missing = ReleaseGroup(id: "x", title: "赤", artist: "アーティスト", date: nil)
        #expect(try await fallback.matches(for: missing).isEmpty)
    }

    private func bodyOf(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private struct Relations: MusicBrainzServing {
    let ids: [String]
    func spotifyIDs(groupID: String) async throws -> [String] { ids }
    func searchReleases(_ search: ReleaseSearch, filter: ReleaseFilter, offset: Int) async throws -> CatalogPage<ReleaseGroup> {
        CatalogPage(items: [], nextOffset: nil)
    }
    func tracks(groupID: String) async throws -> ReleaseTracks? { nil }
    func allowManualRetry() async {}
}

private actor AccessFixture: SpotifyAccess {
    private var token = "initial"
    private(set) var rejected: [String] = []
    func accessToken(rejecting rejected: String?) -> String {
        if let rejected { self.rejected.append(rejected)
            token = "refreshed" }
        return token
    }
    func invalidate(rejected: String) throws { Issue.record("Unexpected authentication invalidation") }
    func allowManualRetry() {}
}

private actor ScriptedHTTP: HTTPTransport {
    struct Step: Sendable {
        let method: String
        let path: String
        let offset: String?
        let query: [String: String]
        let status: Int
        let bearer: String?
        let headers: [String: String]
        let body: String

        init(_ method: String, _ path: String, offset: String? = nil, query: [String: String] = [:],
             status: Int = 200, bearer: String? = nil, headers: [String: String] = [:], body: String) {
            self.method = method
            self.path = path
            self.offset = offset
            self.query = query
            self.status = status
            self.bearer = bearer
            self.headers = headers
            self.body = body
        }
    }

    private var steps: [Step]
    private(set) var requests: [URLRequest] = []
    var remaining: Int { steps.count }

    init(_ steps: [Step]) { self.steps = steps }

    func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let step = try #require(steps.first)
        steps.removeFirst()
        requests.append(request)
        #expect(request.httpMethod == step.method)
        #expect(url.path == step.path)
        let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        if let offset = step.offset {
            #expect(parameters?.first(where: { $0.name == "offset" })?.value == offset)
        }
        for (name, value) in step.query {
            #expect(parameters?.first(where: { $0.name == name })?.value == value)
        }
        if let token = step.bearer {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: step.status, httpVersion: nil, headerFields: step.headers))
        return (Data(step.body.utf8), response)
    }
}
