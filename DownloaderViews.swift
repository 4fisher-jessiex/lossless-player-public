import SwiftUI
import DownloaderKit

// 下载器相关界面(App 层):服务与下载逻辑在 DownloaderKit 模块,
// 这里只放 SwiftUI 视图,依赖播放器的 Theme / PlayerEngine 等界面层类型。

// MARK: - 来自 MultiSource.swift 的界面部分(模块拆分后留在 App 层)

// MARK: - 多音源搜索结果行

/// 网易云/QQ/酷狗搜索结果行:封面 + 歌名歌手 + 音质标签 + 下载按钮。
/// 点行边下边播(整区成队列),右侧按钮单独下载进库。
struct SourceTrackRow: View {
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var multi: MultiSourceStore
    let item: SourceTrack
    let onTap: () -> Void

    private var isCurrent: Bool { player.currentTrack?.id == item.id }

    var body: some View {
        HStack(spacing: 12) {
            RemoteCoverView(url: item.coverURL, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.subheadline)
                    .foregroundStyle(isCurrent ? Theme.accent : Color(.label))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                    .lineLimit(1)
            }
            Spacer()
            if isCurrent {
                EqualizerBars(isPlaying: player.isPlaying)
            }
            // 音质小标签(VIP 的标红提醒播不了的可能性)
            Text(item.qualityLabel)
                .font(.caption2.bold())
                .foregroundStyle(item.qualityLabel.contains("VIP")
                    ? Color.red : Theme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(.tertiarySystemFill))
                .clipShape(Capsule())
            Button {
                multi.downloadSingle(item.playerTrack)
            } label: {
                badge
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    private var subtitle: String {
        var parts = [item.displayArtist]
        if !item.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(item.displayAlbum) }
        var s = parts.joined(separator: " — ")
        if item.duration > 0 {
            s += " · " + formatTime(item.duration)
        }
        return s
    }

    @ViewBuilder
    private var badge: some View {
        if multi.isDownloaded(key: item.id) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(Color.green)
        } else {
            switch multi.queueState(key: item.id) {
            case .pending:
                Image(systemName: "clock")
                    .foregroundStyle(Color(.secondaryLabel))
            case .downloading:
                ProgressView()
                    .frame(width: 20, height: 20)
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Color.red)
            case .done, .none:
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
            }
        }
    }
}

// MARK: - 来自 Subsonic.swift 的界面部分(模块拆分后留在 App 层)

// MARK: - 设置页:私人服务器配置

struct SubsonicSettingsView: View {
    @EnvironmentObject var subsonic: SubsonicStore
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isTesting = false
    @State private var statusText: String?
    @State private var statusIsError = false
    @State private var showClearConfirm = false

    var body: some View {
        List {
            Section {
                TextField("服务器地址,如 http://100.x.x.x:4533", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                SecureField("密码", text: $password)
            } header: {
                Text("服务器")
            } footer: {
                Text("服务器跑 Navidrome 这类 Subsonic 协议的音乐服务。地址可以是局域网 IP、Tailscale 的 100.x 地址或域名。密码只存手机钥匙串,登录用 token 方式,密码本身不上网;但 http 是明文链路,建议走 Tailscale 组网或 https。")
            }

            Section {
                Button {
                    Task { await testAndSave() }
                } label: {
                    HStack(spacing: 8) {
                        if isTesting { ProgressView() }
                        Text(isTesting ? "正在连接…" : "测试连接并保存")
                            .foregroundStyle(Theme.accent)
                    }
                }
                .disabled(isTesting || address.isEmpty
                          || username.isEmpty || password.isEmpty)
                if let statusText {
                    Label(statusText,
                          systemImage: statusIsError
                            ? "exclamationmark.circle" : "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(statusIsError ? Color.red : Color.green)
                }
            }

            if subsonic.isConfigured {
                Section {
                    NavigationLink {
                        SubsonicLibraryView()
                    } label: {
                        Label("浏览服务器曲库", systemImage: "server.rack")
                            .foregroundStyle(Color(.label))
                    }
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("断开并清除配置", systemImage: "xmark.circle")
                    }
                } footer: {
                    Text("清除后首页搜索不再搜私人服务器,已经下载进音乐库的歌不受影响。")
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .background(Theme.background)
        .navigationTitle("私人服务器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let config = subsonic.config {
                address = config.baseURL
                username = config.username
                password = config.password
            }
            if let info = subsonic.serverInfo {
                statusText = "已连接:\(info)"
                statusIsError = false
            }
        }
        .confirmationDialog("断开私人服务器?", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("断开并清除", role: .destructive) {
                subsonic.clear()
                address = ""
                username = ""
                password = ""
                statusText = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("地址、用户名、密码会从钥匙串删掉。")
        }
    }

    @MainActor
    private func testAndSave() async {
        isTesting = true
        statusText = nil
        let config = SubsonicConfig(
            baseURL: SubsonicConfig.normalize(address),
            username: username.trimmingCharacters(in: .whitespaces),
            password: password)
        do {
            let info = try await SubsonicService.ping(config: config)
            subsonic.save(config, serverInfo: info)
            address = config.baseURL
            statusText = "连接成功:\(info),已保存"
            statusIsError = false
        } catch let error as SubsonicError {
            statusText = error.userMessage
            statusIsError = true
        } catch {
            statusText = "连接失败:\(error.localizedDescription)"
            statusIsError = true
        }
        isTesting = false
    }
}

// MARK: - 浏览曲库(专辑/歌手)

struct SubsonicLibraryView: View {
    @EnvironmentObject var player: PlayerEngine
    @State private var tab = 0 // 0 最新 1 随机 2 全部专辑 3 歌手
    @State private var albums: [SubsonicService.Album] = []
    @State private var artists: [SubsonicService.Artist] = []
    @State private var isLoading = false
    @State private var errorText: String?

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        VStack(spacing: 0) {
            Picker("浏览方式", selection: $tab) {
                Text("最新").tag(0)
                Text("随机").tag(1)
                Text("专辑").tag(2)
                Text("歌手").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            content
        }
        .background(Theme.background)
        .navigationTitle("私人服务器")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: tab) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && albums.isEmpty && artists.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在读取服务器曲库…")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText {
            VStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.largeTitle)
                    .foregroundStyle(Color(.secondaryLabel))
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(Color(.label))
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tab == 3 {
            artistList
        } else if albums.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "music.note")
                    .font(.largeTitle)
                    .foregroundStyle(Color(.secondaryLabel))
                Text("服务器里还没有专辑")
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                Text("把歌放进服务器的音乐文件夹,等它扫描完下拉刷新。")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            albumGrid
        }
    }

    private var albumGrid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(albums) { album in
                    NavigationLink {
                        SubsonicAlbumView(album: album)
                    } label: {
                        SubsonicAlbumCell(album: album)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            MiniPlayerSpacer()
        }
        .refreshable { await load() }
    }

    private var artistList: some View {
        List {
            ForEach(artists) { artist in
                NavigationLink {
                    SubsonicArtistView(artist: artist)
                } label: {
                    HStack(spacing: 12) {
                        RemoteCoverView(url: artist.coverURL, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artist.name)
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                            Text("\(artist.albumCount) 张专辑")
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
        .refreshable { await load() }
    }

    @MainActor
    private func load() async {
        isLoading = true
        errorText = nil
        do {
            switch tab {
            case 0: albums = try await SubsonicService.albums(type: "newest")
            case 1: albums = try await SubsonicService.albums(type: "random")
            case 2:
                albums = try await SubsonicService.albums(
                    type: "alphabeticalByName", size: 500)
            default: artists = try await SubsonicService.artists()
            }
        } catch let error as SubsonicError {
            errorText = error.userMessage
        } catch {
            errorText = "读取失败:\(error.localizedDescription)"
        }
        isLoading = false
    }
}

struct SubsonicAlbumCell: View {
    let album: SubsonicService.Album

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RemoteCoverView(url: album.coverURL, size: 150)
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
            Text(album.name)
                .font(.subheadline.bold())
                .foregroundStyle(Color(.label))
                .lineLimit(1)
            Text(album.artist
                 + (album.year > 0 ? " · \(album.year)" : "")
                 + " · \(album.songCount) 首")
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
                .lineLimit(1)
        }
    }
}

struct SubsonicArtistView: View {
    let artist: SubsonicService.Artist
    @State private var albums: [SubsonicService.Album] = []
    @State private var isLoading = false
    @State private var errorText: String?

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        ScrollView {
            if isLoading && albums.isEmpty {
                ProgressView()
                    .padding(.vertical, 40)
            } else if let errorText {
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(Color(.secondaryLabel))
                    .multilineTextAlignment(.center)
                    .padding(24)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(albums) { album in
                        NavigationLink {
                            SubsonicAlbumView(album: album)
                        } label: {
                            SubsonicAlbumCell(album: album)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            MiniPlayerSpacer()
        }
        .background(Theme.background)
        .navigationTitle(artist.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            do {
                albums = try await SubsonicService.artistAlbums(
                    artistId: artist.id)
            } catch let error as SubsonicError {
                errorText = error.userMessage
            } catch {
                errorText = "读取失败:\(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}

struct SubsonicAlbumView: View {
    @EnvironmentObject var player: PlayerEngine
    let album: SubsonicService.Album
    @State private var songs: [SourceTrack] = []
    @State private var isLoading = false
    @State private var errorText: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    RemoteCoverView(url: album.coverURL, size: 84)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(album.name)
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                            .lineLimit(2)
                        Text(album.artist
                             + (album.year > 0 ? " · \(album.year)" : ""))
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(1)
                        Text("\(songs.count) 首 · 私人服务器")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
                Button {
                    play(from: 0)
                } label: {
                    Label("播放整张", systemImage: "play.circle.fill")
                        .font(.body.bold())
                        .foregroundStyle(Theme.accent)
                }
                .disabled(songs.isEmpty)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if isLoading && songs.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取曲目…")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if let errorText {
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(Color(.secondaryLabel))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, item in
                    SourceTrackRow(item: item) {
                        play(from: index)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(Theme.separator)
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            do {
                songs = try await SubsonicService.albumSongs(albumId: album.id)
            } catch let error as SubsonicError {
                errorText = error.userMessage
            } catch {
                errorText = "读取失败:\(error.localizedDescription)"
            }
            isLoading = false
        }
    }

    private func play(from index: Int) {
        guard songs.indices.contains(index) else { return }
        let queue = songs.map { $0.playerTrack }
        player.play(track: songs[index].playerTrack, in: queue)
    }
}

// MARK: - 来自 QQMusicLogin.swift 的界面部分(模块拆分后留在 App 层)

// MARK: - 扫码登录界面(顶部切换微信/QQ,默认微信)

struct QQLoginView: View {
    /// 登录结果回调:设置页据此弹成功/失败/过期提示条
    var onResult: ((String, LoginToastKind) -> Void)? = nil
    @EnvironmentObject var qq: QQMusicStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QQQRLoginModel()
    /// Picker 只绑本地状态,切换动作在 onChange 里做,
    /// 避免 Picker set 同步改 model 的 @Published 导致视图更新重入。
    @State private var selectedMethod: QQLoginMethod = .wechat

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                // 微信扫码 / QQ扫码 切换,切了就换二维码、停另一条轮询
                Picker("扫码方式", selection: $selectedMethod) {
                    ForEach(QQLoginMethod.allCases) { method in
                        Text(method.label).tag(method)
                    }
                }
                .pickerStyle(.segmented)

                Spacer()
                if qq.isLoggedIn, model.status == .success {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(Theme.accent)
                    Text("已登录 \(qq.displayName)")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("\(qq.loginMethodText) · QQ 音乐 VIP 歌现在可以播了,音质优先 FLAC。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                } else {
                    qrCard
                    Text(model.status.text(method: model.method))
                        .font(.subheadline)
                        .foregroundStyle(statusColor)
                        .multilineTextAlignment(.center)
                    if case .failed = model.status {
                        Button("重新生成二维码") { model.start() }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                    }
                }
                Spacer()
                Text("机型固定为 iPhone 16 Pro · 登录态只存本机钥匙串")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationTitle("QQ 音乐扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                selectedMethod = model.method
                if !qq.isLoggedIn { model.start() }
            }
            .onChange(of: selectedMethod) { _, newValue in
                model.switchMethod(newValue)
            }
            .onDisappear { model.stop() }
            .onChange(of: model.status) { _, newValue in
                switch newValue {
                case .success:
                    // 先把成功提示交给设置页,弹窗关掉后立刻能看到
                    onResult?("QQ 音乐登录成功(\(model.method.label))· VIP 歌可播",
                              .success)
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        dismiss()
                    }
                case .failed(let message):
                    onResult?("QQ 音乐登录失败:\(message)", .failure)
                case .expired:
                    onResult?("QQ 音乐二维码已过期,正在自动刷新…", .warning)
                default:
                    break
                }
            }
        }
    }

    /// 状态文案颜色:失败标红、过期标橙,其余次级色,不静默
    private var statusColor: Color {
        switch model.status {
        case .failed: return Color.red
        case .expired: return Theme.accent
        default: return Color(.secondaryLabel)
        }
    }

    private var qrCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.12), radius: 12, y: 4)
            if let image = model.qrImage {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .opacity(model.status == .expired ? 0.35 : 1)
            } else {
                ProgressView()
            }
            if model.status == .scanned || model.status == .exchanging {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.black.opacity(0.45))
                VStack(spacing: 8) {
                    Image(systemName: "iphone.gen3")
                        .font(.largeTitle)
                        .foregroundStyle(Color.white)
                    Text(model.status == .scanned ? "已扫码" : "登录中")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                }
            }
        }
        .frame(width: 260, height: 260)
    }
}

// MARK: - 来自 NetEaseLogin.swift 的界面部分(模块拆分后留在 App 层)

// MARK: - 扫码登录界面

struct NetEaseLoginView: View {
    /// 登录结果回调:设置页据此弹成功/失败/过期提示条
    var onResult: ((String, LoginToastKind) -> Void)? = nil
    @EnvironmentObject var netease: NetEaseStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = NetEaseQRLoginModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                if netease.isLoggedIn, model.status == .success {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(Theme.accent)
                    Text("已登录 \(netease.displayName)")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("网易云 VIP 歌现在可以播了,音质优先无损/Hi-Res。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                } else {
                    qrCard
                    Text(model.status.text)
                        .font(.subheadline)
                        .foregroundStyle(statusColor)
                        .multilineTextAlignment(.center)
                    if case .failed = model.status {
                        Button("重新生成二维码") { model.start() }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                    }
                }
                Spacer()
                Text("机型固定为 iPhone 16 Pro · 登录态只存本机钥匙串")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationTitle("网易云扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if !netease.isLoggedIn { model.start() }
            }
            .onDisappear { model.stop() }
            .onChange(of: model.status) { _, newValue in
                switch newValue {
                case .success:
                    // 先把成功提示交给设置页,弹窗关掉后立刻能看到
                    let name = netease.nickname.isEmpty
                        ? "" : " · \(netease.nickname)"
                    onResult?("网易云登录成功\(name)· VIP 歌可播", .success)
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        dismiss()
                    }
                case .failed(let message):
                    onResult?("网易云登录失败:\(message)", .failure)
                case .expired:
                    onResult?("网易云二维码已过期,正在自动刷新…", .warning)
                default:
                    break
                }
            }
        }
    }

    /// 状态文案颜色:失败标红、过期标橙,其余次级色,不静默
    private var statusColor: Color {
        switch model.status {
        case .failed: return Color.red
        case .expired: return Theme.accent
        default: return Color(.secondaryLabel)
        }
    }

    private var qrCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.12), radius: 12, y: 4)
            if let image = model.qrImage {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .opacity(model.status == .expired ? 0.35 : 1)
            } else {
                ProgressView()
            }
            if case .scanned = model.status {
                overlay(icon: "iphone.gen3", text: "已扫码")
            } else if model.status == .exchanging {
                overlay(icon: "iphone.gen3", text: "登录中")
            }
        }
        .frame(width: 260, height: 260)
    }

    private func overlay(icon: String, text: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(0.45))
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.largeTitle)
                    .foregroundStyle(Color.white)
                Text(text)
                    .font(.headline)
                    .foregroundStyle(Color.white)
            }
        }
    }
}

// MARK: - 清单同步(私人服务器):导入清单,自动或手动逐首下载

struct DownloadListView: View {
    @EnvironmentObject var downloadList: DownloadListStore
    @EnvironmentObject var multi: MultiSourceStore
    @EnvironmentObject var library: LibraryManager
    @EnvironmentObject var subsonic: SubsonicStore
    @State private var pasteText = ""
    @State private var showImporter = false
    @State private var message: String?

    private var localKeys: Set<String> {
        var keys = Set<String>()
        for track in library.tracks {
            keys.insert(DownloadListStore.normalize(track.title)
                        + "|" + DownloadListStore.normalize(track.artist))
            keys.insert(DownloadListStore.normalize(track.title) + "|")
        }
        return keys
    }

    var body: some View {
        List {
            Section {
                Toggle("导入清单后自动下载", isOn: $downloadList.autoDownload)
                Button {
                    Task {
                        await downloadList.processAll(
                            multi: multi, localKeys: localKeys)
                        await library.rescan()
                    }
                } label: {
                    Label(downloadList.isProcessing ? "正在按清单下载…" : "全部下载(自动)",
                          systemImage: "arrow.down.circle")
                }
                .disabled(downloadList.isProcessing || downloadList.items.isEmpty
                          || !subsonic.isConfigured)
                Button {
                    showImporter = true
                } label: {
                    Label("导入清单", systemImage: "list.bullet.rectangle")
                }
            } header: {
                Text("清单同步")
            } footer: {
                Text(subsonic.isConfigured
                     ? "清单每行一首,格式「歌名 - 歌手」或只有歌名。自动模式按顺序逐首在你的私人服务器曲库里匹配并下载进音乐库,本地已有的自动跳过;也可以点每行右侧按钮手动只下那一首。"
                     : "先在设置里配置私人服务器(Navidrome 等),清单才能同步下载。")
            }

            if !downloadList.items.isEmpty {
                Section {
                    ForEach(downloadList.items) { item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .foregroundStyle(Color(.label))
                                    .lineLimit(1)
                                Text(item.artist.isEmpty ? item.status.label
                                     : "\(item.artist) · \(item.status.label)")
                                    .font(.caption)
                                    .foregroundStyle(Color(.secondaryLabel))
                                    .lineLimit(1)
                            }
                            Spacer()
                            if item.status == .working {
                                ProgressView()
                            } else if item.status == .done || item.status == .local {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accent)
                            } else {
                                Button {
                                    Task {
                                        await downloadList.processOne(
                                            itemId: item.id, multi: multi,
                                            localKeys: localKeys)
                                        await library.rescan()
                                    }
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                        .font(.title3)
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                                .disabled(!subsonic.isConfigured)
                            }
                        }
                    }
                    .onDelete { downloadList.remove(at: $0) }
                } header: {
                    Text("清单(\(downloadList.items.count) 首)")
                } footer: {
                    HStack {
                        Button("清除已完成") { downloadList.clearFinished() }
                        Spacer()
                        Button("清空清单", role: .destructive) {
                            downloadList.clearAll()
                        }
                    }
                    .font(.caption)
                }
            }
        }
        .navigationTitle("清单下载")
        .sheet(isPresented: $showImporter) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 12) {
                    Text("粘贴清单,每行一首:「歌名 - 歌手」或只有歌名,带编号也行。")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                    TextEditor(text: $pasteText)
                        .font(.body)
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .stroke(Color(.separator)))
                    if let message {
                        Text(message).font(.caption)
                            .foregroundStyle(Theme.accent)
                    }
                    Spacer()
                }
                .padding()
                .navigationTitle("导入清单")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showImporter = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入") {
                            let added = downloadList.importText(pasteText)
                            pasteText = ""
                            showImporter = false
                            message = nil
                            if downloadList.autoDownload, added > 0 {
                                Task {
                                    await downloadList.processAll(
                                        multi: multi, localKeys: localKeys)
                                    await library.rescan()
                                }
                            }
                        }
                        .disabled(pasteText.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
