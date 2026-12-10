import SwiftUI
import UIKit

/// 遊戲庫的狀態：從 daemon 讀清單 / 目前連線，啟動遊戲，載入圖示。
@MainActor
final class LibraryModel: ObservableObject {
    let api: DaemonAPI
    let optionsStore: GameOptionsStore
    @Published var games: [GameInfo] = []
    @Published var session = GameSession.none
    @Published var message: String?
    @Published var loading = false
    @Published var loaded = false
    @Published var starting: GameInfo?
    @Published var icons: [String: UIImage] = [:]
    @Published var selected: GameInfo?
    private var startTask: Task<Void, Never>?
    private var iconLoading = Set<String>()

    /// 拿到可以連線的 Link 時呼叫（UI 層接手，換成遊玩畫面）
    var onPlay: (Link) -> Void = { _ in }
    var onManual: () -> Void = {}
    var onForget: () -> Void = {}

    init(api: DaemonAPI, optionsStore: GameOptionsStore = GameOptionsStore()) {
        self.api = api
        self.optionsStore = optionsStore
    }

    var host: String { api.pair.host }

    func isRunning(_ game: GameInfo) -> Bool { session.running && session.bundleId == game.bundleId }

    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            async let list = api.games()
            async let current = api.currentSession()
            let (g, s) = try await (list, current)
            games = g
            session = s
            loaded = true
            message = nil
        } catch is CancellationError {
        } catch {
            message = describe(error)
        }
    }

    func loadIcon(_ game: GameInfo) async {
        guard icons[game.id] == nil, !iconLoading.contains(game.id) else { return }
        iconLoading.insert(game.id)
        defer { iconLoading.remove(game.id) }
        if let data = try? await api.icon(game), let image = UIImage(data: data) { icons[game.id] = image }
    }

    func start(_ game: GameInfo, options: StartOptions, restart: Bool) {
        guard starting == nil else { return }
        optionsStore.save(options, for: game.bundleId)
        selected = nil
        starting = game
        message = nil
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                let s = try await api.start(game, options: options, restart: restart)
                starting = nil
                session = s
                guard let link = s.link else { throw APIError.badResponse }
                onPlay(link)
            } catch {
                starting = nil
                if !Task.isCancelled && (error as? URLError)?.code != .cancelled { message = describe(error) }
            }
        }
    }

    /// 啟動等太久：放棄這次等待，也請 daemon 停掉還在啟動的 host.py。
    func cancelStart() {
        startTask?.cancel()
        starting = nil
        Task { try? await api.stop() }
    }

    private func describe(_ error: Error) -> String {
        if let e = error as? URLError, [.cannotConnectToHost, .timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotFindHost].contains(e.code) {
            return NSLocalizedString("Cannot reach the PlayTouch daemon on the Mac. Is it running, and are you on the same Wi-Fi?", comment: "")
        }
        return error.localizedDescription
    }
}

struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @State private var confirmForget = false

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 140), spacing: 18, alignment: .top)]

    var body: some View {
        ZStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if let m = model.message {
                        Text(m).font(.footnote).foregroundStyle(.orange)
                    }
                    if model.games.isEmpty && model.loaded {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No games found").font(.headline)
                            Text("Install a game in PlayCover on the Mac, then pull down to refresh.").font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(.top, 24)
                    }
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                        ForEach(model.games) { game in
                            Button { model.selected = game } label: { GameTile(model: model, game: game) }
                                .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 28).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .refreshable { await model.refresh() }
            .disabled(model.starting != nil)

            if let game = model.starting {
                Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Starting \(game.name)…").font(.headline).foregroundStyle(.white)
                    Text("The first start can take up to a minute.").font(.footnote).foregroundStyle(.white.opacity(0.75))
                    Button("Cancel", role: .cancel) { model.cancelStart() }.buttonStyle(.bordered).tint(.white)
                }
            }
        }
        .background(Color(.systemBackground))
        .task { if !model.loaded { await model.refresh() } }
        .sheet(item: $model.selected) { game in
            OptionsSheet(model: model, game: game)
        }
        .confirmationDialog("Forget this Mac? You will need to scan the pairing QR code again.", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { model.onForget() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Game library").font(.largeTitle.bold())
                Text(model.host).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if model.loading { ProgressView() }
            Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel(Text("Refresh"))
                .buttonStyle(.bordered).disabled(model.loading)
            Menu {
                Button { model.onManual() } label: { Label("Connect with a link or QR code", systemImage: "qrcode.viewfinder") }
                Button(role: .destructive) { confirmForget = true } label: { Label("Forget this Mac", systemImage: "trash") }
            } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel(Text("More"))
                .buttonStyle(.bordered)
        }
    }
}

private struct GameTile: View {
    @ObservedObject var model: LibraryModel
    let game: GameInfo

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .bottom) {
                Group {
                    if let image = model.icons[game.id] {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        ZStack { Color(.secondarySystemFill); Image(systemName: "gamecontroller.fill").font(.title).foregroundStyle(.secondary) }
                    }
                }
                .frame(width: 76, height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                if model.isRunning(game) {
                    Text("Running").font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Color.green))
                        .offset(y: 8)
                }
            }
            Text(game.name).font(.footnote).multilineTextAlignment(.center).lineLimit(2).frame(maxWidth: 110)
                .padding(.top, model.isRunning(game) ? 6 : 0)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .task { await model.loadIcon(game) }
    }
}

private struct OptionsSheet: View {
    @ObservedObject var model: LibraryModel
    let game: GameInfo
    @State private var options: StartOptions
    @Environment(\.dismiss) private var dismiss

    init(model: LibraryModel, game: GameInfo) {
        self.model = model
        self.game = game
        _options = State(initialValue: model.optionsStore.options(for: game.bundleId))
    }

    private var running: Bool { model.isRunning(game) }
    private var full: Bool { options.inject == "full" }
    private var otherRunning: GameInfo? {
        guard model.session.running, !running else { return nil }
        return model.games.first { $0.bundleId == model.session.bundleId }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Video", selection: $options.inject) {
                        Text("Simple (screen capture)").tag("minimal")
                        Text("Full (native video)").tag("full")
                    }
                    Toggle("Hide the game window on the Mac", isOn: $options.headless).disabled(!full)
                    Picker("Video codec", selection: $options.codec) {
                        Text("H.264").tag("h264")
                        Text("HEVC").tag("hevc")
                    }
                    .pickerStyle(.segmented).disabled(!full)
                    Picker("Frame rate", selection: $options.fps) {
                        Text("Saved").tag(0)
                        Text("60 fps").tag(60)
                        Text("120 fps").tag(120)
                    }
                    .pickerStyle(.segmented).disabled(!full)
                } footer: {
                    Text(LocalizedStringKey(full ? "Full mode needs no Screen Recording permission. Your choices are remembered for this game."
                                                 : "Simple mode needs the Screen Recording permission on the Mac. Your choices are remembered for this game."))
                }
                if let other = otherRunning {
                    Section { Text("Starting this will close \(other.name) first.").font(.footnote).foregroundStyle(.orange) }
                }
                Section {
                    Button { model.start(game, options: options, restart: false) } label: {
                        Text(running ? "Continue" : "Start").frame(maxWidth: .infinity).bold()
                    }
                    if running {
                        Button(role: .destructive) { model.start(game, options: options, restart: true) } label: {
                            Text("Restart game").frame(maxWidth: .infinity)
                        }
                    }
                } footer: {
                    if running { Text("Changing the video mode or window setting restarts the game. To play at 120 fps, choose 120 fps and tap Restart game: the game reads the screen rate only when it launches.") }
                    else if full { Text("120 fps on a 60 Hz Mac is set up before the game launches. Choosing 120 fps later, while the game runs, needs a restart from here.") }
                }
            }
            .navigationTitle(game.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.large])
    }
}
