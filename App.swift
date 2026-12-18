import SwiftUI

@main
struct LosslessPlayerApp: App {
    @StateObject private var library = LibraryManager()
    @StateObject private var player = PlayerEngine()
    @StateObject private var qobuz = QobuzDownloader()
    @StateObject private var multi = MultiSourceStore()
    // 私人服务器配置单例:静态服务层也要读同一份
    @StateObject private var subsonic = SubsonicStore.shared
    // Tidal/Deezer 凭证单例:静态服务层也要读同一份
    @StateObject private var extra = ExtraSourceStore.shared

    init() {
        AppLog.log("App", "播放器启动")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(qobuz)
                .environmentObject(multi)
                .environmentObject(subsonic)
                .environmentObject(extra)
                .task {
                    // 启动自动自检四音源账号状态(日志+设置页徽标)
                    await AccountHealthStore.shared.checkAll(
                        qobuz: qobuz, reason: "启动")
                }
            // 不强制深色:跟随系统黑夜/白天模式
        }
    }
}
