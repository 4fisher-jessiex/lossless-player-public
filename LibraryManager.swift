import Foundation
import AVFoundation
import UIKit
import ImageIO
import DownloaderKit

/// 音乐库:扫描沙盒 Documents(含「文件」App 拷进来的),解析标签
@MainActor
final class LibraryManager: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var isScanning = false
    @Published var importMessage: String?
    @Published var matchingText: String? // 联网补全进度,如「正在补全封面歌词 2/10」

    /// iOS 系统(AVAudioFile)能直接解码的格式。APE/OGG/DSF/WMA 等
    /// 系统解不了的不要进曲库列表,点了也播不了,只会让人以为文件坏了;
    /// 导入时遇到这类格式会明确提示先转 FLAC。
    nonisolated static let audioExtensions: Set<String> = [
        "flac", "mp3", "m4a", "m4b", "aac", "wav", "aiff", "aif", "caf",
        "alac", "mp2", "amr", "3gp", "mp4", "mov",
    ]

    /// 认得出是音频、但 iPhone 系统解不了的格式(导入时给明确提示)
    nonisolated static let unsupportedExtensions: Set<String> = [
        "ogg", "oga", "opus", "ape", "wma", "dsf", "dff", "wv", "tta",
        "tak", "mka", "mid", "midi",
    ]

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    var musicURL: URL {
        let url = documentsURL.appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    init() {
        Task { await rescan() }
    }

    /// 重新扫描 Documents 下所有音频文件
    func rescan() async {
        isScanning = true
        let root = documentsURL
        _ = musicURL // 确保 Music 文件夹存在,方便从「文件」App 往里拷
        let found = await Task.detached(priority: .userInitiated) { () async -> [Track] in
            var urls: [URL] = []
            if let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let url as URL in enumerator {
                    // Cache 是边听边缓存的文件夹,不进音乐库列表
                    if url.lastPathComponent == "Cache",
                       (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                        enumerator.skipDescendants()
                        continue
                    }
                    if LibraryManager.audioExtensions.contains(url.pathExtension.lowercased()) {
                        urls.append(url)
                    }
                }
            }
            let states = MetadataMatcher.loadStates()
            // 并行解析标签:歌多时逐首串行扫是启动慢的主因。
            // 分批 8 路并发,结果最后统一排序,顺序和串行一致。
            var found: [Track] = []
            found.reserveCapacity(urls.count)
            var start = 0
            while start < urls.count {
                let batch = Array(urls[start..<min(start + 8, urls.count)])
                let batchTracks = await withTaskGroup(of: Track.self) { group in
                    for url in batch {
                        group.addTask {
                            LibraryManager.loadTrack(
                                url: url,
                                cachedAlbum: states[url.lastPathComponent]?.album)
                        }
                    }
                    var collected: [Track] = []
                    for await track in group { collected.append(track) }
                    return collected
                }
                found.append(contentsOf: batchTracks)
                start += batch.count
            }
            return found
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }.value
        tracks = found
        isScanning = false
        // 扫描后自动联网补缺封面/歌词(已查过无结果的不会重试)
        Task { await matchMissing(force: false) }
    }

    /// 联网补全缺封面/专辑/歌词的歌。force=true 时无视「查过无结果」记录重试。
    /// 并发限制 3,失败静默跳过,不弹窗。
    func matchMissing(force: Bool, only track: Track? = nil) async {
        guard matchingText == nil else { return }
        var states = MetadataMatcher.loadStates()

        func needs(_ t: Track) -> (cover: Bool, lyrics: Bool) {
            let state = states[t.url.lastPathComponent]
            let cover = t.coverData == nil && (force || state?.noCover != true)
            let hasLRC = FileManager.default.fileExists(
                atPath: MetadataMatcher.lrcURL(for: t.url).path)
            let lyrics = !hasLRC && (t.embeddedLyrics?.isEmpty ?? true)
                && (force || state?.noLyrics != true)
            return (cover, lyrics)
        }

        let targets = (track.map { [$0] } ?? tracks).filter {
            let n = needs($0); return n.cover || n.lyrics
        }
        guard !targets.isEmpty else {
            if force { importMessage = "封面和歌词都齐了，不用补" }
            return
        }

        var done = 0
        matchingText = "正在补全封面歌词 0/\(targets.count)"
        // 分批并发,每批 3 首
        for batchStart in stride(from: 0, to: targets.count, by: 3) {
            let batch = Array(targets[batchStart..<min(batchStart + 3, targets.count)])
            let results = await withTaskGroup(
                of: (Track, MetadataMatcher.Result).self
            ) { group in
                for t in batch {
                    let n = needs(t)
                    group.addTask {
                        (t, await MetadataMatcher.match(
                            track: t, needCover: n.cover, needLyrics: n.lyrics))
                    }
                }
                var collected: [(Track, MetadataMatcher.Result)] = []
                for await pair in group { collected.append(pair) }
                return collected
            }
            for (t, result) in results {
                var state = states[t.url.lastPathComponent] ?? .init()
                if let album = result.album { state.album = album }
                if result.coverData != nil { state.coverDone = true; state.noCover = false }
                else if result.coverSearched { state.noCover = true }
                if result.gotLyrics { state.lyricsDone = true; state.noLyrics = false }
                else if result.lyricsSearched { state.noLyrics = true }
                states[t.url.lastPathComponent] = state

                // 反映到列表
                if let i = tracks.firstIndex(where: { $0.id == t.id }) {
                    if let data = result.coverData { tracks[i].coverData = data }
                    if let album = result.album, tracks[i].album == "未知专辑" {
                        tracks[i].album = album
                    }
                }
                done += 1
                matchingText = "正在补全封面歌词 \(done)/\(targets.count)"
            }
            MetadataMatcher.saveStates(states)
        }
        matchingText = nil
    }

    /// 从文件选择器导入(音频 + 同名 .lrc 一起选也能拷)
    func importFiles(_ urls: [URL]) async {
        let dest = musicURL
        let result = await Task.detached(priority: .userInitiated) { () -> (ok: Int, fail: [String]) in
            var ok = 0
            var fail: [String] = []
            for url in urls {
                let ext = url.pathExtension.lowercased()
                if LibraryManager.unsupportedExtensions.contains(ext) {
                    fail.append("\(url.lastPathComponent)：iPhone 系统解不了 \(ext.uppercased())，请先转成 FLAC 再导入")
                    continue
                }
                guard LibraryManager.audioExtensions.contains(ext) || ext == "lrc" else { continue }
                let needsAccess = url.startAccessingSecurityScopedResource()
                defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
                let target = dest.appendingPathComponent(url.lastPathComponent)
                do {
                    if FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.removeItem(at: target)
                    }
                    try FileManager.default.copyItem(at: url, to: target)
                    ok += 1
                } catch {
                    fail.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            return (ok, fail)
        }.value
        await rescan()
        if result.fail.isEmpty {
            importMessage = "导入成功 \(result.ok) 个文件"
        } else {
            importMessage = "导入成功 \(result.ok) 个，失败 \(result.fail.count) 个\n" + result.fail.joined(separator: "\n")
        }
    }

    func delete(_ track: Track) {
        try? FileManager.default.removeItem(at: track.url)
        let lrc = track.url.deletingPathExtension().appendingPathExtension("lrc")
        try? FileManager.default.removeItem(at: lrc)
        try? FileManager.default.removeItem(
            at: MetadataMatcher.cachedCoverURL(for: track.url))
        tracks.removeAll { $0.id == track.id }
    }

    // MARK: - 标签解析

    nonisolated static func loadTrack(url: URL, cachedAlbum: String? = nil) -> Track {
        let ext = url.pathExtension.lowercased()
        var title: String?
        var artist: String?
        var album: String?
        var cover: Data?
        var lyrics: String?
        var quality = ext.uppercased()

        if ext == "flac", let info = FLACMetadata.parse(url: url) {
            title = info.title
            artist = info.artist
            album = info.album
            cover = info.coverData
            lyrics = info.lyrics
            if info.sampleRate > 0 {
                let khz = Double(info.sampleRate) / 1000.0
                let khzText = khz.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
                quality = "FLAC \(info.bitsPerSample)bit/\(khzText)kHz"
            }
        }

        // AVFoundation 兜底(MP3/M4A/WAV 标签、时长、封面)
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(asset.duration)
        if title == nil || artist == nil || album == nil || cover == nil {
            // commonMetadata 对 FLAC 经常为空,再扫全部 metadata format
            var items = asset.commonMetadata
            for format in asset.availableMetadataFormats {
                items += asset.metadata(forFormat: format)
            }
            for item in items {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle: if title == nil { title = item.stringValue }
                case .commonKeyArtist: if artist == nil { artist = item.stringValue }
                case .commonKeyAlbumName: if album == nil { album = item.stringValue }
                case .commonKeyArtwork: if cover == nil { cover = item.dataValue }
                default: break
                }
            }
        }
        if lyrics == nil {
            for item in asset.metadata {
                if item.identifier == .iTunesMetadataLyrics || item.commonKey == .commonKeyDescription {
                    lyrics = item.stringValue
                    if lyrics != nil { break }
                }
            }
        }

        // 文件名兜底:「01 - 許嵩 - 想象之中」/「許嵩 - 想象之中」
        if title == nil || artist == nil {
            let parsed = parseFileName(url.deletingPathExtension().lastPathComponent)
            if title == nil { title = parsed.title }
            if artist == nil { artist = parsed.artist }
        }

        // 联网匹配的缓存:封面文件 + 专辑名
        if cover == nil {
            cover = try? Data(contentsOf: MetadataMatcher.cachedCoverURL(for: url))
        }
        if album == nil { album = cachedAlbum }
        cover = shrinkCover(cover)

        return Track(
            url: url,
            title: title ?? url.deletingPathExtension().lastPathComponent,
            artist: artist ?? "未知歌手",
            album: album ?? "未知专辑",
            duration: duration.isFinite ? duration : 0,
            coverData: cover,
            embeddedLyrics: lyrics,
            qualityText: quality
        )
    }

    /// 拆文件名:去掉开头的曲目号,剩下「歌手 - 歌名」两段则拆开
    nonisolated static func parseFileName(_ name: String) -> (title: String?, artist: String?) {
        var parts = name.components(separatedBy: " - ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // 第一段是纯数字/曲目号(如 01、1、01.)就丢掉
        if parts.count > 1, let first = parts.first,
           first.allSatisfy({ $0.isNumber || $0 == "." }) {
            parts.removeFirst()
        }
        switch parts.count {
        case 0: return (nil, nil)
        case 1: return (parts[0], nil)
        default:
            // 歌名里可能还有「 - 」,只拆第一段作歌手,其余拼回歌名
            return (parts.dropFirst().joined(separator: " - "), parts[0])
        }
    }
}


extension LibraryManager {
    /// 封面瘦身:内嵌封面常有几 MB 原图,整库都捏在内存里很浪费。
    /// 超过约 600KB 的降采样到最长边 1024px 并转 JPEG,
    /// 播放页大封面依然清晰,内存占用降一个数量级。
    nonisolated static func shrinkCover(_ data: Data?) -> Data? {
        guard let data, data.count > 600_000 else { return data }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options)
        else { return data }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary),
              let jpeg = UIImage(cgImage: cgImage)
                .jpegData(compressionQuality: 0.85),
              jpeg.count < data.count else { return data }
        return jpeg
    }
}
