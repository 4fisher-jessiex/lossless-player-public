import Foundation

/// FLAC 元数据解析:Vorbis Comment 标签 + PICTURE 封面块 + STREAMINFO 音质信息。
/// AVFoundation 对 FLAC 标签支持不全,自己解析最可靠。
///
/// 旧版 bug:逐块整块 readData 读入,任一块读不满(大 PADDING / 大封面)
/// 就 break,排在后面的 VORBIS_COMMENT / PICTURE 永远读不到——表现为
/// 音质(STREAMINFO,第一块)正常,标题/歌手/封面全空。
/// 新版:用 seek 跳过不需要的块,只读目标块;另兼容 ID3v2 前缀、
/// Vorbis Comment 里的 base64 METADATA_BLOCK_PICTURE 封面。
enum FLACMetadata {
    struct Info {
        var title: String?
        var artist: String?
        var album: String?
        var lyrics: String?
        var coverData: Data?
        var sampleRate: Int = 0
        var bitsPerSample: Int = 0
        var channels: Int = 0
    }

    static func parse(url: URL) -> Info? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)

        func read(_ count: Int) -> Data? {
            guard count >= 0 else { return nil }
            if count == 0 { return Data() }
            let data = handle.readData(ofLength: count)
            return data.count == count ? data : nil
        }

        var info = Info()

        // 有些文件在 fLaC 前带 ID3v2 标签:先解析它兜底,再跳到 fLaC
        guard let head = read(10) else { return nil }
        if head.prefix(3) == Data("ID3".utf8) {
            let tagSize = (Int(head[6] & 0x7F) << 21) | (Int(head[7] & 0x7F) << 14)
                | (Int(head[8] & 0x7F) << 7) | Int(head[9] & 0x7F)
            if tagSize > 0, tagSize < 64 * 1024 * 1024, let tag = read(tagSize) {
                parseID3(tag, into: &info)
            }
            // ID3 后应紧跟 fLaC;若对不上,全文件扫前 1MB 找标记
            if read(4) != Data("fLaC".utf8) {
                guard seekToFLACMarker(handle) else { return info.hasAnyTag ? info : nil }
            }
        } else {
            guard head.prefix(4) == Data("fLaC".utf8) else { return nil }
            try? handle.seek(toOffset: 4)
        }

        // 逐个 metadata block:1 字节头(最高位=last,低 7 位=type)+ 3 字节长度
        while true {
            let blockStart = (try? handle.offset()) ?? 0
            guard blockStart + 4 <= fileSize, let header = read(4) else { break }
            let isLast = (header[0] & 0x80) != 0
            let blockType = header[0] & 0x7F
            let length = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            let payloadStart = blockStart + 4
            guard length >= 0, payloadStart + UInt64(length) <= fileSize else { break }

            switch blockType {
            case 0: // STREAMINFO(34 字节)
                if let block = read(min(length, 34)) { parseStreamInfo(block, into: &info) }
            case 4: // VORBIS_COMMENT
                if length < 16 * 1024 * 1024, let block = read(length) {
                    parseVorbisComment(block, into: &info)
                }
            case 6: // PICTURE
                if length < 32 * 1024 * 1024, let block = read(length) {
                    info.coverData = parsePicture(block) ?? info.coverData
                }
            default:
                break // PADDING / SEEKTABLE / CUESHEET 等直接跳过,不读入内存
            }
            if isLast { break }
            // 无论上面读了多少,都定位到下一块开头,避免偏移错位连环失败
            try? handle.seek(toOffset: payloadStart + UInt64(length))
        }
        return info
    }

    private static func seekToFLACMarker(_ handle: FileHandle) -> Bool {
        try? handle.seek(toOffset: 0)
        let chunk = handle.readData(ofLength: 1024 * 1024)
        let marker = Data("fLaC".utf8)
        guard let range = chunk.range(of: marker) else { return false }
        try? handle.seek(toOffset: UInt64(range.upperBound))
        return true
    }

    private static func parseStreamInfo(_ data: Data, into info: inout Info) {
        guard data.count >= 18 else { return }
        let b = [UInt8](data)
        info.sampleRate = (Int(b[10]) << 12) | (Int(b[11]) << 4) | (Int(b[12]) >> 4)
        info.channels = Int((b[12] >> 1) & 0x07) + 1
        info.bitsPerSample = (Int(b[12] & 0x01) << 4 | Int(b[13] >> 4)) + 1
    }

    private static func parseVorbisComment(_ data: Data, into info: inout Info) {
        let bytes = [UInt8](data)
        var offset = 0
        func readLE32() -> Int? {
            guard offset + 4 <= bytes.count else { return nil }
            let v = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
            offset += 4
            return v
        }
        guard let vendorLength = readLE32(), vendorLength >= 0 else { return }
        offset += vendorLength
        guard offset <= bytes.count, let count = readLE32(), count >= 0, count < 10000 else { return }
        for _ in 0..<count {
            guard let len = readLE32(), len >= 0, offset + len <= bytes.count else { return }
            let entry = String(decoding: bytes[offset..<(offset + len)], as: UTF8.self)
            offset += len
            guard let eq = entry.firstIndex(of: "=") else { continue }
            let key = entry[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            let value = String(entry[entry.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            switch key {
            case "TITLE": if info.title == nil { info.title = value }
            case "ARTIST", "PERFORMER", "ALBUMARTIST", "ALBUM ARTIST":
                if info.artist == nil { info.artist = value }
            case "ALBUM": if info.album == nil { info.album = value }
            case "LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS":
                if info.lyrics == nil { info.lyrics = value }
            case "METADATA_BLOCK_PICTURE":
                // 有些打标工具把封面 base64 塞进 comment 而不是 PICTURE 块;
                // base64 解出来仍是 PICTURE 块结构
                if info.coverData == nil,
                   let raw = Data(base64Encoded: value) {
                    info.coverData = parsePicture(raw)
                }
            default: break
            }
        }
    }

    private static func parsePicture(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var offset = 0
        func readBE32() -> Int? {
            guard offset + 4 <= bytes.count else { return nil }
            let v = (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            return v
        }
        guard readBE32() != nil, // picture type
              let mimeLength = readBE32(), mimeLength >= 0, mimeLength < 1024 else { return nil }
        offset += mimeLength
        guard offset <= bytes.count, let descLength = readBE32(), descLength >= 0 else { return nil }
        offset += descLength
        offset += 16 // width/height/depth/colors
        guard offset <= bytes.count, let pictureLength = readBE32(),
              pictureLength > 0, offset + pictureLength <= bytes.count else { return nil }
        return Data(bytes[offset..<(offset + pictureLength)])
    }

    // MARK: - ID3v2 兜底(仅 fLaC 前带 ID3 的文件)

    private static func parseID3(_ data: Data, into info: inout Info) {
        let bytes = [UInt8](data)
        var offset = 0
        // 帧头 10 字节:ID(4) + size(4, v2.4 syncsafe / v2.3 普通大端,此处按大端近似) + flags(2)
        while offset + 10 <= bytes.count {
            let id = String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
            guard id.allSatisfy({ $0.isLetter || $0.isNumber }) else { break }
            let size = (Int(bytes[offset + 4]) << 24) | (Int(bytes[offset + 5]) << 16)
                | (Int(bytes[offset + 6]) << 8) | Int(bytes[offset + 7])
            let payloadStart = offset + 10
            guard size > 0, payloadStart + size <= bytes.count else { break }
            let payload = Array(bytes[payloadStart..<(payloadStart + size)])
            switch id {
            case "TIT2": if info.title == nil { info.title = decodeID3Text(payload) }
            case "TPE1", "TPE2": if info.artist == nil { info.artist = decodeID3Text(payload) }
            case "TALB": if info.album == nil { info.album = decodeID3Text(payload) }
            case "USLT":
                if info.lyrics == nil, payload.count > 4 {
                    info.lyrics = decodeID3Text(Array(payload.dropFirst(4)))
                }
            case "APIC":
                if info.coverData == nil { info.coverData = parseAPIC(payload) }
            default: break
            }
            offset = payloadStart + size
        }
    }

    private static func decodeID3Text(_ payload: [UInt8]) -> String? {
        guard let encoding = payload.first else { return nil }
        let body = Data(payload.dropFirst())
        let text: String?
        switch encoding {
        case 0: text = String(data: body, encoding: .isoLatin1)
        case 1: text = String(data: body, encoding: .utf16)
        case 2: text = String(data: body, encoding: .utf16BigEndian)
        default: text = String(data: body, encoding: .utf8)
        }
        let cleaned = text?.trimmingCharacters(in: CharacterSet(charactersIn: "\0 \t\n"))
        return (cleaned?.isEmpty == false) ? cleaned : nil
    }

    private static func parseAPIC(_ payload: [UInt8]) -> Data? {
        // encoding(1) + mime(\0 结尾) + picture type(1) + description(\0 或 \0\0 结尾) + 图片
        guard payload.count > 4 else { return nil }
        let encoding = payload[0]
        var i = 1
        while i < payload.count, payload[i] != 0 { i += 1 }
        i += 2 // 跳过 mime 的 \0 和 picture type
        if encoding == 1 || encoding == 2 {
            while i + 1 < payload.count, !(payload[i] == 0 && payload[i + 1] == 0) { i += 2 }
            i += 2
        } else {
            while i < payload.count, payload[i] != 0 { i += 1 }
            i += 1
        }
        guard i < payload.count else { return nil }
        return Data(payload[i...])
    }
}

private extension FLACMetadata.Info {
    var hasAnyTag: Bool {
        title != nil || artist != nil || album != nil || coverData != nil
    }
}
