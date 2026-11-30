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
                                NavigationLink {
                                    MusicBrainzDetail(group: group, state: state)
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(group.title).font(.headline)
                                        Text(group.artist).font(.subheadline).foregroundStyle(.secondary)
                                        Text("初出 \(group.date ?? "不明") · MusicBrainz")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 5)
                                    .accessibilityElement(children: .combine)
                                }
                                .accessibilityIdentifier("release-group-\(group.id)")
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
        .task(id: key) { await load(key) }
        .refreshable { await load(key, manual: true) }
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

struct LibraryView: View {
    let state: AppState
    @State private var albums: [Album] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        List {
            if state.account == nil {
                SpotifySignInRow(state: state)
            } else {
                Section("保存済みアルバム") {
                    ForEach(albums) { album in
                        NavigationLink {
                            SpotifyAlbumDetail(album: album, state: state)
                        } label: {
                            SpotifyAlbumRow(album: album)
                        }
                        .accessibilityIdentifier("album-\(album.id)")
                    }
                    if loading || (!loaded && error == nil) {
                        ProgressView("読み込み中")
                    } else if let error {
                        LoadFailure(message: error) { Task { await load(manual: true) } }
                    } else if albums.isEmpty {
                        Text("保存済みのアルバムはありません。").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Spotifyライブラリ")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                RefreshButton { Task { await load(manual: true) } }
                AccountButton(state: state)
            }
        }
        .task(id: state.tab == .library) {
            if state.tab == .library { await load() }
        }
        .refreshable { await load(manual: true) }
    }

    private func load(manual: Bool = false) async {
        guard let account = state.account, !loading else { return }
        loading = true
        defer { loading = false }
        if manual { await state.spotify.allowManualRetry() }
        do {
            let fetched = try await state.spotify.savedAlbums()
            if !Task.isCancelled, state.account?.id == account.id {
                var ids: Set<String> = []
                albums = fetched.filter { ids.insert($0.id).inserted }
                error = nil
                loaded = true
            }
        } catch where !Task.isCancelled && state.account?.id == account.id {
            if case AppError.signInRequired = error { state.show(error) }
            else { self.error = error.localizedDescription }
        } catch {}
    }
}
