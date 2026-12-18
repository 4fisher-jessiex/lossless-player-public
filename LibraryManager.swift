import Foundation
import AVFoundation

/// 音乐库:扫描沙盒 Documents(含「文件」App 拷进来的),解析标签
@MainActor
final class LibraryManager: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var isScanning = false
    @Published var importMessage: String?
    @Published var matchingText: String? // 联网补全进度,如「正在补全封面歌词 2/10」

    nonisolated static let audioExtensions: Set<String> = [
        "flac", "mp3", "m4a", "m4b", "aac", "wav", "aiff", "aif", "caf", "alac",
        "ogg", "oga", "opus", "ape", "wma", "dsf", "dff", "wv", "tta", "tak",
        "mka", "mp2", "amr", "3gp", "mp4", "mov", "mid", "midi",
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
        let found = await Task.detached(priority: .userInitiated) { () -> [Track] in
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
            return urls.map {
                LibraryManager.loadTrack(
                    url: $0,
                    cachedAlbum: states[$0.lastPathComponent]?.album)
            }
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

        return Track(
            url: url,
            title: title ?? url.deletingPathExtension().lastPathComponent,
            artist: artist ?? "未知歌手",
            album: album ?? "未知专辑",
            duration: duration.isFinite ? duration : 0,
            coverData: cover,
            embeddedLyrics: lyrics,
            qualityText: quality,
            formatInfo: Self.probeFormatInfo(url: url, duration: duration)
        )
    }


    /// 探本地文件格式信息(播放页显示):扩展名定格式,
    /// FLAC 读 STREAMINFO 采样率/位深/声道,其余走
    /// AVAsset 音轨格式描述 + estimatedDataRate;
    /// 比特率拿不到就用文件大小/时长算。
    nonisolated static func probeFormatInfo(
        url: URL, duration: TimeInterval = 0) -> AudioFormatInfo? {
        guard url.isFileURL else { return nil }
        let ext = url.pathExtension.lowercased()
        var info = AudioFormatInfo(format: ext.isEmpty ? nil : ext.uppercased())
        if let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value, size > 0 {
            info.fileSizeBytes = size
        }
        if ext == "flac", let flac = FLACMetadata.parse(url: url) {
            if flac.sampleRate > 0 { info.sampleRateHz = flac.sampleRate }
            if flac.bitsPerSample > 0 { info.bitDepth = flac.bitsPerSample }
            if flac.channels > 0 { info.channels = flac.channels }
        }
        let asset = AVURLAsset(url: url)
        var assetDuration = duration
        if assetDuration <= 0 {
            let d = CMTimeGetSeconds(asset.duration)
            if d.isFinite, d > 0 { assetDuration = d }
        }
        if let audioTrack = asset.tracks(withMediaType: .audio).first {
            if audioTrack.estimatedDataRate > 0 {
                info.bitrateKbps = Int(audioTrack.estimatedDataRate / 1000)
            }
            for desc in audioTrack.formatDescriptions {
                let formatDesc = desc as! CMAudioFormatDescription
                guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(
                    formatDesc)?.pointee else { continue }
                if info.sampleRateHz == nil, asbd.mSampleRate > 0 {
                    info.sampleRateHz = Int(asbd.mSampleRate)
                }
                if info.bitDepth == nil, asbd.mBitsPerChannel > 0 {
                    info.bitDepth = Int(asbd.mBitsPerChannel)
                }
                if info.channels == nil, asbd.mChannelsPerFrame > 0 {
                    info.channels = Int(asbd.mChannelsPerFrame)
                }
                // m4a 容器里实际编码:ALAC 显示 ALAC,AAC 显示 AAC
                if ext == "m4a" || ext == "mp4" {
                    switch asbd.mFormatID {
                    case kAudioFormatAppleLossless: info.format = "ALAC"
                    case kAudioFormatMPEG4AAC: info.format = "AAC"
                    case kAudioFormatFLAC: info.format = "FLAC"
                    default: break
                    }
                }
                break
            }
        }
        if info.bitrateKbps == nil, let size = info.fileSizeBytes,
           assetDuration > 0 {
            info.bitrateKbps = Int(Double(size) * 8 / assetDuration / 1000)
        }
        return info.displayLine == nil ? nil : info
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
