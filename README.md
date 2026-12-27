# 无损播放器 (LosslessPlayer)

iPhone 本地无损音乐播放器,原创实现,体验参考 Poweramp 的大封面播放页 + 底部播放条。
为 wf 定制:播 Qobuz 下载的 FLAC 24/192 + 同名 .lrc 歌词。

## 功能(第一版)

- **导入**:文件选择器导入 FLAC/MP3/M4A/WAV/AAC/AIFF(可连同名 .lrc 一起选);
  也可在「文件」App 里把歌拷进本 App 的 `Music` 文件夹(UIFileSharingEnabled 已开),
  回 App 点刷新即可。左滑删除歌曲(连 .lrc 一起删)。
- **音乐库**:歌曲 / 专辑 / 歌手三个标签页,搜索(标题/歌手/专辑)。
  FLAC 标签自己解析 Vorbis Comment + PICTURE 封面块(标题/歌手/专辑/封面/内嵌歌词),
  并显示音质如 `FLAC 24bit/192kHz`;MP3/M4A 走 AVFoundation 标签兜底。
- **播放**:AVAudioEngine + AVAudioPlayerNode,系统解码 FLAC 24/192;
  后台播放(UIBackgroundModes=audio)、锁屏/控制中心控制
  (MPNowPlayingInfoCenter + MPRemoteCommandCenter,含拖动进度);
  上一首/下一首、进度拖动、随机、循环(关/全部/单曲);来电等中断自动暂停/恢复。
- **歌词**:同名 .lrc 同步滚动高亮,点歌词行跳转;无 .lrc 时显示 FLAC 内嵌 LYRICS 标签
  (带时间轴的按 LRC 解析,纯文本直接整页显示)。
- **均衡器**:5 段 EQ(60/230/910/3.6k/14k Hz,±12dB,AVAudioUnitEQ),
  预设:平直/流行/摇滚/古典/低音增强/人声,设置自动保存。
- **界面**:深色主题、中文界面、橙色强调色;大封面播放页点封面切歌词。

## 工程结构(扁平,同 Qobuz 下载器管线)

```
App.swift            入口
Models.swift         Track / RepeatMode / 时间格式化
FLACMetadata.swift   FLAC 标签+封面+音质解析
Lyrics.swift         LRC 解析与当前行定位
LibraryManager.swift 扫描 Documents、导入、删除、标签加载
PlayerEngine.swift   播放引擎 + EQ + 锁屏控制
ContentView.swift    歌曲/专辑/歌手列表 + 底部播放条
NowPlayingView.swift 全屏播放页 + 歌词页 + 均衡器页
Info.plist / LaunchScreen.storyboard / project.yml (xcodegen)
.github/workflows/build-ipa.yml  GitHub Actions 编未签名 IPA
```

注意 Qobuz 那次的坑:xcodegen 忽略 `info.path` 内容、`INFOPLIST_KEY_*` 不保证生效,
所以 workflow 打包前用 plistlib 注入 `UILaunchStoryboardName`、`UIFileSharingEnabled`、
`LSSupportsOpeningDocumentsInPlace`、`UIBackgroundModes=[audio]`、`CFBundleDisplayName`。

## 下一步(等 GitHub token 重连)

1. wf 重连 GitHub classic token(repo + workflow 权限)后,新建私有仓库
   (建议名 `lossless-player`),把本目录全部文件推到 main 分支。
2. Actions 自动编译,产物 `LosslessPlayer-unsigned` artifact 里是未签名 IPA。
3. 下载 IPA → ESign 签名安装(免费证书 7 天,到期重签;歌曲在沙盒里,
   重装同包名 App 数据保留,删 App 则歌曲一并没了,重要歌曲别只存这一份)。
4. 首次打开点右上角 + 导入几首 FLAC + .lrc 验证:播放、后台、锁屏、歌词、EQ。

## 已知限制 / 待实机验证

- 本机无 Xcode 工具链,源码只做了结构校验(YAML/plist 合法、括号配平、API 复查),
  **未经真编译**,第一次 Actions 编译可能要修小错。
- 底部播放条用 safeAreaInset 叠在 TabView 上,实机看是否遮挡标签栏,必要时调整。
- 均衡器竖向滑杆是旋转 90° 的横向 Slider,手势方向实机确认。
- 无专辑封面时显示占位图标;无歌词时有提示文案。
- 未做:播放列表、文件夹浏览、淡入淡出、无缝播放、桌面小组件。

## 模块结构(2026-12-27 拆分)

下载器已拆成独立模块 `DownloaderKit`(framework target),播放器 App
只通过公开接口使用它:

- **DownloaderKit**:`Models.swift`(共享曲目模型)、`QobuzService.swift`、
  `MultiSource.swift`、`Subsonic.swift`、`QQMusicLogin.swift`、
  `NetEaseLogin.swift`、`MetadataMatcher.swift`、`DownloadList.swift`
  (清单同步:导入清单后自动/手动从私人服务器逐首下载)。
- **App 层**:播放引擎、曲库、全部 SwiftUI 界面(含下载器相关界面
  `DownloaderViews.swift` / `QobuzView.swift`)。模块不依赖播放器界面,
  界面依赖模块,单向依赖。

构建优化:Release 剥符号(STRIP_STYLE=all)、图标打包时由
`scripts/make_icon.py` 生成、IPA 用 zip -9 压缩。
