import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// 播放引擎:
/// - 本地文件:AVAudioEngine + AVAudioPlayerNode + 5 段均衡器,FLAC 24/192 系统解码
/// - Qobuz 云端曲目:AVPlayer 播 getFileUrl 的 FLAC 流(iOS 原生支持 FLAC
///   编解码 + 渐进式 HTTP),同时让 QobuzDownloader 把文件下载缓存进音乐库;
///   下完在当前位置无缝切回本地文件(均衡器恢复)。流播起不来(格式/网络)
///   就降级:等缓存下完再播本地,界面显示「缓存中 x%」。
/// 队列可混排本地歌和云端歌;下一首是云端歌时会提前预缓存。
/// 播放进度单独一个发布对象:currentTime 每 0.1 秒变一次,
/// 如果挂在 PlayerEngine 上,所有观察 player 的视图(整个首页!)
/// 都会跟着每秒重渲染 10 次,滚动直接掉帧。
/// 现在只有迷你条和播放页观察 progress,首页不受影响。
@MainActor
final class PlayerProgress: ObservableObject {
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var cacheProgress: Double?
    @Published var isBuffering = false
}

/// 边缓存边播的资源加载器:AVPlayer 向自定义 scheme 要数据,
/// 这里从增长中的拼接文件(.part)喂已拼好的字节;还没拼到的
/// 请求先挂起,下载写盘通知后继续喂,播到未缓存处自然等待
/// (timeControl=waiting),拼完后按真实总长收尾。
/// contentLength 必须报正数全长(真实总长或估算)+ 随机访问:
/// 实机证明报未知长度 0 + 顺序读会被 AVPlayer 直接拒绝
/// (首喂 2B 立刻 item failed -11849),Qobuz/Deezer/Tidal
/// 抽帧 FLAC 全中招,直到下完报真实长度才出声。
/// seek 到未缓存处同样挂起等拼到。
final class ProgressiveResourceLoader: NSObject,
    AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "progressive-cache"
    private let feed: ProgressiveFeed
    private let lock = NSLock()
    private let serveLock = NSLock() // 防写盘通知与请求回调并发重复喂/收尾
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var requestLogCount = 0
    private var servedBytes: Int64 = 0

    init(feed: ProgressiveFeed) {
        self.feed = feed
        super.init()
        feed.observe { [weak self] in self?.servePending() }
    }

    var assetURL: URL {
        URL(string: "\(Self.scheme)://track/audio.\(feed.ext)")!
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource
            loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            // UTI 必须与实际字节一致:FLAC 是 org.xiph.flac,
            // MP3 public.mp3,M4A com.apple.m4a-audio
            // (feed.contentType 按 ext 映射,Tidal 抽帧后 ext=flac)。
            info.contentType = feed.contentType
            // 未下完也报全长+随机访问:真实总长优先
            // (Qobuz/Deezer 响应头已修正估算),否则估算
            // (Tidal 抽帧 FLAC/私人服务器)。报 0+顺序读
            // 实机直接 -11849,别再改回去。估算偏大时
            // AVPlayer 要尾部数据就挂起等写盘/下完收尾,
            // FLAC 帧自同步,不靠尾部索引起播。
            info.isByteRangeAccessSupported = true
            info.contentLength = feed.reportedContentLength
        }
        lock.withLock {
            pending.append(loadingRequest)
            requestLogCount += 1
            if requestLogCount <= 20 {
                let offset = loadingRequest.dataRequest?.requestedOffset ?? -1
                let length = loadingRequest.dataRequest?.requestedLength ?? -1
                AppLog.log("AVPlayer", "边播 loader 请求#\(requestLogCount) offset=\(offset) len=\(length) 已写=\(feed.writtenBytes)B 阈值=\(feed.readyThreshold)B 完成=\(feed.isFinished ? "是" : "否")")
            }
        }
        servePending()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        lock.withLock {
            pending.removeAll { $0 === loadingRequest }
        }
    }

    private func servePending() {
        serveLock.lock()
        defer { serveLock.unlock() }
        let requests = lock.withLock { pending }
        for request in requests {
            if feed.isFailed {
                finish(request, error: true)
                continue
            }
            guard let dataRequest = request.dataRequest else {
                finish(request, error: false)
                continue
            }
            // 还剩多少没喂:全量请求(requestsAllDataToEndOfResource
            // 或 requestedLength 超大)按无上限处理,只在下完
            // 且喂到文件尾时 finish;定长请求喂满才 finish。
            // 没喂满绝不 finish,增量 respond 后挂起,
            // 等下次写盘通知继续喂同一请求。
            let allToEnd = dataRequest.requestsAllDataToEndOfResource
            var remaining: Int64 = allToEnd
                ? Int64.max
                : Int64(dataRequest.requestedLength)
                    - (dataRequest.currentOffset
                       - dataRequest.requestedOffset)
            if remaining <= 0 {
                finish(request, error: false)
                continue
            }
            var offset = dataRequest.currentOffset
            while remaining > 0 {
                // 已被 AVPlayer 取消的请求不再喂/收尾
                guard lock.withLock({
                    pending.contains { $0 === request }
                }) else { break }
                // 单次 respond 封顶 1MB:已写很多时分块喂,
                // 不整段读进内存;offset 本地推进,不依赖
                // currentOffset 同步更新
                let chunk = Int(min(remaining, 1_048_576))
                guard let data = feed.read(offset: offset,
                                           length: chunk),
                      !data.isEmpty else { break }
                if servedBytes == 0 {
                    AppLog.log("AVPlayer", "边播 loader 首喂 \(data.count)B offset=\(offset) 全长=\(feed.reportedContentLength)B type=\(feed.contentType)")
                }
                servedBytes += Int64(data.count)
                dataRequest.respond(with: data)
                offset += Int64(data.count)
                remaining -= Int64(data.count)
                if data.count < chunk { break } // 已喂到写盘前沿
            }
            if remaining <= 0 {
                finish(request, error: false)
            } else if feed.isFinished, offset >= feed.writtenBytes {
                // 下完了且喂到真实文件尾(估算全长偏大时
                // 请求会超出实际尾部):收尾,不再挂起
                finish(request, error: false)
            }
            // 还没写到请求处:挂起等待写盘通知,不 finish
        }
    }

    private func finish(_ request: AVAssetResourceLoadingRequest,
                        error: Bool) {
        // 只收尾一次:已被取消/收尾过的请求不再 finishLoading
        let removed = lock.withLock { () -> Bool in
            let before = pending.count
            pending.removeAll { $0 === request }
            return pending.count < before
        }
        guard removed else { return }
        if error {
            request.finishLoading(with: NSError(
                domain: "ProgressiveCache", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "缓存拼接失败"]))
        } else {
            request.finishLoading()
        }
    }
}

@MainActor
final class PlayerEngine: NSObject, ObservableObject {
    @Published var currentTrack: Track?
    @Published var isPlaying = false
    /// 进度/缓冲状态(迷你条、播放页观察它;首页不观察,免得滚动掉帧)
    let progress = PlayerProgress()
    // 下面四个是引擎内部状态,改动时同步到 progress 发布;
    // 本身不 @Published,免得带动整个界面重渲染
    var currentTime: TimeInterval = 0 {
        didSet { progress.currentTime = currentTime }
    }
    var duration: TimeInterval = 0 {
        didSet { progress.duration = duration }
    }
    /// 云端曲目正在连接/缓冲(还没出声)
    var isBuffering = false {
        didSet { progress.isBuffering = isBuffering }
    }
    /// 当前云端曲目的缓存下载进度 0~1;nil = 没在缓存(本地歌或已下完)
    var cacheProgress: Double? {
        didSet { progress.cacheProgress = cacheProgress }
    }
    /// 换源兜底提示,如「私人服务器播不了,正在换 Qobuz…」;nil = 没在换源
    @Published var fallbackStatus: String?
    /// 播放模式:顺序(列表循环)/随机/单曲循环,持久保存
    enum PlayMode: String, CaseIterable {
        case sequence, shuffle, repeatOne
        var label: String {
            switch self {
            case .sequence: return "顺序"
            case .shuffle: return "随机"
            case .repeatOne: return "单曲循环"
            }
        }
    }
    @Published var playMode: PlayMode = .sequence {
        didSet {
            UserDefaults.standard.set(playMode.rawValue, forKey: "playMode")
            if oldValue != playMode {
                plannedNextIndex = nil
                plannedNextTrackId = nil
                clearPreparedNext()
                precacheRequestedTrackId = nil
                precacheNext()
            }
        }
    }
    var shuffle: Bool { playMode == .shuffle }
    var repeatMode: RepeatMode { playMode == .repeatOne ? .one : .all }
    @Published var eqGains: [Float] = [0, 0, 0, 0, 0] // 5 段增益 dB
    @Published var errorMessage: String? // 格式不支持等提示
    @Published private(set) var queueTracks: [Track] = [] // 播放队列(供队列页展示)
    @Published private(set) var queuePosition: Int = 0

    /// Qobuz 层(App 启动时注入):解析流地址、下载缓存、查本地文件
    weak var qobuz: QobuzDownloader?
    /// 私人服务器下载/缓存层(App 启动时注入):同上
    weak var multi: MultiSourceStore?

    /// 边听模式(设置存在 Qobuz 层,私人服务器共用同一设置)
    private var streamMode: StreamCacheMode { qobuz?.streamMode ?? .cache }

    static let eqFrequencies: [Float] = [60, 230, 910, 3600, 14000]
    static let eqPresets: [(name: String, gains: [Float])] = [
        ("平直", [0, 0, 0, 0, 0]),
        ("流行", [3, 1, -1, 2, 4]),
        ("摇滚", [5, 3, -1, 3, 5]),
        ("古典", [4, 2, 0, 2, 4]),
        ("低音增强", [7, 5, 1, 0, 0]),
        ("人声", [-2, 0, 4, 4, 1]),
    ]

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 5)

    private var queue: [Track] = []
    private var queueIndex = 0
    private var audioFile: AVAudioFile?
    private var startFrame: AVAudioFramePosition = 0
    private var generation = 0 // 防止 seek/切歌后旧的完成回调误触发下一首
    private var consecutiveFailures = 0 // 连续播不了的曲目数,防止全队列损坏时递归爆栈
    private var progressTimer: Timer?
    private var anchorPosition: TimeInterval = 0 // 锚点位置(秒)
    private var anchorDate: Date? // 锚点墙钟时刻;暂停时 nil
    private var playHistory: [Track.ID] = [] // 随机模式上一首用
    private var wasPlayingBeforeInterruption = false

    // 云端流播状态
    private var streamPlayer: AVPlayer?
    private var streamItem: AVPlayerItem?
    /// 边缓存边播的资源加载器(强引用,asset 只弱引用 delegate)
    private var progressiveLoader: ProgressiveResourceLoader?
    /// 已拼到 5% 但流播抢先在试的 feed:流失败时立刻接上边播
    private var pendingProgressiveFeed: ProgressiveFeed?
    /// 当前是否在边拼边播(DASH/HLS 拼到 5% 起播)
    private var isProgressive = false
    private var streamStatusObservation: NSKeyValueObservation?
    private var streamTimeControlObservation: NSKeyValueObservation?
    private var streamEndObserver: NSObjectProtocol?
    private var streamStartedAt: Date? // 流播开始时刻,超时没出声就降级等缓存
    private var streamDidStartPlaying = false
    private var waitingForCache = false // 流播失败,等缓存下完播本地
    private var cacheFailed = false // 本次尝试缓存已失败(等流播结果定夺)
    // 换源兜底链:attempt 每换一家音源 +1,失败信号只认当前 attempt,
    // 缓存失败/流失败/超时先后都来也只触发一次换源
    private var attemptCounter = 0
    private var lastFailedAttempt = -1
    private var triedSources: Set<TrackSource> = [] // 这首歌已经试过的音源
    private var userPausedWhileBuffering = false
    /// 正在边播的 feed(无声超时重启一次用)
    private var activeProgressiveFeed: ProgressiveFeed?
    private var progressiveRestarted = false
    /// 边播 item 失败冷却:实机 loader 被拒时 tick 每 0.1 秒
    /// 重启一个新 item、立刻再失败,刷满日志还抢 CPU。
    /// 失败后先等 2 秒、再等 5 秒重试(期间缓存继续下,
    /// 数据更多),3 次还失败就不再边播,等下完切本地。
    private var progressiveFailureCount = 0
    private var progressiveRetryAfter = Date.distantPast
    private var lastProgressivePollLog = Date.distantPast
    // 无缝衔接:预定下一首(随机模式也提前定好)+ 预加载好的
    // AVPlayerItem/本地文件,切歌时直接换,不等取流/缓存
    private var plannedNextIndex: Int?
    private var plannedNextTrackId: String?
    private var preparedNextTrackId: String?
    private var preparedNextItem: AVPlayerItem?
    private var preparedNextLoader: ProgressiveResourceLoader?
    private var preparedNextFeed: ProgressiveFeed?
    private var preparedNextFormat: AudioFormatInfo?
    private var preparedLocalTrackId: String?
    private var preparedLocalFile: AVAudioFile?
    private var preparingNextId: String?
    private var lastPrepareCheck = Date.distantPast
    /// 已为哪首下一首发过预缓存请求(防 tick 反复入队/挂回调);
    /// 切歌/改队列/改模式时清掉重新评估
    private var precacheRequestedTrackId: String?
    private var precacheDeferredLoggedTrackId: String?

    private var isStreaming: Bool { streamPlayer != nil }

    override init() {
        super.init()
        setupAudioSession()
        setupEngine()
        setupRemoteCommands()
        observeInterruptions()
        loadEQ()
        if let raw = UserDefaults.standard.string(forKey: "playMode"),
           let mode = PlayMode(rawValue: raw) {
            playMode = mode
        }
    }

    // MARK: - 初始化

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    private func setupEngine() {
        engine.attach(playerNode)
        engine.attach(eq)
        for (i, band) in eq.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = Self.eqFrequencies[i]
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = false
        }
        engine.connect(playerNode, to: eq, format: nil)
        engine.connect(eq, to: engine.mainMixerNode, format: nil)
        engine.prepare()
    }

    private func observeInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                switch type {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    if self.isPlaying { self.pause() }
                case .ended:
                    try? AVAudioSession.sharedInstance().setActive(true)
                    if self.wasPlayingBeforeInterruption { self.resume() }
                @unknown default:
                    break
                }
            }
        }
    }

    // MARK: - 播放控制

    func play(track: Track, in list: [Track]) {
        playHistory = []
        clearPreparedNext()
        plannedNextIndex = nil
        plannedNextTrackId = nil
        queue = list
        queueIndex = list.firstIndex(of: track) ?? 0
        startCurrent()
    }

    /// 从队列页点选某一首(保持原队列)
    func playQueueItem(at index: Int) {
        guard queue.indices.contains(index) else { return }
        pushHistory()
        queueIndex = index
        startCurrent()
    }

    private func pushHistory() {
        guard let current = currentTrack else { return }
        if playHistory.last != current.id { playHistory.append(current.id) }
        if playHistory.count > 100 { playHistory.removeFirst(playHistory.count - 100) }
    }

    // MARK: - 队列编辑(拖拽排序/移除,不删文件)

    func moveQueue(from source: IndexSet, to destination: Int) {
        let currentID = currentTrack?.id
        queue.move(fromOffsets: source, toOffset: destination)
        if let currentID, let idx = queue.firstIndex(where: { $0.id == currentID }) {
            queueIndex = idx
        }
        queueTracks = queue
        queuePosition = queueIndex
        clearPreparedNext()
        plannedNextIndex = nil
        plannedNextTrackId = nil
        precacheRequestedTrackId = nil
        precacheNext()
    }

    func removeQueueItem(at offsets: IndexSet) {
        let removingCurrent = offsets.contains(queueIndex)
        let currentID = currentTrack?.id
        queue.remove(atOffsets: offsets)
        queueTracks = queue
        if queue.isEmpty {
            queueIndex = 0
            queuePosition = 0
            currentTrack = nil
            stop()
            return
        }
        if removingCurrent {
            queueIndex = min(queueIndex, queue.count - 1)
            startCurrent()
        } else if let currentID, let idx = queue.firstIndex(where: { $0.id == currentID }) {
            queueIndex = idx
            queuePosition = idx
            clearPreparedNext()
            plannedNextIndex = nil
            plannedNextTrackId = nil
            precacheRequestedTrackId = nil
            precacheNext()
        }
    }

    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    func pause() {
        if isBuffering && !isPlaying {
            // 还没出声就按暂停:记住,流/缓存就绪后不要自动出声
            userPausedWhileBuffering = true
            return
        }
        tick() // 先把当前位置定格
        anchorPosition = currentTime
        anchorDate = nil
        if let streamPlayer {
            streamPlayer.pause()
        } else {
            playerNode.pause()
        }
        isPlaying = false
        stopTimer()
        updateNowPlaying()
    }

    func resume() {
        guard currentTrack != nil else { return }
        userPausedWhileBuffering = false
        if isBuffering && !isStreaming && !waitingForCache {
            return // 还在解析/匹配,等它就绪自动播
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        if let streamPlayer {
            streamPlayer.play()
        } else if waitingForCache {
            return // 等缓存下完自动播
        } else {
            if !engine.isRunning { try? engine.start() }
            playerNode.play()
        }
        isPlaying = true
        anchorPosition = currentTime
        anchorDate = Date()
        startTimer()
        updateNowPlaying()
    }

    func next(manual: Bool = true) {
        guard !queue.isEmpty else { return }
        if !manual && playMode == .repeatOne {
            startCurrent()
            return
        }
        pushHistory()
        if let planned = plannedNextIndex,
           queue.indices.contains(planned),
           queue[planned].id == plannedNextTrackId {
            queueIndex = planned
        } else if playMode == .shuffle && queue.count > 1 {
            var nextIndex = queueIndex
            while nextIndex == queueIndex { nextIndex = Int.random(in: 0..<queue.count) }
            queueIndex = nextIndex
        } else {
            queueIndex = (queueIndex + 1) % queue.count
        }
        plannedNextIndex = nil
        plannedNextTrackId = nil
        startCurrent()
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        if playMode == .shuffle {
            // 回到刚才播的那首(历史栈)
            while let lastID = playHistory.popLast() {
                if let idx = queue.firstIndex(where: { $0.id == lastID }), idx != queueIndex {
                    queueIndex = idx
                    startCurrent()
                    return
                }
            }
        }
        queueIndex = (queueIndex - 1 + queue.count) % queue.count
        startCurrent()
    }

    func stop() {
        generation += 1
        attemptCounter += 1 // 作废在途的换源/失败信号
        clearPreparedNext()
        plannedNextIndex = nil
        plannedNextTrackId = nil
        precacheRequestedTrackId = nil
        teardownStream()
        playerNode.stop()
        isPlaying = false
        isBuffering = false
        cacheProgress = nil
        fallbackStatus = nil
        triedSources = []
        waitingForCache = false
        cacheFailed = false
        currentTime = 0
        anchorPosition = 0
        anchorDate = nil
        stopTimer()
        updateNowPlaying()
    }

    func seek(to time: TimeInterval) {
        guard time.isFinite else { return }
        let clamped = min(max(time, 0), max(duration - 0.05, 0))
        if let streamPlayer {
            // 流播 seek:给 0.5 秒容差换速度;缓存切本地后 seek 精确
            streamPlayer.seek(
                to: CMTime(seconds: clamped, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
            currentTime = clamped
            anchorPosition = clamped
            anchorDate = isPlaying ? Date() : nil
            updateNowPlaying()
            return
        }
        if currentTrack?.isCloud == true {
            // 还在匹配/等缓存:先记下位置,切本地后从这里播
            currentTime = clamped
            anchorPosition = clamped
            return
        }
        guard let file = audioFile else { return }
        // 夹到结尾前一点:seek 到 duration 时 remaining=0,没有完成回调会卡在播放态
        let wasPlaying = isPlaying
        schedule(from: clamped, file: file)
        currentTime = clamped
        anchorPosition = clamped
        anchorDate = wasPlaying ? Date() : nil
        if wasPlaying {
            if !engine.isRunning { try? engine.start() }
            playerNode.play()
        }
        updateNowPlaying()
    }

    // MARK: - 切歌调度

    private func startCurrent() {
        guard queue.indices.contains(queueIndex) else { return }
        generation += 1
        let gen = generation
        teardownStream()
        playerNode.stop()
        audioFile = nil
        queueTracks = queue
        queuePosition = queueIndex
        var track = queue[queueIndex]
        currentTrack = track
        currentTime = 0
        duration = track.duration
        isPlaying = false
        isBuffering = false
        cacheProgress = nil
        fallbackStatus = nil
        triedSources = []
        waitingForCache = false
        cacheFailed = false
        userPausedWhileBuffering = false
        progressiveRestarted = false
        progressiveFailureCount = 0
        progressiveRetryAfter = .distantPast
        pendingProgressiveFeed = nil
        precacheRequestedTrackId = nil
        precacheDeferredLoggedTrackId = nil
        anchorPosition = 0
        anchorDate = nil

        AppLog.log("播放", "切歌 \(queueIndex + 1)/\(queue.count)「\(track.title)」- \(track.artist) 音源=\(track.effectiveSource.label) 云端=\(track.isCloud ? "是" : "否")")
        // 云端歌但本地已有缓存文件:直接播本地(按音源查各自索引)
        if track.isCloud, let local = localFileURL(for: track) {
            AppLog.log("播放", "本地已有缓存,直接播本地 \(local.lastPathComponent)")
            track.url = local
            track.formatInfo = (track.formatInfo ?? AudioFormatInfo())
                .merged(with: LibraryManager.probeFormatInfo(
                    url: local, duration: track.duration))
            queue[queueIndex] = track
            queueTracks = queue
            currentTrack = track
        }

        if track.isCloud {
            startCloudTrack(track, generation: gen)
        } else {
            startLocalTrack(track, from: 0, autoplay: true)
        }
        // 切歌即自动补歌词(原音源→LRCLIB→网易→QQ,缓存本地),
        // 不等打开歌词页;失败静默,不影响播放
        LyricsResolver.shared.prefetch(track: track, qobuz: qobuz)
        precacheNext()
        updateNowPlaying()
    }

    /// 预定下一首下标(顺序=下一首,随机=提前抽好,
    /// 单曲循环=自己),无缝衔接靠它提前准备
    private func plannedNext() -> Int? {
        guard queue.count > 1 else { return nil }
        if playMode == .repeatOne { return queueIndex }
        if let planned = plannedNextIndex,
           queue.indices.contains(planned),
           queue[planned].id == plannedNextTrackId,
           planned != queueIndex {
            return planned
        }
        let next: Int
        if playMode == .shuffle {
            var candidate = queueIndex
            while candidate == queueIndex {
                candidate = Int.random(in: 0..<queue.count)
            }
            next = candidate
        } else {
            next = (queueIndex + 1) % queue.count
        }
        plannedNextIndex = next
        plannedNextTrackId = queue[next].id
        return next
    }

    private func clearPreparedNext() {
        preparedNextTrackId = nil
        preparedNextItem = nil
        preparedNextLoader = nil
        preparedNextFeed = nil
        preparedNextFormat = nil
        preparedLocalTrackId = nil
        preparedLocalFile = nil
        preparingNextId = nil
    }

    /// 现在能不能启动下一首预缓存。旧逻辑切歌立刻入队:
    /// Qobuz 当前歌还在异步匹配时,下一首会先占队列;当前
    /// 是 Qobuz、下一首是多音源(或反过来)时两条队列还会
    /// 并行抢带宽。改成等当前歌已起播且自己的缓存下完/
    /// 失败,或已临近结尾(剩 45 秒)才预缓存;tick 每 2 秒
    /// 重新评估,无缝衔接不受影响(切歌前足够拼到 5%)。
    private func canPrecacheNow() -> Bool {
        guard let current = currentTrack,
              !userPausedWhileBuffering else { return false }
        let remaining = duration > 0 ? duration - currentTime : 0
        if !current.isCloud {
            return isPlaying
        }
        // 当前歌自己的边听缓存还在下:不抢,除非临近结尾
        if cacheProgress != nil {
            return (isPlaying || streamDidStartPlaying)
                && remaining > 0 && remaining <= 45
        }
        // 还在匹配/取流/等 5% 起播:先让当前歌出声
        if isBuffering, !streamDidStartPlaying, !isPlaying {
            return false
        }
        // 纯流模式当前歌靠网络流播:临近结尾再预缓存下一首,
        // 免得整首歌期间两条流抢带宽
        if streamMode == .streamOnly, remaining > 60 {
            return false
        }
        return isPlaying || streamDidStartPlaying
    }

    /// 下一首提前预缓存:当前歌起播且缓存不忙(或临近
    /// 结尾)才排进缓存队列,纯流模式下到临时目录/只取流
    /// 预加载,保证切歌时至少缓存过 5% 能立刻出声。
    private func precacheNext() {
        guard let nextIndex = plannedNext(),
              nextIndex != queueIndex else { return }
        let nextTrack = queue[nextIndex]
        if !nextTrack.isCloud {
            prepareNextIfPossible()
            return
        }
        guard localFileURL(for: nextTrack) == nil else {
            prepareNextIfPossible()
            return
        }
        if precacheRequestedTrackId == nextTrack.id {
            prepareNextIfPossible()
            return
        }
        guard canPrecacheNow() else {
            if precacheDeferredLoggedTrackId != nextTrack.id {
                precacheDeferredLoggedTrackId = nextTrack.id
                AppLog.log("衔接", "下一首预缓存延后「\(nextTrack.title)」:等当前歌起播且缓存不忙,不抢当前")
            }
            return
        }
        precacheRequestedTrackId = nextTrack.id
        AppLog.log("衔接", "开始预缓存下一首「\(nextTrack.title)」音源=\(nextTrack.effectiveSource.label) 模式=\(streamMode.rawValue)")
        if nextTrack.effectiveSource.isMultiSource {
            multi?.cacheTrack(nextTrack, mode: streamMode,
                              priority: false,
                              forceTemp: streamMode == .streamOnly,
                              precache: true) { [weak self] _ in
                Task { @MainActor in self?.prepareNextIfPossible() }
            }
        } else if let qobuz, nextTrack.qobuzId != nil,
                  streamMode != .streamOnly {
            qobuz.cacheTrack(qTrack(from: nextTrack), priority: false,
                             precache: true) { [weak self] _ in
                Task { @MainActor in self?.prepareNextIfPossible() }
            }
        }
        prepareNextIfPossible()
    }

    /// 预加载下一首播放器:本地文件先打开 AVAudioFile,
    /// 云端 feed 过 5% 先建好 AVPlayerItem 并预载 asset,
    /// Qobuz 纯流提前取流建 item。切歌时直接换上,无停顿。
    private func prepareNextIfPossible() {
        guard let nextIndex = plannedNext(),
              nextIndex != queueIndex else { return }
        let nextTrack = queue[nextIndex]
        if preparedNextTrackId == nextTrack.id
            || preparedLocalTrackId == nextTrack.id {
            return
        }
        if preparedNextTrackId != nil || preparedLocalTrackId != nil {
            clearPreparedNext() // 预备的是别的歌,作废
        }
        // 本地文件(本地歌/云端已缓存):预打开文件
        let localURL = nextTrack.isCloud
            ? localFileURL(for: nextTrack)
            : nextTrack.url
        if let localURL {
            if let file = try? AVAudioFile(forReading: localURL),
               file.length > 0 {
                preparedLocalTrackId = nextTrack.id
                preparedLocalFile = file
                AppLog.log("衔接", "下一首已预加载本地文件「\(nextTrack.title)」")
            }
            return
        }
        // 云端 feed 已过 5%:预建边播 item
        let feed: ProgressiveFeed?
        if nextTrack.effectiveSource.isMultiSource {
            feed = multi?.progressiveFeed(key: nextTrack.id)
        } else if let qid = nextTrack.qobuzId {
            feed = qobuz?.progressiveFeed(trackId: qid)
        } else {
            feed = nil
        }
        if let feed, feed.isReady, !feed.isFailed {
            let loader = ProgressiveResourceLoader(feed: feed)
            let asset = AVURLAsset(url: loader.assetURL)
            asset.resourceLoader.setDelegate(
                loader, queue: DispatchQueue(label: "progressive-cache"))
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 10
            asset.loadValuesAsynchronously(
                forKeys: ["playable", "duration", "tracks"]) {}
            preparedNextTrackId = nextTrack.id
            preparedNextItem = item
            preparedNextLoader = loader
            preparedNextFeed = feed
            AppLog.log("衔接", "下一首已预加载边播 item「\(nextTrack.title)」已写=\(feed.writtenBytes)B")
            return
        }
        // Qobuz 纯流:提前取流地址建 item 预缓冲
        if streamMode == .streamOnly, let qobuz,
           let qid = nextTrack.qobuzId,
           preparingNextId != nextTrack.id {
            preparingNextId = nextTrack.id
            let trackId = nextTrack.id
            Task { @MainActor in
                defer {
                    if self.preparingNextId == trackId {
                        self.preparingNextId = nil
                    }
                }
                guard let (url, _, format) = try? await qobuz
                    .streamURL(trackId: qid) else { return }
                guard self.plannedNextTrackId == trackId,
                      self.currentTrack?.id != trackId else { return }
                let item = AVPlayerItem(url: url)
                item.preferredForwardBufferDuration = 10
                item.asset.loadValuesAsynchronously(
                    forKeys: ["playable", "duration", "tracks"]) {}
                self.preparedNextTrackId = trackId
                self.preparedNextItem = item
                self.preparedNextFormat = format
                AppLog.log("衔接", "下一首已预加载 Qobuz 流 item")
            }
        }
    }

    /// 云端歌本地已有文件(已下载/缓存)则返回,按音源查各自索引
    private func localFileURL(for track: Track) -> URL? {
        if track.effectiveSource.isMultiSource {
            return multi?.localFileURL(key: track.id)
        }
        if let qid = track.qobuzId {
            return qobuz?.localFileURL(forTrackId: qid)
        }
        return nil
    }

    private func qTrack(from track: Track) -> QTrack {
        QTrack(id: track.qobuzId ?? "",
               title: track.title,
               trackNumber: nil,
               performerName: track.artist,
               duration: track.duration > 0 ? Int(track.duration) : nil)
    }

    // MARK: 本地播放

    private func startLocalTrack(_ track: Track, from startTime: TimeInterval, autoplay: Bool) {
        let preparedFile = preparedLocalTrackId == track.id
            ? preparedLocalFile : nil
        if preparedFile != nil {
            AppLog.log("衔接", "用预加载的本地文件起播「\(track.title)」")
            preparedLocalTrackId = nil
            preparedLocalFile = nil
        }
        guard let file = preparedFile
                ?? (try? AVAudioFile(forReading: track.url)),
              file.length > 0 else {
            AppLog.error("播放", "本地文件打不开/解不了:\(track.url.lastPathComponent)")
            handleUnplayable(track)
            return
        }
        AppLog.log("播放", "本地播放 \(track.url.lastPathComponent) 采样率=\(Int(file.processingFormat.sampleRate))Hz 声道=\(file.processingFormat.channelCount) 起点=\(Int(startTime))s autoplay=\(autoplay ? "是" : "否")")
        if currentTrack?.id == track.id,
           currentTrack?.formatInfo?.fileSizeBytes == nil {
            var updated = currentTrack ?? track
            updated.formatInfo = (updated.formatInfo ?? AudioFormatInfo())
                .merged(with: LibraryManager.probeFormatInfo(
                    url: track.url, duration: track.duration))
            currentTrack = updated
            if queue.indices.contains(queueIndex),
               queue[queueIndex].id == track.id {
                queue[queueIndex] = updated
                queueTracks = queue
            }
        }
        consecutiveFailures = 0
        audioFile = file
        duration = Double(file.length) / file.processingFormat.sampleRate

        // 按文件格式重连,保证 24/192 等采样率正确。
        // 必须先停引擎再改图,且 EQ 输出端也要一起重连到同一格式:
        // 只改 player->EQ 时 EQ 输入 192k、输出还停在硬件 48k,
        // 格式不一致 connect/start 会抛 ObjC 异常直接崩(try? 抓不住);
        // mainMixerNode 负责把文件采样率转到硬件采样率。
        playerNode.stop()
        engine.stop()
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(eq)
        engine.connect(playerNode, to: eq, format: file.processingFormat)
        engine.connect(eq, to: engine.mainMixerNode, format: file.processingFormat)
        engine.prepare()

        schedule(from: startTime, file: file)
        currentTime = startTime
        anchorPosition = startTime
        if autoplay {
            try? AVAudioSession.sharedInstance().setActive(true)
            if !engine.isRunning { try? engine.start() }
            playerNode.play()
            isPlaying = true
            anchorDate = Date()
            startTimer()
        } else {
            isPlaying = false
            anchorDate = nil
        }
        isBuffering = false
        updateNowPlaying()
    }

    private func handleUnplayable(_ track: Track) {
        AppLog.warn("播放", "「\(track.title)」播不了,连续失败=\(consecutiveFailures + 1)/队列\(queue.count)")
        // 播不了就跳下一首;但全队列都播不了时必须停下,
        // 否则 next() -> startCurrent() 无限递归爆栈
        consecutiveFailures += 1
        if queue.count > 1 && consecutiveFailures < queue.count {
            next()
        } else {
            consecutiveFailures = 0
            generation += 1 // 作废旧的完成回调
            attemptCounter += 1
            teardownStream()
            playerNode.stop()
            isPlaying = false
            isBuffering = false
            cacheProgress = nil
            fallbackStatus = nil
            stopTimer()
            updateNowPlaying()
            if track.isCloud {
                let tried = TrackSource.fallbackOrder
                    .filter { triedSources.contains($0) }
                    .map(\.label)
                    .joined(separator: "、")
                errorMessage = "「\(track.title)」在\(tried.isEmpty ? track.effectiveSource.label : tried)"
                    + "上都没找到能播的(各音源都没有、没填凭证,或网络问题)。"
            } else {
                errorMessage = "「\(track.title)」的格式（\(track.url.pathExtension.uppercased())）iPhone 系统解不了，播不了。可以先转成 FLAC 再导入。"
            }
        }
    }

    // MARK: 云端边下边播 + 换源兜底链
    //
    // 在线音源:私人服务器/Qobuz 按音源优先级设置排,其后
    // Tidal、Deezer。任一家播不了时按兜底链去下一家搜
    // 同名同歌手匹配播放(没配置/没填凭证的家直接跳过);
    // 都试完才报错提示跳下一首。榜单待匹配曲目先按优先级
    // 匹配私人服务器/Qobuz,没匹配上再走兜底链的
    // Tidal/Deezer。界面同步显示「XX播不了,正在换 YY…」
    // (fallbackStatus)。Deezer 无直链,边下边解密缓存 5% 起播。

    private func startCloudTrack(_ track: Track, generation gen: Int) {
        attemptCounter += 1
        let attempt = attemptCounter
        cacheFailed = false
        waitingForCache = false
        pendingProgressiveFeed = nil
        // 无缝衔接:下一首已预加载好 item,直接换上起播,
        // 同时照常挂缓存回调(下完切本地/失败换源)
        if preparedNextTrackId == track.id,
           let preparedItem = preparedNextItem {
            let loader = preparedNextLoader
            let feed = preparedNextFeed
            var preparedTrack = track
            if let format = preparedNextFormat {
                preparedTrack.formatInfo =
                    (preparedTrack.formatInfo ?? AudioFormatInfo())
                    .merged(with: format)
                updateQueueTrack(preparedTrack)
            }
            clearPreparedNext()
            triedSources.insert(track.effectiveSource)
            AppLog.log("衔接", "用预加载 item 无缝起播「\(track.title)」边播=\(loader != nil ? "是" : "否")")
            isBuffering = true
            startTimer()
            progressiveLoader = loader
            activeProgressiveFeed = feed
            isProgressive = loader != nil
            registerCacheForPrepared(preparedTrack, generation: gen,
                                     attempt: attempt)
            beginStreaming(item: preparedItem, generation: gen,
                           attempt: attempt, progressive: loader != nil)
            return
        }
        triedSources.insert(track.effectiveSource)
        AppLog.log("播放", "云端播放「\(track.title)」音源=\(track.effectiveSource.label) 边听模式=\(streamMode.rawValue) 已试=\(triedSources.map(\.label).sorted().joined(separator: "/"))")
        if track.effectiveSource.isMultiSource {
            startMultiTrack(track, generation: gen, attempt: attempt)
            return
        }
        guard let qobuz else {
            AppLog.error("播放", "Qobuz 层没注入,走换源")
            handleSourceFailure(track, generation: gen, attempt: attempt)
            return
        }
        isBuffering = true
        startTimer() // 缓存进度/流播超时靠 tick 推进
        Task { @MainActor in
            var track = track
            let priority = SourcePriority.current
            // 榜单待匹配曲目(还没有 Qobuz id)且 Qobuz 优先:
            // 先去 Qobuz 搜同名同歌手,匹配上就播 Qobuz;
            // 没匹配上再走下面私人服务器匹配。
            if track.qobuzId == nil, priority == .qobuzFirst,
               !self.triedSources.contains(.qobuz) {
                self.triedSources.insert(.qobuz)
                self.fallbackStatus = "正在 Qobuz 找「\(track.title)」…"
                if let matchedTrack = await self.matchOnQobuz(track) {
                    guard self.generation == gen,
                          self.attemptCounter == attempt else { return }
                    track = matchedTrack
                    if let qid = track.qobuzId,
                       let local = qobuz.localFileURL(forTrackId: qid) {
                        track.url = local
                        self.updateQueueTrack(track)
                        self.fallbackStatus = nil
                        self.startLocalTrack(
                            track, from: 0,
                            autoplay: !self.userPausedWhileBuffering)
                        return
                    }
                    self.fallbackStatus = nil
                } else {
                    guard self.generation == gen,
                          self.attemptCounter == attempt else { return }
                    self.fallbackStatus = "Qobuz 没有,正在换私人服务器…"
                }
            }
            // 榜单待匹配曲目:私人服务器优先时先来这里;
            // Qobuz 优先且 Qobuz 没匹配上时也来这里兜底。
            // 去服务器搜同名同歌手,找到就播自己的歌。
            if track.qobuzId == nil, !self.triedSources.contains(.subsonic) {
                self.triedSources.insert(.subsonic)
                if priority == .subsonicFirst {
                    self.fallbackStatus = "正在私人服务器找「\(track.title)」…"
                }
                if let switched = await self.resolveOnSource(
                    .subsonic, original: track) {
                    guard self.generation == gen,
                          self.attemptCounter == attempt else { return }
                    self.updateQueueTrack(switched)
                    if let local = self.localFileURL(for: switched) {
                        var localTrack = switched
                        localTrack.url = local
                        self.updateQueueTrack(localTrack)
                        self.fallbackStatus = nil
                        self.startLocalTrack(
                            localTrack, from: 0,
                            autoplay: !self.userPausedWhileBuffering)
                        return
                    }
                    self.fallbackStatus = nil
                    self.startCloudTrack(switched, generation: gen)
                    return
                }
                guard self.generation == gen,
                      self.attemptCounter == attempt else { return }
                if priority == .subsonicFirst {
                    self.fallbackStatus = "私人服务器没有,正在换 Qobuz…"
                }
            }
            // 榜单歌还没有 Qobuz id:私人服务器优先时这时才去
            // Qobuz 搜同名同歌手匹配;Qobuz 优先时前面已试过,
            // 私人/Qobuz 都没有:走兜底链试 Tidal/Deezer。
            if track.qobuzId == nil {
                if self.triedSources.contains(.qobuz) {
                    self.handleSourceFailure(track, generation: gen, attempt: attempt)
                    return
                }
                self.triedSources.insert(.qobuz)
                guard let matchedTrack = await self.matchOnQobuz(track) else {
                    guard self.generation == gen else { return }
                    // Qobuz 也没匹配上:走兜底链试 Tidal/Deezer
                    self.handleSourceFailure(track, generation: gen, attempt: attempt)
                    return
                }
                guard self.generation == gen, self.attemptCounter == attempt
                else { return }
                track = matchedTrack
                // 匹配到的歌本地可能早下过
                if let qid = track.qobuzId,
                   let local = qobuz.localFileURL(forTrackId: qid) {
                    track.url = local
                    self.updateQueueTrack(track)
                    self.fallbackStatus = nil
                    self.startLocalTrack(track, from: 0,
                                         autoplay: !self.userPausedWhileBuffering)
                    return
                }
            }
            guard let qid = track.qobuzId else { return }

            // 1) 按边听模式存歌:下载进库 / 缓存到 Cache,下完若还在流播
            //    这首,在当前位置切本地文件续播。纯流媒体模式不存,只流播。
            if streamMode != .streamOnly {
                qobuz.cacheTrack(self.qTrack(from: track), priority: true,
                                 onProgressive: { [weak self] feed in
                    Task { @MainActor in
                        guard let self, self.generation == gen,
                              self.attemptCounter == attempt,
                              !self.cacheFailed else { return }
                        AppLog.log("播放", "Qobuz 缓存到 5%,边缓存边播")
                        self.offerProgressive(feed: feed, generation: gen,
                                              attempt: attempt)
                    }
                }) { [weak self] localURL in
                    Task { @MainActor in
                        guard let self, self.generation == gen,
                              self.attemptCounter == attempt else { return }
                        self.cacheProgress = nil
                        if let localURL {
                            AppLog.log("播放", "Qobuz 缓存下完,切本地 \(localURL.lastPathComponent)")
                            self.switchToLocalFile(localURL, trackKey: track.id)
                        } else {
                            AppLog.warn("播放", "Qobuz 缓存失败 waitingForCache=\(self.waitingForCache ? "是" : "否")")
                            self.cacheFailed = true
                            if self.waitingForCache {
                                // 流也失败了、缓存也失败:换下一家音源
                                self.handleSourceFailure(track, generation: gen,
                                                         attempt: attempt)
                            }
                            // 流还在试/已出声:等流播结果定夺,不打扰
                        }
                    }
                }
                self.cacheProgress = qobuz.cacheFraction(forTrackId: qid) ?? 0
            }

            // 2) 边听边缓存/下载模式先只走缓存:到 5% 边播,
            //    不再同时另起直链流把同一首下两遍。缓存 3 秒
            //    没到 5%/失败才拿流地址兜底。纯流模式直接流播。
            if streamMode != .streamOnly {
                AppLog.log("播放", "Qobuz 缓存优先:等缓存到 5% 边播,直链流只作兜底")
                guard await self.waitForCacheFirst(
                    generation: gen, attempt: attempt) else { return }
            }
            do {
                let (streamURL, formatId, streamFormat) =
                    try await qobuz.streamURL(trackId: qid)
                guard self.generation == gen, self.attemptCounter == attempt
                else { return }
                track.qualityText = formatId == "5" ? "MP3 320kbps" : "FLAC"
                track.formatInfo = (track.formatInfo ?? AudioFormatInfo())
                    .merged(with: streamFormat)
                self.updateQueueTrack(track)
                if self.isProgressive {
                    AppLog.log("播放", "Qobuz 已在边缓存边播,不另起流播")
                    return
                }
                // 缓存已过 5% 而回调还没到/丢了:直接边播,不等流
                if let feed = qobuz.progressiveFeed(trackId: qid),
                   feed.isReady, !feed.isFailed {
                    AppLog.log("播放", "Qobuz 取流回来时缓存已过 5%,直接边播")
                    self.offerProgressive(feed: feed, generation: gen,
                                          attempt: attempt)
                    return
                }
                AppLog.log("播放", "Qobuz 流地址拿到 format_id=\(formatId),开始流播")
                self.beginStreaming(url: streamURL, generation: gen, attempt: attempt)
            } catch {
                guard self.generation == gen, self.attemptCounter == attempt
                else { return }
                AppLog.warn("播放", "Qobuz 流地址失败:\(error.localizedDescription)")
                self.streamAddressFailed(track, generation: gen, attempt: attempt)
            }
        }
    }

    /// 榜单待匹配曲目去 Qobuz 搜同名同歌手,匹配上把
    /// Qobuz id/时长/专辑/封面填回曲目并同步队列;
    /// 没匹配上返回 nil。
    private func matchOnQobuz(_ track: Track) async -> Track? {
        guard let qobuz,
              let matched = await qobuz.resolveTrack(
                title: track.title, artist: track.artist, quiet: true)
        else { return nil }
        var track = track
        track.qobuzId = matched.id
        track.sourceId = matched.id
        if track.duration <= 0, let d = matched.duration {
            track.duration = TimeInterval(d)
            duration = track.duration
        }
        if track.album.isEmpty || track.album == "未知专辑" {
            track.album = matched.album?.title ?? track.album
        }
        if track.coverURL == nil {
            track.coverURL = matched.album?.image?.bestURL
        }
        updateQueueTrack(track)
        return track
    }

    /// 预加载起播后补挂缓存:下完切本地,失败且没出声换源。
    /// 边播 feed 已在播,offerProgressive 会因 isProgressive 忽略。
    private func registerCacheForPrepared(_ track: Track,
                                          generation gen: Int,
                                          attempt: Int) {
        if track.effectiveSource.isMultiSource, let multi {
            guard streamMode != .streamOnly
                    || track.effectiveSource == .deezer
                    || isProgressive else { return }
            multi.cacheTrack(track, mode: streamMode, priority: true,
                             forceTemp: streamMode == .streamOnly,
                             onProgressive: { [weak self] feed in
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.attemptCounter == attempt,
                          !self.cacheFailed else { return }
                    self.offerProgressive(feed: feed, generation: gen,
                                          attempt: attempt)
                }
            }) { [weak self] localURL in
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.attemptCounter == attempt else { return }
                    self.cacheProgress = nil
                    if let localURL {
                        self.switchToLocalFile(localURL, trackKey: track.id)
                    } else {
                        self.cacheFailed = true
                        if !self.streamDidStartPlaying {
                            self.handleSourceFailure(
                                track, generation: gen, attempt: attempt)
                        }
                    }
                }
            }
            cacheProgress = multi.cacheFraction(key: track.id) ?? 0
        } else if let qobuz, let qid = track.qobuzId,
                  streamMode != .streamOnly {
            qobuz.cacheTrack(qTrack(from: track), priority: true,
                             onProgressive: { [weak self] feed in
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.attemptCounter == attempt,
                          !self.cacheFailed else { return }
                    self.offerProgressive(feed: feed, generation: gen,
                                          attempt: attempt)
                }
            }) { [weak self] localURL in
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.attemptCounter == attempt else { return }
                    self.cacheProgress = nil
                    if let localURL {
                        self.switchToLocalFile(localURL, trackKey: track.id)
                    } else {
                        self.cacheFailed = true
                        if !self.streamDidStartPlaying {
                            self.handleSourceFailure(
                                track, generation: gen, attempt: attempt)
                        }
                    }
                }
            }
            cacheProgress = qobuz.cacheFraction(forTrackId: qid) ?? 0
        }
    }

    /// 多音源(私人服务器/Tidal/Deezer)边下边播:和 Qobuz
    /// 同一套三模式逻辑。Deezer 拿不到流地址,等下载解密
    /// 完切本地。本音源播不了时走兜底链找同名歌。
    private func startMultiTrack(_ track: Track, generation gen: Int, attempt: Int) {
        guard let multi else {
            handleSourceFailure(track, generation: gen, attempt: attempt)
            return
        }
        isBuffering = true
        startTimer()
        // 1) 按边听模式存歌(下载进库/缓存/纯流不存)。
        // Deezer 例外:加密文件没法流播,纯流模式也要下到
        // 临时目录解密才能播(cacheTrack 内部处理落点),
        // 之前纯流模式直接跳过,Deezer 永远播不了。
        if streamMode != .streamOnly || track.effectiveSource == .deezer {
            multi.cacheTrack(track, mode: streamMode, priority: true,
                             onProgressive: { [weak self] feed in
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.attemptCounter == attempt,
                          !self.cacheFailed
                    else { return }
                    AppLog.log("播放", "\(track.effectiveSource.label) 缓存到 5%,边缓存边播")
                    self.offerProgressive(feed: feed, generation: gen,
                                          attempt: attempt)
                }
            }) { [weak self] localURL in
                Task { @MainActor in
                    guard let self, self.generation == gen,
                          self.attemptCounter == attempt else { return }
                    self.cacheProgress = nil
                    if let localURL {
                        AppLog.log("播放", "\(track.effectiveSource.label)缓存下完,切本地 \(localURL.lastPathComponent)")
                        self.switchToLocalFile(localURL, trackKey: track.id)
                    } else {
                        AppLog.warn("播放", "\(track.effectiveSource.label)缓存失败 waitingForCache=\(self.waitingForCache ? "是" : "否") 原因=\(self.multi?.lastFailure[track.id] ?? "(无)")")
                        self.cacheFailed = true
                        if self.waitingForCache {
                            self.handleSourceFailure(track, generation: gen,
                                                     attempt: attempt)
                        }
                    }
                }
            }
            cacheProgress = multi.cacheFraction(key: track.id) ?? 0
        }
        // Deezer 没有可流播直链:只等边下边解密到 5% 边播,
        // 不再走一遍注定抛错的取流(日志也少一串失败)
        if track.effectiveSource == .deezer {
            guard currentTrack?.isCloud == true else { return }
            if cacheFailed {
                handleSourceFailure(track, generation: gen, attempt: attempt)
            } else {
                waitingForCache = true
                isBuffering = true
                AppLog.log("播放", "Deezer 等边下边解密到 5% 边播")
                if let feed = multi.progressiveFeed(key: track.id),
                   feed.isReady, !feed.isFailed {
                    offerProgressive(feed: feed, generation: gen,
                                     attempt: attempt)
                }
            }
            return
        }
        // 2) 私人服务器边听边缓存/下载模式先只走缓存:到
        //    5% 边播,不再同时另起 stream.view 把同一首从
        //    家里服务器下两遍。3 秒没到 5%/缓存失败才流兜底。
        //    Tidal 保持原取流判断(DASH/HLS/直链),纯流直接流。
        Task { @MainActor in
            if track.effectiveSource == .subsonic,
               self.streamMode != .streamOnly {
                AppLog.log("播放", "私人服务器缓存优先:等缓存到 5% 边播,直链流只作兜底")
                guard await self.waitForCacheFirst(
                    generation: gen, attempt: attempt) else { return }
            }
            do {
                let info = try await MultiSourceService.streamInfo(for: track)
                guard self.generation == gen, self.attemptCounter == attempt
                else { return }
                var updated = track
                updated.qualityText = info.quality
                updated.formatInfo = (updated.formatInfo ?? AudioFormatInfo())
                    .merged(with: info.formatInfo)
                self.updateQueueTrack(updated)
                if self.isProgressive {
                    // 已拼到 5% 边缓存边播,不再等整首/另起流播
                    AppLog.log("播放", "已在边缓存边播,取流结果 kind=\(info.kind) 不重复起播")
                    return
                }
                if info.kind == .dash {
                    // DASH AVPlayer 播不了 MPD:拼到 5% 边播,
                    // 没拼到先等;纯流模式没启动缓存,补临时下载
                    AppLog.log("播放", "\(track.effectiveSource.label) 是 DASH,等拼到 5% 边播")
                    if self.cacheFailed {
                        // 缓存已先失败,别干等
                        self.handleSourceFailure(track, generation: gen,
                                                 attempt: attempt)
                        return
                    }
                    self.waitingForCache = true
                    self.isBuffering = true
                    // 等待期间缓存可能已过 5%(回调竞态):立刻边播
                    if let feed = multi.progressiveFeed(key: track.id),
                       feed.isReady, !feed.isFailed {
                        AppLog.log("播放", "DASH 取流回来时缓存已过 5%,直接边播")
                        self.offerProgressive(feed: feed, generation: gen,
                                              attempt: attempt)
                        return
                    }
                    if self.streamMode == .streamOnly, !self.cacheFailed {
                        multi.cacheTrack(track, mode: self.streamMode,
                                         priority: true,
                                         forceTemp: true,
                                         onProgressive: { [weak self] feed in
                            Task { @MainActor in
                                guard let self, self.generation == gen,
                                      self.attemptCounter == attempt,
                                      !self.cacheFailed else { return }
                                AppLog.log("播放", "DASH 纯流拼到 5%,边缓存边播")
                                self.offerProgressive(
                                    feed: feed, generation: gen,
                                    attempt: attempt)
                            }
                        }) { [weak self] localURL in
                            Task { @MainActor in
                                guard let self, self.generation == gen,
                                      self.attemptCounter == attempt
                                else { return }
                                self.cacheProgress = nil
                                if let localURL {
                                    AppLog.log("播放", "DASH 临时下载拼完,切本地 \(localURL.lastPathComponent)")
                                    self.switchToLocalFile(localURL,
                                                           trackKey: track.id)
                                } else {
                                    AppLog.warn("播放", "DASH 临时下载失败 原因=\(self.multi?.lastFailure[track.id] ?? "(无)")")
                                    self.cacheFailed = true
                                    if self.waitingForCache {
                                        self.handleSourceFailure(
                                            track, generation: gen,
                                            attempt: attempt)
                                    }
                                }
                            }
                        }
                        self.cacheProgress =
                            multi.cacheFraction(key: track.id) ?? 0
                    }
                    return
                }
                // HLS(Tidal EMU 的 .m3u8)和直链一样直接给
                // AVPlayer,原生支持;下载侧另走拼分段
                if let feed = multi.progressiveFeed(key: track.id),
                   feed.isReady, !feed.isFailed {
                    AppLog.log("播放", "取流回来时缓存已过 5%,直接边播不走流")
                    self.offerProgressive(feed: feed, generation: gen,
                                          attempt: attempt)
                    return
                }
                AppLog.log("播放", "\(track.effectiveSource.label)流地址拿到 \(info.quality) kind=\(info.kind == .hls ? "HLS" : "直链") ext=\(info.ext),开始流播")
                self.beginStreaming(url: info.url, generation: gen, attempt: attempt)
            } catch {
                guard self.generation == gen, self.attemptCounter == attempt
                else { return }
                let reason: String
                if let multiError = error as? MultiSourceError,
                   case .unplayable(let message) = multiError {
                    reason = message
                } else {
                    reason = error.localizedDescription
                }
                AppLog.warn("播放", "\(track.effectiveSource.label)流地址失败:\(reason)")
                self.streamAddressFailed(track, generation: gen, attempt: attempt)
            }
        }
    }

    /// 边听边缓存/边听边下载模式下,先只走缓存这一条路:
    /// 缓存到约 5% 就边播,不再同时另起一条直链流把同一首
    /// 歌下两遍(Qobuz/私人服务器旧逻辑双份流量,私人服务器
    /// 上行小更明显,界面也像在自动下载)。给缓存 3 秒宽限:
    /// 期间已边播/已切本地/已出声就不用流;缓存失败立刻
    /// 放行流兜底;3 秒还没到 5%(队列被手动下载占着、
    /// 网络慢)也放行流兜底,feed 之后到了再抢占/接上。
    /// 返回 true = 需要启动直链流兜底。
    private func waitForCacheFirst(generation gen: Int,
                                   attempt: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            guard generation == gen, attemptCounter == attempt else {
                return false
            }
            if isProgressive || streamDidStartPlaying {
                return false
            }
            if currentTrack?.isCloud == false {
                return false // 缓存已整首下完切本地
            }
            if cacheFailed {
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard generation == gen, attemptCounter == attempt,
              !isProgressive, !streamDidStartPlaying,
              currentTrack?.isCloud == true else { return false }
        AppLog.log("播放", "缓存 3 秒还没到 5%,启动直链流兜底(缓存继续下)")
        return true
    }

    /// 拿不到流地址:纯流模式或缓存已失败 -> 直接换源;
    /// 否则等缓存结果(下完切本地,失败在缓存回调里换源)
    private func streamAddressFailed(_ track: Track, generation gen: Int,
                                     attempt: Int) {
        if let feed = pendingProgressiveFeed, !cacheFailed {
            AppLog.log("播放", "没流地址,接上已缓存 5% 的边播")
            beginProgressive(feed: feed, generation: gen, attempt: attempt)
            return
        }
        // Deezer 本来就没流地址,等临时下载解密;纯流模式也等
        if (streamMode == .streamOnly
            && track.effectiveSource != .deezer) || cacheFailed {
            AppLog.warn("播放", "没流地址且没缓存可等(模式=\(streamMode.rawValue) cacheFailed=\(cacheFailed ? "是" : "否")),换源")
            handleSourceFailure(track, generation: gen, attempt: attempt)
        } else {
            AppLog.log("播放", "没流地址,等缓存下完播本地")
            waitingForCache = true
            isBuffering = true
        }
    }

    private func updateQueueTrack(_ track: Track) {
        if queue.indices.contains(queueIndex) {
            queue[queueIndex] = track
            queueTracks = queue
        }
        currentTrack = track
    }

    /// 本音源播不了:按兜底链去没试过的家找同名同歌手,
    /// 找到就换过去播;都试完才报错跳下一首。
    /// 同一 attempt 的多个失败信号只处理一次。
    private func handleSourceFailure(_ track: Track, generation gen: Int,
                                     attempt: Int) {
        guard generation == gen, attemptCounter == attempt,
              lastFailedAttempt != attempt else { return }
        // 已经在流播出声就别换了(缓存失败不该打断播放)
        guard !streamDidStartPlaying else { return }
        lastFailedAttempt = attempt
        // 换一家音源重新算边播失败次数
        progressiveFailureCount = 0
        progressiveRetryAfter = .distantPast
        triedSources.insert(track.effectiveSource)
        isBuffering = true
        waitingForCache = false
        cacheProgress = nil
        teardownStream()

        // 榜单待匹配曲目 effectiveSource 是 .local,文案别说「本地播不了」
        let failedLabel = track.effectiveSource == .local
            ? "前面音源" : track.effectiveSource.label
        let remaining = TrackSource.fallbackOrder
            .filter { !triedSources.contains($0) }
        AppLog.warn("换源", "\(failedLabel)播不了「\(track.title)」,剩余可试=\(remaining.map(\.label).joined(separator: "/"))")
        guard !remaining.isEmpty else {
            AppLog.error("换源", "兜底链全试完,放弃这首")
            isBuffering = false
            fallbackStatus = nil
            handleUnplayable(track)
            return
        }
        Task { @MainActor in
            for source in remaining {
                guard self.generation == gen else { return }
                AppLog.log("换源", "试下一家:\(source.label)")
                self.fallbackStatus =
                    "\(failedLabel)播不了,正在换\(source.label)…"
                self.triedSources.insert(source)
                if let switched = await self.resolveOnSource(
                    source, original: track) {
                    guard self.generation == gen else { return }
                    AppLog.log("换源", "\(source.label)有这首,换过去播")
                    self.updateQueueTrack(switched)
                    // 那家本地可能早下过/缓存过
                    if let local = self.localFileURL(for: switched) {
                        var localTrack = switched
                        localTrack.url = local
                        self.updateQueueTrack(localTrack)
                        self.fallbackStatus = nil
                        self.startLocalTrack(
                            localTrack, from: 0,
                            autoplay: !self.userPausedWhileBuffering)
                        return
                    }
                    self.startCloudTrack(switched, generation: gen)
                    return
                }
            }
            guard self.generation == gen else { return }
            AppLog.error("换源", "剩余音源都没匹配上,放弃这首")
            self.isBuffering = false
            self.fallbackStatus = nil
            self.handleUnplayable(track)
        }
    }

    /// 在指定音源搜同名同歌手,匹配上就组装成该音源的云端曲目
    private func resolveOnSource(_ source: TrackSource,
                                 original: Track) async -> Track? {
        if source == .qobuz {
            guard let qobuz, qobuz.isLoggedIn,
                  let matched = await qobuz.resolveTrack(
                    title: original.title, artist: original.artist, quiet: true)
            else { return nil }
            var switched = original
            switched.source = .qobuz
            switched.sourceId = matched.id
            switched.sourceExtra = nil
            switched.qobuzId = matched.id
            switched.url = URL(string: "qobuz://track/\(matched.id)")!
            switched.qualityText = "Qobuz"
            if switched.duration <= 0, let d = matched.duration {
                switched.duration = TimeInterval(d)
            }
            if switched.album.isEmpty || switched.album == "未知专辑" {
                switched.album = matched.album?.title ?? switched.album
            }
            if switched.coverURL == nil {
                switched.coverURL = matched.album?.image?.bestURL
            }
            return switched
        }
        guard source.isMultiSource,
              let matched = await MultiSourceService.resolveMatch(
                source: source, title: original.title,
                artist: original.artist) else { return nil }
        var switched = matched.playerTrack
        // 保留原曲目的专辑/封面/时长(榜单信息通常更全),缺了才用匹配结果的
        if !original.album.isEmpty, original.album != "未知专辑" {
            switched.album = original.album
        }
        if let cover = original.coverURL { switched.coverURL = cover }
        if original.duration > 0 { switched.duration = original.duration }
        if let coverData = original.coverData {
            switched.coverData = coverData
        }
        return switched
    }

    /// 边缓存边播:DASH/HLS 拼到约 5% 就从增长中的拼接文件
    /// 起播,后台继续拼;播到未缓存处 loader 挂起请求等待。
    /// 拼完缓存回调切本地续播(均衡器恢复),和直链流播同路。
    /// 收到 5% feed:没在流播就立刻边播;流播抢先在试就先
    /// 存着,流失败/没出声降级时接上,不用等整首缓存完
    /// 边播失败后还能不能重试:冷却期内不重试,
    /// 3 次失败后只等下完(feed 完成或切本地),不再重启 item
    private func progressiveRetryAllowed(feed: ProgressiveFeed) -> Bool {
        if feed.isFinished { return true }
        if progressiveFailureCount >= 3 { return false }
        return Date() >= progressiveRetryAfter
    }

    private func registerProgressiveFailure() {
        progressiveFailureCount += 1
        let cooldown: TimeInterval =
            progressiveFailureCount == 1 ? 2 : 5
        progressiveRetryAfter = Date().addingTimeInterval(cooldown)
        AppLog.warn("播放", "边播 item 失败第 \(progressiveFailureCount) 次,\(progressiveFailureCount >= 3 ? "不再边播重试,等下完切本地" : "\(Int(cooldown)) 秒后再试(缓存继续下)")")
    }

    private func offerProgressive(feed: ProgressiveFeed,
                                  generation gen: Int, attempt: Int) {
        guard generation == gen, attemptCounter == attempt,
              !cacheFailed, !feed.isFailed else {
            AppLog.warn("播放", "边播 feed 被拒(gen/attempt 不符或缓存已失败) 已写=\(feed.writtenBytes)B")
            return
        }
        if isProgressive {
            AppLog.log("播放", "已在边缓存边播,feed 重复通知忽略")
            return
        }
        // 失败冷却中:tick 每 0.1 秒都会来问,静默挡回去,
        // 冷却结束/下完后 tick 自然再起播
        guard progressiveRetryAllowed(feed: feed) else { return }
        if streamDidStartPlaying {
            // 流已经出声,不打断;存着万一后面断了再接
            pendingProgressiveFeed = feed
            AppLog.log("播放", "已缓存到 5%,流播已出声,不打断")
            return
        }
        // 流播还没出声(在试/在等/根本没起):缓存到 5% 就
        // 抢占起播,不再存 pending 干等流失败或 15 秒超时——
        // 这正是实机缓存 27% 还 0:00 的主因之一。
        if streamPlayer != nil {
            AppLog.log("播放", "缓存到 5%,流播未出声,抢占边播")
            teardownStream()
        }
        pendingProgressiveFeed = feed
        beginProgressive(feed: feed, generation: gen, attempt: attempt)
    }

    private func beginProgressive(feed: ProgressiveFeed,
                                  generation gen: Int, attempt: Int) {
        guard progressiveRetryAllowed(feed: feed) else {
            AppLog.warn("AVPlayer", "边播起播被冷却挡下(失败 \(progressiveFailureCount) 次),等缓存下完")
            waitingForCache = true
            isBuffering = true
            return
        }
        guard streamPlayer == nil else {
            AppLog.warn("AVPlayer", "边播起播被拒:已有 streamPlayer(已写=\(feed.writtenBytes)B)")
            return
        }
        pendingProgressiveFeed = nil
        activeProgressiveFeed = feed
        AppLog.log("AVPlayer", "边缓存边播起播 已写 \(feed.writtenBytes)B/阈值 \(feed.readyThreshold)B/估算 \(feed.estimatedBytes)B ext=\(feed.ext)")
        let loader = ProgressiveResourceLoader(feed: feed)
        progressiveLoader = loader
        isProgressive = true
        let asset = AVURLAsset(url: loader.assetURL)
        asset.resourceLoader.setDelegate(
            loader, queue: DispatchQueue(label: "progressive-cache"))
        waitingForCache = false
        beginStreaming(item: AVPlayerItem(asset: asset),
                       generation: gen, attempt: attempt,
                       progressive: true)
    }

    private func beginStreaming(url: URL, generation gen: Int, attempt: Int) {
        AppLog.log("AVPlayer", "开始流播 \(AppLog.url(url))")
        beginStreaming(item: AVPlayerItem(url: url),
                       generation: gen, attempt: attempt)
    }

    private func beginStreaming(item: AVPlayerItem,
                                generation gen: Int, attempt: Int,
                                progressive: Bool = false) {
        let player = AVPlayer(playerItem: item)
        // 边播时只有约 5% 数据,automaticallyWaits 会等攒够
        // 缓冲才出声,看着像没起播;关掉并立即播放
        player.automaticallyWaitsToMinimizeStalling = !progressive
        streamPlayer = player
        streamItem = item
        streamStartedAt = Date()
        streamDidStartPlaying = false

        // .initial:预加载的下一首 item 可能在切歌前就已失败,
        // 只听 .new 会错过,卡到无声超时才降级
        streamStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.generation == gen,
                      self.attemptCounter == attempt,
                      self.streamItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    let dur = item.duration.seconds
                    AppLog.log("AVPlayer", "readyToPlay 时长=\(dur.isFinite ? String(Int(dur)) + "s" : "?")")
                case .failed:
                    let err = item.error as NSError?
                    AppLog.error("AVPlayer", "item failed domain=\(err?.domain ?? "?") code=\(err?.code ?? 0):\(item.error?.localizedDescription ?? "无错误信息")")
                case .unknown:
                    AppLog.log("AVPlayer", "item status=unknown")
                @unknown default:
                    AppLog.log("AVPlayer", "item status=其他")
                }
                if item.status == .failed {
                    // teardown 会清 isProgressive,先记下
                    let wasProgressive = self.isProgressive
                    if wasProgressive {
                        self.registerProgressiveFailure()
                    }
                    self.teardownStream()
                    if (self.streamMode == .streamOnly && !wasProgressive) || self.cacheFailed {
                        // 没缓存可等:走兜底链换下一家音源
                        if let track = self.currentTrack {
                            self.handleSourceFailure(track, generation: gen,
                                                     attempt: attempt)
                        }
                    } else if let feed = self.pendingProgressiveFeed,
                              !self.cacheFailed {
                        // 流播起不来但缓存已到 5%:立刻边缓存边播
                        AppLog.log("播放", "流播失败,接上已缓存 5% 的边播")
                        self.beginProgressive(feed: feed, generation: gen,
                                              attempt: attempt)
                    } else {
                        // 流播起不来:降级等缓存到 5%/下完播本地
                        self.waitingForCache = true
                        self.isBuffering = true
                    }
                }
            }
        }
        streamTimeControlObservation = player.observe(
            \.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.generation == gen,
                      self.attemptCounter == attempt,
                      self.streamPlayer === player else { return }
                switch player.timeControlStatus {
                case .playing:
                    AppLog.log("AVPlayer", "timeControl=playing")
                case .waitingToPlayAtSpecifiedRate:
                    AppLog.warn("AVPlayer", "timeControl=waiting 原因=\(player.reasonForWaitingToPlay?.rawValue ?? "?")")
                case .paused:
                    AppLog.log("AVPlayer", "timeControl=paused")
                @unknown default:
                    AppLog.log("AVPlayer", "timeControl=其他")
                }
            }
        }
        streamEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == gen, self.isPlaying else { return }
                self.next(manual: false)
            }
        }

        try? AVAudioSession.sharedInstance().setActive(true)
        if !userPausedWhileBuffering {
            AppLog.log("AVPlayer", "play() 已调用\(progressive ? "(边播立即播放)" : "")")
            if progressive {
                player.playImmediately(atRate: 1)
            } else {
                player.play()
            }
            isPlaying = true
            anchorPosition = currentTime
            anchorDate = Date()
        }
        updateNowPlaying()
    }

    /// 缓存下完:流播中切本地文件,在当前位置续播(均衡器随之恢复)
    private func switchToLocalFile(_ localURL: URL, trackKey: String) {
        guard var track = currentTrack, track.id == trackKey else {
            AppLog.warn("播放", "切本地被忽略(曲目已变) \(localURL.lastPathComponent)")
            return
        }
        let position = currentTime
        AppLog.log("播放", "切本地续播 \(localURL.lastPathComponent) 位置=\(Int(position))s")
        // 等缓存时 isPlaying 是 false,但用户没按过暂停就该自动出声
        let wasPlaying = (isPlaying || waitingForCache || isBuffering)
            && !userPausedWhileBuffering
        teardownStream()
        waitingForCache = false
        fallbackStatus = nil
        track.url = localURL
        track.formatInfo = (track.formatInfo ?? AudioFormatInfo())
            .merged(with: LibraryManager.probeFormatInfo(
                url: localURL, duration: track.duration))
        if queue.indices.contains(queueIndex) {
            queue[queueIndex] = track
            queueTracks = queue
        }
        currentTrack = track
        startLocalTrack(track, from: position, autoplay: wasPlaying)
    }

    private func teardownStream() {
        streamStatusObservation?.invalidate()
        streamStatusObservation = nil
        streamTimeControlObservation?.invalidate()
        streamTimeControlObservation = nil
        if let streamEndObserver {
            NotificationCenter.default.removeObserver(streamEndObserver)
            self.streamEndObserver = nil
        }
        streamPlayer?.pause()
        streamPlayer?.replaceCurrentItem(with: nil)
        streamPlayer = nil
        streamItem = nil
        progressiveLoader = nil
        activeProgressiveFeed = nil
        isProgressive = false
        streamStartedAt = nil
        streamDidStartPlaying = false
    }

    // MARK: - 内部调度

    private func schedule(from time: TimeInterval, file: AVAudioFile) {
        generation += 1
        let gen = generation
        playerNode.stop()
        let sampleRate = file.processingFormat.sampleRate
        // 夹住起始帧:负数/越界/NaN 转 AVAudioFramePosition 会 trap
        let safeTime = time.isFinite ? max(time, 0) : 0
        startFrame = min(AVAudioFramePosition(safeTime * sampleRate), max(file.length - 1, 0))
        let remaining = file.length - startFrame
        guard remaining > 0 else { return }
        playerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            // 超长文件 remaining 可能超过 UInt32 上限,直接转 AVAudioFrameCount 会 trap
            frameCount: AVAudioFrameCount(min(remaining, Int64(UInt32.max))),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == gen, self.isPlaying else { return }
                self.next(manual: false)
            }
        }
    }

    private func startTimer() {
        stopTimer()
        // 0.1 秒刷新 + common 模式:拖动/滚动时也不停摆,进度平滑
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func tick() {
        // 无缝衔接:定期看下一首能不能预加载了(feed 过 5%/
        // 缓存下完/本地文件),切歌前备好
        if Date().timeIntervalSince(lastPrepareCheck) > 2 {
            lastPrepareCheck = Date()
            // 预缓存门控:当前歌起播且缓存不忙/临近结尾才放行
            precacheNext()
            prepareNextIfPossible()
        }
        // 云端:更新缓存进度;流播出声后关掉缓冲状态;超时没出声降级等缓存
        if let track = currentTrack, track.isCloud {
            let fraction: Double?
            if track.effectiveSource.isMultiSource {
                fraction = multi?.cacheFraction(key: track.id)
            } else if let qid = track.qobuzId {
                fraction = qobuz?.cacheFraction(forTrackId: qid)
            } else {
                fraction = nil
            }
            if let fraction {
                cacheProgress = fraction
            }
            // 5% 起播兜底轮询:回调万一丢了/竞态错过,
            // 这里每 0.1 秒查 feed,过阈值立刻起播;
            // 没过阈值但进度已过 5% 时限频记诊断日志,
            // 能看出卡在写盘/阈值/队列哪一步。
            if !streamDidStartPlaying, !isProgressive, !cacheFailed,
               isBuffering || waitingForCache {
                let feed: ProgressiveFeed?
                if track.effectiveSource.isMultiSource {
                    feed = multi?.progressiveFeed(key: track.id)
                } else if let qid = track.qobuzId {
                    feed = qobuz?.progressiveFeed(trackId: qid)
                } else {
                    feed = nil
                }
                if let feed, feed.isReady, !feed.isFailed,
                   progressiveRetryAllowed(feed: feed) {
                    AppLog.log("播放", "tick 兜底:缓存已过 5%(进度=\(Int((cacheProgress ?? 0) * 100))% 已写=\(feed.writtenBytes)B),起播")
                    offerProgressive(feed: feed, generation: generation,
                                     attempt: attemptCounter)
                } else if (cacheProgress ?? 0) >= 0.05,
                          Date().timeIntervalSince(lastProgressivePollLog) > 2 {
                    lastProgressivePollLog = Date()
                    if let feed {
                        AppLog.warn("播放", "缓存进度 \(Int((cacheProgress ?? 0) * 100))% 未起播:已写=\(feed.writtenBytes)B 阈值=\(feed.readyThreshold)B 估算=\(feed.estimatedBytes)B 完成=\(feed.isFinished ? "是" : "否") 边播失败=\(progressiveFailureCount)次 waiting=\(waitingForCache ? "是" : "否") streamPlayer=\(streamPlayer == nil ? "无" : "有")")
                    } else {
                        AppLog.warn("播放", "缓存进度 \(Int((cacheProgress ?? 0) * 100))% 未起播:没有 feed(下载还没开始?队列被占) waiting=\(waitingForCache ? "是" : "否")")
                    }
                }
            }
        }
        if let streamPlayer, let item = streamItem {
            let t = streamPlayer.currentTime().seconds
            if t.isFinite, t > 0 {
                if !streamDidStartPlaying {
                    streamDidStartPlaying = true
                    AppLog.log("AVPlayer", "流播出声了(t=\(String(format: "%.1f", t))s)")
                    isBuffering = false
                    fallbackStatus = nil // 换源成功出声,提示撤掉
                    consecutiveFailures = 0
                    progressiveFailureCount = 0
                    progressiveRetryAfter = .distantPast
                }
                if isPlaying { currentTime = min(t, max(duration, t)) }
            }
            let itemDuration = item.duration.seconds
            if itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
            }
            let noSoundLimit: TimeInterval = isProgressive ? 8 : 15
            if !streamDidStartPlaying, let started = streamStartedAt,
               Date().timeIntervalSince(started) > noSoundLimit {
                AppLog.warn("AVPlayer", "\(Int(noSoundLimit)) 秒没出声,降级(边播=\(isProgressive ? "是" : "否") 模式=\(streamMode.rawValue) cacheFailed=\(cacheFailed ? "是" : "否"))")
                // 15 秒还没出声(多半是流格式/网络问题):降级等缓存;
                // 纯流媒体或缓存已失败没得等,走兜底链换下一家
                let timedOutTrack = currentTrack
                let pendingFeed = pendingProgressiveFeed
                let wasProgressive = isProgressive
                let activeFeed = activeProgressiveFeed
                teardownStream()
                if wasProgressive, !progressiveRestarted,
                   let activeFeed, !activeFeed.isFailed, !cacheFailed {
                    // 边播 item 卡住没出声:换新 loader/item 重起一次
                    progressiveRestarted = true
                    AppLog.warn("播放", "边播无声,重启一次 已写=\(activeFeed.writtenBytes)B 完成=\(activeFeed.isFinished ? "是" : "否")")
                    beginProgressive(feed: activeFeed,
                                     generation: generation,
                                     attempt: attemptCounter)
                } else if let pendingFeed, !cacheFailed, !wasProgressive {
                    AppLog.log("播放", "流播超时,接上已缓存 5% 的边播")
                    beginProgressive(feed: pendingFeed,
                                     generation: generation,
                                     attempt: attemptCounter)
                } else if (streamMode == .streamOnly && !wasProgressive) || cacheFailed {
                    if let timedOutTrack {
                        handleSourceFailure(timedOutTrack,
                                            generation: generation,
                                            attempt: attemptCounter)
                    }
                } else {
                    waitingForCache = true
                    isBuffering = true
                }
            }
            return
        }
        // 本地:锚点+墙钟计算,不依赖 lastRenderTime(暂停/seek 后常为 nil 或跳变)
        guard isPlaying, let anchorDate else { return }
        let elapsed = anchorPosition + Date().timeIntervalSince(anchorDate)
        currentTime = min(max(elapsed, 0), duration)
    }

    // MARK: - 均衡器

    func setEQGain(band: Int, gain: Float) {
        guard eqGains.indices.contains(band) else { return }
        eqGains[band] = gain
        eq.bands[band].gain = gain
        saveEQ()
    }

    func applyEQPreset(_ gains: [Float]) {
        for (i, gain) in gains.enumerated() where eqGains.indices.contains(i) {
            eqGains[i] = gain
            eq.bands[i].gain = gain
        }
        saveEQ()
    }

    private func saveEQ() {
        UserDefaults.standard.set(eqGains, forKey: "eqGains")
    }

    private func loadEQ() {
        if let saved = UserDefaults.standard.array(forKey: "eqGains") as? [Float],
           saved.count == eqGains.count {
            applyEQPreset(saved)
        }
    }

    // MARK: - 锁屏 / 远程控制

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            Task { @MainActor in self?.seek(to: time) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let image = track.coverImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
