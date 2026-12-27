// DownloaderKit 模块:清单同步
//
// 导入一份曲目清单(每行「歌名 - 歌手」或只有歌名),逐首在
// 自己的私人服务器(Subsonic/Navidrome)曲库里匹配,匹配上就下载进
// 音乐库。两种方式:
// - 自动:导入清单后(或点「全部下载」)按顺序逐首匹配+下载,已在
//   本地库的自动跳过;
// - 手动:清单里每一行有单独的下载按钮,只下那一首。
// 清单和每首的状态持久保存,切页面/重开 App 不丢。
// 只同步自己服务器上的歌,不做商业音源的批量抓取。

import Foundation
import Combine

public enum DownloadListStatus: String, Codable {
    case pending    // 待处理
    case working    // 匹配/下载中
    case done       // 已下载进库
    case local      // 本地已有,跳过
    case notFound   // 服务器曲库里没匹配上
    case failed     // 下载失败,可重试

    public var label: String {
        switch self {
        case .pending: return "待下载"
        case .working: return "下载中…"
        case .done: return "已下载"
        case .local: return "本地已有"
        case .notFound: return "服务器上没找到"
        case .failed: return "失败,可重试"
        }
    }
}

public struct DownloadListItem: Identifiable, Codable, Equatable {
    public var id: UUID = UUID()
    public var title: String
    public var artist: String
    public var status: DownloadListStatus = .pending

    public init(title: String, artist: String) {
        self.title = title
        self.artist = artist
    }

    /// 匹配/去重用的规范化键:小写、去空白和标点
    public var matchKey: String {
        DownloadListStore.normalize(title) + "|" + DownloadListStore.normalize(artist)
    }
}

@MainActor
public final class DownloadListStore: ObservableObject {
    @Published public private(set) var items: [DownloadListItem] = []
    /// 导入清单后是否自动开始下载(持久保存)
    @Published public var autoDownload: Bool {
        didSet { UserDefaults.standard.set(autoDownload, forKey: "downloadListAuto") }
    }
    @Published public private(set) var isProcessing = false

    private static let storageKey = "downloadListItems"

    public init() {
        autoDownload = UserDefaults.standard.bool(forKey: "downloadListAuto")
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([DownloadListItem].self, from: data) {
            // 上次中断在「下载中」的,恢复成待处理
            items = decoded.map {
                var item = $0
                if item.status == .working { item.status = .pending }
                return item
            }
        }
    }

    // MARK: 清单导入

    /// 解析清单文本并并入现有清单(按歌名+歌手去重)。
    /// 支持每行:「歌名 - 歌手」「歌手 - 歌名」需在界面选顺序时
    /// 统一按「歌名 - 歌手」;也支持只有歌名、带编号(1. / 01)、
    /// 带书名号《歌名》、制表符分隔。返回新增条数。
    @discardableResult
    public func importText(_ text: String) -> Int {
        let parsed = Self.parse(text)
        var known = Set(items.map(\.matchKey))
        var added = 0
        for item in parsed where !known.contains(item.matchKey) {
            items.append(item)
            known.insert(item.matchKey)
            added += 1
        }
        save()
        return added
    }

    public nonisolated static func parse(_ text: String) -> [DownloadListItem] {
        var result: [DownloadListItem] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            // 去掉行首编号:1. / 01 / 1、 / #1
            line = line.replacingOccurrences(
                of: #"^#?\d{1,3}\s*[.、)\]]\s*"#, with: "",
                options: .regularExpression)
            // 《歌名》形式:取书名号内为歌名,号外剩余作歌手
            var title = ""
            var artist = ""
            if let open = line.firstIndex(of: "《"),
               let close = line.firstIndex(of: "》"), open < close {
                title = String(line[line.index(after: open)..<close])
                artist = (String(line[..<open]) + String(line[line.index(after: close)...]))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " -–—·\t"))
            } else {
                let parts = line
                    .replacingOccurrences(of: "\t", with: " - ")
                    .components(separatedBy: " - ")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if parts.count >= 2 {
                    title = parts[0]
                    artist = parts[1]
                } else {
                    title = line
                }
            }
            title = title.trimmingCharacters(in: .whitespaces)
            artist = artist.trimmingCharacters(in: .whitespaces)
            if !title.isEmpty {
                result.append(DownloadListItem(title: title, artist: artist))
            }
        }
        return result
    }

    public func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        save()
    }

    public func clearFinished() {
        items.removeAll { $0.status == .done || $0.status == .local }
        save()
    }

    public func clearAll() {
        items.removeAll()
        save()
    }

    // MARK: 自动 / 手动下载

    /// 自动:按清单顺序逐首处理所有待下载/失败的条目。
    /// localKeys 是本地曲库已有的规范化键集合,命中的直接跳过。
    public func processAll(multi: MultiSourceStore, localKeys: Set<String>) async {
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }
        for item in items where item.status == .pending || item.status == .failed {
            await process(itemId: item.id, multi: multi, localKeys: localKeys)
        }
    }

    /// 手动:只处理清单里的一首。
    public func processOne(itemId: UUID, multi: MultiSourceStore,
                           localKeys: Set<String>) async {
        await process(itemId: itemId, multi: multi, localKeys: localKeys)
    }

    private func process(itemId: UUID, multi: MultiSourceStore,
                         localKeys: Set<String>) async {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        let item = items[index]
        if localKeys.contains(item.matchKey)
            || localKeys.contains(Self.normalize(item.title) + "|") {
            setStatus(itemId, .local)
            return
        }
        setStatus(itemId, .working)
        let query = item.artist.isEmpty ? item.title : "\(item.title) \(item.artist)"
        guard let candidates = await SubsonicService.search(query: query),
              let best = Self.bestMatch(for: item, in: candidates) else {
            setStatus(itemId, .notFound)
            return
        }
        let track = best.playerTrack
        if multi.isDownloaded(key: track.id) {
            setStatus(itemId, .done)
            return
        }
        let url: URL? = await withCheckedContinuation { continuation in
            multi.cacheTrack(track, mode: .download, priority: false) { localURL in
                continuation.resume(returning: localURL)
            }
        }
        setStatus(itemId, url != nil ? .done : .failed)
    }

    /// 在服务器搜索结果里挑最像清单条目的那首:
    /// 歌名规范化后相等优先,其次互相包含;歌手对上再加分。
    nonisolated static func bestMatch(for item: DownloadListItem,
                          in candidates: [SourceTrack]) -> SourceTrack? {
        let wantTitle = normalize(item.title)
        let wantArtist = normalize(item.artist)
        var best: (track: SourceTrack, score: Int)?
        for candidate in candidates {
            let title = normalize(candidate.title)
            var score = 0
            if title == wantTitle {
                score += 100
            } else if title.contains(wantTitle) || wantTitle.contains(title) {
                score += 40
            } else {
                continue
            }
            if !wantArtist.isEmpty {
                let artist = normalize(candidate.artist)
                if artist == wantArtist {
                    score += 30
                } else if artist.contains(wantArtist) || wantArtist.contains(artist) {
                    score += 15
                }
            }
            if best == nil || score > best!.score {
                best = (candidate, score)
            }
        }
        return best?.track
    }

    public nonisolated static func normalize(_ s: String) -> String {
        s.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    private func setStatus(_ itemId: UUID, _ status: DownloadListStatus) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        items[index].status = status
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}
