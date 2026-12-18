import Foundation
import SwiftUI
import UIKit

// MARK: - 全局日志
//
// 排查「播不了/卡 0%」用:内存环形缓冲(最近 2000 条)+
// 追加写 Documents/app.log,设置页「日志」可查看/复制/清空。
// 红线:绝不记录 token/ARL/密码;URL 只记 scheme+域名+路径,
// 不记查询串(Subsonic 的 t/s、Qobuz 签名、CDN 预签名都在查询串里)。
// sanitize 再兜底抹掉长串凭证形状,埋点时手滑也不会落盘。

final class AppLog: ObservableObject {
    static let shared = AppLog()

    /// 给日志页看的快照(主线程发布,节流合并,免得下载回调刷爆界面)
    @Published private(set) var entries: [String] = []

    private let lock = NSLock()
    private var buffer: [String] = []
    private let maxEntries = 2000
    private var publishScheduled = false
    private let fileQueue = DispatchQueue(label: "com.losslessplayer.applog")
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("app.log")
    }

    private init() {
        rotateIfNeeded()
        append(tag: "App", message: "日志启动")
    }

    // MARK: 埋点入口(任意线程可调)

    static func log(_ tag: String, _ message: String) {
        shared.append(tag: tag, message: message)
    }

    static func warn(_ tag: String, _ message: String) {
        shared.append(tag: tag, message: "⚠️ " + message)
    }

    static func error(_ tag: String, _ message: String) {
        shared.append(tag: tag, message: "❌ " + message)
    }

    /// URL 脱敏:只留 scheme://host[:port]/path,不带查询串和账号密码
    static func url(_ url: URL) -> String {
        var text = "\(url.scheme ?? "?")://\(url.host ?? "?")"
        if let port = url.port { text += ":\(port)" }
        text += url.path
        return text
    }

    private func append(tag: String, message: String) {
        // DateFormatter 非线程安全,格式化也放锁里
        lock.lock()
        let line = "[\(formatter.string(from: Date()))] [\(tag)] "
            + Self.sanitize(message)
        buffer.append(line)
        if buffer.count > maxEntries {
            buffer.removeFirst(buffer.count - maxEntries)
        }
        let shouldSchedule = !publishScheduled
        if shouldSchedule { publishScheduled = true }
        lock.unlock()

        let url = fileURL
        fileQueue.async {
            let data = Data((line + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }

        if shouldSchedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.publishScheduled = false
                let snapshot = self.buffer
                self.lock.unlock()
                self.entries = snapshot
            }
        }
    }

    // MARK: 查看 / 复制 / 清空

    var allText: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer.joined(separator: "\n")
    }

    func clear() {
        lock.lock()
        buffer = []
        lock.unlock()
        entries = []
        let url = fileURL
        fileQueue.async {
            try? Data().write(to: url, options: .atomic)
        }
        append(tag: "App", message: "日志已清空")
    }

    /// app.log 超过 2MB 就只留尾部约 1MB,免得无限长
    private func rotateIfNeeded() {
        let url = fileURL
        guard let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value,
            size > 2_000_000,
            let data = try? Data(contentsOf: url) else { return }
        var tail = data.suffix(1_000_000)
        if let newline = tail.firstIndex(of: 0x0A) {
            tail = tail[tail.index(after: newline)...]
        }
        try? Data(tail).write(to: url, options: .atomic)
    }

    // MARK: 脱敏兜底

    private static let redactPatterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            // JWT(Tidal access/refresh token)
            (#"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
             "<token>"),
            // Bearer xxx
            (#"(?i)(bearer\s+)[A-Za-z0-9._-]+"#, "$1<redacted>"),
            // key=value 形状的凭证(ARL cookie、api_token、签名、密码…)
            (#"(?i)\b(arl|access_token|refresh_token|api_token|license_token|track_token|checkform|request_sig|user_auth_token|token|password|passwd|pwd)=[^&\s"']+"#,
             "$1=<redacted>"),
            // 超长不间断串(预签名路径段、裸 token 等)
            (#"[A-Za-z0-9_-]{80,}"#, "<redacted>"),
        ]
        return specs.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    static func sanitize(_ message: String) -> String {
        var result = message
        for (regex, template) in redactPatterns {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: template)
        }
        return result
    }
}

// MARK: - 日志页(设置 -> 日志)

struct AppLogView: View {
    @ObservedObject private var log = AppLog.shared
    @State private var copied = false
    @State private var showClearConfirm = false

    var body: some View {
        Group {
            if log.entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.largeTitle)
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("暂无日志")
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("播一首在线歌,这里会记录取流/下载/播放的每一步")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(log.entries.enumerated()),
                                    id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Color(.label))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity,
                                           alignment: .leading)
                            }
                            Color.clear.frame(height: 1).id("logBottom")
                        }
                        .padding(12)
                    }
                    .onAppear {
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                    .onChange(of: log.entries.count) { _, _ in
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
            }
        }
        .background(Theme.background)
        .navigationTitle("日志(\(log.entries.count))")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = log.allText
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制全部",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(log.entries.isEmpty)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清空", systemImage: "trash")
                }
                .disabled(log.entries.isEmpty)
            }
        }
        .confirmationDialog("清空全部日志?", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清空", role: .destructive) { log.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("内存和 Documents/app.log 一起清掉。")
        }
    }
}
