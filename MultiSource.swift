import Foundation
import SwiftUI

// MARK: - 私人服务器 / Tidal / Deezer 音源 + QQ 榜单请求
//
// 在线音源:私人服务器(Subsonic,自己的歌)与 Qobuz(见
// QobuzService)按音源优先级排,其后 Tidal、Deezer(见
// ExtraSources,填自己账号凭证才出现)。网易云/QQ/酷狗/咪咕
// 已全部删除;QQ 音乐只在发现页保留榜单列表,点歌按兜底链
// 匹配播放。Spotify 不加。
// 歌词/封面补全来源(LRCLIB/网易云/QQ 歌词接口,见
// MetadataMatcher)不算音源,保留不动,但不再带任何登录 cookie。

/// QQ 相关请求(发现页 QQ 榜单、QQ 歌词补全)统一机型:
/// iPhone 16 Pro 写死,不读真机型号。全工程只定义这一处,
/// 别在别处再拼 UA。
enum QQDevice {
    static let modelName = "iPhone 16 Pro"
    /// iPhone 16 Pro 的机型标识
    static let modelIdentifier = "iPhone17,1"
    static let systemVersion = "18_5"
    /// 榜单/歌词用的 Safari UA(iPhone 16 Pro + iOS 18.5)
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS \(systemVersion) like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 "
        + "Mobile/15E148 Safari/604.1"
}

/// 私人服务器搜索结果里的一首歌(统一形状,行组件和队列共用)
struct SourceTrack: Identifiable {
    let source: TrackSource
    let sourceId: String // Subsonic 歌曲 id
    let title: String
    let artist: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
    /// 行内音质标签,如 "FLAC" / "MP3 320k"(实际音质播时再更新)
    let qualityLabel: String
    /// 私人服务器文件后缀(flac/mp3…),下载落盘定扩展名用
    var extra: String? = nil

    var id: String { "\(source.rawValue):\(sourceId)" }

    /// 显示兜底:任何字段为空都不显示空白
    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "未知歌曲" : t
    }
    var displayArtist: String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知歌手" : a
    }
    var displayAlbum: String {
        let a = album.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知专辑" : a
    }

    var playerTrack: Track {
        Track(url: URL(string: "\(source.rawValue)://track/\(sourceId)")!,
              title: displayTitle,
              artist: displayArtist,
              album: displayAlbum,
              duration: duration,
              coverData: nil,
              embeddedLyrics: nil,
              qualityText: "\(source.label) · \(qualityLabel)",
              qobuzId: nil,
              coverURL: coverURL,
              source: source,
              sourceId: sourceId,
              sourceExtra: extra)
    }
}

enum MultiSourceError: Error {
    /// 本音源播不了(播放引擎会按兜底链自动换下一家)
    case unplayable(String)
    case network
}

enum MultiSourceService {
    static let browserUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    // MARK: 通用请求(QQ 榜单用)

    static func fetchJSON(_ request: URLRequest) async -> [String: Any]? {
        var request = request
        request.timeoutInterval = 10
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        return dict
    }

    /// QQ 榜单专用 GET:机型写死 iPhone 16 Pro 的 UA,不带登录 cookie
    static func qqRequest(_ urlString: String) -> URLRequest? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: 搜索(失败返回 nil,界面静默隐藏该区)

    static func search(_ source: TrackSource, query: String) async -> [SourceTrack]? {
        switch source {
        case .subsonic: return await SubsonicService.search(query: query)
        case .tidal: return await TidalService.search(query: query)
        case .deezer: return await DeezerService.search(query: query)
        case .local, .qobuz: return nil
        }
    }

    /// 换源兜底用:在指定音源搜同名同歌手,挑最像的一首。
    /// 分数门槛和 Qobuz 匹配一致(歌名至少像、总分过线),
    /// 宁可说没找到,也不乱播错歌。没配置/没填凭证的家
    /// 搜索直接返回 nil 跳过;私人服务器连不上时短超时
    /// (6 秒),免得每首榜单歌都白等。
    static func resolveMatch(source: TrackSource, title: String,
                             artist: String) async -> SourceTrack? {
        guard source.isMultiSource else { return nil }
        AppLog.log("换源", "在\(source.label)找「\(title)」- \(artist)")
        let query = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        let results: [SourceTrack]?
        if source == .subsonic {
            results = await SubsonicService.search(query: query, timeout: 6)
        } else {
            results = await search(source, query: query)
        }
        guard let results, !results.isEmpty else {
            AppLog.warn("换源", "\(source.label)没搜到(或没配置/连不上)")
            return nil
        }
        AppLog.log("换源", "\(source.label)搜到 \(results.count) 首,挑最像的")
        var best: (item: SourceTrack, score: Int)?
        for item in results {
            let titleScore = QobuzDownloader.nameScore(item.title, title)
            let artistScore = QobuzDownloader.nameScore(item.artist, artist)
            let score = titleScore * 2 + artistScore
            if best == nil || score > best!.score {
                best = (item, score)
            }
        }
        guard let best,
              QobuzDownloader.nameScore(best.item.title, title) >= 2,
              best.score >= 5 else {
            AppLog.warn("换源", "\(source.label)最像的「\(best?.item.title ?? "?")」分数不够(best=\(best?.score ?? -1)),不乱播")
            return nil
        }
        AppLog.log("换源", "\(source.label)匹配上「\(best.item.title)」- \(best.item.artist)(score=\(best.score))")
        return best.item
    }

    // MARK: 播放地址(流播和下载共用;拿不到抛 unplayable)

    /// 返回 (播放地址, 实际音质文字, 文件扩展名)。
    /// Deezer 文件是加密的,没有可直接流播的地址:抛错让
    /// 播放引擎等下载解密完播本地(纯流模式下到临时目录)。
    static func streamURL(for track: Track) async throws -> (URL, String, String) {
        AppLog.log("取流", "\(track.effectiveSource.label)「\(track.title)」")
        switch track.effectiveSource {
        case .subsonic: return try await SubsonicService.streamURL(for: track)
        case .tidal: return try await TidalService.streamURL(for: track)
        case .deezer:
            AppLog.log("取流", "Deezer 无直链,等下载解密")
            throw MultiSourceError.unplayable("Deezer 需下载解密后播放")
        case .local, .qobuz:
            throw MultiSourceError.unplayable("不是多音源曲目")
        }
    }

    /// 下载计划:(下载地址, 扩展名, 是否 Deezer 加密文件需解密)
    static func downloadPlan(for track: Track) async throws
        -> (URL, String, Bool) {
        switch track.effectiveSource {
        case .deezer:
            let info = try await DeezerService.downloadInfo(for: track)
            AppLog.log("下载", "Deezer 计划 ext=\(info.ext) 需解密 \(AppLog.url(info.url))")
            return (info.url, info.ext, true)
        case .subsonic, .tidal:
            let (url, quality, ext) = try await streamURL(for: track)
            AppLog.log("下载", "\(track.effectiveSource.label) 计划 \(quality) ext=\(ext) \(AppLog.url(url))")
            return (url, ext, false)
        case .local, .qobuz:
            throw MultiSourceError.unplayable("不是多音源曲目")
        }
    }

    // MARK: 歌词(下载落库时顺手存同名 .lrc,拿不到静默)

    static func lyrics(for track: Track) async -> String? {
        switch track.effectiveSource {
        case .subsonic:
            // 服务器自带歌词(同步歌词优先),没有靠联网补全
            return await SubsonicService.lyrics(for: track)
        case .local, .qobuz, .tidal, .deezer:
            // Tidal/Deezer 不取歌词,靠联网补全(MetadataMatcher)
            return nil
        }
    }
}

// MARK: - 多音源下载/缓存 store(私人服务器 / Tidal / Deezer)
//
// 和 Qobuz 一样的边听三模式落点:下载进 Music 库 / 缓存进 Cache /
// 纯流不存。索引按「音源:id」存,和 Qobuz 的索引分开文件,
// 已下载标记互不干扰。手动下载按钮始终进库。
// 例外:Deezer 文件加密必须下完解密才能播,纯流模式下到
// 临时目录播,不进库不进缓存索引,系统自动清理。

@MainActor
final class MultiSourceStore: ObservableObject {
    @Published var downloadedKeys: Set<String> = []
    @Published var downloadFinishedCount = 0
    @Published private(set) var states: [String: QDownloadState] = [:]
    @Published var errorMessage: String?

    private var downloadedFiles: [String: String] = [:]
    private var cachedFiles: [String: String] = [:]
    private var fractions: [String: Double] = [:]
    /// 每首歌最近一次失败的具体原因(哪一步失败),界面提示用
    private(set) var lastFailure: [String: String] = [:]
    private var handlers: [String: [(URL?) -> Void]] = [:]

    private struct Job {
        let track: Track
        let cacheOnly: Bool
        /// Deezer 纯流模式:下到临时目录解密播放,不落索引
        var tempOnly: Bool = false
    }
    private var pending: [Job] = []
    private var isProcessing = false
    private var activeSession: URLSession?

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var musicURL: URL {
        let url = documentsURL.appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var cacheURL: URL {
        let url = documentsURL.appendingPathComponent("Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var downloadedIndexURL: URL {
        documentsURL.appendingPathComponent(".multisource-downloaded.json")
    }
    private var cachedIndexURL: URL {
        documentsURL.appendingPathComponent(".multisource-cache.json")
    }

    init() {
        downloadedFiles = loadIndex(downloadedIndexURL)
        cachedFiles = loadIndex(cachedIndexURL)
        downloadedKeys = Set(downloadedFiles.keys)
    }

    private func loadIndex(_ url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded.filter { _, relPath in
            FileManager.default.fileExists(
                atPath: documentsURL.appendingPathComponent(relPath).path)
        }
    }

    private func saveIndex(_ dict: [String: String], to url: URL) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func record(key: String, fileURL: URL, cacheOnly: Bool) {
        let docPath = documentsURL.path
        let relPath = fileURL.path.hasPrefix(docPath + "/")
            ? String(fileURL.path.dropFirst(docPath.count + 1))
            : fileURL.lastPathComponent
        if cacheOnly {
            cachedFiles[key] = relPath
            saveIndex(cachedFiles, to: cachedIndexURL)
        } else {
            downloadedFiles[key] = relPath
            downloadedKeys.insert(key)
            saveIndex(downloadedFiles, to: downloadedIndexURL)
        }
    }

    func isDownloaded(key: String) -> Bool {
        guard downloadedKeys.contains(key),
              let relPath = downloadedFiles[key] else { return false }
        return FileManager.default.fileExists(
            atPath: documentsURL.appendingPathComponent(relPath).path)
    }

    func queueState(key: String) -> QDownloadState? { states[key] }

    /// 本地已有文件(已下载优先,其次缓存)返回 URL
    func localFileURL(key: String) -> URL? {
        for relPath in [downloadedFiles[key], cachedFiles[key]] {
            guard let relPath else { continue }
            let url = documentsURL.appendingPathComponent(relPath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    func cacheFraction(key: String) -> Double? {
        guard let state = states[key], state == .pending || state == .downloading
        else { return nil }
        return state == .pending ? 0 : (fractions[key] ?? 0)
    }

    /// 清缓存时清掉多音源缓存索引(文件由 Qobuz 层统一删 Cache 目录)
    func clearCacheIndex() {
        cachedFiles = [:]
        saveIndex(cachedFiles, to: cachedIndexURL)
    }

    /// 边听时存歌,落点看边听模式;纯流模式直接返回不存不回调。
    /// 已有本地文件直接回调;已在队列只挂回调不重复下。
    func cacheTrack(_ track: Track, mode: StreamCacheMode, priority: Bool,
                    completion: @escaping (URL?) -> Void) {
        let key = track.id
        if let local = localFileURL(key: key) {
            AppLog.log("下载", "\(track.effectiveSource.label)「\(track.title)」本地已有 \(local.lastPathComponent)")
            completion(local)
            return
        }
        if mode == .streamOnly {
            // 只有 Deezer 需要下完解密才能播:下到临时目录
            guard track.effectiveSource == .deezer else { return }
            AppLog.log("下载", "Deezer 纯流模式:下到临时目录解密「\(track.title)」")
            handlers[key, default: []].append(completion)
            enqueue(Job(track: track, cacheOnly: true, tempOnly: true),
                    priority: priority)
            return
        }
        handlers[key, default: []].append(completion)
        enqueue(Job(track: track, cacheOnly: mode == .cache), priority: priority)
    }

    /// 手动点下载按钮:始终进音乐库
    func downloadSingle(_ track: Track) {
        let key = track.id
        AppLog.log("下载", "手动下载 \(track.effectiveSource.label)「\(track.title)」")
        if isDownloaded(key: key) {
            AppLog.log("下载", "已下载过,跳过")
            return
        }
        enqueue(Job(track: track, cacheOnly: false), priority: false)
    }

    private func enqueue(_ job: Job, priority: Bool) {
        let key = job.track.id
        if states[key] == .pending || states[key] == .downloading {
            if priority, let idx = pending.firstIndex(where: { $0.track.id == key }),
               idx > 0 {
                let item = pending.remove(at: idx)
                pending.insert(item, at: 0)
            }
            return
        }
        states[key] = .pending
        fractions[key] = 0
        if priority {
            pending.insert(job, at: 0)
        } else {
            pending.append(job)
        }
        guard !isProcessing else { return }
        isProcessing = true
        Task { await processQueue() }
    }

    private func processQueue() async {
        while !pending.isEmpty {
            let job = pending.removeFirst()
            let key = job.track.id
            states[key] = .downloading
            fractions[key] = max(fractions[key] ?? 0, 0.01) // 取流阶段也别显示 0%
            AppLog.log("下载", "开始 \(job.track.effectiveSource.label)「\(job.track.title)」落点=\(job.tempOnly ? "临时" : (job.cacheOnly ? "缓存" : "音乐库"))")
            do {
                let dest = try await download(job)
                AppLog.log("下载", "完成「\(job.track.title)」-> \(dest.lastPathComponent)")
                if !job.tempOnly {
                    record(key: key, fileURL: dest, cacheOnly: job.cacheOnly)
                }
                states[key] = .done
                fractions[key] = 1
                if !job.cacheOnly {
                    downloadFinishedCount += 1
                }
                fireHandlers(key: key, url: dest)
            } catch {
                states[key] = .failed
                // 具体卡在哪一步记下来,别只给一句笼统失败
                let reason: String
                if let multiError = error as? MultiSourceError,
                   case .unplayable(let message) = multiError {
                    reason = message
                } else if (error as? URLError)?.code == .timedOut
                            || (error as? URLError)?.code == .cancelled {
                    reason = "\(job.track.effectiveSource.label) 下载超时/停滞,已取消"
                } else {
                    reason = "\(job.track.effectiveSource.label) 下载失败:"
                        + error.localizedDescription
                }
                lastFailure[key] = reason
                AppLog.error("下载", "失败「\(job.track.title)」:\(reason)")
                let hadHandlers = handlers[key] != nil
                fireHandlers(key: key, url: nil)
                if !hadHandlers {
                    // 手动下载失败才弹提示;边听缓存失败由播放引擎处理
                    errorMessage = "「\(job.track.title)」\(reason)"
                }
            }
        }
        isProcessing = false
    }

    private func fireHandlers(key: String, url: URL?) {
        let list = handlers.removeValue(forKey: key) ?? []
        for handler in list { handler(url) }
    }

    private func download(_ job: Job) async throws -> URL {
        let (streamURL, ext, needsDecrypt) =
            try await MultiSourceService.downloadPlan(for: job.track)
        let folder = job.tempOnly
            ? FileManager.default.temporaryDirectory
            : (job.cacheOnly ? cacheURL : musicURL)
        let name = "\(clean(job.track.artist)) - \(clean(job.track.title)).\(ext)"
        let dest = folder.appendingPathComponent(name)
        // 已有同名文件但不是音频(上次失败留的加密残片/错误页):
        // 删掉重下,别每次都卡在同一个坏文件上
        if FileManager.default.fileExists(atPath: dest.path),
           !Self.looksLikeAudio(dest) {
            AppLog.warn("下载", "同名文件不是音频(残片),删掉重下:\(dest.lastPathComponent)")
            try? FileManager.default.removeItem(at: dest)
        }
        if !FileManager.default.fileExists(atPath: dest.path) {
            try await downloadFile(from: streamURL, to: dest, key: job.track.id,
                                   estimatedBytes: Self.estimatedBytes(
                                       ext: ext, duration: job.track.duration))
            if needsDecrypt {
                // Deezer 条纹加密:解密后才是能播的音频文件。
                // 纯 Swift 解密几十 MB 不能在主线程跑(界面会冻住、
                // 进度不动像卡死),丢后台线程。
                guard let trackId = job.track.sourceId else {
                    try? FileManager.default.removeItem(at: dest)
                    throw MultiSourceError.unplayable("Deezer 曲目缺 id")
                }
                let encSize = (try? FileManager.default.attributesOfItem(
                    atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
                AppLog.log("Deezer", "开始解密 \(dest.lastPathComponent)(\(encSize)B)")
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Blowfish.decryptDeezerFile(at: dest,
                                                       trackId: trackId)
                    }.value
                    AppLog.log("Deezer", "解密完成,像音频=\(Self.looksLikeAudio(dest) ? "是" : "否")")
                } catch {
                    AppLog.error("Deezer", "解密失败:\(error.localizedDescription)")
                    try? FileManager.default.removeItem(at: dest)
                    throw MultiSourceError.unplayable(
                        "Deezer 解密失败:\(error.localizedDescription)")
                }
            }
            // 校验真是音频文件:防把 404 错误页/没解开的加密文件存成歌
            guard Self.looksLikeAudio(dest) else {
                AppLog.error("下载", "下完校验不是音频,删掉:\(dest.lastPathComponent)")
                try? FileManager.default.removeItem(at: dest)
                throw MultiSourceError.unplayable(
                    needsDecrypt ? "Deezer 解密后不是音频(ARL/账号权限问题?)"
                                 : "下载到的不是音频")
            }
        }
        // 歌词顺手存同名 .lrc,拿不到静默
        if let lyrics = await MultiSourceService.lyrics(for: job.track) {
            let lrc = dest.deletingPathExtension().appendingPathExtension("lrc")
            try? lyrics.write(to: lrc, atomically: true, encoding: .utf8)
        }
        return dest
    }

    /// 文件头校验:MP3(ID3/帧同步)/FLAC/Ogg/M4A(ftyp),且大小像一首歌
    private static func looksLikeAudio(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 12)
        guard head.count >= 4 else { return false }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 100_000 else { return false }
        if head.starts(with: [0x49, 0x44, 0x33]) { return true } // ID3
        if head[0] == 0xFF, head[1] & 0xE0 == 0xE0 { return true } // MP3 帧
        if head.starts(with: [0x66, 0x4C, 0x61, 0x43]) { return true } // fLaC
        if head.starts(with: [0x4F, 0x67, 0x67, 0x53]) { return true } // OggS
        if head.starts(with: [0x52, 0x49, 0x46, 0x46]) { return true } // RIFF(WAV)
        if head.starts(with: [0x46, 0x4F, 0x52, 0x4D]) { return true } // FORM(AIFF)
        if head.count >= 8,
           Array(head[4..<8]) == [0x66, 0x74, 0x79, 0x70] { return true } // ftyp
        return false
    }

    private func clean(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        return s.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 带进度的单次下载(复用 Qobuz 的下载 delegate)。
    /// 防卡死:请求停滞 20 秒系统超时 + 看门狗——25 秒没收到
    /// 任何新字节就取消报错(走失败/换源),不再无限缓存 0%。
    /// CDN 不给 Content-Length 时按时长估总大小,进度才不会一直 0%
    private static func estimatedBytes(ext: String,
                                       duration: TimeInterval) -> Int64 {
        guard duration > 0 else { return 0 }
        let bytesPerSecond: Double = ext == "flac" ? 112_500 : 40_000
        return Int64(duration * bytesPerSecond)
    }

    private func downloadFile(from url: URL, to dest: URL, key: String,
                              estimatedBytes: Int64 = 0) async throws {
        AppLog.log("下载", "GET \(AppLog.url(url)) -> \(dest.lastPathComponent) 估算=\(estimatedBytes)B")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = QDownloadDelegate()
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 900
            let session = URLSession(configuration: config,
                                     delegate: delegate, delegateQueue: nil)
            activeSession = session
            // 看门狗状态(delegate 回调在后台队列,用锁保护)
            let lock = NSLock()
            var lastBytes: Int64 = 0
            var lastProgressAt = Date()
            var finished = false
            var lastMilestone = 0 // 已记的进度里程碑(25/50/75/90)
            func markFinished() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if finished { return false }
                finished = true
                return true
            }
            let task = session.downloadTask(with: url)
            delegate.onProgress = { [weak self] written, expected, _ in
                lock.lock()
                if written > lastBytes {
                    lastBytes = written
                    lastProgressAt = Date()
                }
                // 进度里程碑只记 25/50/75/90,别刷屏
                let totalForLog = expected > 0 ? expected : estimatedBytes
                var milestone = 0
                if totalForLog > 0 {
                    let pct = Int(Double(written) / Double(totalForLog) * 100)
                    for mark in [25, 50, 75, 90] where pct >= mark && mark > lastMilestone {
                        milestone = mark
                    }
                    if milestone > 0 { lastMilestone = milestone }
                }
                lock.unlock()
                if milestone > 0 {
                    AppLog.log("下载", "\(dest.lastPathComponent) 进度 \(milestone)%(\(written)/\(totalForLog)B)")
                }
                Task { @MainActor in
                    guard let self else { return }
                    // expected<=0(CDN 没给总大小)时用估算值,
                    // 封顶 99%,下完由上层置 100%
                    let total = expected > 0 ? expected : estimatedBytes
                    guard total > 0 else {
                        self.fractions[key] = 0.01
                        return
                    }
                    self.fractions[key] = min(
                        0.99, Double(written) / Double(total))
                }
            }
            delegate.onFinish = { [weak self] location in
                guard markFinished() else { return }
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: location.path)[.size] as? NSNumber)?.int64Value ?? 0
                AppLog.log("下载", "下完 \(dest.lastPathComponent)(\(size)B)")
                do {
                    try FileManager.default.moveItem(at: location, to: dest)
                    Task { @MainActor in self?.activeSession = nil }
                    cont.resume()
                } catch {
                    AppLog.error("下载", "搬文件失败 \(dest.lastPathComponent):\(error.localizedDescription)")
                    Task { @MainActor in self?.activeSession = nil }
                    cont.resume(throwing: error)
                }
            }
            delegate.onError = { [weak self] error in
                guard markFinished() else { return }
                AppLog.error("下载", "下载出错 \(dest.lastPathComponent):\(error.localizedDescription)")
                Task { @MainActor in self?.activeSession = nil }
                cont.resume(throwing: error)
            }
            task.resume()
            // 看门狗:每 5 秒查一次,25 秒无新字节就取消任务,
            // onError 会以取消错误收尾 -> 上层失败提示/换源
            Task.detached {
                while true {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    lock.lock()
                    let done = finished
                    let stalled = Date().timeIntervalSince(lastProgressAt) > 25
                    lock.unlock()
                    if done { return }
                    if stalled {
                        AppLog.warn("下载", "25 秒无新字节,看门狗取消 \(dest.lastPathComponent)")
                        task.cancel()
                        return
                    }
                }
            }
        }
    }
}

// MARK: - 多音源搜索结果行

/// 搜索结果行:封面 + 歌名歌手 + 音质标签 + 下载按钮。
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
            // 音质小标签
            Text(item.qualityLabel)
                .font(.caption2.bold())
                .foregroundStyle(Theme.accent)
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
