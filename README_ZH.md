# xue_hua_navite_video_player

[English](README.md)

跨平台 Flutter 音视频播放插件。Dart 侧提供统一的控制器与可选 UI；各端由原生引擎负责解码与渲染（ExoPlayer / AVPlayer / libmpv / HTML5）。

| 项       | 说明                                                                                                        |
| -------- | ----------------------------------------------------------------------------------------------------------- |
| 仓库     | [GitHub](https://github.com/Matkurban/xue_hua_navite_video_player)                                          |
| 主页     | [jsontodart.cn](https://jsontodart.cn)                                                                      |
| 在线演示 | [matkurban.github.io/xue_hua_navite_video_player](https://matkurban.github.io/xue_hua_navite_video_player/) |
| 许可证   | Apache 2.0                                                                                                  |

---

## 目录

- [xue_hua_navite_video_player](#xue_hua_navite_video_player)
  - [目录](#目录)
  - [功能一览](#功能一览)
  - [平台引擎与渲染方式](#平台引擎与渲染方式)
  - [架构概览](#架构概览)
  - [安装](#安装)
  - [Package skills](#package-skills)
  - [平台配置](#平台配置)
    - [Android](#android)
    - [iOS](#ios)
    - [macOS](#macos)
    - [Linux](#linux)
    - [Windows](#windows)
    - [Web](#web)
  - [快速开始](#快速开始)
  - [重要约束：单一活跃会话](#重要约束单一活跃会话)
  - [媒体来源 VideoSource](#媒体来源-videosource)
  - [媒体缓存（六端多线程分片缓存 · 断点续传 · 二次秒开）](#媒体缓存六端多线程分片缓存--断点续传--二次秒开)
  - [控制器 VideoPlayerController](#控制器-videoplayercontroller)
    - [生命周期](#生命周期)
    - [打开与播放](#打开与播放)
    - [音量、静音、倍速、亮度](#音量静音倍速亮度)
    - [跳过步进与画面模式](#跳过步进与画面模式)
    - [全屏](#全屏)
    - [截图](#截图)
    - [响应式 Signals](#响应式-signals)
  - [投屏](#投屏)
  - [播放状态 PlayState](#播放状态-playstate)
  - [UI 组件](#ui-组件)
    - [`CorePlayer` — 纯画面](#coreplayer--纯画面)
    - [`VideoPlayer` — 完整控件](#videoplayer--完整控件)
      - [自定义槽位](#自定义槽位)
      - [视觉全屏](#视觉全屏)
  - [主题 VideoPlayerTheme](#主题-videoplayertheme)
  - [全屏契约](#全屏契约)
  - [手势与快捷键](#手势与快捷键)
    - [全屏手势（Web 除外）](#全屏手势web-除外)
    - [桌面 / Web（已聚焦 — 全屏或非全屏）](#桌面--web已聚焦--全屏或非全屏)
  - [截图与媒体探测](#截图与媒体探测)
    - [当前帧截图](#当前帧截图)
    - [封面候选帧（无需起播）](#封面候选帧无需起播)
    - [探测时长（无需起播）](#探测时长无需起播)
  - [自定义 UI（Signals）](#自定义-uisignals)
  - [示例应用](#示例应用)
  - [常见问题](#常见问题)
    - [为什么同时创建两个控制器，第二个会打断第一个？](#为什么同时创建两个控制器第二个会打断第一个)
    - [全屏后画面没有铺满？](#全屏后画面没有铺满)
    - [Asset 播放失败？](#asset-播放失败)
    - [Linux 编译报找不到 mpv？](#linux-编译报找不到-mpv)
    - [Web 上无法截图或黑屏？](#web-上无法截图或黑屏)
    - [`initialize()` 要调几次？](#initialize-要调几次)
  - [许可证](#许可证)

---

## 功能一览

- **六端支持**：Android、iOS、macOS、Linux、Windows、Web
- **原生渲染**：Android / iOS / macOS 使用 PlatformView；Linux / Windows 使用 Texture（libmpv）；Web 使用 HTML5 `<video>`
- **多来源播放**：网络 URL、本地文件、Flutter asset（原生平台抽取到临时文件；Web / WASM 使用 Flutter 托管的 `assets/` URL）
- **六端多线程分片缓存（Schema v2）**：默认开启全平台并发分片缓存（Android `ChunkedMediaDataSource` + HLS/DASH `SimpleCache`、iOS/macOS 流式多线程 `AVAssetResourceLoaderDelegate`、Windows/Linux 本机 `206` Range 代理、Web 分片 `Blob` LRU），支持默认 3 线程并发下载、Seek 抢占、片内断点续传、`ETag`/`Last-Modified` 校验、TTL 过期清理、引用计数固定与实时 `precacheProgressStream`
- **完整控制**：播放 / 暂停 / 跳转 / 音量 / 静音 / 倍速 / 亮度 / 画面适应模式 / 截图 / 双层缓冲进度条（`bufferedPercent`）
- **无线投屏**：`VideoPlayer` 或 `showCastPicker()` / `stopCasting()` 调起系统选择器。Android 为 Google Cast；iOS、macOS 与 Safari 为 AirPlay
- **内置 UI**：开箱即用的 `VideoPlayer`（带控件层）与纯画面 `CorePlayer`
- **主题扩展**：通过 `ThemeData.extensions` 注册 `VideoPlayerTheme`
- **全屏**：移动端方向 / 沉浸式 UI、桌面窗口全屏、以及浏览器 Fullscreen API；视觉 Overlay 控件需挂载 `VideoPlayer`
- **工具能力**：不启动播放会话即可探测时长、抽取封面候选帧
- **响应式状态**：基于 [`signals_flutter`](https://pub.dev/packages/signals_flutter) 暴露播放状态，便于自定义 UI

---

## 平台引擎与渲染方式

| 平台    | 原生引擎           | 画面承载                                    |
| ------- | ------------------ | ------------------------------------------- |
| Android | ExoPlayer (Media3) | `AndroidView` PlatformView（`TextureView`） |
| iOS     | AVPlayer           | `UiKitView` PlatformView                    |
| macOS   | AVPlayer           | `AppKitView` PlatformView                   |
| Linux   | libmpv（软件渲染） | Flutter `Texture`                           |
| Windows | libmpv（软件渲染） | Flutter `Texture`                           |
| Web     | HTML5 `<video>`    | `HtmlElementView`                           |

画面适应模式 `AspectRatioMode`（`fit` / `fill` / `stretch`）会映射到各端原生属性（如 videoGravity、resizeMode、object-fit、mpv keepaspect/panscan）。

---

## 架构概览

```text
┌─────────────────────────────────────────────────────────┐
│  App UI                                                  │
│  VideoPlayer / CorePlayer / 自定义 Widget                │
└───────────────────────────┬─────────────────────────────┘
                            │
┌───────────────────────────▼─────────────────────────────┐
│  VideoPlayerController（公开门面）                        │
│  └── PlaybackSession（状态机 + Signals）                  │
│       └── PlayerBackend / ChannelPlayerBackend           │
└───────────────────────────┬─────────────────────────────┘
                            │ Pigeon（FFI / JNI / Channel）
┌───────────────────────────▼─────────────────────────────┐
│  Native：ExoPlayer / AVPlayer / libmpv / HTML5           │
└─────────────────────────────────────────────────────────┘

XueHuaNaviteVideoPlayer.instance
  └── MediaProbe（时长探测 / 封面抽取，不占用播放会话）
```

| 概念                      | 含义                                                                             |
| ------------------------- | -------------------------------------------------------------------------------- |
| **VideoSource**           | 密封来源模型（network / file / asset），解析为原生可消费 URL                     |
| **PlayState**             | 高层播放状态，由 `PlaybackSession` 维护                                          |
| **PlayerBackend**         | 会话传输接口：create / open / play / pause / seek / volume / speed / snapshot 等 |
| **PlaybackSession**       | 管理 open → ready → playing / paused / stopped / completed / error               |
| **VideoPlayerController** | 面向应用与 UI 的稳定公开 API                                                     |
| **MediaProbe**            | 不创建播放会话的探测能力（时长、封面）                                           |

更细的领域说明见仓库内 [CONTEXT.md](CONTEXT.md)。

---

## 安装

在应用的 `pubspec.yaml` 中加入：

```yaml
dependencies:
  xue_hua_navite_video_player: ^3.2.0
```

然后执行：

```bash
flutter pub get
```

引入：

```dart
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';
```

公开导出主要包括：`VideoSource`、`VideoCacheConfig`、`VideoCacheState`、`VideoCacheStatus`、`VideoCacheProgress`、`VideoPlayerController`、`PlayerOrientationController`、`VideoPlayer`、`CorePlayer`、`LivePhotoPlayer`、`LivePhotoSource`、`VideoPlayerTheme`、`PlayState`、`CastState`、`AspectRatioMode`、`SkipSecondType`、`FullscreenGestureSideMapping`、`PlayerLockButtonPosition`、`PlayerHudKind`、`PlayerGestureHudContext`、`PlayerGestureHud`、`PlayerLockButton`、`VideoCoverFrame`、`NaviteFile`、`XueHuaNaviteVideoPlayer`、`PlayerScrubberSlider`、`VideoPlayerSlotContext`，以及通过精确 `show` 子句开箱即用重导出的 `signals_flutter` 7.1.0 核心能力（`FlutterReadonlySignal`、`FlutterSignal`、`FlutterComputed`、`SignalBuilder`、`SignalWidget`、`SignalStatefulWidget`、`signal`、`computed`、`effect`、`batch`、`untracked` 等，不污染宿主全局基础类型扩展）。

---

## Package skills

本包随版本发布 [Agent Skills](https://dart.dev/tools/pub/package-skills)，供 AI 编码助手按真实公开 API（签名、默认值、易错点）生成代码。应用加入依赖后执行：

```bash
dart run skills@ get
# 或跳过交互安装全部
dart run skills@ get --all
```

Skills：

- `xue-hua-navite-video-player-setup` — 安装、平台配置、initialize、单会话
- `xue-hua-navite-video-player-playback` — `VideoSource`、`VideoPlayerController`、探测 API
- `xue-hua-navite-video-player-ui` — `VideoPlayer`、`CorePlayer`、主题、进度条
- `xue-hua-navite-video-player-cast` — `showCastPicker`、`stopCasting`、`CastState`、投屏按钮与遮罩

---

## 平台配置

最低系统版本：Android API 24、iOS 13、macOS 10.15、Windows 10。Linux 与 Web 不设额外的系统版本下限。

### Android

在 `android/app/src/main/AndroidManifest.xml` 中确保具备网络权限（播放网络资源时）：

```xml
<uses-permission android:name="android.permission.INTERNET"/>
```

Google Cast 需要设备上的 Play 服务。`MainActivity` 保持 `FlutterActivity` 即可。插件清单已合并 Cast options provider 与 `MediaTransferReceiver`。详见 [投屏](#投屏)。

### iOS

一般无需额外权限即可播放 HTTPS 资源。若需访问明文 HTTP，请在 `Info.plist` 中按需配置 App Transport Security（不推荐生产环境放开全部 HTTP）。

本地文件需保证沙盒路径可读。

### macOS

网络播放需在 `macos/Runner/DebugProfile.entitlements` 与 `Release.entitlements` 中加入：

```xml
<key>com.apple.security.network.client</key>
<true/>
```

若需访问用户选中的文件以外的路径，还需配置相应的文件访问 entitlement。

### Linux

需安装 libmpv 开发库，以便编译与运行：

```bash
# Debian / Ubuntu
sudo apt install libmpv-dev

# Fedora
sudo dnf install mpv-libs-devel

# Arch
sudo pacman -S mpv
```

### Windows

插件通过 libmpv 软件渲染。首次 Windows 构建会从 [shinchiro/mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake/releases) 按 `FLUTTER_TARGET_PLATFORM` 下载对应的预编译 SDK（`mpv-dev-x86_64` 或 `mpv-dev-aarch64`）到 `windows/mpv-dev-<arch>/`。

若自动下载失败，请手动下载对应的 `mpv-dev-*.7z`，解压后把 CMake 指到含 `include/mpv/` 的目录：设置环境变量 `MPV_DIR`，或传入 `-DMPV_DIR=<path>`。也可用 `-DMPV_DOWNLOAD_URL=` / `-DMPV_DOWNLOAD_SHA256=` 覆盖下载源。构建成功后仍无法播放时，优先检查本机是否缺少 mpv 运行时依赖。

### Web

使用 HTML5 `<video>`。注意：

- 跨域视频需目标服务器提供正确的 CORS 头，否则可能无法播放或无法截图
- 部分浏览器对自动播放有策略限制（通常需要用户手势后才能出声播放）

---

## 快速开始

```dart
import 'package:flutter/material.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await XueHuaNaviteVideoPlayer.instance.initialize();
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  late final VideoPlayerController _controller = VideoPlayerController();

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await _controller.initialize();
    await _controller.playNetwork('https://example.com/video.mp4');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: ThemeData(
        extensions: const [
          VideoPlayerTheme(
            foregroundColor: Colors.white,
            backgroundColor: Colors.black,
          ),
        ],
      ),
      home: Scaffold(
        backgroundColor: Colors.black,
        body: VideoPlayer(
          controller: _controller,
          fill: true,
          onClose: () {},
        ),
      ),
    );
  }
}
```

`XueHuaNaviteVideoPlayer.instance.initialize()` 是幂等的轻量初始化（`isInitialized` 变为 true，确保 Flutter binding 就绪）。它**不会**创建原生播放器。真正创建原生会话的是 `VideoPlayerController.initialize()`。`XueHuaNaviteVideoPlayer.dispose()` 只清除该 binding 标记；释放播放器必须 `dispose()` 控制器。

---

## 重要约束：单一活跃会话

插件在进程内通过全局原生桥接（Pigeon FFI / JNI / Channel）**只挂载一个原生播放器**。

这意味着：

- 不要把多个 `VideoPlayerController` 当成可并行、互不干扰的独立播放器
- 后一次 `open` / `play*` 会接管同一原生会话
- 页面切换时务必在旧页面 `dispose()` 控制器，再在新页面创建并 `initialize()`

若业务需要「画中画 + 后台列表预览」等多实例并发，当前版本**不支持**；请在产品层串行复用同一会话，或等待后续多实例方案。

---

## 媒体来源 VideoSource

`VideoSource` 是密封类型，三种实现：

| 类型                 | 工厂                                                                    | 说明                                                                |
| -------------------- | ----------------------------------------------------------------------- | ------------------------------------------------------------------- |
| `NetworkVideoSource` | `VideoSource.network(url, {cacheKey, headers, enableCache})`            | HTTP(S) URL；默认开启边播边存缓存，支持签名去重 `cacheKey` 与请求头 |
| `FileVideoSource`    | `VideoSource.file(path)`                                                | 绝对路径或 `file://` URI                                            |
| `AssetVideoSource`   | `VideoSource.asset(path, {bundle})`                                     | Flutter asset；原生抽取到临时文件，Web 使用 `assets/` URL           |

```dart
final network = VideoSource.network(
  'https://cdn.example.com/a.mp4?token=123',
  cacheKey: 'video-a', // 签名防盗链 URL 轮换时仍命中同一份本地缓存
  headers: const {'Authorization': 'Bearer xxx'},
);
final file = VideoSource.file('/absolute/path/to/movie.mp4');
final asset = VideoSource.asset('assets/videos/intro.mp4');

// 解析为原生可播放 URL（原生 asset 会抽取；Web 返回 assets/ URL）
final nativeUrl = await network.resolveToNativeUrl();
```

使用 asset 时，请在应用 `pubspec.yaml` 中声明：

```yaml
flutter:
  assets:
    - assets/videos/intro.mp4
```

---

## 媒体缓存（六端多线程分片缓存 · 断点续传 · 二次秒开）

插件**默认开启**六端统一的多线程分片缓存引擎（默认总容量 `512 MiB`、单文件上限 `256 MiB`、并发 `3` 线程、固定分片 `2 MiB`、分片阈值 `4 MiB`、前瞻预取 `3` 片），业务侧无需修改任何 `playNetwork(url)` 调用即可自动获得**边播边存 + Seek 抢占 + 分片内断点续传 + 二次零网络秒开**体验。

| 平台 | 多线程分片缓存引擎（Schema v2） |
| ---- | ------------------------------- |
| Android | 自研多线程 `ChunkedMediaDataSource` + `SegmentedDownloadScheduler`（完整缓存直走 `file://`；HLS/DASH 保留 Media3 `SimpleCache` 路径） |
| iOS / macOS | 完整缓存直走 `file://`；流式 `URLSessionDataDelegate` 多线程分片 `AVAssetResourceLoaderDelegate` 引擎 |
| Windows / Linux | 完整缓存直走 `file://`；`127.0.0.1` HTTP `206` Range 回环代理 + 多线程 `SegmentedDownloadScheduler` |
| Web | 有界内存分片/Range `Blob` LRU（`URL.createObjectURL`），CORS 受限时无感降级原生 `<video>` |

- **完整性校验与 TTL 过期**：断点续传默认校验 `ETag` / `Last-Modified` / `Content-Length`（`validateContentIntegrity: true`），支持 `maxCacheAge` 过期策略与 `clearExpiredCache()`。
- **引用计数 Pin 保护**：播放会话与 `MediaProbe` 探测均采用引用计数 `pin` / `unpin`，活跃播放条目绝不会被误淘汰。
- **无线投屏隔离**：即使本地走 `file://` 或 `127.0.0.1` 缓存播放，向 Chromecast / AirPlay / Windows Cast 发起投屏时仍自动传递原始公网 `https://` 地址。
- **动态照片缓存复用**：单文件网络动态照片（`LivePhotoSource.network`）与配对实况照片的视频轨同样自动复用磁盘缓存，支持 `cacheKey` 与 `headers`。

```dart
// 1. 初始化或运行时调整全局缓存与多线程分片策略（可选，默认已开启）
await XueHuaNaviteVideoPlayer.instance.initialize(
  cacheConfig: VideoCacheConfig(
    enabled: true,
    maxCacheBytes: 1024 * 1024 * 1024, // 1 GiB
    maxSingleFileBytes: 512 * 1024 * 1024, // 512 MiB
    enableSegmentedDownload: true,
    concurrentDownloadThreads: 3,
    segmentSizeBytes: 2 * 1024 * 1024, // 2 MiB
    prefetchAheadSegments: 3,
    maxCacheAge: const Duration(days: 7),
    cacheKeyBuilder: (uri) => uri.replace(query: '').toString(),
  ),
);

// 2. 列表滑动预加载与实时进度流 / 单次回调
final nextSource = VideoSource.network('https://example.com/feed_2.mp4');
final sub = XueHuaNaviteVideoPlayer.instance.precacheProgressStream.listen((p) {
  debugPrint('${p.cacheKey}: ${p.state} ${p.progress} (${p.bytesPerSecond} B/s)');
});
await XueHuaNaviteVideoPlayer.instance.precache(
  nextSource,
  preloadBytes: 4 * 1024 * 1024,
  onProgress: (p) => debugPrint('活跃线程数: ${p.activeThreads}'),
);
await XueHuaNaviteVideoPlayer.instance.cancelPrecache(nextSource);
await XueHuaNaviteVideoPlayer.instance.cancelAllPrecaches();
await sub.cancel();

// 3. 查询分片状态与清理缓存
final VideoCacheStatus status = await XueHuaNaviteVideoPlayer.instance.getCacheStatus(nextSource);
final bool hit = await XueHuaNaviteVideoPlayer.instance.isCached(nextSource);
final int totalBytes = await XueHuaNaviteVideoPlayer.instance.getCacheSize();
final int freedBytes = await XueHuaNaviteVideoPlayer.instance.clearExpiredCache();
await XueHuaNaviteVideoPlayer.instance.removeCache(nextSource);
await XueHuaNaviteVideoPlayer.instance.clearCache();
```

---

## 控制器 VideoPlayerController

### 生命周期

```dart
final controller = VideoPlayerController();
await controller.initialize(); // 创建原生会话并订阅事件
// ... 播放控制 ...
await controller.dispose();    // 释放原生资源；之后不可再用
controller.reset();            // 重置 Dart 侧状态（不销毁会话）
```

构造时可注入测试用依赖（一般应用无需关心；`PlayerBackend` / `FullscreenCoordinator` / `BrightnessController` **未**从 barrel 导出，应用侧请保持默认）：

```dart
VideoPlayerController({
  PlayerBackend? backend,
  FullscreenCoordinator? fullscreen,
  BrightnessController? brightness,
});
```

### 打开与播放

| API                                                                 | 行为                                                                                   |
| ------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `playNetwork(url, {cacheKey, headers, enableCache})`                | 打开网络源并开始播放（默认启用边播边存缓存）                                           |
| `openNetwork(url, {cacheKey, headers, enableCache})`                | 仅打开，不自动开播                                                                     |
| `playFile(path)` / `openFile(path)`                                 | 本地文件                                                                               |
| `playAsset(path, {bundle})` / `openAsset(...)` | Flutter asset                                                                          |
| `playSource(source)` / `openSource(source)`    | 通用入口                                                                               |
| `play()` / `pause()` / `playOrPause()`         | 播放控制                                                                               |
| `stop()`                                       | 主动停止（区别于播完）                                                                 |
| `seek(position)`                               | 跳转到指定位置                                                                         |
| `seekForward()` / `seekBackward()`             | 按 `skipSecondType` 步进                                                               |
| `setVideoViewSize`                             | 向 libmpv 上报 Flutter 视图尺寸（Linux / Windows）。`CorePlayer` 的 Texture 已自动调用 |

```dart
// 打开后手动开播
await controller.openNetwork('https://example.com/video.mp4');
await controller.play();

// 或一步到位
await controller.playSource(VideoSource.file('/tmp/a.mp4'));
```

### 音量、静音、倍速、亮度

```dart
await controller.setVolume(0.8);      // 0.0 – 1.0
await controller.setMuted(true);
await controller.toggleMuted();
await controller.setSpeed(1.5);       // 内置菜单提供 0.5 / 1.0 / 1.25 / 1.5 / 2.0
await controller.setBrightness(0.6);  // 0.0 – 1.0（屏幕亮度，移动端手势常用）
```

### 跳过步进与画面模式

```dart
controller.setSkipSecondType(SkipSecondType.second15);
// second5 / second10 / second15 / second30 / second45 / second60

await controller.setAspectRatioMode(AspectRatioMode.fill);
// fit：适应留边 | fill：等比裁切铺满 | stretch：拉伸填满
```

### 全屏与锁屏

```dart
await controller.enterFullscreen();
await controller.exitFullscreen();
await controller.toggleFullscreen();

// 全屏锁定当前方向与防误触；解锁后通过 Flutter 官方 SystemChrome 恢复双向横屏重力自动旋转
await controller.lock();
await controller.unlock();
await controller.toggleLocked();
```

详见 [全屏契约](#全屏契约)。

### 截图

```dart
final NaviteFile png = await controller.takeSnapshot();
// 可选：指定保存路径
final NaviteFile saved = await controller.takeSnapshot(savePath: '/tmp/frame.png');
```

### 响应式 Signals（只读 `FlutterReadonlySignal<T>`）

`VideoPlayerController` 与 `PlayerOrientationController` 的全部公开响应式属性统一返回只读 `FlutterReadonlySignal<T>`（六端统一 100ms / 10Hz 原生播放时钟），保证严格单向数据流，并在 `controller.dispose()` 时自动销毁释放，可用 `SignalBuilder` / `SignalWidget` / `effect` 订阅：

| 只读 Signal             | 值类型             | 含义                                                       |
| ----------------------- | ------------------ | ---------------------------------------------------------- |
| `playState`             | `PlayState`        | 播放状态                                                   |
| `position` / `duration` | `Duration`         | 10Hz 实时播放进度与总时长                                  |
| `bufferedPosition`      | `Duration`         | 已缓冲到的媒体时间位置（本地/完整缓存命中为总长）          |
| `volume` / `speed`      | `double`           | 音量与倍速                                                 |
| `isBuffering`           | `bool`             | 是否缓冲中                                                 |
| `errorMessage`          | `String?`          | 错误信息                                                   |
| `currentUrl`            | `String?`          | 来源 identity（`url` / `file://…` / `asset://…`）          |
| `mimeType`              | `String?`          | MIME 类型                                                  |
| `videoSize`             | `Size`             | 视频尺寸                                                   |
| `rotationDegrees`       | `int`              | 旋转角度                                                   |
| `videoAspectRatio`      | `double`           | 考虑旋转后的宽高比                                         |
| `isVideo` / `isAudio`   | `bool`             | 根据 mime 推断                                             |
| `isPlaying`             | `bool`             | 是否正在播放                                               |
| `progressPercent`       | `double`           | 安全钳制在 `0.0 – 1.0` 的播放进度比例（总长为 0 时为 `0`） |
| `bufferedPercent`       | `double`           | 安全钳制在 `0.0 – 1.0` 的已缓冲进度比例（双层轨道使用）    |
| `muted` / `isLooping`   | `bool`             | 是否静音 / 是否循环播放                                    |
| `skipSecondType`        | `SkipSecondType`   | 跳过步进                                                   |
| `aspectRatioMode`       | `AspectRatioMode`  | 画面模式                                                   |
| `isFullscreen`          | `bool`             | 是否全屏                                                   |
| `isLocked`              | `bool`             | 全屏控件与方向是否已锁定                                   |
| `brightness`            | `double`           | 屏幕亮度                                                   |
| `textureId`             | `int?`             | Texture 平台的纹理 ID                                      |
| `livePhotoBundle`       | `LivePhotoBundle?` | 当前动态照片包（另有 `isLivePhoto`、`livePhotoStillImage`、`livePhotoMetadata`） |
| `castState`             | `CastState`        | 投屏状态，初始为 `unavailable`                             |
| `castDeviceName`        | `String?`          | 连接中或已连接时的远端设备名                               |
| `isCastSupported`       | `bool`             | `castState != unavailable`                                 |
| `isCasting`             | `bool`             | `connecting` 或 `connected`                                |

```dart
SignalBuilder(
  builder: (context) {
    final state = controller.playState.value;
    final pos = controller.position.value;
    return Text('${state.name}  ${pos.inSeconds}s');
  },
);
```

---

## 投屏

`isCastSupported` 为 true 时，`VideoPlayer` 的默认顶栏显示投屏按钮。`showCastButton` 默认 true。自定义 `topBarBuilder` 会换掉这块顶栏，需要自己调用 `showCastPicker()`。默认按钮的点击调用 `showCastPicker()`。`isCasting` 为 true 时控件不再自动隐藏，画面被盖住，默认遮罩提供 **切换设备** 和 **退出投屏**。用 `castingOverlayBuilder` 替换这块遮罩。`CorePlayer` 没有投屏按钮和遮罩。

```dart
await controller.showCastPicker();
await controller.stopCasting();

VideoPlayer(
  controller: controller,
  showCastButton: true,
);
```

投屏过程中 `play` / `pause` / `seek` / `setVolume` / `setSpeed` 仍是原来的方法。`reset()` 保留 `castState`，因此换片时可以留在同一接收端。`dispose()` 把状态设为 `unavailable` 并关掉本地 HTTP 服务。选择器无法弹出时，`showCastPicker()` 正常返回，不向应用抛异常。

| 平台 | 弹出的界面 | 能接到的设备 |
| ---- | ---------- | ------------ |
| Android | Google Cast 对话框。需要 Play 服务。宿主保持 `FlutterActivity`。 | 同一局域网中的 Chromecast 及其他 Cast 设备。只支持 AirPlay 的电视不会出现。 |
| iOS、macOS | 系统 AirPlay 选择器 | AirPlay。播放的是 `AVPlayer` 当前条目。 |
| Windows | 系统 Casting 设备选择器 | 支持视频投射的设备。 |
| Linux | 已安装 `gnome-network-displays` 时启动它，否则弹出说明对话框 | 不会把当前片源推到 DLNA 接收端。 |
| Web | Remote Playback 的 `prompt()`，或 Safari 的 AirPlay 选择器 | 由浏览器决定。Web 没有本地 HTTP 投屏服务。 |

打开文件或 asset 时会在进程内起一个支持 Range 的 HTTP 服务。Android 与 Windows 把这个局域网地址交给接收端。网络地址按原 URL 投屏，并关掉该服务。服务起不来时，本地播放仍然继续。iOS 与 macOS 的 AirPlay 不会改播这个 HTTP 地址。

没有 Play 服务的 Android 设备，以及既没有 Remote Playback 也没有 WebKit 选择器的浏览器，会停在 `CastState.unavailable`，按钮不显示（`isCastSupported` 为 false）。

---

## 播放状态 PlayState

```dart
enum PlayState { idle, loading, playing, paused, stopped, completed, error }
```

| 状态        | 含义                            |
| ----------- | ------------------------------- |
| `idle`      | 初始 / 重置后                   |
| `loading`   | 打开媒体、准备中                |
| `playing`   | 正在播放                        |
| `paused`    | 已暂停                          |
| `stopped`   | 调用 `stop()` 主动停止          |
| `completed` | 自然播放到结尾（UI 可显示重播） |
| `error`     | 出错，见 `errorMessage`         |

`isBuffering` 可与上述状态叠加（例如 `playing` + buffering）。

---

## UI 组件

### `CorePlayer` — 纯画面

只渲染原生画面与加载 / 缓冲 / 错误态，适合完全自定义控件层。组件会**铺满父布局**；`aspectRatio` 不是布局约束（为 null 时会在尺寸/旋转变化时重建）。请自行用 `AspectRatio` / `Expanded` 等包一层。

```dart
CorePlayer(
  controller: controller,
  backgroundColor: Colors.black,
  loadingBuilder: (context) => const CircularProgressIndicator(),
  errorBuilder: (context, message) => Text(message ?? 'Error'),
);
```

> 仅使用 `CorePlayer` 时，调用 `enterFullscreen()` **仍会**切换方向 / 窗口 / 浏览器全屏，**不会**出现边缘到边缘的视觉全屏 Overlay。

### `VideoPlayer` — 完整控件

带顶部栏、中央传输控件、底部进度条的即用型播放器。点击画面可显隐控件；播放中默认约 3 秒自动隐藏。

```dart
VideoPlayer(
  controller: controller,
  fill: true,                                    // 铺满父布局
  aspectRatio: null,                             // 可选固定比例
  autoHideDelay: const Duration(seconds: 3),
  fadeDuration: const Duration(milliseconds: 250),
  initiallyVisible: true,
  onClose: () => Navigator.pop(context),
  leading: null,                                 // 默认关闭按钮
  title: const Text('标题'),
  actions: const [],                             // 顶部右侧操作
  topBarActions: const [],                       // 紧接 actions 之后合并（遗留参数）
  showCastButton: true,
  showAspectRatioMenu: true,
  enableFullscreen: true,
  enableFullscreenVerticalGestures: true,
  verticalGestureMapping: FullscreenGestureSideMapping.leftBrightnessRightVolume,
  verticalGestureLeftWidthRatio: 0.3,
  verticalGestureRightWidthRatio: 0.3,
  verticalGestureHeightRatio: 0.7,
  showLockButton: true,
  lockButtonPosition: PlayerLockButtonPosition.left,
  skipSecondType: SkipSecondType.second10,
  // 自定义槽位：
  // topBarBuilder / centerControlsBuilder / bottomScrubberBuilder /
  // castingOverlayBuilder / extraOverlayBuilder / gestureHudBuilder /
  // lockButtonBuilder / errorBuilder / loadingBuilder
);
```

#### 自定义槽位

槽位 builder 会收到 `VideoPlayerSlotContext`。`VideoPlayer` 已在每个自定义插槽（`topBarBuilder`、`centerControlsBuilder`、`bottomScrubberBuilder`、`castingOverlayBuilder`、`extraOverlayBuilder`、`lockButtonBuilder`）外层自动包裹独立的叶子级 `SignalBuilder`，因此在插槽闭包中直接读取 `slot.controller.position.value` 或 `slot.controller.progressPercent.value` 即可获得自动、细粒度的响应式刷新：

```dart
class VideoPlayerSlotContext {
  final VideoPlayerController controller;
  final VideoPlayerTheme theme;
  final VoidCallback showControls;
  final VoidCallback hideControls;
}
```

示例：替换底部进度条区域（`PlayerScrubberSlider` **没有** `controller` 参数，直接绑定 `slot.controller.progressPercent.value`，在 `onChangeEnd` 里 `seek`）：

```dart
VideoPlayer(
  controller: controller,
  bottomScrubberBuilder: (context, slot) {
    final d = slot.controller.duration.value.inMilliseconds;
    return PlayerScrubberSlider(
      value: slot.controller.progressPercent.value,
      bufferedValue: slot.controller.bufferedPercent.value,
      onChangeEnd: d > 0
          ? (value) {
              slot.controller.seek(Duration(milliseconds: (d * value).round()));
              slot.showControls();
            }
          : null,
    );
  },
);
```

#### 视觉全屏

`VideoPlayer` 通过 `OverlayPortal` 将同一路画面挂到根 `Overlay`：

- 进入全屏时在同一帧把画面用 `GlobalKey` 迁到 Overlay 宿主，避免先销毁再重建
- Android 使用默认 `AndroidView` + `TextureView`（不用 expensive Hybrid Composition，避免播放时 NativeAlloc GC 风暴）
- 请在已挂载 `VideoPlayer` 且存在 `Overlay` 祖先时调用 `controller.toggleFullscreen()`

---

## 主题 VideoPlayerTheme

通过 `ThemeData.extensions` 注册。未配置时使用内置默认外观。

```dart
MaterialApp(
  theme: ThemeData(
    extensions: const [
      VideoPlayerTheme(
        foregroundColor: Colors.white,
        backgroundColor: Colors.black,
        chromeIconSize: 22,
        scrubberActiveColor: Colors.white,
        menuBackgroundColor: Color(0xF01A1A1A),
        // 另见：centerPlayButtonIconSize、hudTextStyle、
        // scrubberTrackHeight、topBarPadding …
      ),
    ],
  ),
);
```

常用字段分组：

| 分组        | 字段示例                                                                                                       |
| ----------- | -------------------------------------------------------------------------------------------------------------- |
| 基础色      | `foregroundColor`、`backgroundColor`                                                                           |
| 中央控件    | `centerControlsSpacing`、`centerPlayButtonIconSize`、`centerSkipButtonIconSize`、`centerButtonBackgroundColor` |
| 顶栏 / 底栏 | `chromeIconSize`、`topBarPadding`、`bottomBarPadding`、`timeTextStyle`                                         |
| 进度条      | `scrubberActiveColor`、`scrubberBufferedColor`、`scrubberInactiveColor`、`scrubberThumbColor`、轨道/滑块尺寸   |
| 菜单        | `menuBackgroundColor`、`menuBorderRadius`、`menuItemTextStyle`、`menuIconSize`                                 |
| 手势 HUD    | `hudBackgroundColor`、`hudBorderRadius`、`hudPadding`、`hudIconSize`、`hudTextStyle`                           |

在子树中读取：

```dart
final theme = VideoPlayerTheme.of(context);
```

---

## 全屏契约

```dart
await controller.enterFullscreen(); // 更新 isFullscreen + 平台全屏宿主
await controller.exitFullscreen();
```

| 调用场景                                    | 效果                                      |
| ------------------------------------------- | ----------------------------------------- |
| 已挂载 `VideoPlayer`，且存在 `Overlay` 祖先 | 平台全屏 **以及** 铺满的视觉 Overlay 控件 |
| 仅控制器，或只有 `CorePlayer`               | 仅平台全屏，**无**视觉全屏宿主            |

平台宿主：

- **移动端** — 按 `videoAspectRatio` 选择方向，并进入沉浸式系统 UI
- **桌面** — 操作系统窗口全屏（Windows 无边框、macOS 原生全屏、Linux `gtk_window_fullscreen`）
- **Web** — 对 Flutter 文档根使用浏览器 Fullscreen API（不是 `<video>` 元素）

手势与锁屏按钮在 **全屏且 `VideoPlayer` 已挂载** 时生效。快捷键（桌面 / Web）在全屏或非全屏下均可使用，需 **`VideoPlayer` 已挂载且获得焦点**（点击播放器区域即可）。`Esc` 在锁定时先解锁，未锁定时退出全屏。

---

## 手势、锁屏与快捷键

### 全屏横屏手势与实时指示器

在全屏、未锁定且已挂载 `VideoPlayer` 时生效（Web 端无系统屏幕亮度接口，自动跳过亮度手势，保留音量手势）。

| 手势     | 区域（默认）                              | 作用                                                        |
| -------- | ----------------------------------------- | ----------------------------------------------------------- |
| 水平滑动 | 任意（超过 48px）                         | 快进 / 快退（幅度受 `skipSecondType` 影响）                 |
| 垂直滑动 | 仅横屏：左侧 30% 宽度 × 居中 70% 高度     | 默认调节屏幕亮度（可通过 `verticalGestureMapping` 左右切换）|
| 垂直滑动 | 仅横屏：右侧 30% 宽度 × 居中 70% 高度     | 默认调节音量（可通过 `verticalGestureMapping` 左右切换）    |
| 单击     | 任意区域                                  | 显隐控件（锁定时仅显隐解锁按钮）                            |

- **区域与左右映射可配**：通过 `verticalGestureMapping`（`FullscreenGestureSideMapping.leftBrightnessRightVolume` / `leftVolumeRightBrightness`）、`verticalGestureLeftWidthRatio`（`0.0..1.0`，默认 `0.3`）、`verticalGestureRightWidthRatio`（`0.0..1.0`，默认 `0.3`，且校验 `left + right <= 1.0`）与 `verticalGestureHeightRatio`（`0.0..1.0`，默认 `0.7`）灵活控制。
- **默认 HUD 主题适配与完全自定义**：内置 `PlayerGestureHud` 实时显示进度条与百分比，默认自动适配 Material（`LinearProgressIndicator`）与 Cupertino（毛玻璃胶囊进度条）主题；传入 `gestureHudBuilder` 可完全自定义指示器组件。
- **基础锁定与双向横屏**：基于 Flutter 官方 `SystemChrome.setPreferredOrientations`，锁定时固定当前方向并屏蔽误触操作，解锁后自动恢复 `landscapeLeft` / `landscapeRight` 重力感应双向横屏旋转；锁屏按钮可通过 `lockButtonPosition`（`left` / `right`）配置左右位置，并通过 `lockButtonBuilder` 完全自定义。

### 桌面 / Web（已聚焦 — 全屏或非全屏）

| 按键      | 作用                         |
| --------- | ---------------------------- |
| `Space`   | 播放 / 暂停                  |
| `←` / `→` | 按步进后退 / 前进            |
| `↑` / `↓` | 音量 ±0.05                   |
| `Esc`     | 解锁（若已锁定）/ 退出全屏   |

---

## 截图与媒体探测

### 当前帧截图

```dart
final NaviteFile png = await controller.takeSnapshot();
```

- **iOS / macOS**：在当前播放时间点用 `AVAssetImageGenerator` 取帧（画面由 `AVPlayerLayer` PlatformView 显示，不依赖 Texture 推帧）
- **其他平台**：走各自原生截图路径
- 返回 PNG 格式的 `NaviteFile`（内置跨平台文件类型，无需依赖 `cross_file`）
- 跨平台标识是 `uri`（原生为 `file://`，Web 为 `data:` 或 `blob:` URL）。原生本地文件路径是 `path`，同时提供 `name`、`mimeType`、`readAsBytes()`、`length()` 与 `saveTo(targetPath)`。

### 封面候选帧（无需起播）

```dart
final frames = await XueHuaNaviteVideoPlayer.instance.extractCoverCandidates(
  VideoSource.network('https://example.com/video.mp4'),
  count: 5,
  minBrightness: 0.08, // 过滤过暗 / 纯黑帧
  // outputDir: '/tmp/covers', // 可选输出目录
);

for (final frame in frames) {
  // frame.image      → NaviteFile（PNG）
  // frame.position   → 帧时间戳
  // frame.brightness → 0.0 – 1.0 平均亮度
}
```

跨平台标识是 `uri`（原生为 `file://`，Web 为 `data:` 或 `blob:` URL）。原生本地文件路径是 `frame.image.path`。

### 探测时长（无需起播）

```dart
final duration = await XueHuaNaviteVideoPlayer.instance.getDuration(
  VideoSource.network('https://example.com/video.mp4'),
  timeout: const Duration(seconds: 15),
);
// 失败、超时或非有限时长（如直播）时返回 null
```

探测走 `MediaProbe`，**不占用**当前播放会话的原生播放器状态机（与 transport 共享部分底层通道能力，但 API 独立）。

---

## 自定义 UI（Signals）

若内置 `VideoPlayer` 不满足需求，可用 `CorePlayer` + 控制器 Signals 自建控件：

```dart
class MyPlayer extends StatelessWidget {
  const MyPlayer({super.key, required this.controller});

  final VideoPlayerController controller;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(child: CorePlayer(controller: controller)),
        SignalBuilder(
          builder: (context) {
            final playing = controller.isPlaying.value;
            return IconButton(
              icon: Icon(playing ? Icons.pause : Icons.play_arrow),
              onPressed: controller.playOrPause,
            );
          },
        ),
      ],
    );
  }
}
```

进度条也可直接使用导出的 `PlayerScrubberSlider`（`required value`，**没有** `controller` 参数）。按下不拖动不会 seek，在 `onChangeEnd` 里提交：

```dart
SignalBuilder(
  builder: (context) {
    final duration = controller.duration.value;
    final position = controller.position.value;
    final progress = duration.inMilliseconds == 0
        ? 0.0
        : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
    return PlayerScrubberSlider(
      value: progress,
      onChangeEnd: (v) {
        controller.seek(
          Duration(milliseconds: (duration.inMilliseconds * v).round()),
        );
      },
    );
  },
);
```

---

## 动态照片（Live Photo / Motion Photo）

支持全平台解析、提取与播放 **Apple 配对实况照片（Live Photo）** 与 **Android / Google / Xiaomi / OPPO / Samsung 单文件动态照片（Motion Photo）**：

- **双文件配对格式（`LivePhotoSource.paired` / `.network` / `.file` / `.asset`）**：显式传入静态封面图与短视频源；或仅传入本地图片路径（自动发现同目录同名 `.MOV`/`.MP4` 及 macOS `.pvt` 包）。
- **单文件内嵌格式（`LivePhotoSource.single` / `.bytes`）**：内置纯 Dart 二进制与 XMP 解析器 `LivePhotoParser`，支持 Google Camera MicroVideo XMP（`GCamera:MicroVideoOffset`）、Android Motion Photo 1.0（`Container:Directory` / `Item:Semantic="MotionPhoto"` + `Item:Length`）、Samsung Motion Photo（`MotionPhoto_Data` 标记块）与通用尾部内嵌 ISO BMFF（`ftyp`）MP4/MOV 视频流，并支持 `LivePhotoParser.createMotionPhotoBytes` 合成标准单文件动态照片。
- **专用交互组件 `LivePhotoPlayer`**：静态封面图常驻底层，触发播放时平滑交叉淡入视频帧并附带 iOS 相册风格微缩放动效（`1.0 -> 1.035`），支持 `LivePhotoPlayMode.longPress`（长按播放，松手恢复）、`tap`（点击播放一次）、`autoPlayOnce`（自动播放一次）与 `loop`（无缝循环）。

```dart
// 1. 使用专用 LivePhotoPlayer 组件（在列表/网格中按需自动协调全局单会话）
LivePhotoPlayer(
  source: LivePhotoSource.file(imagePath: '/path/to/MVIMG_2026.jpg'),
  playMode: LivePhotoPlayMode.longPress,
  badgePosition: LivePhotoBadgePosition.topLeft,
  badgeLabel: '实况',
  aspectRatio: 4 / 3,
  borderRadius: BorderRadius.circular(12),
);

// 2. 通过 VideoPlayerController 直接播放动态照片或开启循环
await controller.playLivePhoto(
  LivePhotoSource.paired(
    image: VideoSource.network('https://example.com/photo.jpg'),
    video: VideoSource.network('https://example.com/photo.mov'),
  ),
  loop: true,
);

// 3. 不起播探测与拆分单文件动态照片（获取纯净封面图 NaviteFile、视频源与偏移元数据）
final LivePhotoBundle? bundle = await XueHuaNaviteVideoPlayer.instance.extractLivePhoto(
  VideoSource.file('/path/to/MVIMG_2026.jpg'),
);
```

---

## 示例应用

在线演示：<https://matkurban.github.io/xue_hua_navite_video_player/>

仓库 [`example/`](example/) 提供完整演示，包括：

- 网络播放列表
- 内置 `VideoPlayer` UI 与主题
- 全屏切换
- 截图预览
- 封面候选帧抽取
- 播放状态展示

运行：

```bash
cd example
flutter run
```

---

## 常见问题

### 投屏按钮不出现

`castState` 为 `unavailable`：Android 没有 Play 服务，或浏览器既没有 Remote Playback 也没有 Safari AirPlay。此时 `isCastSupported` 为 false。

### Android 和 iOS 搜到的电视不一样

Android 打开的是 Google Cast 对话框（同一局域网，且有 Play 服务）。只支持 AirPlay 的接收端出现在 iOS、macOS 和 Safari 上。Android 宿主保持 `FlutterActivity`。

### 为什么同时创建两个控制器，第二个会打断第一个？

这是设计约束：进程内只有一个原生播放会话。请串行复用，并在页面销毁时 `dispose()`。

### 全屏后画面没有铺满？

确认：

1. 使用的是 `VideoPlayer`（不是单独的 `CorePlayer`）
2. 组件已挂载，且祖先树中有 `Overlay`（`MaterialApp` 默认提供）
3. 通过 `controller.enterFullscreen()` / `toggleFullscreen()` 进入
4. 桌面 / Web 会同时进入窗口或浏览器文档全屏

### Asset 播放失败？

检查 `pubspec.yaml` 是否声明了对应 asset，且 `playAsset` / `VideoSource.asset` 的路径与声明一致。原生平台首次播放会抽取到临时目录（需写入权限）；Web 使用托管的 `assets/` URL。

### Linux 编译报找不到 mpv？

安装 `libmpv-dev`（或发行版对应包），见 [平台配置 · Linux](#linux)。

### Web 上无法截图或黑屏？

检查视频 URL 的 CORS 配置，以及浏览器是否允许对跨域媒体做像素读取。

### `initialize()` 要调几次？

- `XueHuaNaviteVideoPlayer.instance.initialize()`：可选、幂等，通常在 `main` 调一次。**不会**创建原生播放器。插件 `dispose()` 只清除 `isInitialized`
- `VideoPlayerController.initialize()`：每个控制器生命周期调一次；`dispose()` 后不可再使用同一实例

---

## 许可证

本项目基于 [Apache License 2.0](LICENSE) 开源。
