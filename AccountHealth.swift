import Foundation
import SwiftUI

// MARK: - 四音源账号自检
//
// 启动时和进设置页时自动检测:私人服务器连通、Qobuz token
// 有效、Tidal token 有效(临期自动续,续不上/失效提示重登)、
// Deezer ARL 有效。设置页每源显示状态徽标,结果记日志
// (不记任何凭证)。网络不通不误判过期,显示「待确认」。

enum AccountStatus: Equatable {
    case checking
    case ok(String)          // 正常,附说明(地区/服务器信息等)
    case expired(String)     // 过期/失效,附提示(重登等)
    case notConfigured
    case unknown(String)     // 网络等原因没测出来,不误判过期

    var badgeText: String {
        switch self {
        case .checking: return "检测中"
        case .ok: return "正常"
        case .expired: return "已过期"
        case .notConfigured: return "未配置"
        case .unknown: return "待确认"
        }
    }
    var detail: String {
        switch self {
        case .checking: return "正在检测…"
        case .ok(let text), .expired(let text), .unknown(let text):
            return text
        case .notConfigured: return "未配置"
        }
    }
    var color: Color {
        switch self {
        case .ok: return .green
        case .expired: return .red
        case .checking, .unknown: return .orange
        case .notConfigured: return Color(.secondaryLabel)
        }
    }
}

@MainActor
final class AccountHealthStore: ObservableObject {
    static let shared = AccountHealthStore()

    @Published private(set) var statuses: [TrackSource: AccountStatus] = [:]
    @Published private(set) var lastCheckedAt: Date?
    private var isChecking = false

    func status(for source: TrackSource) -> AccountStatus {
        statuses[source] ?? .unknown("还没检测")
    }

    /// 四家并行自检;正在检就跳过(启动+进设置撞一起不重复跑)
    func checkAll(qobuz: QobuzDownloader, reason: String) async {
        guard !isChecking else {
            AppLog.log("自检", "已在检测中,跳过(\(reason))")
            return
        }
        isChecking = true
        defer { isChecking = false }
        AppLog.log("自检", "开始检测四音源账号(\(reason))")
        for source in [TrackSource.subsonic, .qobuz, .tidal, .deezer] {
            if statuses[source] == nil { statuses[source] = .checking }
        }
        async let subsonicCheck = checkSubsonic()
        async let qobuzCheck = qobuz.checkLoginStatus()
        async let tidalCheck = checkTidal()
        async let deezerCheck = checkDeezer()
        let results: [(TrackSource, AccountStatus)] = [
            (.subsonic, await subsonicCheck),
            (.qobuz, await qobuzCheck),
            (.tidal, await tidalCheck),
            (.deezer, await deezerCheck),
        ]
        for (source, status) in results {
            statuses[source] = status
            AppLog.log("自检", "\(source.label):\(status.badgeText) \(status.detail)")
        }
        lastCheckedAt = Date()
        AppLog.log("自检", "检测完成")
    }

    private func checkSubsonic() async -> AccountStatus {
        guard let config = SubsonicStore.shared.config,
              config.isValid else { return .notConfigured }
        do {
            let info = try await SubsonicService.ping(config: config)
            SubsonicStore.shared.setServerInfo(info)
            return .ok(info)
        } catch let error as SubsonicError {
            switch error {
            case .server(let code, let message):
                // 40 = 用户名/密码错,41 = token 认证不支持等
                return .expired("服务器拒绝(code=\(code)):\(message),检查账号密码")
            case .notConfigured:
                return .notConfigured
            case .badURL:
                return .expired("服务器地址不对,检查配置")
            case .network(let message):
                return .unknown("连不上服务器:\(message)")
            }
        } catch {
            return .unknown("连不上服务器:\(error.localizedDescription)")
        }
    }

    private func checkTidal() async -> AccountStatus {
        guard ExtraSourceStore.shared.tidalConfigured else {
            return .notConfigured
        }
        // credentials() 内部:临期/过期且有 refresh 就自动续
        guard let creds = await TidalService.credentials(),
              creds.isValid else { return .notConfigured }
        if let result = await TidalService.validate(token: creds.accessToken) {
            let expiry: String
            if creds.expiresAt > 0 {
                let remain = Int(creds.expiresAt
                                 - Date().timeIntervalSince1970)
                expiry = remain > 0
                    ? ",token 还剩约 \(max(remain / 60, 1)) 分钟"
                      + (creds.refreshToken.isEmpty ? "" : ",会自动续")
                    : ""
            } else {
                expiry = ""
            }
            return .ok("地区 \(result.countryCode)\(expiry)")
        }
        // 校验不过:有 refresh 再强制续一次试试
        if !creds.refreshToken.isEmpty,
           let renewed = await TidalAuth.refresh(
               refreshToken: creds.refreshToken) {
            var updated = creds
            updated.accessToken = renewed.accessToken
            if !renewed.refreshToken.isEmpty {
                updated.refreshToken = renewed.refreshToken
            }
            updated.expiresAt = renewed.expiresAt
            if !renewed.userId.isEmpty { updated.userId = renewed.userId }
            if !renewed.countryCode.isEmpty {
                updated.countryCode = renewed.countryCode
            }
            ExtraSourceStore.shared.saveTidal(updated)
            if let result = await TidalService.validate(
                token: updated.accessToken) {
                AppLog.log("自检", "Tidal 强制续期后恢复正常")
                return .ok("地区 \(result.countryCode),已自动续期")
            }
        }
        return .expired("token 已失效,请在 Tidal 设置里重新登录")
    }

    private func checkDeezer() async -> AccountStatus {
        guard let arl = ExtraSourceStore.shared.deezerARL,
              !arl.isEmpty else { return .notConfigured }
        if await DeezerService.validate(arl: arl) != nil {
            return .ok("ARL 有效")
        }
        return .expired("ARL 无效或网络不通,请重新填 ARL")
    }
}

/// 设置页状态徽标:正常绿/过期红/未配置灰/检测中·待确认橙
struct AccountStatusBadge: View {
    let source: TrackSource
    @ObservedObject private var health = AccountHealthStore.shared

    var body: some View {
        let status = health.status(for: source)
        Text(status.badgeText)
            .font(.caption2.bold())
            .foregroundStyle(status.color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(status.color.opacity(0.14),
                        in: Capsule())
    }
}
