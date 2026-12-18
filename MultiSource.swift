import Foundation
import SwiftUI

// MARK: - 私人服务器音源 + QQ 榜单请求
//
// 在线音源只保留两家:私人服务器(Subsonic,自己的歌,优先)
// 和 Qobuz(无损,见 QobuzService)。网易云/QQ/酷狗/咪咕的
// 搜索、播放、换源已全部删除;QQ 音乐只在发现页保留榜单
// 列表,点歌走私人服务器->Qobuz 匹配播放。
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
    /// 本音源播不了(播放引擎会自动换另一家:私人服务器<->Qobuz)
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

    // MARK: 搜索(只剩私人服务器;失败返回 nil,界面静默隐藏该区)

    static func search(_ source: TrackSource, query: String) async -> [SourceTrack]? {
        switch source {
        case .subsonic: return await SubsonicService.search(query: query)
        case .local, .qobuz: return nil
        }
    }

    /// 换源兜底用:在私人服务器搜同名同歌手,挑最像的一首。
    /// 分数门槛和 Qobuz 匹配一致(歌名至少像、总分过线),
    /// 宁可说没找到,也不乱播错歌。服务器没配置直接跳过;
    /// 配置了但连不上时短超时(6 秒),免得每首榜单歌都白等。
    static func resolveMatch(source: TrackSource, title: String,
                             artist: String) async -> SourceTrack? {
        guard source == .subsonic else { return nil }
        let query = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        guard let results = await SubsonicService.search(query: query,
                                                         timeout: 6),
              !results.isEmpty else { return nil }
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
              best.score >= 5 else { return nil }
        return best.item
    }

    // MARK: 播放地址(流播和下载共用;拿不到抛 unplayable)

    /// 返回 (播放地址, 实际音质文字, 文件扩展名)
    static func streamURL(for track: Track) async throws -> (URL, String, String) {
        switch track.effectiveSource {
        case .subsonic: return try await SubsonicService.streamURL(for: track)
        case .local, .qobuz:
            throw MultiSourceError.unplayable("不是私人服务器曲目")
        }
    }

    // MARK: 歌词(下载落库时顺手存同名 .lrc,拿不到静默)

    static func lyrics(for track: Track) async -> String? {
        switch track.effectiveSource {
        case .subsonic:
            // 服务器自带歌词(同步歌词优先),没有靠联网补全
            return await SubsonicService.lyrics(for: track)
        case .local, .qobuz:
            return nil
        }
    }
}

// MARK: - 私人服务器下载/缓存 store
//
// 和 Qobuz 一样的边听三模式落点:下载进 Music 库 / 缓存进 Cache /
// 纯流不存。索引按「subsonic:id」存,和 Qobuz 的索引分开文件,
// 已下载标记互不干扰。手动下载按钮始终进库。

@MainActor
final class MultiSourceStore: ObservableObject {
    @Published var downloadedKeys: Set<String> = []
    @Published var downloadFinishedCount = 0
    @Published private(set) var states: [String: QDownloadState] = [:]
    @Published var errorMessage: String?

    private var downloadedFiles: [String: String] = [:]
    private var cachedFiles: [String: String] = [:]
    private var fractions: [String: Double] = [:]
    private var handlers: [String: [(URL?) -> Void]] = [:]

    private struct Job {
        let track: Track
        let cacheOnly: Bool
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

    /// 清缓存时清掉私人服务器缓存索引(文件由 Qobuz 层统一删 Cache 目录)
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
            completion(local)
            return
        }
        guard mode != .streamOnly else { return }
        handlers[key, default: []].append(completion)
        enqueue(Job(track: track, cacheOnly: mode == .cache), priority: priority)
    }

    /// 手动点下载按钮:始终进音乐库
    func downloadSingle(_ track: Track) {
        let key = track.id
        if isDownloaded(key: key) { return }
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
            do {
                let dest = try await download(job)
                record(key: key, fileURL: dest, cacheOnly: job.cacheOnly)
                states[key] = .done
                fractions[key] = 1
                if !job.cacheOnly {
                    downloadFinishedCount += 1
                }
                fireHandlers(key: key, url: dest)
            } catch {
                states[key] = .failed
                let hadHandlers = handlers[key] != nil
                fireHandlers(key: key, url: nil)
                if !hadHandlers {
                    // 手动下载失败才弹提示;边听缓存失败由播放引擎处理
                    errorMessage = "「\(job.track.title)」从私人服务器下不下来,"
                        + "检查服务器开着没、网络通不通。"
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
        let (streamURL, _, ext) = try await MultiSourceService.streamURL(for: job.track)
        let folder = job.cacheOnly ? cacheURL : musicURL
        let name = "\(clean(job.track.artist)) - \(clean(job.track.title)).\(ext)"
        let dest = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try await downloadFile(from: streamURL, to: dest, key: job.track.id)
            // 校验真是音频文件:防把 404 错误页存成歌
            guard Self.looksLikeAudio(dest) else {
                try? FileManager.default.removeItem(at: dest)
                throw MultiSourceError.unplayable("下载到的不是音频")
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

    /// 带进度的单次下载(复用 Qobuz 的下载 delegate)
    private func downloadFile(from url: URL, to dest: URL, key: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = QDownloadDelegate()
            let session = URLSession(configuration: .default,
                                     delegate: delegate, delegateQueue: nil)
            activeSession = session
            delegate.onProgress = { [weak self] written, expected, _ in
                Task { @MainActor in
                    guard let self, expected > 0 else { return }
                    self.fractions[key] = Double(written) / Double(expected)
                }
            }
            delegate.onFinish = { [weak self] location in
                do {
                    try FileManager.default.moveItem(at: location, to: dest)
                    Task { @MainActor in self?.activeSession = nil }
                    cont.resume()
                } catch {
                    Task { @MainActor in self?.activeSession = nil }
                    cont.resume(throwing: error)
                }
            }
            delegate.onError = { [weak self] error in
                Task { @MainActor in self?.activeSession = nil }
                cont.resume(throwing: error)
            }
            session.downloadTask(with: url).resume()
        }
    }
}

// MARK: - 私人服务器搜索结果行

/// 私人服务器搜索结果行:封面 + 歌名歌手 + 音质标签 + 下载按钮。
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
