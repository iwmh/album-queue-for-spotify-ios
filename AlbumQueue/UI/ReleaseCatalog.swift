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
        let search: ReleaseSearch
        let accountID: String?
        var musicBrainzFilter = ReleaseFilter.all
    }

    struct SearchForm {
        var isPresented = false
        var draft = ReleaseSearch()
        var submitted = ReleaseSearch()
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
    var searches: [Source: SearchForm] = [:]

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

    func load(_ request: Request, mode: Load = .initial, manual: Bool = false, spotifyFilter: ReleaseFilter = .all,
              shouldContinue: @escaping @MainActor () -> Bool = { true }) async throws {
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
            var updated = mode == .nextPage ? listing(for: request) : Listing()
            do {
                switch request.source {
                case .spotify:
                    if manual { await spotify.allowManualRetry() }
                    let browsing = request.search.isEmpty
                    let query = browsing ? "tag:new" : request.search.query
                    var ids = Set(updated.albums.map(\.id))
                    var pageOffset = offset
                    var remainingPages = browsing ? 3 : 1
                    while true {
                        let page = try await spotify.search(query, offset: pageOffset, genre: request.search.genre)
                        let albums = page.items.filter { ids.insert($0.id).inserted }
                        updated.albums += albums
                        updated.nextOffset = page.nextOffset
                        guard let nextOffset = page.nextOffset, shouldContinue() else { break }
                        if spotifyFilter == .albums {
                            // Rows hidden by the filter cannot trigger another scroll event.
                            guard !albums.contains(where: { $0.releaseKind == .album }) else { break }
                        } else {
                            remainingPages -= 1
                            guard albums.isEmpty, remainingPages > 0 else { break }
                        }
                        pageOffset = nextOffset
                    }
                case .musicBrainz:
                    if manual { await musicBrainz.allowManualRetry() }
                    let page = try await musicBrainz.searchReleases(request.search, filter: request.musicBrainzFilter,
                                                                  offset: offset)
                    var ids = Set(updated.groups.map(\.id))
                    updated.groups += page.items.filter { ids.insert($0.id).inserted }
                    updated.nextOffset = page.nextOffset
                }
                updated.hasLoaded = true
                listings[request] = updated
            } catch AppError.signInRequired {
                throw AppError.signInRequired
            } catch {
                if mode == .nextPage { listings[request] = updated }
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
