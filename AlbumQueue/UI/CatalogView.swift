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

    private enum AddTarget: Equatable {
        case spotify(String), musicBrainz(String)
    }

    private enum SearchField: Hashable {
        case query, genre
    }

    let state: AppState
    let initialSource: ReleaseCatalog.Source
    @AppStorage("catalogReleaseFilter") private var releaseFilter = ReleaseFilter.all
    @State private var adding: AddTarget?
    @State private var editionChoice: EditionChoice?
    @State private var selectedEdition: (album: Album, accountID: String)?
    @FocusState private var searchField: SearchField?

    private var source: ReleaseCatalog.Source {
        state.catalog.source ?? initialSource
    }

    private var key: ReleaseCatalog.Request {
        ReleaseCatalog.Request(source: source,
                               search: state.catalog.searches[source]?.submitted ?? ReleaseSearch(),
                               accountID: source == .spotify ? state.account?.id : nil,
                               musicBrainzFilter: source == .musicBrainz ? releaseFilter : .all)
    }

    private var canAdd: Bool {
        adding == nil && state.checkedSavedSession && !state.accountBusy && !state.queueBusy &&
            !state.playbackStarting && state.queueStatus?.pending != true
    }

    var body: some View {
        let catalog = state.catalog
        let request = key
        let listing = catalog.listing(for: request)
        let searchForm = Binding(get: { catalog.searches[request.source] ?? ReleaseCatalog.SearchForm() },
                                 set: { catalog.searches[request.source] = $0 })
        let maySearch = source == .musicBrainz || state.account != nil
        let albums = releaseFilter == .albums ? listing.albums.filter { $0.releaseKind == .album } : listing.albums
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Picker("情報源", selection: Binding(get: { source }, set: { catalog.source = $0 })) {
                    ForEach(ReleaseCatalog.Source.allCases) { source in Text(source.rawValue).tag(source) }
                }
                if maySearch {
                    Picker("表示する作品", selection: $releaseFilter) {
                        ForEach(ReleaseFilter.allCases) { Text($0.label).tag($0) }
                    }
                    .accessibilityIdentifier("catalog-release-filter")
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(.bar)

            List {
                if maySearch, searchForm.wrappedValue.isPresented {
                    searchControls(searchForm, source: request.source)
                }

                if source == .spotify, state.account == nil {
                    SpotifySignInRow(state: state)
                } else {
                    Section(request.search.isEmpty ? "直近2週間" : "検索結果") {
                        if source == .spotify {
                            ForEach(albums) { spotifyRow($0) }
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
                        } else if albums.isEmpty && listing.groups.isEmpty {
                            Text("作品が見つかりませんでした。").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("新譜")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if maySearch, !searchForm.wrappedValue.isPresented {
                    Button("作品を検索", systemImage: "magnifyingglass") { searchForm.isPresented.wrappedValue = true }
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
        .onChange(of: source) { searchField = nil }
        .refreshable { await load(request, mode: .refresh, manual: true) }
    }

    private func searchControls(_ form: Binding<ReleaseCatalog.SearchForm>, source: ReleaseCatalog.Source) -> some View {
        Section {
            TextField("作品名・アーティスト名", text: form.draft.query)
                .focused($searchField, equals: .query)
                .submitLabel(.search)
                .onSubmit { submit(form, source: source) }
            TextField("ジャンル（jazz など）", text: form.draft.genre)
                .accessibilityIdentifier("catalog-genre")
                .focused($searchField, equals: .genre)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { submit(form, source: source) }
            HStack {
                Button("検索") { submit(form, source: source) }
                    .disabled(form.wrappedValue.draft.trimmed.isEmpty)
                Spacer()
                Button("新譜に戻る") {
                    searchField = nil
                    form.wrappedValue = ReleaseCatalog.SearchForm()
                }
            }
            .buttonStyle(.borderless)
        } footer: {
            if !form.wrappedValue.draft.trimmed.genre.isEmpty {
                switch source {
                case .spotify: Text("ジャンルに一致する曲から収録作品を表示します。")
                case .musicBrainz: Text("作品に登録されているジャンルタグで検索します。")
                }
            }
        }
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
                        let count = group.trackCount.map { ["\($0)曲"] } ?? []
                        Text(([group.releaseKind?.label ?? "種別不明", date] + count).joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 3)
                .accessibilityElement(children: .combine)
            }
            .accessibilityIdentifier("release-group-\(group.id)")
            addButton(for: .musicBrainz(group.id), title: group.title, identifier: "add-release-\(group.id)") {
                await addRelease(group)
            }
        }
    }

    private func spotifyRow(_ album: Album) -> some View {
        HStack(spacing: 8) {
            NavigationLink {
                SpotifyAlbumDetail(album: album, state: state)
            } label: {
                SpotifyAlbumRow(album: album, showsReleaseKind: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("album-\(album.id)")
            addButton(for: .spotify(album.id), title: album.title, identifier: "add-album-\(album.id)") {
                await state.add(album)
            }
        }
    }

    @ViewBuilder
    private func addButton(for target: AddTarget, title: String, identifier: String,
                           action: @escaping @MainActor () async -> Void) -> some View {
        if adding == target {
            ProgressView().accessibilityLabel("追加中").frame(width: 44, height: 44)
        } else {
            Button {
                Task {
                    guard canAdd else { return }
                    adding = target
                    defer { adding = nil }
                    await action()
                }
            } label: {
                Image(systemName: "plus.circle")
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("「次に聴く」に追加")
            .accessibilityHint(title)
            .accessibilityIdentifier(identifier)
            .disabled(!canAdd)
        }
    }

    private func addRelease(_ group: ReleaseGroup) async {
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

    private func submit(_ form: Binding<ReleaseCatalog.SearchForm>, source: ReleaseCatalog.Source) {
        searchField = nil
        let search = form.wrappedValue.draft.trimmed
        if search == form.wrappedValue.submitted, !search.isEmpty {
            let request = key
            guard request.source == source else { return }
            Task { await load(request, mode: .refresh, manual: true) }
        } else {
            form.submitted.wrappedValue = search
        }
    }

    private func load(_ request: ReleaseCatalog.Request, mode: ReleaseCatalog.Load = .initial, manual: Bool = false) async {
        let filter = releaseFilter
        do {
            try await state.catalog.load(request, mode: mode, manual: manual, spotifyFilter: filter) {
                state.tab == .new && key == request && releaseFilter == filter
            }
        } catch where !Task.isCancelled && key == request {
            state.show(error)
        } catch {}
    }
}
