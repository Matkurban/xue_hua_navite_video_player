import 'package:material_ui/material_ui.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';
import 'package:xue_hua_navite_video_player_example/app_theme.dart';
import 'package:xue_hua_navite_video_player_example/pages/home_page.dart';
import 'package:xue_hua_navite_video_player_example/pages/live_photo_demo_page.dart';
import 'package:xue_hua_navite_video_player_example/widgets/design_style_selector.dart';

export 'models/demo_item.dart';
export 'pages/home_page.dart';
export 'pages/live_photo_demo_page.dart';
export 'pages/live_photo_fullscreen_page.dart';
export 'pages/player_page.dart';
export 'widgets/cache_manager_sheet.dart';
export 'widgets/covers_dialog.dart';
export 'widgets/design_style_selector.dart';
export 'widgets/navite_file_image.dart';
export 'widgets/snapshot_dialog.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await XueHuaNaviteVideoPlayer.instance.initialize();
  runApp(const ExampleApp());
}

/// 启动示例应用供集成测试或 `flutter drive` 调用。
///
/// Boots the example app for integration / driver tests.
Future<void> startExampleApp() async {
  WidgetsFlutterBinding.ensureInitialized();
  await XueHuaNaviteVideoPlayer.instance.initialize();
  runApp(const ExampleApp());
}

/// 仅启动 [LivePhotoDemoPage] 以便 `flutter drive` 保持在单页完成测试。
///
/// Boots only [LivePhotoDemoPage] so flutter drive stays on one screen.
Future<void> startLivePhotoDemoApp() async {
  WidgetsFlutterBinding.ensureInitialized();
  await XueHuaNaviteVideoPlayer.instance.initialize();
  runApp(const LivePhotoDemoApp());
}

/// 动态照片演示专用顶层应用壳组件。
///
/// Minimal app shell whose home is the live-photo demo (driver / IT).
class LivePhotoDemoApp extends SignalWidget {
  const LivePhotoDemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    final playerTheme = resolveExamplePlayerTheme(playerStyleSignal.value);
    return MaterialApp(
      title: 'Live Photo Demo',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: AppTheme.light.copyWith(extensions: <ThemeExtension<dynamic>>[playerTheme]),
      darkTheme: AppTheme.dark.copyWith(extensions: <ThemeExtension<dynamic>>[playerTheme]),
      home: const LivePhotoDemoPage(),
    );
  }
}

class ExampleApp extends SignalWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    final playerTheme = resolveExamplePlayerTheme(playerStyleSignal.value);
    return MaterialApp(
      title: 'Video Player',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: AppTheme.light.copyWith(extensions: <ThemeExtension<dynamic>>[playerTheme]),
      darkTheme: AppTheme.dark.copyWith(extensions: <ThemeExtension<dynamic>>[playerTheme]),
      home: const HomePage(),
    );
  }
}
