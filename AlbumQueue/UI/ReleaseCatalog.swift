import Observation

@MainActor
@Observable
final class ReleaseCatalog {
    enum Source: String, CaseIterable, Identifiable {
        case spotify = "Spotify"
        case musicBrainz = "MusicBrainz"

        var id: Self { self }
    }

    struct Request: Hashable {
        let source: Source
        let query: String
        let accountID: String?
    }

    enum Load {
        case initial, refresh, nextPage
    }

    struct Listing {
        var albums: [Album] = []
        var groups: [ReleaseGroup] = []
        var nextOffset: Int?
        var isLoading = false
        var hasLoaded = false
        var error: String?
        var failedLoad: Load?
    }

    var source: Source?
    var showsSpotifySearch = false
    var query = ""
    var submitted = ""

    private let spotify: any SpotifyServing
    private let musicBrainz: any MusicBrainzServing
    private var listings: [Request: Listing] = [:]
    private var recentRequests: [Request] = []
    private var activeLoads: [Request: Task<Void, Error>] = [:]

    init(spotify: any SpotifyServing, musicBrainz: any MusicBrainzServing) {
        self.spotify = spotify
        self.musicBrainz = musicBrainz
    }

    func listing(for request: Request) -> Listing {
        listings[request] ?? Listing()
    }

    func load(_ request: Request, mode: Load = .initial, manual: Bool = false) async throws {
        guard request.source == .musicBrainz || request.accountID != nil else { return }
        touch(request)
        if let task = activeLoads[request] { return try await task.value }
        let current = listing(for: request)
        if mode == .initial, !manual, current.hasLoaded || current.error != nil { return }
        let offset: Int
        if mode == .nextPage {
            guard let nextOffset = current.nextOffset else { return }
            offset = nextOffset
        } else {
            offset = 0
        }

        listings[request] = current
        listings[request]?.isLoading = true
        listings[request]?.error = nil
        listings[request]?.failedLoad = nil
        // A page load belongs to the catalog session and can finish while another screen is open.
        let task = Task {
            defer {
                listings[request]?.isLoading = false
                activeLoads[request] = nil
                trimListings()
            }
            do {
                var updated = mode == .nextPage ? listing(for: request) : Listing()
                switch request.source {
                case .spotify:
                    if manual { await spotify.allowManualRetry() }
                    let browsing = request.query.isEmpty
                    var ids = Set(updated.albums.map(\.id))
                    var pageOffset = offset
                    // A page of Spotify new releases can contain only singles after server-side pagination.
                    for _ in 0..<(browsing ? 3 : 1) {
                        let page = try await spotify.search(browsing ? "tag:new" : request.query, offset: pageOffset)
                        let albums = page.items.filter { ids.insert($0.id).inserted }
                        updated.albums += albums
                        updated.nextOffset = page.nextOffset
                        guard albums.isEmpty, let nextOffset = page.nextOffset else { break }
                        pageOffset = nextOffset
                    }
                case .musicBrainz:
                    if manual { await musicBrainz.allowManualRetry() }
                    let page = try await musicBrainz.newReleases(offset: offset)
                    var ids = Set(updated.groups.map(\.id))
                    updated.groups += page.items.filter { ids.insert($0.id).inserted }
                    updated.nextOffset = page.nextOffset
                }
                updated.hasLoaded = true
                listings[request] = updated
            } catch AppError.signInRequired {
                throw AppError.signInRequired
            } catch {
                listings[request]?.error = error.localizedDescription
                listings[request]?.failedLoad = mode
            }
        }
        activeLoads[request] = task
        try await task.value
    }

    private func touch(_ request: Request) {
        recentRequests.removeAll { $0 == request }
        recentRequests.append(request)
    }

    private func trimListings() {
        while recentRequests.count > 8,
              let old = recentRequests.dropLast().firstIndex(where: { activeLoads[$0] == nil }) {
            let request = recentRequests.remove(at: old)
            listings.removeValue(forKey: request)
        }
    }
}
