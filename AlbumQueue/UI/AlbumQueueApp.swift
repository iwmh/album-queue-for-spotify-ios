import SwiftUI

@main
struct AlbumQueueApp: App {
    @State private var state = AppState.live()

    private static let preferences: UserDefaults = {
        #if DEBUG
        let process = ProcessInfo.processInfo
        if process.arguments.contains("-fixture") {
            let session = process.environment["ALBUMQUEUE_FIXTURE_SESSION"]
                ?? (process.arguments.contains("-fixture-signed-out") ? "signed-out" : "signed-in")
            if let defaults = UserDefaults(suiteName: "AlbumQueue.Fixture.\(session)") { return defaults }
        }
        #endif
        return .standard
    }()

    var body: some Scene {
        WindowGroup {
            RootView(state: state)
                .defaultAppStorage(Self.preferences)
                .environment(\.locale, Locale(identifier: "ja_JP"))
        }
    }
}

struct RootView: View {
    private enum SpotifyWelcomeChoice: String { case pending, signedIn, musicBrainz }

    @Bindable var state: AppState
    @AppStorage("spotifyWelcomeChoice") private var welcomeChoice = SpotifyWelcomeChoice.pending
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if welcomeChoice == .pending && state.account == nil {
                SpotifyWelcomeView(state: state) { welcomeChoice = .musicBrainz }
            } else {
                tabs
            }
        }
        .task { await state.restore() }
        .onChange(of: state.account != nil, initial: true) { _, signedIn in
            if signedIn { welcomeChoice = .signedIn }
        }
        .sheet(isPresented: $state.settings) {
            NavigationStack { SettingsView(state: state) }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: Binding(get: { !state.unavailableTracks.isEmpty },
                                    set: { if !$0 { state.unavailableTracks = [] } })) {
            NavigationStack {
                List(Array(state.unavailableTracks.enumerated()), id: \.offset) { _, reason in
                    Text(reason)
                }
                .navigationTitle("全曲を追加できません")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("閉じる") { state.unavailableTracks = [] }
                    }
                }
            }
        }
        .alert("AlbumQueue", isPresented: Binding(get: { state.notice != nil }, set: { if !$0 { state.notice = nil } })) {
            Button("閉じる", role: .cancel) { state.notice = nil }
        } message: {
            Text(state.notice ?? "")
        }
    }

    private var tabs: some View {
        TabView(selection: $state.tab) {
            Tab("新譜", systemImage: "sparkles", value: AppState.Tab.new) {
                NavigationStack {
                    CatalogView(state: state, initialSource: welcomeChoice == .musicBrainz ? .musicBrainz : .spotify)
                }
            }
            Tab("発掘", systemImage: "music.note.list", value: AppState.Tab.discovery) {
                NavigationStack { DiscoveryView(state: state) }
                    .id(state.account?.id)
            }
            Tab("次に聴く", systemImage: "text.line.first.and.arrowtriangle.forward", value: AppState.Tab.queue) {
                NavigationStack { QueueView(state: state) }
                    .task(id: playbackAccountID) {
                        if let accountID = playbackAccountID { await state.watchPlayback(accountID: accountID) }
                    }
            }
        }
    }

    private var playbackAccountID: String? {
        guard scenePhase == .active, state.tab == .queue,
              state.queueStatus?.state?.items.isEmpty == false else { return nil }
        return state.account?.id
    }
}

private struct SpotifyWelcomeView: View {
    let state: AppState
    let browseMusicBrainz: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Label("AlbumQueue", systemImage: "opticaldisc")
                    .font(.headline)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Spotifyで聴く準備")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("spotifyWelcome")
                    Text("Spotifyにログインすると、気になるアルバムを「次に聴く」に追加できます。")
                        .foregroundStyle(.secondary)
                }
                if let error = state.accountError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 14) {
                    SpotifySignInButton(state: state, fullWidth: true)
                    Button("MusicBrainzの新譜を見る", action: browseMusicBrainz)
                        .accessibilityIdentifier("browseWithoutSpotify")
                }
            }
            .frame(maxWidth: 420)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }
}

struct AccountButton: View {
    let state: AppState

    var body: some View {
        Button {
            state.settings = true
        } label: {
            Image(systemName: "person.crop.circle")
        }
        .accessibilityLabel("アカウント設定")
    }
}

struct SpotifySignInRow: View {
    let state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.accountError ?? "Spotifyにログインすると利用できます。")
                .foregroundStyle(.secondary)
            SpotifySignInButton(state: state)
        }
        .padding(.vertical, 8)
    }
}

private struct SpotifySignInButton: View {
    let state: AppState
    var fullWidth = false

    var body: some View {
        if state.accountBusy || !state.checkedSavedSession {
            ProgressView("ログインを確認中")
                .frame(maxWidth: fullWidth ? .infinity : nil)
        } else {
            Button {
                Task { await state.signIn() }
            } label: {
                Text("Spotifyにログイン")
                    .frame(maxWidth: fullWidth ? .infinity : nil)
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.queueBusy)
            .accessibilityIdentifier("spotifySignIn")
        }
    }
}

private struct SettingsView: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section("Spotify") {
                if let account = state.account {
                    Label(account.name, systemImage: "person.crop.circle.fill")
                    Button("ログアウト", role: .destructive) { Task { await state.signOut() } }
                        .disabled(state.accountBusy || state.queueBusy || state.playbackStarting)
                } else {
                    SpotifySignInRow(state: state)
                    if state.accountError != nil {
                        Button("接続を再確認") {
                            Task {
                                await state.spotify.allowManualRetry()
                                await state.restore()
                            }
                        }
                        .disabled(state.accountBusy)
                    }
                }
            }
        }
        .navigationTitle("アカウント")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } } }
    }
}

struct SpotifyAlbumRow: View {
    let album: Album
    var showsCount = false
    var showsAttribution = true
    var showsReleaseKind = false

    var body: some View {
        HStack(spacing: 14) {
            AlbumArtwork(url: album.artwork)
            VStack(alignment: .leading, spacing: 5) {
                Text(album.title).font(.headline)
                Text(album.artist).font(.subheadline).foregroundStyle(.secondary)
                Text(metadata.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if showsAttribution { SpotifyAttribution() }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var metadata: [String] {
        var values = [album.date ?? "発売日不明"]
        if showsReleaseKind {
            let kind = album.releaseKind
            values.insert(kind == .album ? "アルバム" : kind?.label ?? "種別不明", at: 0)
        }
        if showsCount, let trackCount = album.trackCount { values.append("\(trackCount)曲") }
        return values
    }
}

struct SpotifyAttribution: View {
    var body: some View {
        Image(.spotifyLogo)
            .resizable()
            .scaledToFit()
            .frame(width: 72, height: 24, alignment: .leading)
            .accessibilityLabel("Spotify")
    }
}

struct AlbumArtwork: View {
    let url: URL?
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 56

    init(url: URL?, size: CGFloat = 56) {
        self.url = url
        self._size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(0.12))
            if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: min(size, 100), height: min(size, 100))
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        Image(systemName: "opticaldisc")
            .font(.title2)
            .foregroundStyle(Color.accentColor)
    }
}

struct LoadFailure: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            Button("再試行", action: retry)
        }
        .padding(.vertical, 5)
    }
}

struct RefreshButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "arrow.clockwise") }
            .accessibilityLabel("更新")
    }
}
