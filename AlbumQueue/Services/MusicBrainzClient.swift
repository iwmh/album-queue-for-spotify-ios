import Foundation

actor MusicBrainzClient: MusicBrainzServing {
    private let transport: any HTTPTransport
    private let agent: String?
    private let clock = ContinuousClock()
    private let rateLimit = RateLimit()
    private var nextRequest: ContinuousClock.Instant?
    private var releasesByGroup: [String: [ReleaseDTO]] = [:]

    init(transport: any HTTPTransport, agent: String?) {
        self.transport = transport
        self.agent = agent
    }

    func allowManualRetry() async { await rateLimit.allowManualRetry() }

    func searchReleases(_ search: ReleaseSearch, filter: ReleaseFilter, offset: Int) async throws -> CatalogPage<ReleaseGroup> {
        let types = filter == .albums ? "primarytype:Album" : "(primarytype:Album OR primarytype:Single OR primarytype:EP)"
        var terms = [types]
        if search.isEmpty {
            terms.append("firstreleasedate:\(recentDateRange())")
        }
        if !search.query.isEmpty {
            let keyword = search.query.quotedSearchTerm
            terms.append("(releasegroup:\(keyword) OR artist:\(keyword))")
        }
        if !search.genre.isEmpty {
            terms.append("tag:\(search.genre.quotedSearchTerm)")
        }
        if filter == .albums {
            terms.append("NOT secondarytype:Compilation")
        }
        let dto: GroupSearchDTO = try await get("release-group", [
            .init(name: "query", value: terms.joined(separator: " AND ")),
            .init(name: "limit", value: "50"), .init(name: "offset", value: String(offset))
        ])
        let next = offset + dto.groups.count
        let trackCounts = try await catalogTrackCounts(releaseIDs: dto.groups.compactMap(\.preferredReleaseID))
        let groups = dto.groups.map {
            ReleaseGroup(id: $0.id, title: $0.title, artist: $0.credits.map { $0.name + ($0.joinphrase ?? "") }.joined(),
                         date: $0.date, creditedArtists: $0.credits.map(\.name),
                         trackCount: $0.preferredReleaseID.flatMap { trackCounts[$0] }, releaseKind: $0.releaseKind)
        }
        return CatalogPage(items: groups, nextOffset: next < dto.count && next > offset ? next : nil)
    }

    private func recentDateRange() -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let end = Date()
        let start = calendar.date(byAdding: .day, value: -13, to: end)!
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "[\(formatter.string(from: start)) TO \(formatter.string(from: end))]"
    }

    private func catalogTrackCounts(releaseIDs: [String]) async throws -> [String: Int] {
        var counts: [String: Int] = [:]
        // Keep the exact-ID search URLs short. A catalog page has at most 50 groups.
        let batchSize = 25
        for start in stride(from: 0, to: releaseIDs.count, by: batchSize) {
            let batch = releaseIDs[start..<min(start + batchSize, releaseIDs.count)]
            let terms = batch.map { "reid:\($0)" }.joined(separator: " OR ")
            do {
                let result: ReleaseCountSearchDTO = try await get("release", [
                    .init(name: "query", value: terms), .init(name: "limit", value: String(batch.count))
                ])
                for release in result.releases {
                    if let count = release.trackCount, count > 0 {
                        counts[release.id] = count
                    }
                }
            } catch {
                try Task.checkCancellation()
                // Titles and artwork are still usable if the supplemental search fails.
                break
            }
        }
        return counts
    }

    func tracks(groupID: String) async throws -> ReleaseTracks? {
        let releases = try await releases(groupID: groupID)
        let ordered = releases.sorted {
            ($0.sortingDate, $0.country == "JP" ? 0 : 1, $0.id) <
            ($1.sortingDate, $1.country == "JP" ? 0 : 1, $1.id)
        }
        guard let edition = ordered.first(where: { $0.media?.contains { ($0.trackCount ?? 0) > 0 } == true })
                ?? ordered.first else { return nil }
        let dto: ReleaseDTO = try await get("release/\(edition.id)", [.init(name: "inc", value: "recordings")])
        let tracks = (dto.media ?? []).sorted { $0.position < $1.position }.flatMap { medium in
            (medium.tracks ?? []).sorted { $0.position < $1.position }.map {
                Track(uri: nil, name: $0.title, disc: medium.position, number: $0.position, unavailable: nil)
            }
        }
        return ReleaseTracks(edition: [dto.title, dto.disambiguation, dto.date, dto.country]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "), tracks: tracks)
    }

    func spotifyIDs(groupID: String) async throws -> [String] {
        let releases = try await releases(groupID: groupID)
        var ids = Set<String>()
        for release in releases {
            for relation in release.relations ?? [] {
                guard let resource = relation.url?.resource, let url = URL(string: resource),
                      url.host == "open.spotify.com" else { continue }
                let parts = url.path.split(separator: "/")
                guard parts.count >= 2, parts[parts.count - 2] == "album",
                      let id = parts.last.map(String.init), id.isSpotifyID else { continue }
                ids.insert(id)
            }
        }
        return ids.sorted()
    }

    private func releases(groupID: String) async throws -> [ReleaseDTO] {
        if let cached = releasesByGroup[groupID] { return cached }
        guard UUID(uuidString: groupID) != nil else { throw AppError.invalidResponse }
        var releases: [ReleaseDTO] = []
        var offset = 0
        while true {
            let page: ReleaseBrowseDTO = try await get("release", [
                .init(name: "release-group", value: groupID), .init(name: "inc", value: "url-rels+media"),
                .init(name: "limit", value: "100"), .init(name: "offset", value: String(offset))
            ])
            releases += page.releases
            offset += page.releases.count
            if offset >= page.count { break }
            guard !page.releases.isEmpty else { throw AppError.invalidResponse }
        }
        if releasesByGroup.count >= 30 { releasesByGroup.removeAll() }
        releasesByGroup[groupID] = releases
        return releases
    }

    private func reserveRequest() async throws {
        // Recheck after sleeping so concurrent waiters cannot start in a burst.
        while let nextRequest, nextRequest > clock.now {
            try await clock.sleep(until: nextRequest)
        }
        try Task.checkCancellation()
        nextRequest = clock.now.advanced(by: .seconds(1))
    }

    private func get<Value: Decodable>(_ path: String, _ parameters: [URLQueryItem]) async throws -> Value {
        guard let agent else {
            throw AppError.configuration("MusicBrainzの連絡先をConfiguration/Local.xcconfigに設定してください。")
        }
        var url = URLComponents(string: "https://musicbrainz.org/ws/2/\(path)")!
        url.queryItems = parameters + [.init(name: "fmt", value: "json")]
        // MusicBrainz's query parser reads a literal plus as a space.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: url.url!)
        request.timeoutInterval = 20
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        for attempt in 0...1 {
            try await rateLimit.check()
            try await reserveRequest()
            try await rateLimit.check()
            let (data, response) = try await transport.send(request)
            if response.statusCode == 429 || (response.statusCode == 503 && retryAfter(response) != nil) {
                let seconds = retryAfter(response)
                if attempt == 0, let seconds, seconds <= 5 {
                    _ = await rateLimit.limited(seconds: seconds)
                    try await clock.sleep(for: .seconds(seconds))
                    await rateLimit.allowManualRetry()
                    continue
                }
                throw await rateLimit.limited(seconds: seconds)
            }
            guard (200...299).contains(response.statusCode) else {
                throw AppError.service("MusicBrainzの取得に失敗しました（HTTP \(response.statusCode)）。")
            }
            do { return try JSONDecoder().decode(Value.self, from: data) }
            catch { throw AppError.service("MusicBrainzから受け取ったデータを確認できませんでした。") }
        }
        throw AppError.invalidResponse
    }
}

struct ReleaseMatcher: Sendable {
    let spotify: any SpotifyServing
    let musicBrainz: any MusicBrainzServing

    func matches(for group: ReleaseGroup) async throws -> [Album] {
        var linked: [Album] = []
        for id in try await musicBrainz.spotifyIDs(groupID: group.id) {
            do {
                let album = try await spotify.album(id: id)
                if album.restriction == nil { linked.append(album) }
            } catch AppError.notFound {
                continue
            }
        }
        if !linked.isEmpty { return linked.sorted { ($0.title, $0.date ?? "", $0.id) < ($1.title, $1.date ?? "", $1.id) } }

        // Use both fields, then keep title/artist matches to avoid treating unrelated search results as editions.
        let mainArtist = group.creditedArtists.first ?? group.artist
        let query = "album:\(group.title.quotedSearchTerm) artist:\(mainArtist.quotedSearchTerm)"
        let normalizedTitle = normalize(group.title)
        let normalizedArtist = normalize(mainArtist)
        guard !normalizedTitle.isEmpty, !normalizedArtist.isEmpty else { return [] }
        var offset: Int? = 0
        var ids: Set<String> = []
        var results: [Album] = []
        while let pageOffset = offset {
            let page = try await spotify.search(query, offset: pageOffset)
            results += page.items.filter { album in
                let title = normalize(album.title)
                let artists = album.artist.components(separatedBy: "、").map(normalize)
                return album.restriction == nil && matchesTitle(title, original: normalizedTitle)
                    && (artists.contains(normalizedArtist) || normalize(album.artist) == normalize(group.artist))
                    && ids.insert(album.id).inserted
            }
            offset = page.nextOffset
        }
        return results
    }

    private func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func matchesTitle(_ title: String, original: String) -> Bool {
        if title == original { return true }
        guard title.hasPrefix(original + " ") else { return false }
        let suffix = title.dropFirst(original.count + 1)
        return ["edition", "deluxe", "remaster", "expanded", "anniversary", "bonus", "version",
                "reissue", "エディション", "デラックス", "リマスター"].contains { suffix.contains($0) }
    }
}

private struct GroupSearchDTO: Decodable {
    struct Group: Decodable {
        struct Credit: Decodable { let name: String; let joinphrase: String? }
        struct Release: Decodable {
            let id: String
            let title: String?
            let status: String?
            let date: String?
        }
        let id: String
        let title: String
        let date: String?
        let credits: [Credit]
        let releases: [Release]
        let primaryType: String?
        let secondaryTypes: [String]?

        var releaseKind: MusicBrainzReleaseKind? {
            if primaryType == "Album", secondaryTypes?.contains("Compilation") == true { return .compilation }
            return primaryType.flatMap(MusicBrainzReleaseKind.init(rawValue:))
        }

        var preferredReleaseID: String? {
            releases.filter { UUID(uuidString: $0.id) != nil }.min {
                ($0.status == "Official" ? 0 : 1, $0.title == title ? 0 : 1, $0.date ?? "9999") <
                ($1.status == "Official" ? 0 : 1, $1.title == title ? 0 : 1, $1.date ?? "9999")
            }?.id
        }

        enum CodingKeys: String, CodingKey {
            case id, title, releases
            case date = "first-release-date", credits = "artist-credit"
            case primaryType = "primary-type", secondaryTypes = "secondary-types"
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            date = try values.decodeIfPresent(String.self, forKey: .date)
            credits = try values.decodeIfPresent([Credit].self, forKey: .credits) ?? []
            releases = try values.decodeIfPresent([Release].self, forKey: .releases) ?? []
            primaryType = try values.decodeIfPresent(String.self, forKey: .primaryType)
            secondaryTypes = try values.decodeIfPresent([String].self, forKey: .secondaryTypes)
        }
    }
    let count: Int
    let groups: [Group]
    enum CodingKeys: String, CodingKey { case count; case groups = "release-groups" }
}

private struct ReleaseCountSearchDTO: Decodable {
    struct Release: Decodable {
        let id: String
        let trackCount: Int?
        enum CodingKeys: String, CodingKey { case id; case trackCount = "track-count" }
    }
    let releases: [Release]
}

private struct ReleaseBrowseDTO: Decodable {
    let count: Int
    let releases: [ReleaseDTO]
    enum CodingKeys: String, CodingKey { case releases; case count = "release-count" }
}

private struct ReleaseDTO: Decodable {
    struct Relation: Decodable {
        struct Target: Decodable { let resource: String }
        let url: Target?
    }
    struct Medium: Decodable {
        struct Recording: Decodable { let title: String; let position: Int }
        let position: Int
        let tracks: [Recording]?
        let trackCount: Int?
        enum CodingKeys: String, CodingKey { case position, tracks; case trackCount = "track-count" }
    }
    let id: String
    let title: String
    let date: String?
    let country: String?
    let disambiguation: String?
    var sortingDate: String { date.flatMap { $0.isEmpty ? nil : $0 } ?? "9999" }
    let relations: [Relation]?
    let media: [Medium]?
}
