import SwiftUI

struct CatalogView: View {
    private struct EditionChoice: Identifiable {
        let id: String
        let accountID: String
        let albums: [Album]
    }

    private struct NextPage: Hashable {
        let request: ReleaseCatalog.Request
        let offset: Int
    }

    let state: AppState
    let initialSource: ReleaseCatalog.Source
    @State private var matchingReleaseID: String?
    @State private var editionChoice: EditionChoice?
    @State private var selectedEdition: (album: Album, accountID: String)?

    private var source: ReleaseCatalog.Source {
        state.catalog.source ?? initialSource
    }

    private var key: ReleaseCatalog.Request {
        ReleaseCatalog.Request(source: source,
                               query: source == .spotify && state.catalog.showsSpotifySearch ? state.catalog.submitted : "",
                               accountID: source == .spotify ? state.account?.id : nil)
    }

    var body: some View {
        @Bindable var catalog = state.catalog
        let request = key
        let listing = catalog.listing(for: request)
        VStack(spacing: 0) {
            Picker("情報源", selection: Binding(get: { source }, set: { catalog.source = $0 })) {
                ForEach(ReleaseCatalog.Source.allCases) { source in Text(source.rawValue).tag(source) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(.bar)

            List {
                if source == .spotify, state.account != nil, catalog.showsSpotifySearch {
                    Section {
                        TextField("作品名・アーティスト名", text: $catalog.query)
                            .submitLabel(.search)
                            .onSubmit { submit() }
                        HStack {
                            Button("検索") { submit() }
                                .disabled(catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Spacer()
                            Button("新譜に戻る") {
                                catalog.query = ""
                                catalog.submitted = ""
                                catalog.showsSpotifySearch = false
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if source == .spotify, state.account == nil {
                    SpotifySignInRow(state: state)
                } else {
                    Section(request.query.isEmpty ? "直近2週間" : "検索結果") {
                        if source == .spotify {
                            ForEach(listing.albums) { album in
                                NavigationLink {
                                    SpotifyAlbumDetail(album: album, state: state)
                                } label: {
                                    SpotifyAlbumRow(album: album)
                                }
                                .accessibilityIdentifier("album-\(album.id)")
                            }
                        } else {
                            ForEach(listing.groups) { group in
                                releaseRow(group)
                            }
                        }
                        if let error = listing.error {
                            LoadFailure(message: error) {
                                Task { await load(request, mode: listing.failedLoad ?? .refresh, manual: true) }
                            }
                        } else if let offset = listing.nextOffset {
                            nextPageRow(NextPage(request: request, offset: offset), isLoading: listing.isLoading)
                        } else if listing.isLoading || !listing.hasLoaded {
                            ProgressView("読み込み中")
                        } else if listing.albums.isEmpty && listing.groups.isEmpty {
                            Text("作品が見つかりませんでした。").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("新譜")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if source == .spotify, state.account != nil, !catalog.showsSpotifySearch {
                    Button("作品を検索", systemImage: "magnifyingglass") { catalog.showsSpotifySearch = true }
                        .labelStyle(.iconOnly)
                }
                RefreshButton { Task { await load(request, mode: .refresh, manual: true) } }
                AccountButton(state: state)
            }
        }
        .sheet(item: $editionChoice, onDismiss: addSelectedEdition) { choice in
            NavigationStack {
                List(choice.albums) { album in
                    Button {
                        selectedEdition = (album, choice.accountID)
                        editionChoice = nil
                    } label: {
                        SpotifyAlbumRow(album: album, showsCount: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("この版を「次に聴く」に追加します")
                    .accessibilityIdentifier("add-edition-\(album.id)")
                }
                .navigationTitle("Spotifyの版を選択")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("キャンセル") { editionChoice = nil }
                    }
                }
            }
        }
        .task(id: request) {
            if catalog.source == nil { catalog.source = initialSource }
            await load(request)
        }
        .refreshable { await load(request, mode: .refresh, manual: true) }
    }

    private func nextPageRow(_ page: NextPage, isLoading: Bool) -> some View {
        ProgressView("読み込み中")
            .opacity(isLoading ? 1 : 0)
            .accessibilityHidden(!isLoading)
            .onScrollVisibilityChange(threshold: 0.9) { isVisible in
                guard isVisible else { return }
                Task {
                    let listing = state.catalog.listing(for: page.request)
                    guard state.tab == .new, key == page.request, listing.nextOffset == page.offset,
                          !listing.isLoading, listing.error == nil else { return }
                    await load(page.request, mode: .nextPage)
                }
            }
            .id(page)
    }

    private func releaseRow(_ group: ReleaseGroup) -> some View {
        HStack(spacing: 8) {
            NavigationLink {
                MusicBrainzDetail(group: group, state: state)
            } label: {
                HStack(spacing: 14) {
                    AlbumArtwork(url: group.artwork)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(group.title).font(.headline)
                        Text(group.artist).font(.subheadline).foregroundStyle(.secondary)
                        let date = group.date.flatMap { $0.isEmpty ? nil : $0 } ?? "発売日不明"
                        let count = group.trackCount.map { " · \($0)曲" } ?? ""
                        Text(date + count).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 3)
                .accessibilityElement(children: .combine)
            }
            .accessibilityIdentifier("release-group-\(group.id)")
            if matchingReleaseID == group.id {
                ProgressView().accessibilityLabel("Spotifyで照合中")
                    .frame(width: 44, height: 44)
            } else {
                Button {
                    Task { await addRelease(group) }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("「次に聴く」に追加")
                .accessibilityHint(group.title)
                .accessibilityIdentifier("add-release-\(group.id)")
                .disabled(matchingReleaseID != nil || state.accountBusy || !state.checkedSavedSession ||
                          state.queueBusy || state.playbackStarting || state.queueStatus?.pending == true)
            }
        }
    }

    private func addRelease(_ group: ReleaseGroup) async {
        guard matchingReleaseID == nil, !state.accountBusy, !state.queueBusy,
              !state.playbackStarting, state.queueStatus?.pending != true else { return }
        matchingReleaseID = group.id
        defer { matchingReleaseID = nil }
        if state.account == nil { await state.signIn() }
        guard let accountID = state.account?.id else { return }

        await state.spotify.allowManualRetry()
        await state.musicBrainz.allowManualRetry()
        do {
            let matcher = ReleaseMatcher(spotify: state.spotify, musicBrainz: state.musicBrainz)
            let albums = try await matcher.matches(for: group)
            guard state.account?.id == accountID, !Task.isCancelled else { return }
            if albums.isEmpty {
                throw AppError.service("「\(group.title)」はSpotifyで見つかりませんでした。")
            }
            if albums.count == 1, let album = albums.first {
                await state.add(album)
            } else {
                editionChoice = EditionChoice(id: group.id, accountID: accountID, albums: albums)
            }
        } catch {
            state.show(error)
        }
    }

    private func addSelectedEdition() {
        guard let selection = selectedEdition else { return }
        selectedEdition = nil
        Task {
            guard state.account?.id == selection.accountID else { return }
            await state.add(selection.album)
        }
    }

    private func submit() {
        let trimmed = state.catalog.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            state.catalog.submitted = ""
            return
        }
        if trimmed == state.catalog.submitted {
            Task { await load(key, mode: .refresh, manual: true) }
        } else {
            state.catalog.submitted = trimmed
        }
    }

    private func load(_ request: ReleaseCatalog.Request, mode: ReleaseCatalog.Load = .initial, manual: Bool = false) async {
        do {
            try await state.catalog.load(request, mode: mode, manual: manual)
        } catch where !Task.isCancelled && key == request {
            state.show(error)
        } catch {}
    }
}
