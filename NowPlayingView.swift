import SwiftUI

/// 全屏播放页(Poweramp 风格):封面模糊氛围底 + 大封面 + 音质徽章 +
/// 进度 + 大圆播放键 + 底部歌词/均衡器/队列
struct NowPlayingView: View {
    @EnvironmentObject var player: PlayerEngine

    var body: some View {
        NowPlayingContent(player: player, progress: player.progress)
    }
}

private struct NowPlayingContent: View {
    let player: PlayerEngine
    @ObservedObject var progress: PlayerProgress
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var showLyrics = false
    @State private var showEQ = false
    @State private var showQueue = false
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0

    var body: some View {
        ZStack {
            background
            VStack(spacing: 14) {
                // 顶栏:收起 + 队列计数
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                            .frame(width: 36, height: 36)
                            .background(Color(.label).opacity(0.08))
                            .clipShape(Circle())
                    }
                    Spacer()
                    if !player.queueTracks.isEmpty {
                        Text("\(player.queuePosition + 1) / \(player.queueTracks.count)")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                    if let track = player.currentTrack {
                        TrackActionsView(track: track, iconSize: 19)
                    }
                }

                if let track = player.currentTrack {
                    // 封面/歌词固定高度盒子:歌词再多也不会把进度条和控制区挤出屏幕
                    Group {
                        if showLyrics {
                            LyricsView(track: track, progress: progress)
                        } else {
                            CoverView(track: track, size: 300)
                                .shadow(color: .black.opacity(0.6), radius: 28, y: 12)
                                .onTapGesture { showLyrics = true }
                        }
                    }
                    .frame(height: 300)
                    .frame(maxWidth: .infinity)

                    // 歌名 / 歌手 / 音质徽章
                    VStack(spacing: 6) {
                        Text(track.displayTitle)
                            .font(.title2.bold())
                            .foregroundStyle(Color(.label))
                            .lineLimit(1)
                        Text(track.displayArtist)
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(1)
                        Text(track.displayAlbum)
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(1)
                        // 格式信息小标签排:音源 + 格式/位深采样率/
                        // 比特率/大小,能拿到多少显示多少
                        // 放得下居中一排,放不下横向滚动,不挤压
                        ViewThatFits(in: .horizontal) {
                            formatTagRow(track)
                            ScrollView(.horizontal, showsIndicators: false) {
                                formatTagRow(track)
                                    .padding(.horizontal, 2)
                            }
                        }
                        .frame(height: 22)
                    }
                    .frame(maxWidth: .infinity)

                    // 进度条:精致细条 + 时间两端对齐;云端歌显示缓存段
                    VStack(spacing: 8) {
                        ProgressBar(
                            value: scrubbing ? scrubTime : progress.currentTime,
                            duration: max(progress.duration, 1),
                            cacheFraction: progress.cacheProgress,
                            onScrub: { scrubbing = true; scrubTime = $0 },
                            onCommit: { scrubbing = false; player.seek(to: $0) }
                        )
                        if let status = streamStatusText {
                            HStack(spacing: 6) {
                                if progress.isBuffering {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                                Text(status)
                                    .font(.caption2)
                                    .foregroundStyle(Color(.secondaryLabel))
                            }
                            .transition(.opacity)
                        }
                    }
                    .layoutPriority(1)
                    .animation(.easeInOut(duration: 0.25), value: streamStatusText)

                    // 主控制:随机 / 上一首 / 大圆播放键 / 下一首 / 单曲循环
                    // 固定宽度居中排布,不用 Spacer 撑,五键完整显示不裁切
                    VStack(spacing: 2) {
                        HStack(spacing: 8) {
                            modeButton(icon: "shuffle", label: "随机",
                                       active: player.playMode == .shuffle) {
                                player.playMode = player.playMode == .shuffle ? .sequence : .shuffle
                            }
                            Button { player.previous() } label: {
                                Image(systemName: "backward.fill")
                                    .font(.title2)
                                    .foregroundStyle(Color(.label))
                                    .frame(width: 52, height: 52)
                            }
                            Button { player.togglePlayPause() } label: {
                                ZStack {
                                    Circle().fill(Theme.accent)
                                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.title)
                                        .foregroundStyle(Color.white)
                                        .offset(x: player.isPlaying ? 0 : 2)
                                }
                                .frame(width: 72, height: 72)
                                .shadow(color: Theme.accent.opacity(0.45), radius: 16, y: 6)
                            }
                            Button { player.next() } label: {
                                Image(systemName: "forward.fill")
                                    .font(.title2)
                                    .foregroundStyle(Color(.label))
                                    .frame(width: 52, height: 52)
                            }
                            modeButton(icon: "repeat.1", label: "单曲",
                                       active: player.playMode == .repeatOne) {
                                player.playMode = player.playMode == .repeatOne ? .sequence : .repeatOne
                            }
                        }
                        Text("播放模式：\(player.playMode.label)")
                            .font(.caption2)
                            .foregroundStyle(player.playMode == .sequence
                                ? Color(.secondaryLabel) : Theme.accent)
                    }
                    .layoutPriority(1)

                    // 底部小按钮:歌词 / 均衡器 / 队列
                    HStack(spacing: 44) {
                        bottomButton(title: "歌词", icon: "text.quote", active: showLyrics) {
                            showLyrics.toggle()
                        }
                        bottomButton(title: "均衡器", icon: "slider.vertical.3", active: false) {
                            showEQ = true
                        }
                        bottomButton(title: "队列", icon: "list.bullet", active: false) {
                            showQueue = true
                        }
                    }
                } else {
                    Spacer()
                    Text("没有正在播放的歌曲").foregroundStyle(Color(.secondaryLabel))
                    Spacer()
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 20)
        }
        .sheet(isPresented: $showEQ) {
            EQView().environmentObject(player)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $showQueue) {
            QueueView().environmentObject(player)
                .presentationDetents([.medium, .large])
        }
    }

    private func formatTagRow(_ track: Track) -> some View {
        HStack(spacing: 6) {
            formatTag(track.effectiveSource.label, accent: true)
            ForEach(formatTags(track), id: \.self) {
                formatTag($0, accent: false)
            }
        }
    }

    /// 格式标签文字:FLAC / 24bit/192kHz / 1411kbps / 38.2MB
    private func formatTags(_ track: Track) -> [String] {
        guard let info = track.formatInfo else {
            // 还没探到格式信息:退回音质文字去掉音源前缀
            let quality = track.qualityText
                .replacingOccurrences(
                    of: track.effectiveSource.label + " · ", with: "")
            return quality.isEmpty ? [] : [quality]
        }
        var tags: [String] = []
        if let format = info.format, !format.isEmpty {
            tags.append(format)
        }
        var depthRate: [String] = []
        if let depth = info.bitDepth, depth > 0 {
            depthRate.append("\(depth)bit")
        }
        if let rate = info.sampleRateHz, rate > 0 {
            let khz = Double(rate) / 1000
            depthRate.append(khz.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0fkHz", khz)
                : String(format: "%.1fkHz", khz))
        }
        if !depthRate.isEmpty {
            tags.append(depthRate.joined(separator: "/"))
        }
        if let kbps = info.bitrateKbps, kbps > 0 {
            tags.append("\(kbps)kbps")
        }
        if let channels = info.channels, channels > 2 {
            tags.append("\(channels)声道")
        }
        if let size = info.fileSizeBytes, size > 0 {
            let mb = Double(size) / 1_048_576
            let text = mb >= 1
                ? String(format: "%.1fMB", mb)
                : String(format: "%.0fKB", Double(size) / 1024)
            tags.append((info.fileSizeEstimated ? "约" : "") + text)
        }
        return tags
    }

    private func formatTag(_ text: String, accent: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(accent ? .bold : .medium))
            .foregroundStyle(accent ? Theme.accent
                             : Color(.secondaryLabel))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(accent ? Theme.accent.opacity(0.14)
                        : Color(.label).opacity(0.06))
            .overlay(
                Capsule().strokeBorder(
                    accent ? Theme.accent.opacity(0.25)
                           : Color(.label).opacity(0.08),
                    lineWidth: 0.5))
            .clipShape(Capsule())
    }

    /// 云端边下边播状态:换源中 / 缓冲中 / 缓存中 x%
    private var streamStatusText: String? {
        if let fallback = player.fallbackStatus {
            return fallback
        }
        if progress.isBuffering {
            if let cache = progress.cacheProgress {
                return "缓存中 \(Int(cache * 100))%,马上开播"
            }
            return "正在连接\(player.currentTrack?.effectiveSource.label ?? "")…"
        }
        if let cache = progress.cacheProgress {
            return "边播边缓存 \(Int(cache * 100))%"
        }
        return nil
    }

    private func modeButton(icon: String, label: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.body)
                Text(label).font(.caption2)
            }
            .foregroundStyle(active ? Theme.accent : Color(.secondaryLabel))
            .frame(width: 48, height: 52)
            .background(active ? Theme.accent.opacity(0.15) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func bottomButton(title: String, icon: String, active: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.body)
                Text(title).font(.caption2)
            }
            .foregroundStyle(active ? Theme.accent : Color(.secondaryLabel))
            .frame(width: 56)
        }
    }

    /// 封面模糊放大做氛围底;无封面用自适应渐变。
    /// 深色模式压黑蒙层,白天模式压白蒙层,文字都保持可读
    @ViewBuilder
    private var background: some View {
        if let track = player.currentTrack, let data = track.coverData,
           let image = CoverImageCache.image(data: data, key: track.id,
                                             maxPixel: 240) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .blur(radius: 60)
                .overlay(colorScheme == .dark
                    ? Color.black.opacity(0.55)
                    : Color.white.opacity(0.55))
                .ignoresSafeArea()
        } else {
            LinearGradient(
                colors: [Color(.secondarySystemBackground), Theme.background],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }
}

/// 精致进度条(Apple Music / Poweramp 式):
/// 4pt 圆角细条,橙色渐变已播段,半透明未播段,浅橙缓存段(云端歌),
/// 小圆点拖柄带阴影、拖动时放大且条加粗到 6pt;下方时间两端对齐。
/// 左右边距写死在组件内(24pt),任何机型不贴边不裁切。
struct ProgressBar: View {
    let value: Double
    let duration: Double
    var cacheFraction: Double? = nil
    var onScrub: (Double) -> Void
    var onCommit: (Double) -> Void
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                let width = geo.size.width
                let fraction = min(max(value / duration, 0), 1)
                let barHeight: CGFloat = dragging ? 6 : 4
                let handleSize: CGFloat = dragging ? 18 : 12
                ZStack(alignment: .leading) {
                    // 未播段
                    Capsule()
                        .fill(Color(.label).opacity(0.14))
                        .frame(height: barHeight)
                    // 缓存段(云端边下边播时显示下载到哪了)
                    if let cacheFraction {
                        Capsule()
                            .fill(Theme.accent.opacity(0.32))
                            .frame(width: max(width * CGFloat(min(max(cacheFraction, 0), 1)), barHeight),
                                   height: barHeight)
                    }
                    // 已播段:橙色微渐变
                    Capsule()
                        .fill(LinearGradient(
                            colors: [Color(red: 1.0, green: 0.62, blue: 0.05), Theme.accent],
                            startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(width * fraction, barHeight), height: barHeight)
                    // 拖柄:白圆点 + 橙边 + 柔和阴影
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(Theme.accent, lineWidth: 2))
                        .frame(width: handleSize, height: handleSize)
                        .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                        .offset(x: min(max(width * fraction - handleSize / 2, 0),
                                       max(width - handleSize, 0)))
                }
                .frame(height: 24)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            dragging = true
                            let f = min(max(gesture.location.x / width, 0), 1)
                            onScrub(f * duration)
                        }
                        .onEnded { gesture in
                            dragging = false
                            let f = min(max(gesture.location.x / width, 0), 1)
                            onCommit(f * duration)
                        }
                )
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: dragging)
            }
            .frame(height: 24)

            HStack {
                Text(formatTime(value))
                Spacer()
                Text("-\(formatTime(max(duration - value, 0)))")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(Color(.secondaryLabel))
        }
        .padding(.horizontal, 2)
    }
}

// MARK: - 播放队列

struct QueueView: View {
    @EnvironmentObject var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("播放模式", selection: $player.playMode) {
                    ForEach(PlayerEngine.PlayMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                List {
                ForEach(Array(player.queueTracks.enumerated()), id: \.element.id) { index, track in
                    TrackRow(track: track, isCurrent: index == player.queuePosition,
                                     isPlaying: player.isPlaying)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            player.playQueueItem(at: index)
                            dismiss()
                        }
                        .listRowBackground(
                            index == player.queuePosition
                                ? Theme.accent.opacity(0.12) : Color.clear
                        )
                        .listRowSeparatorTint(Theme.separator)
                }
                .onMove { source, destination in
                    player.moveQueue(from: source, to: destination)
                }
                .onDelete { offsets in
                    player.removeQueueItem(at: offsets)
                }
                }
                .listStyle(.plain)
            }
            .background(Theme.background)
            .navigationTitle("播放队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 歌词

struct LyricsView: View {
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var qobuz: QobuzDownloader
    let track: Track
    @ObservedObject var progress: PlayerProgress
    @State private var lines: [LyricLine] = []
    @State private var source: String?
    @State private var isLoading = true
    @State private var loadToken = 0

    var body: some View {
        Group {
            if lines.isEmpty {
                VStack(spacing: 12) {
                    if isLoading {
                        ProgressView()
                        Text("正在找歌词…")
                            .foregroundStyle(Color(.secondaryLabel))
                        Text("原音源 → LRCLIB → 网易云 → QQ")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                    } else {
                        Image(systemName: "text.quote")
                            .font(.largeTitle)
                            .foregroundStyle(Color(.secondaryLabel))
                        Text("没有找到歌词")
                            .foregroundStyle(Color(.secondaryLabel))
                        Text("六个来源都查过了;也可以把同名 .lrc 和歌曲一起导入")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                            .multilineTextAlignment(.center)
                        Button("重新找一次") { loadToken += 1 }
                            .buttonStyle(.bordered)
                            .tint(Theme.accent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 20) {
                            ForEach(Array(lines.enumerated()),
                                    id: \.element.id) { index, line in
                                Text(line.text.isEmpty ? "♪" : line.text)
                                    .font(isCurrent(index)
                                          ? .title3.bold() : .body)
                                    .multilineTextAlignment(.center)
                                    .foregroundStyle(isCurrent(index)
                                        ? Theme.accent
                                        : Color(.secondaryLabel))
                                    .scaleEffect(isCurrent(index)
                                                 ? 1.05 : 1.0)
                                    .id(index)
                                    .onTapGesture {
                                        if let t = line.time {
                                            player.seek(to: t)
                                        }
                                    }
                            }
                            if let source {
                                Text("歌词来源:\(source)")
                                    .font(.caption2)
                                    .foregroundStyle(
                                        Color(.tertiaryLabel))
                            }
                        }
                        .padding(.vertical, 120)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: currentIndex) { _, newIndex in
                        guard let newIndex else { return }
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .onAppear {
                        if let index = currentIndex {
                            proxy.scrollTo(index, anchor: .center)
                        }
                    }
                }
            }
        }
        .task(id: "\(track.id)|\(track.url.path)|\(loadToken)") {
            isLoading = true
            let resolved = await LyricsResolver.shared.resolve(
                track: track, qobuz: qobuz, force: loadToken > 0)
            guard !Task.isCancelled else { return }
            lines = resolved?.lines ?? []
            source = resolved?.source
            isLoading = false
        }
    }

    private var currentIndex: Int? {
        LyricsLoader.currentIndex(lines: lines, time: progress.currentTime)
    }

    private func isCurrent(_ index: Int) -> Bool {
        currentIndex == index
    }
}

// MARK: - 均衡器

struct EQView: View {
    @EnvironmentObject var player: PlayerEngine

    var body: some View {
        VStack(spacing: 20) {
            Text("均衡器")
                .font(.headline)
                .foregroundStyle(Color(.label))

            HStack(alignment: .bottom, spacing: 16) {
                ForEach(0..<5, id: \.self) { band in
                    VStack(spacing: 8) {
                        Text(String(format: "%+.0f", player.eqGains[band]))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(player.eqGains[band] == 0 ? Color(.secondaryLabel) : Theme.accent)
                        Slider(
                            value: Binding(
                                get: { Double(player.eqGains[band]) },
                                set: { player.setEQGain(band: band, gain: Float($0)) }
                            ),
                            in: -12...12,
                            step: 1,
                            label: { EmptyView() }
                        )
                        .rotationEffect(.degrees(-90))
                        .frame(width: 120, height: 30)
                        .tint(Theme.accent)
                        Text(frequencyText(PlayerEngine.eqFrequencies[band]))
                            .font(.caption2)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                    .frame(width: 52)
                }
            }
            .frame(height: 190)

            HStack(spacing: 8) {
                ForEach(PlayerEngine.eqPresets, id: \.name) { preset in
                    Button(preset.name) { player.applyEQPreset(preset.gains) }
                        .font(.caption)
                        .foregroundStyle(isActivePreset(preset.gains) ? Color.white : Color(.label))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(isActivePreset(preset.gains) ? Theme.accent : Color(.label).opacity(0.08))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }

    private func isActivePreset(_ gains: [Float]) -> Bool {
        player.eqGains == gains
    }

    private func frequencyText(_ hz: Float) -> String {
        hz >= 1000 ? String(format: "%.0fk", hz / 1000) : String(format: "%.0f", hz)
    }
}
