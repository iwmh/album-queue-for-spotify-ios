import SwiftUI

struct CatalogView: View {
    enum Source: String, CaseIterable, Identifiable {
        case spotify = "Spotify"
        case musicBrainz = "MusicBrainz"
        var id: Self { self }
    }

    struct RequestKey: Equatable {
        let source: Source
        let query: String
        let accountID: String?
    }

    private struct EditionChoice: Identifiable {
        let id: String
        let accountID: String
        let albums: [Album]
    }

    let state: AppState
    @State private var source: Source
    @State private var query = ""
    @State private var submitted = ""
    @State private var spotifyAlbums: [Album] = []
    @State private var groups: [ReleaseGroup] = []
    @State private var activeRequest: RequestKey?
    @State private var next: Int?
    @State private var error: String?
    @State private var loading = false
    @State private var revision = 0
    @State private var matchingReleaseID: String?
    @State private var editionChoice: EditionChoice?
    @State private var selectedEdition: (album: Album, accountID: String)?

    init(state: AppState, initialSource: Source) {
        self.state = state
        _source = State(initialValue: initialSource)
    }

    private var key: RequestKey {
        RequestKey(source: source, query: source == .spotify ? submitted : "",
                   accountID: source == .spotify ? state.account?.id : nil)
    }

    var body: some View {
        List {
            Section {
                Picker("情報源", selection: $source) {
                    ForEach(Source.allCases) { source in Text(source.rawValue).tag(source) }
                }
                .pickerStyle(.segmented)
                if source == .spotify, state.account != nil {
                    TextField("作品名・アーティスト名", text: $query)
                        .submitLabel(.search)
                        .onSubmit { submit() }
                    if !query.isEmpty || !submitted.isEmpty {
                        HStack {
                            Button("検索") { submit() }
                            Spacer()
                            Button("新譜に戻る") { query = ""; submitted = "" }
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if source == .spotify, state.account == nil {
                SpotifySignInRow(state: state)
            } else {
                Section(key.query.isEmpty ? "直近2週間" : "検索結果") {
                    if activeRequest == key {
                        if source == .spotify {
                            ForEach(spotifyAlbums) { album in
                                NavigationLink {
                                    SpotifyAlbumDetail(album: album, state: state)
                                } label: {
                                    SpotifyAlbumRow(album: album)
                                }
                                .accessibilityIdentifier("album-\(album.id)")
                            }
                        } else {
                            ForEach(groups) { group in
                                releaseRow(group)
                            }
                        }
                        if loading {
                            ProgressView("読み込み中")
                        } else if let error {
                            LoadFailure(message: error) { Task { await load(key, append: next != nil, manual: true) } }
                        } else if let next {
                            Button("次の結果を読み込む") { Task { await load(key, append: true, offset: next) } }
                        } else if spotifyAlbums.isEmpty && groups.isEmpty {
                            Text("作品が見つかりませんでした。").foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView("読み込み中")
                    }
                }
            }
        }
        .navigationTitle("新譜")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                RefreshButton { Task { await load(key, manual: true) } }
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
        .task(id: key) { await load(key) }
        .refreshable { await load(key, manual: true) }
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
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == submitted {
            Task { await load(key, manual: true) }
        } else {
            submitted = trimmed
        }
    }

    private func load(_ request: RequestKey, append: Bool = false, offset: Int? = nil, manual: Bool = false) async {
        guard request.source == .musicBrainz || request.accountID != nil else { return }
        if append && loading { return }
        let pageOffset = offset ?? (append ? next : nil) ?? 0
        revision += 1
        let started = revision
        if !append {
            activeRequest = request
            next = nil
            spotifyAlbums = []
            groups = []
        }
        loading = true
        error = nil
        defer { if started == revision { loading = false } }

        do {
            switch request.source {
            case .spotify:
                if manual { await state.spotify.allowManualRetry() }
                let page = try await state.spotify.search(request.query.isEmpty ? "tag:new" : request.query, offset: pageOffset)
                guard !Task.isCancelled, started == revision, key == request else { return }
                var ids = Set(spotifyAlbums.map(\.id))
                spotifyAlbums += page.items.filter { ids.insert($0.id).inserted }
                next = page.nextOffset
            case .musicBrainz:
                if manual { await state.musicBrainz.allowManualRetry() }
                let page = try await state.musicBrainz.newReleases(offset: pageOffset)
                guard !Task.isCancelled, started == revision, key == request else { return }
                var ids = Set(groups.map(\.id))
                groups += page.items.filter { ids.insert($0.id).inserted }
                next = page.nextOffset
            }
        } catch where !Task.isCancelled && started == revision && key == request {
            if case AppError.signInRequired = error { state.show(error) }
            else { self.error = error.localizedDescription }
        } catch {}
    }
}
