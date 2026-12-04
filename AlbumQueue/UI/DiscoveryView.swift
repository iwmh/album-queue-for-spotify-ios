import SwiftUI

struct DiscoveryView: View {
    let state: AppState
    @State private var picker = false
    @State private var discard = false
    @State private var removal: Removal?
    @State private var addMessage: String?
    @State private var operation: Operation?
    @AppStorage("discoveryReleaseFilter") private var releaseFilter = ReleaseFilter.all

    private enum ReleaseFilter: String {
        case all, albums
    }

    private enum Operation {
        case adding, refreshing, confirming

        var label: LocalizedStringKey {
            switch self {
            case .adding: "「次に聴く」に追加中"
            case .refreshing: "発掘用プレイリストを読み込み中"
            case .confirming: "Spotifyの反映状況を確認中"
            }
        }
    }

    private struct Removal {
        let range: QueueRemoval
        let boundary: String
        let outsideQueueCount: Int
    }

    private var playlist: PlaylistState? { state.discoveryStatus?.state }

    private var queuedIDs: Set<String> {
        Set(state.queueStatus?.state?.items.compactMap { $0.album?.id } ?? [])
    }

    private var canEdit: Bool {
        !state.accountBusy && !state.queueBusy && !state.playbackStarting && operation == nil
    }

    private var progressLabel: LocalizedStringKey? {
        if let operation { return operation.label }
        if state.discoveryStatus == nil && (state.queueBusy || state.accountBusy) {
            return Operation.refreshing.label
        }
        return nil
    }

    var body: some View {
        List {
            if state.account == nil {
                SpotifySignInRow(state: state)
            } else {
                if let addMessage {
                    Section { Text(addMessage).accessibilityIdentifier("discovery-result") }
                }
                if let status = state.discoveryStatus {
                    if let message = status.recoveryMessage {
                        Section {
                            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            if status.pending {
                                Button("保留中の削除を解除", role: .destructive) { discard = true }
                                    .disabled(!canEdit)
                            }
                        }
                    }
                    if let playlist {
                        Picker("表示する作品", selection: $releaseFilter) {
                            Text("シングル・EPを含む").tag(ReleaseFilter.all)
                            Text("アルバムのみ").tag(ReleaseFilter.albums)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("discovery-release-filter")
                        sourceSection(playlist, pending: status.pending)
                    } else if !status.pending {
                        Section {
                            Button("発掘用プレイリストを選ぶ") { picker = true }.disabled(!canEdit)
                        } footer: {
                            Text("公開プレイリストの曲は、Spotifyの「…」→「他のプレイリストに追加」で自分のプレイリストへコピーすると、ここから取り込めます。")
                        }
                    }
                } else if progressLabel == nil {
                    LoadFailure(message: "発掘用プレイリストを確認できませんでした。") { Task { await refresh(manual: true) } }
                }
            }
        }
        .navigationTitle("発掘")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                RefreshButton { Task { await refresh(manual: true) } }.disabled(!canEdit)
                AccountButton(state: state)
                if playlist != nil {
                    Menu {
                        Button("発掘用プレイリストを変更", systemImage: "link") { picker = true }
                            .disabled(!canEdit || state.discoveryStatus?.pending == true)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("発掘用プレイリストの操作")
                    .accessibilityIdentifier("discovery-menu")
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if state.account != nil { progressBanner }
        }
        .sheet(isPresented: $picker) {
            NavigationStack { DiscoverySourcePicker(state: state) }
        }
        .confirmationDialog("「発掘」から外しますか？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { item in
            Button("\(item.range.positions.count)曲を外す", role: .destructive) {
                removal = nil
                Task { await state.remove(item.range, slot: .discovery) }
            }
        } message: { item in
            Text(removalMessage(item))
        }
        .confirmationDialog("保留中の削除を解除しますか？", isPresented: $discard, titleVisibility: .visible) {
            Button("保留を解除", role: .destructive) { Task { await state.discardPending(slot: .discovery) } }
        } message: {
            Text("Spotifyに反映済みの変更は取り消されません。")
        }
        .task(id: state.tab == .discovery) {
            if state.tab == .discovery && !state.accountBusy { await refresh() }
        }
        .refreshable { await refresh(manual: true) }
        .onChange(of: playlist?.playlist.id) { oldID, id in
            if let id, id != oldID { addMessage = nil }
        }
    }

    @ViewBuilder
    private var progressBanner: some View {
        let queuePending = state.queueStatus?.pending == true
        let waiting = queuePending || state.discoveryStatus?.pending == true
        let waitingStatus = queuePending ? state.queueStatus : state.discoveryStatus
        if progressLabel != nil || waiting {
            VStack(alignment: .leading, spacing: 8) {
                if let progressLabel {
                    ProgressView(progressLabel)
                        .accessibilityIdentifier("discovery-progress")
                } else {
                    if waitingStatus?.operation != .synchronizing {
                        Label("Spotifyの反映確認待ち", systemImage: "clock")
                            .accessibilityIdentifier("discovery-pending")
                    }
                    Button("反映を確認") {
                        Task { await refresh(manual: true, confirmQueue: queuePending) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canEdit)
                    .accessibilityIdentifier("discovery-confirm")
                }
            }
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.regularMaterial)
        }
    }

    private func sourceSection(_ playlist: PlaylistState, pending: Bool) -> some View {
        let candidates = visibleAlbums(in: playlist)
        let queued = queuedIDs
        return Section {
            if candidates.isEmpty {
                Text(releaseFilter == .albums ? "表示できるアルバムがありません。" : "収録アルバムを取得できる曲がありません。")
                    .foregroundStyle(.secondary)
            }
            ForEach(candidates) { item in
                albumRow(item, playlist: playlist, queued: queued.contains(item.id), pending: pending)
            }
        } header: {
            Text(playlist.playlist.name)
        } footer: {
            Link(destination: playlist.playlist.spotifyURL) { SpotifyAttribution() }
                .accessibilityLabel("Spotifyで発掘用プレイリストを開く")
        }
    }

    private func visibleAlbums(in playlist: PlaylistState) -> [QueuedAlbum] {
        playlist.groups.filter { releaseFilter == .all || $0.album.releaseKind == .album }
    }

    private func albumRow(_ item: QueuedAlbum, playlist: PlaylistState, queued: Bool, pending: Bool) -> some View {
        let canRemove = canEdit && !pending
        let sourceDetails = AlbumTrackDetails.fromPlaylistTracks(
            item.positions.compactMap { playlist.items[$0].track }, expectedCount: item.album.trackCount
        )
        return HStack(spacing: 9) {
            AlbumArtwork(url: item.album.artwork, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.album.title).font(.headline)
                Text(item.album.artist).font(.subheadline).foregroundStyle(.secondary)
                DiscoveryTrackDetailsView(state: state, album: item.album, sourceDetails: sourceDetails)
                if queued {
                    Text("次に聴くに追加済み").font(.caption).foregroundStyle(.secondary)
                } else if let kind = item.album.releaseKind?.label {
                    Text(kind).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !queued {
                Button {
                    Task { await add(item.album, from: playlist.playlist.id) }
                } label: {
                    Label("「次に聴く」に追加", systemImage: "plus.circle")
                        .labelStyle(.iconOnly)
                        .font(.title2)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("「\(item.album.title)」を「次に聴く」に追加")
                .accessibilityIdentifier("discovery-add-\(item.id)")
                .disabled(!canEdit || pending || state.queueStatus?.pending == true)
            }

            Menu {
                Button("このアルバムまで発掘から外す", systemImage: "minus.circle", role: .destructive) {
                    selectRemoval(.throughAlbum(item.id), boundary: "「\(item.album.title)」の最後の曲", from: playlist)
                }
                .disabled(!canRemove)
                if item.positions.count > 1 {
                    Menu("曲を指定してここまで外す") {
                        ForEach(item.positions, id: \.self) { position in
                            let track = playlist.items[position].track
                            let name = track?.name ?? "曲名不明"
                            Button(trackTitle(track), role: .destructive) {
                                selectRemoval(.throughTrack(position), boundary: "「\(item.album.title)」の「\(name)」", from: playlist)
                            }
                        }
                    }
                    .disabled(!canRemove)
                }
                Link("Spotifyでアルバムを開く", destination: item.album.spotifyURL)
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 36, minHeight: 36)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(item.album.title)の操作")
            .accessibilityIdentifier("discovery-album-actions-\(item.id)")
        }
    }

    private func trackTitle(_ track: Track?) -> String {
        guard let track else { return "曲名不明" }
        guard track.number > 0 else { return track.name }
        let number = track.disc > 1 ? "\(track.disc)–\(track.number)" : String(track.number)
        return "\(number)  \(track.name)"
    }

    private func selectRemoval(_ target: QueueRemoval.Target, boundary: String, from playlist: PlaylistState) {
        let visibleIDs = releaseFilter == .albums ? Set(visibleAlbums(in: playlist).map(\.id)) : nil
        guard let range = playlist.removal(target, albumIDs: visibleIDs) else { return }
        let albumIDs = Set(range.positions.compactMap { playlist.items[$0].album?.id })
        removal = Removal(range: range, boundary: boundary, outsideQueueCount: albumIDs.subtracting(queuedIDs).count)
    }

    private func removalMessage(_ item: Removal) -> String {
        let range = "一覧の先頭から\(item.boundary)までを発掘用プレイリストから外します。"
        guard item.outsideQueueCount > 0 else { return range }
        return range + "\n現在「次に聴く」にない作品が\(item.outsideQueueCount)件含まれます。"
    }

    private func refresh(manual: Bool = false, confirmQueue: Bool = false) async {
        guard canEdit, state.account != nil else { return }
        operation = confirmQueue || state.discoveryStatus?.pending == true ? .confirming : .refreshing
        defer { operation = nil }
        if confirmQueue {
            await state.refreshQueue(manual: manual)
            guard state.queueStatus?.pending == false else { return }
            addMessage = nil
        }
        await state.refreshQueue(manual: manual && !confirmQueue, slot: .discovery)
    }

    private func add(_ album: Album, from sourceID: String) async {
        guard canEdit else { return }
        operation = .adding
        addMessage = nil
        defer { operation = nil }
        guard let outcome = await state.addDiscoveredAlbum(album, from: sourceID), !Task.isCancelled else { return }
        switch outcome {
        case .success(.added): addMessage = "「\(album.title)」を追加しました。"
        case .success(.alreadyQueued): addMessage = "「\(album.title)」はすでに「次に聴く」に含まれています。"
        case .failure(AppError.playlistSyncPending): break
        case .failure(let error): addMessage = "「\(album.title)」\n\(error.localizedDescription)"
        }
    }
}

private struct DiscoveryTrackDetailsView: View {
    let state: AppState
    let album: Album
    let sourceDetails: AlbumTrackDetails?
    @Environment(\.scenePhase) private var scenePhase
    @State private var catalogDetails: AlbumTrackDetails?
    @State private var loaded = false

    private var loadingAccountID: String? {
        guard sourceDetails == nil, !loaded, state.tab == .discovery, scenePhase == .active,
              !state.accountBusy, !state.queueBusy, state.queueStatus?.pending != true,
              state.discoveryStatus?.pending != true else { return nil }
        return state.account?.id
    }

    var body: some View {
        let details = sourceDetails ?? catalogDetails
        let count = (details?.count ?? album.trackCount).map { "\($0)曲" } ?? "曲数不明"
        let duration = details?.durationMilliseconds.map(durationLabel)
            ?? (loaded ? "再生時間不明" : "再生時間を取得中")
        Text("\(count) · \(duration)")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("discovery-metadata-\(album.id)")
            .task(id: loadingAccountID) {
                guard let accountID = loadingAccountID else { return }
                let details = try? await state.queue.discoveryTrackDetails(for: album, accountID: accountID)
                guard !Task.isCancelled, accountID == state.account?.id else { return }
                catalogDetails = details
                loaded = true
            }
    }

    private func durationLabel(_ milliseconds: Int) -> String {
        let seconds = milliseconds / 1_000
        if seconds >= 3_600 {
            return String(format: "%d:%02d:%02d", seconds / 3_600, (seconds / 60) % 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct DiscoverySourcePicker: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [Playlist]?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        List {
            if let error {
                LoadFailure(message: error) { Task { await load(manual: true) } }
            } else if let playlists {
                if playlists.isEmpty {
                    Text("発掘用に選べる本人所有のプレイリストがありません。").foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    Button(playlist.name) {
                        Task {
                            if await state.reconnect(playlist.id, slot: .discovery) {
                                dismiss()
                            } else if let notice = state.notice {
                                error = notice
                                state.notice = nil
                            }
                        }
                    }
                    .disabled(state.queueBusy || state.accountBusy || state.playbackStarting)
                    .accessibilityIdentifier("discovery-source-\(playlist.id)")
                }
            } else {
                ProgressView("プレイリストを読み込み中")
            }
        }
        .navigationTitle("発掘用プレイリスト")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
        .task { await load() }
        .refreshable { await load(manual: true) }
    }

    private func load(manual: Bool = false) async {
        guard let account = state.account, !loading else { return }
        loading = true
        defer { loading = false }
        if manual { await state.spotify.allowManualRetry() }
        do {
            let fetched = try await state.queue.ownedPlaylists(account: account, slot: .discovery)
            guard !Task.isCancelled, state.account?.id == account.id else { return }
            playlists = fetched
            error = nil
        } catch where !Task.isCancelled && state.account?.id == account.id {
            if case AppError.signInRequired = error {
                dismiss()
                state.show(error)
            } else {
                self.error = error.localizedDescription
            }
        } catch {}
    }
}
