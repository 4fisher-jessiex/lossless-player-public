import SwiftUI
import UIKit

/// Qobuz 标签页:token 登录 + 搜索(全部/歌曲/歌手/专辑/歌单)+ 下载。
/// 状态全在 QobuzDownloader 里,切到其他标签页回来搜索结果和下载进度都还在。
/// 下载的歌直接落到音乐库 Documents/Music,下完自动刷新歌曲列表。
struct QobuzView: View {
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var player: PlayerEngine
    @State private var searchText = ""
    @State private var searchCategory = 0 // 0 全部 1 歌曲 2 歌手 3 专辑 4 歌单
    @State private var userIdInput = ""
    @State private var tokenInput = ""
    @FocusState private var focusedField: Field?

    enum Field: Hashable {
        case search, userId, token
    }

    var body: some View {
        List {
            loginSection
            if let message = qobuz.errorMessage {
                errorSection(message)
            }
            searchSection
            if qobuz.isDownloading {
                progressSection
            }
            if !qobuz.queue.isEmpty {
                queueSection
            }
            resultsSections
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle("Qobuz")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
            }
        }
        .onAppear {
            // token 过期被踢回登录页时,USER_ID 预填好,只重填 token
            if userIdInput.isEmpty { userIdInput = qobuz.userId }
        }
    }

    // MARK: 登录(和 Qobuz 下载器一致:只填 USER_ID + token,存钥匙串自动恢复)

    @ViewBuilder
    private var loginSection: some View {
        Section {
            if qobuz.isLoggedIn {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已登录")
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                        Text("USER_ID \(qobuz.userId) · 可以搜索下载了,下完直接进音乐库")
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("退出 / 更换账号") {
                        qobuz.logout()
                        tokenInput = ""
                    }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Image(systemName: "person.circle")
                            .font(.title2)
                            .foregroundStyle(Color(.secondaryLabel))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("未登录")
                                .font(.headline)
                                .foregroundStyle(Color(.label))
                            Text("先登录,再搜索下载")
                                .font(.footnote)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                        Spacer()
                        if qobuz.isLoggingIn {
                            ProgressView()
                        }
                        Button(qobuz.isLoggingIn ? "登录中..." : "登录") {
                            startLogin()
                        }
                        .disabled(qobuz.isLoggingIn
                            || userIdInput.trimmingCharacters(in: .whitespaces).isEmpty
                            || tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                    }
                    TextField("USER_ID", text: $userIdInput)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.numberPad)
                        .focused($focusedField, equals: .userId)
                    SecureField("USER_AUTH_TOKEN", text: $tokenInput)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .focused($focusedField, equals: .token)
                        .submitLabel(.go)
                        .onSubmit { startLogin() }
                    Text("用 Qobuz 下载器里同一个 token 就行。邮箱密码登录已被 Qobuz 停用,只能用 token:在浏览器里登录 play.qobuz.com,开发者工具 -> Application -> Local Storage -> localuser 里找 USER_ID 和 token。填一次就存钥匙串,下次自动登录,只存在你自己手机上。")
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .padding(.vertical, 2)
            }
        }
        .listRowBackground(Theme.card)
        .listRowSeparatorTint(Theme.separator)
    }

    private func startLogin() {
        focusedField = nil
        Task { await qobuz.login(userId: userIdInput, token: tokenInput) }
    }

    @ViewBuilder
    private func errorSection(_ message: String) -> some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(Color.red)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color(.label))
                Spacer()
                Button {
                    qobuz.errorMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .buttonStyle(.plain)
            }
        }
        .listRowBackground(Color.red.opacity(0.1))
        .listRowSeparatorTint(Theme.separator)
    }

    // MARK: 搜索

    @ViewBuilder
    private var searchSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    TextField("输歌名、歌手、专辑或歌单名,比如 黑色毛衣", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .focused($focusedField, equals: .search)
                        .submitLabel(.search)
                        .onSubmit { startSearch() }
                    Button(qobuz.isSearching ? "搜..." : "搜索") {
                        startSearch()
                    }
                    .disabled(qobuz.isSearching || !qobuz.isLoggedIn
                        || searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                }
                Picker("分类", selection: $searchCategory) {
                    Text("全部").tag(0)
                    Text("歌曲").tag(1)
                    Text("歌手").tag(2)
                    Text("专辑").tag(3)
                    Text("歌单").tag(4)
                }
                .pickerStyle(.segmented)
                if !qobuz.isLoggedIn {
                    Text("先点上面的登录,再搜索。")
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                } else if qobuz.isSearching {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在搜索…")
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .listRowBackground(Theme.card)
        .listRowSeparatorTint(Theme.separator)
    }

    private func startSearch() {
        focusedField = nil
        Task { await qobuz.search(query: searchText) }
    }

    // MARK: 下载进度 + 队列

    @ViewBuilder
    private var progressSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(qobuz.currentName.isEmpty ? "准备中..." : qobuz.currentName)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                        .lineLimit(1)
                    Spacer()
                    let remaining = qobuz.queue.filter {
                        $0.state == .pending || $0.state == .downloading
                    }.count
                    if remaining > 1 {
                        Text("队列还剩 \(remaining) 首")
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                }
                ProgressView(value: min(max(qobuz.progressFraction, 0), 1))
                    .tint(Theme.accent)
                Text(qobuz.progressDetail.isEmpty ? "准备中..." : qobuz.progressDetail)
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                Text("下歌时别切后台,切了会断。")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(.vertical, 2)
        }
        .listRowBackground(Theme.card)
        .listRowSeparatorTint(Theme.separator)
    }

    @ViewBuilder
    private var queueSection: some View {
        Section {
            ForEach(qobuz.queue) { item in
                HStack(spacing: 8) {
                    QStateIcon(state: item.state)
                    Text(item.name)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                        .lineLimit(1)
                    Spacer()
                    Text(item.isPrecache ? "预缓存"
                         : (item.isCacheOnly ? "边听缓存" : "下载"))
                        .font(.caption2)
                        .foregroundStyle(Theme.accent)
                    Text(qStateLabel(item.state))
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                }
            }
        } header: {
            HStack {
                Text("下载 / 缓存队列")
                Spacer()
                if !qobuz.isDownloading {
                    Button("清空") { qobuz.clearFinishedQueue() }
                        .font(.footnote)
                }
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(Theme.separator)
    }

    // MARK: 搜索结果(全部=四类分区,顺序和下载器一致:歌曲/专辑/歌手/歌单)

    @ViewBuilder
    private var resultsSections: some View {
        if qobuz.searchHasRun && !qobuz.isSearching {
            if searchResultsEmpty {
                Section {
                    Text(searchCategory == 0
                        ? "没有找到相关结果,换个词试试。"
                        : "这个分类下没有结果,点其它分类看看。")
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                if searchCategory == 0 || searchCategory == 1 {
                    trackSection
                }
                if searchCategory == 0 || searchCategory == 3 {
                    albumSection
                }
                if searchCategory == 0 || searchCategory == 2 {
                    artistSection
                }
                if searchCategory == 0 || searchCategory == 4 {
                    playlistSection
                }
            }
        }
    }

    private var searchResultsEmpty: Bool {
        switch searchCategory {
        case 1: return qobuz.searchTrackResults.isEmpty
        case 2: return qobuz.searchArtistResults.isEmpty
        case 3: return qobuz.searchAlbumResults.isEmpty
        case 4: return qobuz.searchPlaylistResults.isEmpty
        default:
            return qobuz.searchTrackResults.isEmpty
                && qobuz.searchArtistResults.isEmpty
                && qobuz.searchAlbumResults.isEmpty
                && qobuz.searchPlaylistResults.isEmpty
        }
    }

    @ViewBuilder
    private var trackSection: some View {
        if !qobuz.searchTrackResults.isEmpty {
            Section("歌曲") {
                ForEach(qobuz.searchTrackResults) { t in
                    QSearchTrackRow(item: t) {
                        // 点歌直接播:整列搜索结果成队列,边下边播并缓存
                        focusedField = nil
                        let queue = qobuz.searchTrackResults.map { qPlayerTrack(from: $0) }
                        player.play(track: qPlayerTrack(from: t), in: queue)
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Theme.separator)
        }
    }

    @ViewBuilder
    private var albumSection: some View {
        if !qobuz.searchAlbumResults.isEmpty {
            Section("专辑") {
                ForEach(qobuz.searchAlbumResults) { a in
                    NavigationLink {
                        QAlbumDetailView(albumId: a.id,
                                         title: a.title ?? a.id,
                                         artistName: a.artist?.name ?? "")
                    } label: {
                        HStack(spacing: 12) {
                            RemoteCoverView(url: a.image?.bestURL, size: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(qHans(a.title ?? a.id))
                                    .font(.subheadline)
                                    .foregroundStyle(Color(.label))
                                    .lineLimit(1)
                                Text(qHans(a.artist?.name ?? ""))
                                    .font(.footnote)
                                    .foregroundStyle(Color(.secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Theme.separator)
        }
    }

    @ViewBuilder
    private var artistSection: some View {
        if !qobuz.searchArtistResults.isEmpty {
            Section("歌手") {
                ForEach(qobuz.searchArtistResults) { a in
                    NavigationLink {
                        ArtistPageView(name: a.name ?? a.id, qobuzArtistId: a.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(qHans(a.name ?? a.id))
                                .font(.subheadline)
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                            Text(a.albumsCount.map { "\($0) 张专辑" } ?? "歌手")
                                .font(.footnote)
                                .foregroundStyle(Color(.secondaryLabel))
                                .lineLimit(1)
                        }
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Theme.separator)
        }
    }

    @ViewBuilder
    private var playlistSection: some View {
        if !qobuz.searchPlaylistResults.isEmpty {
            Section("歌单") {
                ForEach(qobuz.searchPlaylistResults) { p in
                    NavigationLink {
                        QPlaylistDetailView(playlistId: p.id, name: p.name ?? p.id)
                    } label: {
                        HStack(spacing: 12) {
                            RemoteCoverView(url: p.coverURL, size: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(qHans(p.name ?? p.id))
                                    .font(.subheadline)
                                    .foregroundStyle(Color(.label))
                                    .lineLimit(1)
                                Text(playlistSubtitle(p))
                                    .font(.footnote)
                                    .foregroundStyle(Color(.secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Theme.separator)
        }
    }

    private func playlistSubtitle(_ p: QSearchPlaylistItem) -> String {
        var parts: [String] = []
        if let o = p.owner?.name, !o.isEmpty { parts.append(qHans(o)) }
        if let n = p.tracksCount { parts.append("\(n) 首") }
        return parts.isEmpty ? "歌单" : parts.joined(separator: " · ")
    }
}

/// Qobuz 搜索歌曲副标题:歌手 — 专辑 · 时长(首页搜索和 Qobuz 页共用)
func qSearchTrackSubtitle(_ t: QSearchTrackItem) -> String {
    var parts: [String] = []
    if let p = t.performer?.name, !p.isEmpty { parts.append(qHans(p)) }
    if let a = t.album?.title, !a.isEmpty { parts.append(qHans(a)) }
    var s = parts.joined(separator: " — ")
    if let d = t.duration {
        let dur = formatTime(TimeInterval(d))
        s = s.isEmpty ? dur : s + " · " + dur
    }
    return s.isEmpty ? "单曲" : s
}

/// Qobuz 搜索结果歌曲行(首页搜索和 Qobuz 页共用):
/// 点行边下边播,右侧按钮单独下载,正在播的橙字+均衡器动画
struct QSearchTrackRow: View {
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var player: PlayerEngine
    let item: QSearchTrackItem
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            RemoteCoverView(url: item.album?.image?.bestURL, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(qHans(item.title ?? item.id))
                    .font(.subheadline)
                    .foregroundStyle(player.currentTrack?.qobuzId == item.id
                        ? Theme.accent : Color(.label))
                    .lineLimit(1)
                Text(qSearchTrackSubtitle(item))
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                    .lineLimit(1)
            }
            Spacer()
            if player.currentTrack?.qobuzId == item.id {
                EqualizerBars(isPlaying: player.isPlaying)
            }
            TrackActionsView(track: qPlayerTrack(from: item))
            Text("FLAC")
                .font(.caption2.bold())
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(.tertiarySystemFill))
                .clipShape(Capsule())
            Button {
                Task { await qobuz.downloadSingle(item) }
            } label: {
                QTrackDownloadBadge(trackId: item.id)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }
}

// MARK: - 行状态小部件

func qStateLabel(_ state: QDownloadState) -> String {
    switch state {
    case .pending: return "等待"
    case .downloading: return "下载中"
    case .done: return "完成"
    case .failed: return "失败"
    }
}

struct QStateIcon: View {
    let state: QDownloadState

    var body: some View {
        switch state {
        case .pending:
            Image(systemName: "circle")
                .foregroundStyle(Color(.secondaryLabel))
        case .downloading:
            ProgressView()
                .frame(width: 20, height: 20)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(Color.red)
        }
    }
}

/// 歌曲行右侧:已下载显示勾+「已下载」,下载中/等待显示进度圈,失败红圈可重试,其余下载箭头
struct QTrackDownloadBadge: View {
    @EnvironmentObject var qobuz: QobuzDownloader
    let trackId: String

    var body: some View {
        if qobuz.isDownloaded(trackId: trackId) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.green)
                Text("已下载")
                    .font(.footnote)
                    .foregroundStyle(Color.green)
            }
        } else {
            switch qobuz.queueState(trackId: trackId) {
            case .downloading, .pending:
                ProgressView()
                    .frame(width: 24, height: 24)
            case .failed:
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(Color.red)
            case .done, .none:
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
            }
        }
    }
}

// MARK: - 专辑曲目页

struct QAlbumDetailView: View {
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var player: PlayerEngine
    let albumId: String
    let title: String
    let artistName: String
    @State private var album: QAlbum?
    @State private var isLoading = false
    @State private var loadFailed = false

    private var tracks: [QTrack] { album?.tracks?.items ?? [] }
    private var allDownloaded: Bool {
        !tracks.isEmpty && tracks.allSatisfy { qobuz.isDownloaded(trackId: $0.id) }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(qHans(album?.title ?? title))
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text(qHans(album?.artist?.name ?? artistName))
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                    if isLoading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载曲目…")
                                .font(.footnote)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                    } else if loadFailed {
                        Button("加载失败,点这里重试") {
                            Task { await load(force: true) }
                        }
                        .font(.footnote)
                    } else if !tracks.isEmpty {
                        Button {
                            playAlbum(from: 0)
                        } label: {
                            Label("播放整张", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        Button {
                            if let album { qobuz.downloadAlbum(album) }
                        } label: {
                            Label(allDownloaded ? "已全部下载" : "下载整张(\(tracks.count) 首)",
                                  systemImage: allDownloaded
                                    ? "checkmark.circle.fill" : "arrow.down.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .disabled(allDownloaded)
                        Text("点曲目直接播,边下边缓存进音乐库;下载整张则全部下到「\(qHans(album?.artist?.name ?? artistName)) - \(qHans(album?.title ?? title))」文件夹。FLAC 最高音质,拿不到自动降档。下歌时别切后台。")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                    } else if album != nil {
                        Text("这张专辑没有曲目列表。")
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowBackground(Theme.card)
            .listRowSeparatorTint(Theme.separator)

            if !tracks.isEmpty {
                Section("曲目") {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, t in
                        HStack(spacing: 10) {
                            Text(String(format: "%02d", t.track_number ?? 0))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(Color(.secondaryLabel))
                                .frame(width: 26, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(qHans(t.title ?? t.id))
                                    .font(.subheadline)
                                    .foregroundStyle(player.currentTrack?.qobuzId == t.id
                                        ? Theme.accent : Color(.label))
                                    .lineLimit(1)
                                if let performer = t.performer?.name, !performer.isEmpty {
                                    Text(qHans(performer))
                                        .font(.footnote)
                                        .foregroundStyle(Color(.secondaryLabel))
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if player.currentTrack?.qobuzId == t.id {
                                EqualizerBars(isPlaying: player.isPlaying)
                            }
                            TrackActionsView(track: qPlayerTrack(
                                from: t,
                                albumTitle: album?.title ?? title,
                                albumArtist: album?.artist?.name ?? artistName,
                                coverURL: album?.image?.bestURL))
                            Button {
                                if let album { qobuz.downloadAlbumTrack(t, album: album) }
                            } label: {
                                QTrackDownloadBadge(trackId: t.id)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onTapGesture { playAlbum(from: index) }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }

            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(qHans(title))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load(force: false) }
    }

    private func playAlbum(from index: Int) {
        let queue = tracks.map {
            qPlayerTrack(from: $0,
                         albumTitle: album?.title ?? title,
                         albumArtist: album?.artist?.name ?? artistName,
                         coverURL: album?.image?.bestURL)
        }
        guard queue.indices.contains(index) else { return }
        player.play(track: queue[index], in: queue)
    }

    @MainActor
    private func load(force: Bool) async {
        guard force || album == nil, !isLoading else { return }
        isLoading = true
        loadFailed = false
        let result = await qobuz.loadAlbum(albumId: albumId)
        album = result
        loadFailed = result == nil
        isLoading = false
    }
}

// MARK: - 歌手专辑列表页

struct QArtistDetailView: View {
    @EnvironmentObject var qobuz: QobuzDownloader
    let artistId: String
    let name: String
    @State private var albums: [QSearchAlbumItem] = []
    @State private var loaded = false
    @State private var isLoading = false
    @State private var loadFailed = false

    var body: some View {
        List {
            if isLoading {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在加载专辑…")
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if loadFailed {
                Section {
                    Button("加载失败,点这里重试") {
                        Task { await load(force: true) }
                    }
                    .font(.footnote)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if loaded && albums.isEmpty {
                Section {
                    Text("这位歌手在 Qobuz 上没有专辑。")
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if !albums.isEmpty {
                Section("\(qHans(name)) 的专辑") {
                    ForEach(albums) { a in
                        NavigationLink {
                            QAlbumDetailView(albumId: a.id,
                                             title: a.title ?? a.id,
                                             artistName: a.artist?.name ?? name)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(qHans(a.title ?? a.id))
                                    .font(.subheadline)
                                    .foregroundStyle(Color(.label))
                                    .lineLimit(1)
                                Text(qHans(a.artist?.name ?? name))
                                    .font(.footnote)
                                    .foregroundStyle(Color(.secondaryLabel))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }

            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(qHans(name))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load(force: false) }
    }

    @MainActor
    private func load(force: Bool) async {
        guard force || !loaded, !isLoading else { return }
        isLoading = true
        loadFailed = false
        if let artist = await qobuz.loadArtist(artistId: artistId) {
            albums = qobuz.dedupById(artist.albums?.items ?? [])
            loaded = true
        } else {
            loadFailed = true
        }
        isLoading = false
    }
}

// MARK: - 歌单曲目页

struct QPlaylistDetailView: View {
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var player: PlayerEngine
    let playlistId: String
    let name: String
    @State private var playlist: QPlaylist?
    @State private var tracks: [QTrack] = []
    @State private var isLoading = false
    @State private var loadFailed = false

    private var allDownloaded: Bool {
        !tracks.isEmpty && tracks.allSatisfy { qobuz.isDownloaded(trackId: $0.id) }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(qHans(playlist?.name ?? name))
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    if isLoading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载曲目…")
                                .font(.footnote)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                    } else if loadFailed {
                        Button("加载失败,点这里重试") {
                            Task { await load(force: true) }
                        }
                        .font(.footnote)
                    } else if !tracks.isEmpty {
                        Button {
                            playPlaylist(from: 0)
                        } label: {
                            Label("播放整单", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        Button {
                            if let playlist {
                                qobuz.downloadPlaylist(playlist, tracks: tracks)
                            }
                        } label: {
                            Label(allDownloaded ? "已全部下载" : "下载整单(\(tracks.count) 首)",
                                  systemImage: allDownloaded
                                    ? "checkmark.circle.fill" : "arrow.down.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .disabled(allDownloaded)
                        Text("点曲目直接播,边下边缓存进音乐库;下载整单则全部下到「\(qHans(playlist?.name ?? name))」文件夹并按顺序编号。FLAC 最高音质,拿不到自动降档。下歌时别切后台。")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                    } else if playlist != nil {
                        Text("这个歌单的曲目列表是空的,下不了。")
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowBackground(Theme.card)
            .listRowSeparatorTint(Theme.separator)

            if !tracks.isEmpty {
                Section("曲目") {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { index, t in
                        HStack(spacing: 10) {
                            Text(String(format: "%02d", index + 1))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(Color(.secondaryLabel))
                                .frame(width: 26, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(qHans(t.title ?? t.id))
                                    .font(.subheadline)
                                    .foregroundStyle(player.currentTrack?.qobuzId == t.id
                                        ? Theme.accent : Color(.label))
                                    .lineLimit(1)
                                if let performer = t.performer?.name, !performer.isEmpty {
                                    Text(qHans(performer))
                                        .font(.footnote)
                                        .foregroundStyle(Color(.secondaryLabel))
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if player.currentTrack?.qobuzId == t.id {
                                EqualizerBars(isPlaying: player.isPlaying)
                            }
                            TrackActionsView(track: qPlayerTrack(
                                from: t,
                                albumTitle: playlist?.name ?? name,
                                albumArtist: t.performer?.name ?? "",
                                coverURL: nil))
                            Button {
                                if let playlist {
                                    qobuz.downloadPlaylistTrack(
                                        t, playlist: playlist, number: index + 1)
                                }
                            } label: {
                                QTrackDownloadBadge(trackId: t.id)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onTapGesture { playPlaylist(from: index) }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }

            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(qHans(name))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load(force: false) }
    }

    private func playPlaylist(from index: Int) {
        let queue = tracks.map {
            qPlayerTrack(from: $0,
                         albumTitle: playlist?.name ?? name,
                         albumArtist: $0.performer?.name ?? "",
                         coverURL: nil)
        }
        guard queue.indices.contains(index) else { return }
        player.play(track: queue[index], in: queue)
    }

    @MainActor
    private func load(force: Bool) async {
        guard force || playlist == nil, !isLoading else { return }
        isLoading = true
        loadFailed = false
        if let result = await qobuz.loadPlaylist(playlistId: playlistId) {
            playlist = result.playlist
            tracks = result.tracks
        } else {
            loadFailed = true
        }
        isLoading = false
    }
}


// MARK: - 云端曲目构造(点播边下边播)

/// Qobuz 搜索结果 -> 播放器曲目(云端占位,播时边下边播并缓存)
func qPlayerTrack(from item: QSearchTrackItem) -> Track {
    Track(url: URL(string: "qobuz://track/\(item.id)")!,
          title: item.title ?? item.id,
          artist: item.performer?.name ?? "未知歌手",
          album: item.album?.title ?? "未知专辑",
          duration: TimeInterval(item.duration ?? 0),
          coverData: nil,
          embeddedLyrics: nil,
          qualityText: "Qobuz · FLAC",
          qobuzId: item.id,
          coverURL: item.album?.image?.bestURL,
          source: .qobuz,
          sourceId: item.id)
}

/// 专辑/歌单曲目 -> 播放器曲目
func qPlayerTrack(from track: QTrack, albumTitle: String,
                  albumArtist: String, coverURL: URL?) -> Track {
    Track(url: URL(string: "qobuz://track/\(track.id)")!,
          title: track.title ?? track.id,
          artist: track.performer?.name ?? albumArtist,
          album: albumTitle,
          duration: TimeInterval(track.duration ?? 0),
          coverData: nil,
          embeddedLyrics: nil,
          qualityText: "Qobuz · FLAC",
          qobuzId: track.id,
          coverURL: coverURL,
          source: .qobuz,
          sourceId: track.id)
}
