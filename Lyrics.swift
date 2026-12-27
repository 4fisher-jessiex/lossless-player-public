import Foundation
import DownloaderKit

struct LyricLine: Identifiable {
    let id = UUID()
    let time: TimeInterval? // nil = 无时间轴的纯文本行
    let text: String
}

enum LyricsLoader {
    /// 优先同名 .lrc 文件,其次内嵌歌词标签
    static func load(for track: Track) -> [LyricLine] {
        let lrcURL = track.url.deletingPathExtension().appendingPathExtension("lrc")
        if let text = try? String(contentsOf: lrcURL, encoding: .utf8) {
            let lines = parseLRC(text)
            if !lines.isEmpty { return lines }
        }
        if let embedded = track.embeddedLyrics, !embedded.isEmpty {
            let lines = parseLRC(embedded)
            if lines.contains(where: { $0.time != nil }) { return lines }
            return embedded
                .components(separatedBy: .newlines)
                .map { LyricLine(time: nil, text: $0) }
        }
        return []
    }

    static func parseLRC(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        // [mm:ss.xx] 或 [mm:ss] ,一行可有多个时间标签
        let pattern = #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for rawLine in text.components(separatedBy: .newlines) {
            let nsLine = rawLine as NSString
            let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }
            let lyricText = regex.stringByReplacingMatches(
                in: rawLine, range: NSRange(location: 0, length: nsLine.length), withTemplate: ""
            ).trimmingCharacters(in: .whitespaces)
            for match in matches {
                let minute = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let second = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound {
                    let fracText = nsLine.substring(with: match.range(at: 3))
                    fraction = (Double(fracText) ?? 0) / pow(10.0, Double(fracText.count))
                }
                result.append(LyricLine(time: minute * 60 + second + fraction, text: lyricText))
            }
        }
        return result.sorted { ($0.time ?? 0) < ($1.time ?? 0) }
    }

    /// 当前时间对应的歌词行下标
    static func currentIndex(lines: [LyricLine], time: TimeInterval) -> Int? {
        var index: Int? = nil
        for (i, line) in lines.enumerated() {
            guard let t = line.time else { continue }
            if t <= time { index = i } else { break }
        }
        return index
    }
}
