import SwiftUI
import UIKit
import ImageIO
import CryptoKit

// MARK: - 封面图缓存 + 降采样
//
// 首页卡顿/封面慢的解法统一在这里:
// - 内存缓存:NSCache,滚动回来直接命中
// - 磁盘缓存:降采样后的 JPEG 存 Caches 目录,重启 App
//   不用重新下载(以前只有 URLCache,经常被系统清掉)
// - 降采样:ImageIO 直接解到显示尺寸(点数 x 3),不全尺寸解码
// - 去重:同一封面同时被多行请求只下载一次,共用结果
// - 并发限流:同时最多 6 张在下,可见区优先于预取,
//   不跟歌曲流播抢带宽、不把连接打满
// - 预取:推荐行出现时提前下后面几张,横滑过去已经好了
// - 占位不闪:缓存命中首帧直接显示;没命中占位垫底,
//   图到了淡入,不先闪一下空白再跳图

enum CoverImageCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 64 * 1024 * 1024 // 约 64MB,够几百张小封面
        c.countLimit = 600
        return c
    }()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    private static let gate = CoverGate(limit: 6)
    private static let inFlight = CoverInFlight()

    /// 本地封面数据 -> 降采样图(带缓存)。key 用曲目 id,尺寸不同分开存。
    static func image(data: Data, key: String, maxPixel: CGFloat) -> UIImage? {
        let cacheKey = "\(key)@\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        guard let image = downsample(data: data, maxPixel: maxPixel) else {
            return nil
        }
        store(image, forKey: cacheKey)
        return image
    }

    /// 远程封面:内存 -> 磁盘(降采样图) -> 下载。
    /// 同一 URL+尺寸并发请求合并成一次下载。
    /// priority=true 是屏幕上正在显示的,排在预取前面。
    static func remoteImage(url: URL, maxPixel: CGFloat,
                            priority: Bool = true) async -> UIImage? {
        let key = cacheKey(url: url, maxPixel: maxPixel)
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let task = await inFlight.task(key: key) {
            await load(url: url, maxPixel: maxPixel, key: key,
                       priority: priority)
        }
        return await task.value
    }

    /// 预取一批封面(推荐行可见时调用):低优先级,
    /// 已缓存/正在下的自动跳过,只提前下前 16 张。
    static func prefetch(urls: [URL?], size: CGFloat) {
        let maxPixel = size * 3
        var seen = Set<String>()
        for url in urls.prefix(16) {
            guard let url else { continue }
            let key = cacheKey(url: url, maxPixel: maxPixel)
            guard seen.insert(key).inserted,
                  cache.object(forKey: key as NSString) == nil else {
                continue
            }
            Task(priority: .utility) {
                _ = await remoteImage(url: url, maxPixel: maxPixel,
                                      priority: false)
            }
        }
    }

    /// 同步查内存缓存(视图首帧能直接显示,不闪占位图)
    static func peek(url: URL, maxPixel: CGFloat) -> UIImage? {
        cache.object(forKey: cacheKey(url: url, maxPixel: maxPixel)
            as NSString)
    }

    private static func cacheKey(url: URL, maxPixel: CGFloat) -> String {
        "\(url.absoluteString)@\(Int(maxPixel))"
    }

    private static func load(url: URL, maxPixel: CGFloat, key: String,
                             priority: Bool) async -> UIImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        // 磁盘里存的是降采样好的 JPEG,读出来直接用
        if let data = try? Data(contentsOf: diskURL(key: key)),
           let image = UIImage(data: data) {
            store(image, forKey: key as NSString)
            return image
        }
        await gate.acquire(priority: priority)
        defer { Task { await gate.release() } }
        // 排队期间可能已被别的请求下好
        if let hit = cache.object(forKey: key as NSString) { return hit }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await session.data(
                for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let image = downsample(data: data, maxPixel: maxPixel)
        else {
            return nil
        }
        store(image, forKey: key as NSString)
        writeDisk(image, key: key)
        return image
    }

    // MARK: 磁盘缓存(Caches/CoverImages,系统空间紧张时可清)

    private static var diskDirectory: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(
            "CoverImages", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func diskURL(key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent("\(digest).jpg")
    }

    private static var didPruneDisk = false
    private static let pruneLock = NSLock()

    private static func writeDisk(_ image: UIImage, key: String) {
        let url = diskURL(key: key)
        Task.detached(priority: .utility) {
            if let data = image.jpegData(compressionQuality: 0.82) {
                try? data.write(to: url, options: .atomic)
            }
            pruneDiskIfNeeded()
        }
    }

    /// 磁盘封面总量封顶约 150MB,超了删最旧的;每次启动最多查一遍
    private static func pruneDiskIfNeeded() {
        pruneLock.lock()
        let shouldPrune = !didPruneDisk
        didPruneDisk = true
        pruneLock.unlock()
        guard shouldPrune else { return }
        let dir = diskDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys:
                [.fileSizeKey, .contentModificationDateKey]) else {
            return
        }
        var entries: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for file in files {
            let values = try? file.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            total += size
            entries.append((file, size,
                            values?.contentModificationDate ?? .distantPast))
        }
        let limit = 150 * 1024 * 1024
        guard total > limit else { return }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if total <= limit { break }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    private static func store(_ image: UIImage, forKey key: NSString) {
        let cost = Int(image.size.width * image.size.height
            * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key, cost: max(cost, 1))
    }

    /// ImageIO 降采样:不先全尺寸解码,内存和 CPU 都省一大截
    private static func downsample(data: Data, maxPixel: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options)
        else { return UIImage(data: data) }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 1),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }
}

/// 下载并发闸门:同时最多 limit 张,可见区(priority)插队到预取前面
private actor CoverGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(priority: Bool,
                           continuation: CheckedContinuation<Void, Never>)] = []

    init(limit: Int) { self.limit = limit }

    func acquire(priority: Bool) async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            if priority,
               let index = waiters.firstIndex(where: { !$0.priority }) {
                waiters.insert((priority, continuation), at: index)
            } else {
                waiters.append((priority, continuation))
            }
        }
    }

    func release() {
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            // 名额直接转给排队者,running 不变
            waiters.removeFirst().continuation.resume()
        }
    }
}

/// 同一封面并发请求合并:后来的直接等先发的那次下载结果
private actor CoverInFlight {
    private var tasks: [String: (id: UUID, task: Task<UIImage?, Never>)] = [:]

    func task(key: String,
              create: @escaping @Sendable () async -> UIImage?)
        async -> Task<UIImage?, Never> {
        if let existing = tasks[key] { return existing.task }
        let id = UUID()
        let task = Task<UIImage?, Never> { [weak self] in
            let result = await create()
            await self?.remove(key: key, id: id)
            return result
        }
        tasks[key] = (id, task)
        return task
    }

    private func remove(key: String, id: UUID) {
        if tasks[key]?.id == id { tasks[key] = nil }
    }
}

/// 远程封面视图:缓存命中首帧直接显示,没命中占位垫底淡入。
/// 替代 AsyncImage(不降采样、滚动回收后反复解码,是掉帧元凶)。
struct CachedRemoteCover: View {
    let url: URL
    let size: CGFloat
    @State private var image: UIImage?
    @State private var loadedKey: String?

    private var maxPixel: CGFloat { size * 3 } // 按 3x 屏准备,够清晰
    private var key: String { "\(url.absoluteString)@\(Int(maxPixel))" }

    init(url: URL, size: CGFloat) {
        self.url = url
        self.size = size
        // 首帧先查内存缓存:命中就不闪占位图
        let hit = CoverImageCache.peek(url: url, maxPixel: size * 3)
        _image = State(initialValue: hit)
        _loadedKey = State(initialValue: hit == nil ? nil
            : "\(url.absoluteString)@\(Int(size * 3))")
    }

    var body: some View {
        ZStack {
            CoverPlaceholder()
            if let image, loadedKey == key {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: min(12, size * 0.14)))
        .animation(.easeOut(duration: 0.18), value: loadedKey)
        .task(id: url) {
            if let hit = CoverImageCache.peek(url: url, maxPixel: maxPixel) {
                image = hit
                loadedKey = key
                return
            }
            // 不先清空旧图:占位垫底,新图到了再换,不闪空白
            let loaded = await CoverImageCache.remoteImage(
                url: url, maxPixel: maxPixel)
            guard !Task.isCancelled, let loaded else { return }
            image = loaded
            loadedKey = key
        }
    }
}

/// 无封面占位:渐变底 + 音符(深浅色都顺眼)
struct CoverPlaceholder: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.15)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .foregroundStyle(Color(.secondaryLabel))
        }
    }
}
