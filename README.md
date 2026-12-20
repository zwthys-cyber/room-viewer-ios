# Room Viewer

一个用于在 iPhone 上观看并录制直播间画面的 iOS App（WKWebView）。

## 功能

- 输入房间名或 `https://stripchat.com/房间名` 链接进入直播间
- 自动选择最高画质
- 保存最近观看、收藏常用房间，并显示开播状态
- 全屏播放、画面旋转、画中画与后台音频
- 录制画面并保存为 MP4，可预览、分享或保存到相册
- 录制直播原声，可切换「录制原声 / 静音」
- 支持跟随源帧率或选择 30 / 60 / 120fps 录制
- 支持竖屏与横屏录像，保持原始画面比例

## 录制说明

- 视频通过 `canvas.captureStream` + `MediaRecorder` 录制，写入 app 临时目录后再转存到「文件」的 `Room Viewer / Recordings`。
- 音频不依赖 ReplayKit：页面主世界会拦截 MSE 的 `SourceBuffer.appendBuffer`，解析 fMP4 分段提取 AAC 音频，再发送到原生端与视频合并（WebKit 对 HLS/MSE 的 `createMediaElementSource` 会输出静音）。
- 画布尺寸按照旋转后的视频原始宽高比创建，最高限制为 4K（短边 ≤ 2160，长边 ≤ 3840），横屏录像在相册中横屏查看时可正常铺满。
- 进入房间后会自动尝试切换最高画质；也可使用界面上的「最高画质」按钮重试。

## 目录结构

- `Sources/RoomViewerApp.swift`：App 入口、房间输入页和直链 AVPlayer 播放页
- `Sources/RoomScreen.swift`：WKWebView 房间页面、全屏/画质选择与录制控制
- `Sources/VideoRecording.swift`：录制状态管理、视频/音频数据接收、合成与保存到相册
- `Sources/ClipAudio.swift`：音频检测与音视频合并
- `Sources/Recorder.js`：注入到隔离世界的录制脚本（采集画布、MediaRecorder、上传分片）
- `Sources/AudioBridge.js`：页面主世界的 MSE 音频采集与 Web Audio 回退
- `Sources/MSEAudio.js`：fMP4 分段解析与纯音频 fMP4 重组
- `Tests/RoomRecordingTests.swift`：模拟器上的录制/全屏/横屏回归测试
- `.github/workflows/build-ipa.yml`：构建未签名 IPA 并运行模拟器测试

## 构建

项目使用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 生成 Xcode 工程：

```bash
brew install xcodegen
xcodegen generate
open RoomViewer.xcodeproj
```

也可以直接推送 `main` 分支，由 GitHub Actions 自动构建并上传未签名 IPA（`RoomViewer-Unsigned-IPA`）。

Deployment Target：iOS 16.0
