import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 全局主题:橙色强调 + 自适应系统颜色(跟随黑夜/白天模式)
enum Theme {
    static let accent = Color.orange
    // 计算属性而非 static let:确保每次取色都按当前深浅色 trait 解析
    static var background: Color { Color(.systemBackground) }
    static var card: Color { Color(.secondarySystemBackground) }
    static var separator: Color { Color(.separator) }
    static let miniPlayerHeight: CGFloat = 64
}

struct ContentView: View {
    @EnvironmentObject var library: LibraryManager
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var multi: MultiSourceStore
    @State private var showImporter = false
    @State private var showNowPlaying = false
    @State private var selectedTab = 0
    @State private var rescanTask: Task<Void, Never>?

    var body: some View {
        tabView
        .onAppear {
            // 播放引擎边下边播要调 Qobuz 层(流地址/缓存/本地文件查询)
            player.qobuz = qobuz
            player.multi = multi
        }
        .onChange(of: library.tracks) { _, newTracks in
            // 联网补全后,把新封面/专辑同步到正在播放的歌(播放页/迷你条)
            if let current = player.currentTrack,
               let updated = newTracks.first(where: {
                   $0.id == current.id || $0.url.path == current.url.path
               }) {
                // 保留音源身份,免得正在播的云端歌身份丢了
                var merged = updated
                if merged.qobuzId == nil { merged.qobuzId = current.qobuzId }
                if merged.source == nil { merged.source = current.source }
                if merged.sourceId == nil { merged.sourceId = current.sourceId }
                if merged.sourceExtra == nil { merged.sourceExtra = current.sourceExtra }
                player.currentTrack = merged
            }
        }
        .onChange(of: qobuz.downloadFinishedCount) { _, _ in
            scheduleRescan()
        }
        .onChange(of: multi.downloadFinishedCount) { _, _ in
            scheduleRescan()
        }
    }

    /// 每下完一首刷新音乐库;防抖 1.5 秒,连下多首时只在最后一首后扫一次
    private func scheduleRescan() {
        rescanTask?.cancel()
        rescanTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await library.rescan()
        }
    }

    private var tabView: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                SongListView(showImporter: $showImporter, selectedTab: $selectedTab,
                             showNowPlaying: $showNowPlaying)
            }
            .tabItem { Label("歌曲", systemImage: "music.note.list") }
            .tag(0)

            NavigationStack {
                AlbumListView()
            }
            .tabItem { Label("专辑", systemImage: "square.stack") }
            .tag(1)

            NavigationStack {
                ArtistListView()
            }
            .tabItem { Label("歌手", systemImage: "person.crop.circle") }
            .tag(2)

            NavigationStack {
                QobuzView()
            }
            .tabItem { Label("Qobuz", systemImage: "arrow.down.circle") }
            .tag(3)
        }
        .tint(Theme.accent)
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingView()
                .environmentObject(player)
        }
        .alert("播不了", isPresented: Binding(
            get: { player.errorMessage != nil },
            set: { if !$0 { player.errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { player.errorMessage = nil }
        } message: {
            Text(player.errorMessage ?? "")
        }
        .sheet(isPresented: $showImporter) {
            DocumentPicker { urls in
                Task { await library.importFiles(urls) }
            }
        }
        .alert("下载失败", isPresented: Binding(
            get: { multi.errorMessage != nil },
            set: { if !$0 { multi.errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { multi.errorMessage = nil }
        } message: {
            Text(multi.errorMessage ?? "")
        }
        .alert("导入", isPresented: Binding(
            get: { library.importMessage != nil },
            set: { if !$0 { library.importMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { library.importMessage = nil }
        } message: {
            Text(library.importMessage ?? "")
        }
    }
}

/// 列表底部留白:迷你条悬浮在标签栏上方(折叠左下胶囊/展开居中),
/// 不顶起内容,留出展开高度,最后一行能滚到它上方不被挡住
struct MiniPlayerSpacer: View {
    var body: some View {
        // 迷你条高 64 + 紧贴标签栏的 6pt 缝 + 6pt 余量
        Color.clear.frame(height: 76)
    }
}

/// 系统文件选择器(SwiftUI fileImporter 在某些机型上点「打开」无反应,改用 UIKit 版)
struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio, .data], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}

// MARK: - 歌曲首页(搜索框 + 发现板块 + 我的音乐)

/// 首页:顶部吸顶搜索框,下面单 List 纵向滚动。
/// 没搜索时:发现板块(推荐/榜单) -> 我的音乐列表。
/// 搜索时:本地结果即时过滤 + Qobuz 在线歌曲(点播边下边播)。
extension Notification.Name {
    /// 滚动/搜索时通知迷你条折叠回左下角(走通知,不带动首页重渲染)
    static let miniPlayerCollapse = Notification.Name("miniPlayerCollapse")
}

struct SongListView: View {
    @EnvironmentObject var library: LibraryManager
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var subsonic: SubsonicStore
    @Binding var showImporter: Bool
    @Binding var selectedTab: Int
    @Binding var showNowPlaying: Bool

    @State private var searchText = ""
    @State private var qobuzResults: [QSearchTrackItem] = []
    @State private var isQobuzSearching = false
    @State private var qobuzSearchFailed = false
    @State private var searchedQuery = ""
    @State private var searchTask: Task<Void, Never>?
    // 多音源搜索:每家独立状态,谁先回来谁先显示,挂了的静默隐藏
    @State private var sourceResults: [TrackSource: [SourceTrack]] = [:]
    @State private var sourceSearching: Set<TrackSource> = []
    @State private var sourceSearchedQuery: [TrackSource: String] = [:]
    @State private var expandedSections: Set<String> = []
    @State private var discoverRefreshToken = 0
    @StateObject private var discover = DiscoverModel()
    @FocusState private var searchFocused: Bool
    @State private var lastCollapseSignal = Date.distantPast

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var isSearchMode: Bool { !trimmedQuery.isEmpty }

    var filtered: [Track] {
        guard isSearchMode else { return library.tracks }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.artist.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.album.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            homeList
        }
        .background(Theme.background)
        .navigationTitle("无损播放器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showImporter = true } label: { Image(systemName: "plus") }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await library.matchMissing(force: true) }
                } label: {
                    Image(systemName: "wand.and.stars")
                }
                .accessibilityLabel("补全封面歌词")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await library.rescan() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
        .overlay(alignment: .top) {
            if let text = library.matchingText {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(text).font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial)
                .clipShape(Capsule())
                .padding(.top, 8)
            }
        }
        .overlay {
            if library.isScanning { ProgressView() }
        }
        // 迷你播放栏:折叠时是左下角小胶囊,展开时整条居中
        // (左右各 12pt 对称),都紧贴标签栏上沿只留 6pt 缝。
        // 不拖动、位置固定。挂在歌曲页根视图上:切到其他标签页
        // 自然隐身,推入设置/曲库/详情页时被新页面盖住,
        // 播放页是 sheet 同样盖住。
        // ignoresSafeArea(.keyboard):键盘弹出时不被顶到半空,
        // 老实呆在底部被键盘盖住即可。
        .overlay(alignment: .bottomLeading) {
            if player.currentTrack != nil, !showNowPlaying {
                GeometryReader { geo in
                    MiniPlayerView(availableWidth: geo.size.width) {
                        showNowPlaying = true
                    }
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity,
                           alignment: .bottomLeading)
                    // 紧贴标签栏上沿:歌曲页安全区下沿本就在标签栏
                    // 上沿之上,底距只留 6pt 缝,不重叠、不挡标签点击
                    .padding(.leading, 12)
                    .padding(.bottom, 6)
                }
                .ignoresSafeArea(.keyboard)
            }
        }
        .onChange(of: searchText) { _, _ in
            postCollapseSignal()
            scheduleSearches()
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { postCollapseSignal() }
        }
        .task(id: discoverRefreshToken) {
            await discover.load(qobuz: qobuz)
        }
    }

    /// 通知迷你条折叠(节流 0.5 秒,滚动时不刷屏发通知)
    private func postCollapseSignal() {
        let now = Date()
        guard now.timeIntervalSince(lastCollapseSignal) > 0.5 else { return }
        lastCollapseSignal = now
        NotificationCenter.default.post(name: .miniPlayerCollapse, object: nil)
    }

    // MARK: 吸顶搜索框

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(.secondaryLabel))
                TextField("搜索歌曲、歌手、专辑", text: $searchText)
                    .font(.body)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit {
                        searchFocused = false
                        searchTask?.cancel()
                        let query = trimmedQuery
                        guard !query.isEmpty else { return }
                        runAllSearches(query)
                    }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color(.tertiarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            if searchFocused || isSearchMode {
                Button("取消") {
                    searchText = ""
                    searchFocused = false
                }
                .font(.body)
                .foregroundStyle(Theme.accent)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.background)
        .animation(.easeInOut(duration: 0.2), value: searchFocused)
        .animation(.easeInOut(duration: 0.2), value: isSearchMode)
    }

    // MARK: 首页列表

    private var homeList: some View {
        List {
            if isSearchMode {
                searchSections
            } else {
                discoverRows
                myMusicHeader
                if library.tracks.isEmpty {
                    emptyLibraryRow
                } else {
                    localTrackRows(library.tracks)
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
        // 滚动列表时迷你条折叠回左下角,不挡内容
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { _ in postCollapseSignal() }
        )
        .refreshable {
            discoverRefreshToken += 1
            await library.rescan()
        }
    }

    // MARK: 发现板块(逐行拆开,List 逐行懒加载回收,不再一整块塞一行)

    @ViewBuilder
    private var discoverRows: some View {
        if subsonic.isConfigured {
            subsonicEntryRow
        }
        if !qobuz.isLoggedIn {
            loginHintRow
        }
        if discover.isLoading && discover.allEmpty {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载推荐和榜单…")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        if !discover.newAlbums.isEmpty {
            discoverHeader("新专辑", "Qobuz 官方推荐")
            DiscoverAlbumRow(albums: discover.newAlbums)
                .discoverRowStyle()
        }
        if !discover.hotAlbums.isEmpty {
            discoverHeader("热门专辑", "Qobuz 大家都在听")
            DiscoverAlbumRow(albums: discover.hotAlbums)
                .discoverRowStyle()
        }
        if !discover.editorPlaylists.isEmpty {
            discoverHeader("编辑精选歌单", "Qobuz 官方推荐")
            DiscoverPlaylistRow(playlists: discover.editorPlaylists)
                .discoverRowStyle()
        }
        chartRows(title: "热歌榜", source: "网易云音乐", tracks: discover.neteaseHot)
        chartRows(title: "新歌榜", source: "网易云音乐", tracks: discover.neteaseNew)
        chartRows(title: "热歌榜", source: "QQ 音乐", tracks: discover.qqHot)
        chartRows(title: "新歌榜", source: "QQ 音乐", tracks: discover.qqNew)
        chartRows(title: "TOP500", source: "酷狗音乐", tracks: discover.kugouTop)
        chartRows(title: "热门歌曲", source: "Apple Music · 点歌去其他音源匹配",
                  tracks: discover.appleHot)
        if discover.hasLoaded && discover.allEmpty && !discover.isLoading {
            emptyDiscoverRow
        }
    }

    private func discoverHeader(_ title: String, _ source: String) -> some View {
        DiscoverHeaderRow(title: title, source: source)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func chartRows(title: String, source: String,
                           tracks: [ChartTrack]) -> some View {
        if !tracks.isEmpty {
            DiscoverHeaderRow(title: title, source: source) {
                playChartTracks(tracks, from: 0, player: player)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 2, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            ForEach(Array(tracks.prefix(10).enumerated()),
                    id: \.element.id) { index, item in
                ChartTrackRow(rank: index + 1, item: item,
                              isLast: index == min(tracks.count, 10) - 1) {
                    playChartTracks(tracks, from: index, player: player)
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }
        }
    }

    /// 私人服务器入口(配置过才出现):进曲库浏览专辑/歌手
    private var subsonicEntryRow: some View {
        NavigationLink {
            SubsonicLibraryView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("私人服务器")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color(.label))
                    Text(subsonic.serverInfo.map { "\($0) · 浏览你的曲库" }
                         ?? "浏览你的曲库")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(14)
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 14)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var loginHintRow: some View {
        Button {
            selectedTab = 3 // 跳 Qobuz 页登录
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("登录 Qobuz 看官方推荐")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color(.label))
                    Text("点这里去 Qobuz 页填一次 token;网易云/QQ/酷狗/咪咕不用登录就能播,播不了会自动换其他音源找。")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(14)
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 14)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var emptyDiscoverRow: some View {
        VStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.largeTitle)
                .foregroundStyle(Color(.secondaryLabel))
            Text("推荐和榜单都没加载出来")
                .font(.headline)
                .foregroundStyle(Color(.label))
            Text("检查网络后下拉刷新试试。")
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Button("重新加载") {
                discoverRefreshToken += 1
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var myMusicHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("我的音乐")
                .font(.title3.bold())
                .foregroundStyle(Color(.label))
            Text("\(library.tracks.count) 首")
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Spacer()
        }
        .padding(.top, 14)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var emptyLibraryRow: some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note")
                .font(.system(size: 40))
                .foregroundStyle(Color(.secondaryLabel))
            Text("还没有本地歌曲")
                .font(.headline)
                .foregroundStyle(Color(.label))
            Text("点右上角 + 导入音乐文件(FLAC / MP3 / APE / DSD 等都行),\n或在「文件」App 里把歌拷进本 App 的 Music 文件夹。\n也可以直接搜歌、点上面的榜单边听边下。")
                .font(.subheadline)
                .foregroundStyle(Color(.secondaryLabel))
                .multilineTextAlignment(.center)
            Button("导入音乐") { showImporter = true }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func localTrackRows(_ tracks: [Track]) -> some View {
        ForEach(tracks) { track in
            TrackRow(track: track, isCurrent: player.currentTrack?.id == track.id,
                         isPlaying: player.isPlaying)
                .contentShape(Rectangle())
                .onTapGesture { player.play(track: track, in: tracks) }
                .swipeActions {
                    Button(role: .destructive) { library.delete(track) } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
                .contextMenu {
                    Button {
                        Task { await library.matchMissing(force: true, only: track) }
                    } label: {
                        Label("补全封面歌词", systemImage: "wand.and.stars")
                    }
                }
                .listRowBackground(
                    player.currentTrack?.id == track.id
                        ? Theme.accent.opacity(0.12) : Color.clear
                )
                .listRowSeparatorTint(Theme.separator)
        }
    }

    // MARK: 搜索结果(本地 / 私人服务器 / Qobuz / 网易云 / QQ音乐 / 酷狗 / 咪咕,分区显示,Qobuz 在线音源里排第一)

    private static let sectionPreviewCount = 8

    @ViewBuilder
    private var searchSections: some View {
        // 本地
        sectionHeaderRow(title: "本地音乐", source: "\(filtered.count) 首",
                         sectionKey: "local", totalCount: filtered.count)
        if filtered.isEmpty {
            hintRow("本地没有找到「\(trimmedQuery)」")
        } else {
            localTrackRows(visibleItems(filtered, sectionKey: "local"))
        }

        // 私人服务器(配置过才搜,自己的歌原始音质)
        if subsonic.isConfigured {
            sourceSection(.subsonic)
        }

        // Qobuz(无损,需登录)
        sectionHeaderRow(title: "Qobuz", source: "无损 FLAC · 点歌边听边播",
                         sectionKey: "qobuz", totalCount: qobuzResults.count,
                         searching: isQobuzSearching)
        if !qobuz.isLoggedIn {
            Button {
                selectedTab = 3
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.circle")
                        .foregroundStyle(Theme.accent)
                    Text("登录 Qobuz 后可以搜无损歌曲,点这里去登录")
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else if isQobuzSearching && qobuzResults.isEmpty {
            searchingRow("正在 Qobuz 搜索…")
        } else if qobuzSearchFailed {
            Button {
                Task { await runQobuzSearch(trimmedQuery) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.slash")
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("Qobuz 搜索失败,点这里重试")
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } else if qobuzResults.isEmpty && searchedQuery == trimmedQuery {
            hintRow("Qobuz 没有找到「\(trimmedQuery)」")
        } else {
            ForEach(visibleItems(qobuzResults, sectionKey: "qobuz")) { item in
                QSearchTrackRow(item: item) {
                    searchFocused = false
                    let queue = qobuzResults.map { qPlayerTrack(from: $0) }
                    player.play(track: qPlayerTrack(from: item), in: queue)
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }
        }

        // 网易云 / QQ音乐 / 酷狗 / 咪咕(不用登录,无账号多为 128k/320k;排在 Qobuz 之后)
        ForEach([TrackSource.netease, .qq, .kugou, .migu], id: \.self) { source in
            sourceSection(source)
        }
    }

    @ViewBuilder
    private func sourceSection(_ source: TrackSource) -> some View {
        let results = sourceResults[source] ?? []
        let searching = sourceSearching.contains(source)
        let searched = sourceSearchedQuery[source] == trimmedQuery
        let subtitle = source == .subsonic
            ? "你的服务器 · 原始音质 · 点歌边听边播"
            : "在线歌曲 · 点歌边听边播"
        // 还没搜完先不占位;搜完没结果(或接口挂了)静默隐藏整区
        if searching && results.isEmpty {
            sectionHeaderRow(title: source.label,
                             source: subtitle,
                             sectionKey: source.rawValue, totalCount: 0,
                             searching: true)
            searchingRow("正在\(source.label)搜索…")
        } else if !results.isEmpty {
            sectionHeaderRow(title: source.label,
                             source: subtitle,
                             sectionKey: source.rawValue,
                             totalCount: results.count, searching: searching)
            ForEach(visibleItems(results, sectionKey: source.rawValue)) { item in
                SourceTrackRow(item: item) {
                    searchFocused = false
                    let queue = results.map { $0.playerTrack }
                    player.play(track: item.playerTrack, in: queue)
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }
        } else if searched {
            // 接口失败或真没结果:不显示,免得首页被空区占满
            EmptyView()
        }
    }

    private func visibleItems<T>(_ items: [T], sectionKey: String) -> [T] {
        if expandedSections.contains(sectionKey) { return items }
        return Array(items.prefix(Self.sectionPreviewCount))
    }

    private func sectionHeaderRow(title: String, source: String,
                                  sectionKey: String, totalCount: Int,
                                  searching: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(Color(.label))
            Text(source)
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Spacer()
            if searching && totalCount > 0 {
                ProgressView()
            }
            if totalCount > Self.sectionPreviewCount {
                Button {
                    if expandedSections.contains(sectionKey) {
                        expandedSections.remove(sectionKey)
                    } else {
                        expandedSections.insert(sectionKey)
                    }
                } label: {
                    Text(expandedSections.contains(sectionKey)
                         ? "收起" : "展开全部 \(totalCount) 首")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 16)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 4, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func hintRow(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Color(.secondaryLabel))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func searchingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Color(.secondaryLabel))
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: 多音源并发搜索(输入防抖 0.7 秒,各区独立出结果)

    private func scheduleSearches() {
        searchTask?.cancel()
        let query = trimmedQuery
        guard !query.isEmpty else {
            qobuzResults = []
            isQobuzSearching = false
            qobuzSearchFailed = false
            searchedQuery = ""
            sourceResults = [:]
            sourceSearching = []
            sourceSearchedQuery = [:]
            expandedSections = []
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            runAllSearches(query)
        }
    }

    /// 在线音源并发搜,谁先回来谁先显示,不互相拖慢
    private func runAllSearches(_ query: String) {
        expandedSections = []
        if subsonic.isConfigured {
            Task { await runSourceSearch(.subsonic, query: query) }
        }
        if qobuz.isLoggedIn {
            Task { await runQobuzSearch(query) }
        }
        for source in [TrackSource.netease, .qq, .kugou, .migu] {
            Task { await runSourceSearch(source, query: query) }
        }
    }

    @MainActor
    private func runSourceSearch(_ source: TrackSource, query: String) async {
        guard !query.isEmpty else { return }
        sourceSearching.insert(source)
        let results = await MultiSourceService.search(source, query: query)
        guard trimmedQuery == query else { return }
        sourceSearching.remove(source)
        sourceSearchedQuery[source] = query
        // nil = 接口失败,和没结果一样静默隐藏该区
        sourceResults[source] = results ?? []
    }

    @MainActor
    private func runQobuzSearch(_ query: String) async {
        guard !query.isEmpty, qobuz.isLoggedIn else { return }
        isQobuzSearching = true
        qobuzSearchFailed = false
        let results = await qobuz.searchTracksOnly(query: query)
        // 搜索期间输入又变了:丢弃旧结果,新的防抖任务会接手
        guard trimmedQuery == query else { return }
        isQobuzSearching = false
        searchedQuery = query
        if let results {
            qobuzResults = results
        } else {
            qobuzResults = []
            qobuzSearchFailed = true
        }
    }
}

// MARK: - 设置

/// 登录结果提示条:成功/失败/过期都明确告诉用户,别静默
enum LoginToastKind {
    case success
    case failure
    case warning

    var icon: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: return Theme.accent
        case .failure: return Color.red
        case .warning: return Theme.accent
        }
    }
}

struct LoginToast: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let kind: LoginToastKind
}

/// 设置页顶部浮动提示条:毛玻璃 + 橙色主题,深浅色自适应
struct LoginToastView: View {
    let toast: LoginToast

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.kind.icon)
                .font(.title3)
                .foregroundStyle(toast.kind.color)
            Text(toast.message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color(.label))
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Theme.accent.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.15), radius: 12, y: 4)
        .padding(.horizontal, 16)
    }
}

/// 设置页:边听模式三选一 + 缓存管理 + 播放模式 + 补全入口
struct SettingsView: View {
    @EnvironmentObject var library: LibraryManager
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var multi: MultiSourceStore
    @EnvironmentObject var subsonic: SubsonicStore
    @EnvironmentObject var qq: QQMusicStore
    @EnvironmentObject var netease: NetEaseStore
    @State private var showQQLogin = false
    @State private var showQQLogoutConfirm = false
    @State private var showNetEaseLogin = false
    @State private var showNetEaseLogoutConfirm = false
    @State private var cacheSize: Int64 = 0
    @State private var showClearCacheConfirm = false
    @State private var loginToast: LoginToast?
    @State private var loginToastTask: Task<Void, Never>?
    /// 登录弹窗关闭后才弹的提示:弹窗盖着设置页时弹 toast 会被盖住
    /// 并白白计时(实机没看到的根源),先存着,onDismiss 再显示
    @State private var pendingLoginToast: LoginToast?

    /// 弹一条登录提示,5 秒后自动消失;新提示覆盖旧的并重新计时。
    /// 只在设置页可见时调用(登录弹窗的结果先存 pending,关闭后弹)
    private func showLoginToast(_ message: String, _ kind: LoginToastKind) {
        loginToastTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            loginToast = LoginToast(message: message, kind: kind)
        }
        loginToastTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                loginToast = nil
            }
        }
    }

    /// 登录弹窗关闭后把存着的提示弹出来(成功页已在弹窗内停留 1.5 秒)
    private func flushPendingLoginToast() {
        guard let pending = pendingLoginToast else { return }
        pendingLoginToast = nil
        // 等弹窗关闭动画走完再滑入,免得和 sheet 动画打架被吞
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            showLoginToast(pending.message, pending.kind)
        }
    }

    /// 已登录/已过期徽标,账号区一眼可见
    private func loginBadge(expired: Bool) -> some View {
        Text(expired ? "已过期" : "已登录")
            .font(.caption2.bold())
            .foregroundStyle(Color.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(expired ? Color.red : Theme.accent,
                        in: Capsule())
    }

    var body: some View {
        List {
            Section {
                ForEach(StreamCacheMode.allCases) { mode in
                    modeRow(mode)
                }
            } header: {
                Text("边听模式")
            } footer: {
                Text("点播在线歌曲(Qobuz/网易云/QQ音乐/酷狗/咪咕/私人服务器)时怎么存。切换后对之后点播的歌生效;已经下载进库的歌不受影响。手动点下载按钮的歌始终下载进音乐库。")
            }

            Section {
                NavigationLink {
                    SubsonicSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("私人服务器")
                                .font(.body)
                                .foregroundStyle(Color(.label))
                            Text(subsonic.isConfigured
                                 ? (subsonic.serverInfo ?? "已配置")
                                 : "未配置 · Navidrome 等 Subsonic 协议")
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }
                if subsonic.isConfigured {
                    NavigationLink {
                        SubsonicLibraryView()
                    } label: {
                        Label("浏览服务器曲库", systemImage: "music.note.list")
                            .foregroundStyle(Color(.label))
                    }
                }
            } header: {
                Text("私人服务器")
            } footer: {
                Text("连你自己笔记本改的服务器,听存那儿的歌,原始音质不转码。配置后首页搜索会多一个「私人服务器」分区。")
            }

            Section {
                if qq.isLoggedIn {
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(qq.displayName)
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                loginBadge(expired: qq.needsRelogin)
                            }
                            Text(qq.needsRelogin
                                 ? "登录可能已过期,请重新扫码"
                                 : "已登录(\(qq.loginMethodText)) · VIP 歌可播,音质优先 FLAC")
                                .font(.caption)
                                .foregroundStyle(qq.needsRelogin
                                                 ? Color.red
                                                 : Color(.secondaryLabel))
                        }
                        Spacer()
                        if qq.needsRelogin {
                            Button("重新扫码") { showQQLogin = true }
                                .font(.subheadline)
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.vertical, 2)
                    Button(role: .destructive) {
                        showQQLogoutConfirm = true
                    } label: {
                        Label("退出 QQ 音乐登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                } else {
                    Button {
                        showQQLogin = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "qrcode")
                                .font(.title3)
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("微信/QQ 扫码登录 QQ 音乐")
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                Text("未登录 · 登录后 VIP 歌可播,音质优先 FLAC")
                                    .font(.caption)
                                    .foregroundStyle(Color(.secondaryLabel))
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("QQ 音乐账号")
            } footer: {
                Text("用微信或手机 QQ 扫码登录你的会员账号(弹窗顶部可切换,默认微信),机型固定为 iPhone 16 Pro。登录态只存本机钥匙串,过期后重新扫码即可。")
            }

            Section {
                if netease.isLoggedIn {
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(netease.displayName)
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                loginBadge(expired: netease.needsRelogin)
                            }
                            Text(netease.needsRelogin
                                 ? "登录可能已过期,请重新扫码"
                                 : "已登录 · VIP 歌可播,音质优先无损/Hi-Res")
                                .font(.caption)
                                .foregroundStyle(netease.needsRelogin
                                                 ? Color.red
                                                 : Color(.secondaryLabel))
                        }
                        Spacer()
                        if netease.needsRelogin {
                            Button("重新扫码") { showNetEaseLogin = true }
                                .font(.subheadline)
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.vertical, 2)
                    Button(role: .destructive) {
                        showNetEaseLogoutConfirm = true
                    } label: {
                        Label("退出网易云登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                } else {
                    Button {
                        showNetEaseLogin = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "qrcode")
                                .font(.title3)
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("扫码登录网易云音乐")
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                Text("未登录 · 登录后 VIP 歌可播,音质优先无损/Hi-Res")
                                    .font(.caption)
                                    .foregroundStyle(Color(.secondaryLabel))
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("网易云账号")
            } footer: {
                Text("用网易云音乐 App 扫码登录你的会员账号,机型固定为 iPhone 16 Pro。登录态只存本机钥匙串,过期后重新扫码即可。")
            }

            Section {
                HStack {
                    Label("缓存占用", systemImage: "internaldrive")
                        .foregroundStyle(Color(.label))
                    Spacer()
                    Text(QobuzDownloader.formatBytes(cacheSize))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Color(.secondaryLabel))
                }
                Button(role: .destructive) {
                    showClearCacheConfirm = true
                } label: {
                    Label("清除缓存", systemImage: "trash")
                }
                .disabled(cacheSize == 0)
            } header: {
                Text("缓存")
            } footer: {
                Text("只清边听边缓存的文件(Documents/Cache),音乐库里下载的歌不删。")
            }

            Section("播放") {
                Picker("播放模式", selection: $player.playMode) {
                    Text("顺序").tag(PlayerEngine.PlayMode.sequence)
                    Text("随机").tag(PlayerEngine.PlayMode.shuffle)
                    Text("单曲循环").tag(PlayerEngine.PlayMode.repeatOne)
                }
                Button {
                    Task { await library.matchMissing(force: true) }
                } label: {
                    Label("补全全部封面歌词", systemImage: "wand.and.stars")
                        .foregroundStyle(Color(.label))
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .background(Theme.background)
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .top) {
            if let loginToast {
                LoginToastView(toast: loginToast)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(10)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            cacheSize = qobuz.cacheSizeBytes()
            // 设置页打开就实际校验网易云登录态,失效立刻提示重扫
            Task { await netease.validateLogin() }
        }
        .onChange(of: qq.needsRelogin) { _, needs in
            if needs {
                showLoginToast("QQ 音乐登录已过期,请重新扫码登录", .warning)
            }
        }
        .onChange(of: netease.needsRelogin) { _, needs in
            if needs {
                showLoginToast("网易云登录已过期,请重新扫码登录", .warning)
            }
        }
        .sheet(isPresented: $showQQLogin,
               onDismiss: { flushPendingLoginToast() }) {
            QQLoginView { message, kind in
                pendingLoginToast = LoginToast(message: message, kind: kind)
            }
            .environmentObject(qq)
        }
        .sheet(isPresented: $showNetEaseLogin,
               onDismiss: { flushPendingLoginToast() }) {
            NetEaseLoginView { message, kind in
                pendingLoginToast = LoginToast(message: message, kind: kind)
            }
            .environmentObject(netease)
        }
        .confirmationDialog("退出网易云登录?", isPresented: $showNetEaseLogoutConfirm,
                            titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { netease.logout() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后网易云 VIP 歌将播不了,可随时重新扫码登录。")
        }
        .confirmationDialog("退出 QQ 音乐登录?", isPresented: $showQQLogoutConfirm,
                            titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { qq.logout() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后 QQ 音乐 VIP 歌将播不了,可随时重新扫码登录。")
        }
        .confirmationDialog("清除全部缓存?", isPresented: $showClearCacheConfirm,
                            titleVisibility: .visible) {
            Button("清除缓存", role: .destructive) {
                qobuz.clearCache()
                multi.clearCacheIndex()
                cacheSize = qobuz.cacheSizeBytes()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("缓存的歌下次播放会重新流播/缓存,音乐库里的歌不受影响。")
        }
    }

    private func modeRow(_ mode: StreamCacheMode) -> some View {
        Button {
            qobuz.streamMode = mode
        } label: {
            HStack(spacing: 12) {
                Image(systemName: modeIcon(mode))
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(modeTitle(mode))
                        .font(.body)
                        .foregroundStyle(Color(.label))
                    Text(modeDetail(mode))
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                if qobuz.streamMode == mode {
                    Image(systemName: "checkmark")
                        .font(.body.bold())
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func modeIcon(_ mode: StreamCacheMode) -> String {
        switch mode {
        case .download: return "arrow.down.circle.fill"
        case .cache: return "internaldrive.fill"
        case .streamOnly: return "antenna.radiowaves.left.and.right"
        }
    }

    private func modeTitle(_ mode: StreamCacheMode) -> String {
        switch mode {
        case .download: return "边听边下载"
        case .cache: return "边听边缓存"
        case .streamOnly: return "纯流媒体"
        }
    }

    private func modeDetail(_ mode: StreamCacheMode) -> String {
        switch mode {
        case .download:
            return "听的歌直接下载进音乐库,下完就是本地歌曲,标记已下载。占空间,但离线能听。"
        case .cache:
            return "缓存在根目录 Cache 文件夹,不进音乐库、不标记已下载;下次播同一首用缓存秒开。可在下面清缓存。"
        case .streamOnly:
            return "只流播不存任何文件,最省空间。每次听都要联网,均衡器不生效,拖进度靠流缓冲。"
        }
    }
}

/// 歌曲行。不观察 PlayerEngine(否则进度刷新带动整列重渲染),
/// 是否正在播由父视图传值进来。
struct TrackRow: View {
    let track: Track
    let isCurrent: Bool
    var isPlaying: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            CoverView(track: track, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.displayTitle)
                    .font(.body)
                    .lineLimit(1)
                    .foregroundStyle(isCurrent ? Theme.accent : Color(.label))
                Text("\(track.displayArtist) · \(track.displayAlbum)")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
                    .lineLimit(1)
            }
            Spacer()
            if isCurrent {
                EqualizerBars(isPlaying: isPlaying)
            }
            if track.isCloud {
                Text(track.effectiveSource.label)
                    .font(.caption2.bold())
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(Capsule())
            }
            VStack(alignment: .trailing, spacing: 2) {
                Text(formatTime(track.duration))
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
                Text(track.qualityText)
                    .font(.caption2)
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 正在播放的小均衡器动画(Poweramp 标志性元素)
struct EqualizerBars: View {
    let isPlaying: Bool
    @State private var animate = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<3, id: \.self) { i in
                Capsule()
                    .fill(Theme.accent)
                    .frame(width: 3, height: barHeight(i))
            }
        }
        .frame(height: 16, alignment: .bottom)
        .onAppear { updateAnimation() }
        .onChange(of: isPlaying) { _, _ in updateAnimation() }
    }

    private func updateAnimation() {
        // 暂停时停掉无限动画,免得一直占用渲染
        if isPlaying {
            withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) {
                animate = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) { animate = false }
        }
    }

    private func barHeight(_ i: Int) -> CGFloat {
        guard isPlaying else { return 5 }
        let heights: [CGFloat] = [14, 8, 12]
        let lows: [CGFloat] = [5, 13, 6]
        return animate ? heights[i] : lows[i]
    }
}

/// 封面:本地数据走降采样缓存(以前每次 body 都全尺寸解码,滚动掉帧),
/// 云端走远程缓存图
struct CoverView: View {
    let track: Track
    let size: CGFloat

    var body: some View {
        Group {
            if let data = track.coverData,
               let image = CoverImageCache.image(
                   data: data, key: track.id, maxPixel: size * 3) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(
                        cornerRadius: min(12, size * 0.12)))
            } else if let coverURL = track.coverURL {
                CachedRemoteCover(url: coverURL, size: size)
            } else {
                CoverPlaceholder()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(
                        cornerRadius: min(12, size * 0.12)))
            }
        }
    }
}

// MARK: - 专辑(封面墙)/ 歌手

struct AlbumListView: View {
    @EnvironmentObject var library: LibraryManager

    var albums: [(name: String, artist: String, tracks: [Track])] {
        let grouped = Dictionary(grouping: library.tracks, by: { $0.album })
        return grouped.map { (name: $0.key, artist: $0.value.first?.artist ?? "", tracks: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(albums, id: \.name) { album in
                    NavigationLink {
                        TrackCollectionView(title: album.name, tracks: album.tracks)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            if let first = album.tracks.first {
                                CoverView(track: first, size: 150)
                                    .frame(maxWidth: .infinity)
                                    .aspectRatio(1, contentMode: .fit)
                            }
                            Text(album.name)
                                .font(.subheadline.bold())
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                            Text("\(album.artist) · \(album.tracks.count) 首")
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            MiniPlayerSpacer()
        }
        .background(Theme.background)
        .navigationTitle("专辑")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ArtistListView: View {
    @EnvironmentObject var library: LibraryManager

    var artists: [(name: String, tracks: [Track])] {
        let grouped = Dictionary(grouping: library.tracks, by: { $0.artist })
        return grouped.map { (name: $0.key, tracks: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        List {
            ForEach(artists, id: \.name) { artist in
                NavigationLink {
                    TrackCollectionView(title: artist.name, tracks: artist.tracks)
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Theme.accent.opacity(0.2))
                            Text(String(artist.name.prefix(1)))
                                .font(.headline)
                                .foregroundStyle(Theme.accent)
                        }
                        .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artist.name).lineLimit(1)
                            Text("\(artist.tracks.count) 首")
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                    }
                    .padding(.vertical, 2)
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
        .navigationTitle("歌手")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TrackCollectionView: View {
    @EnvironmentObject var player: PlayerEngine
    let title: String
    let tracks: [Track]

    var body: some View {
        List {
            ForEach(tracks) { track in
                TrackRow(track: track, isCurrent: player.currentTrack?.id == track.id,
                         isPlaying: player.isPlaying)
                    .contentShape(Rectangle())
                    .onTapGesture { player.play(track: track, in: tracks) }
                    .listRowBackground(
                        player.currentTrack?.id == track.id
                            ? Theme.accent.opacity(0.12) : Color.clear
                    )
                    .listRowSeparatorTint(Theme.separator)
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 底部迷你播放条

/// 迷你播放栏两态:
/// - 折叠:左下角小胶囊(封面+播放/暂停),紧贴标签栏上沿左侧
/// - 展开:整条居中(左右各 12pt 对称),紧贴标签栏上沿只留 6pt 缝
/// 点胶囊展开;展开后闲置 4 秒、滚动或搜索时自动折叠;
/// 切歌短暂展开露歌名再折叠。不拖动、位置固定。
/// 只在「歌曲」页显示(由 SongListView 挂载控制)。
struct MiniPlayerView: View {
    @EnvironmentObject var player: PlayerEngine
    let availableWidth: CGFloat
    let onTap: () -> Void

    @State private var expanded = false
    @State private var idleTask: Task<Void, Never>?

    var body: some View {
        if let track = player.currentTrack {
            MiniPlayerContent(player: player, progress: player.progress,
                              track: track, expanded: expanded,
                              onTap: handleTap,
                              onActivity: scheduleCollapse)
                // 折叠 96pt 靠左;展开占满可用宽减左右边距 = 居中
                .frame(width: expanded ? max(availableWidth - 24, 0) : 96,
                       height: expanded ? Theme.miniPlayerHeight : 52)
                .animation(.spring(response: 0.42, dampingFraction: 0.86),
                           value: expanded)
                .onAppear { expandTemporarily() }
                .onChange(of: player.currentTrack?.id) { _, _ in
                    // 切歌短暂展开露歌名,4 秒后自己折叠
                    expandTemporarily()
                }
                .onChange(of: player.fallbackStatus) { _, status in
                    // 换源中保持展开,让用户看见在找音源
                    if status != nil { expandTemporarily() }
                }
                .onReceive(NotificationCenter.default.publisher(
                    for: .miniPlayerCollapse)) { _ in
                    collapse()
                }
                .onDisappear { idleTask?.cancel() }
        }
    }

    private func handleTap() {
        if expanded {
            onTap() // 展开态点条身进播放页
        } else {
            expandTemporarily() // 点胶囊展开
        }
    }

    private func expandTemporarily() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            expanded = true
        }
        scheduleCollapse()
    }

    /// 闲置 4 秒自动折叠;点播放控制按钮会重新计时
    private func scheduleCollapse() {
        idleTask?.cancel()
        idleTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            collapse()
        }
    }

    private func collapse() {
        idleTask?.cancel()
        guard expanded else { return }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            expanded = false
        }
    }
}

private struct MiniPlayerContent: View {
    let player: PlayerEngine
    @ObservedObject var progress: PlayerProgress
    let track: Track
    let expanded: Bool
    let onTap: () -> Void
    let onActivity: () -> Void

    var body: some View {
        Group {
            if expanded {
                expandedContent
                    .transition(.opacity)
            } else {
                collapsedContent
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: expanded ? 16 : 26))
        .overlay(
            RoundedRectangle(cornerRadius: expanded ? 16 : 26)
                .stroke(Theme.separator, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    /// 折叠态:封面(外绕橙色进度环)+ 播放/暂停
    private var collapsedContent: some View {
        HStack(spacing: 8) {
            ZStack {
                CoverView(track: track, size: 36)
                Circle()
                    .stroke(Color(.label).opacity(0.12), lineWidth: 2)
                    .frame(width: 42, height: 42)
                Circle()
                    .trim(from: 0, to: progressFraction)
                    .stroke(Theme.accent,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 42, height: 42)
                    .rotationEffect(.degrees(-90))
                if progress.isBuffering {
                    ProgressView()
                        .frame(width: 16, height: 16)
                }
            }
            .frame(width: 44, height: 44)
            Button {
                player.togglePlayPause()
                onActivity()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
        }
        .padding(.horizontal, 8)
    }

    /// 展开态:封面+歌名歌手+三按钮+底部双进度线
    private var expandedContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                CoverView(track: track, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.displayTitle)
                        .font(.subheadline.bold())
                        .foregroundStyle(Color(.label))
                        .lineLimit(1)
                    // 换源兜底时副标题显示进度,让用户知道在努力找音源
                    Text(player.fallbackStatus ?? track.displayArtist)
                        .font(.caption)
                        .foregroundStyle(player.fallbackStatus != nil
                            ? Theme.accent : Color(.secondaryLabel))
                        .lineLimit(1)
                }
                Spacer()
                if progress.isBuffering {
                    ProgressView()
                        .frame(width: 20, height: 20)
                }
                Button {
                    player.previous()
                    onActivity()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.body)
                        .foregroundStyle(Color(.label))
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    player.togglePlayPause()
                    onActivity()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .foregroundStyle(Theme.accent)
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    player.next()
                    onActivity()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.body)
                        .foregroundStyle(Color(.label))
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            // 细进度线:浅橙=缓存下载进度,橙=播放进度
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color(.label).opacity(0.12))
                    if let cache = progress.cacheProgress {
                        Rectangle()
                            .fill(Theme.accent.opacity(0.35))
                            .frame(width: geo.size.width * CGFloat(min(max(cache, 0), 1)))
                    }
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: geo.size.width * progressFraction)
                }
            }
            .frame(height: 2)
        }
    }

    private var progressFraction: CGFloat {
        guard progress.duration > 0 else { return 0 }
        return min(max(CGFloat(progress.currentTime / progress.duration), 0), 1)
    }
}
