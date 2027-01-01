/// 跨平台六端原生音视频与动态照片播放插件主入口导出库。
///
/// Main public barrel library for `xue_hua_navite_video_player`, exporting
/// media sources, data models, enums, reactive controller, core Signals primitives,
/// and built-in UI widgets.
library;

// Signals (core reactive primitives & Flutter widgets without global primitive extensions)
export 'package:signals_flutter/signals_flutter.dart'
    show
        Computed,
        ComputedOptions,
        EffectCleanup,
        EffectOptions,
        FlutterComputed,
        FlutterReadonlySignal,
        FlutterSignal,
        ReadonlySignal,
        Signal,
        SignalAnimatedBuilder,
        SignalBuilder,
        SignalEffect,
        SignalListener,
        SignalOptions,
        SignalStatefulWidget,
        SignalWidget,
        batch,
        computed,
        effect,
        lazySignal,
        readonly,
        signal,
        untracked;

// Core
export 'src/core/live_photo_source.dart';
export 'src/core/video_source.dart';

// Data models & enums
export 'src/data/enums/aspect_ratio_mode.dart';
export 'src/data/enums/cast_state.dart';
export 'src/data/enums/fullscreen_gesture_side_mapping.dart';
export 'src/data/enums/live_photo_badge_position.dart';
export 'src/data/enums/live_photo_format.dart';
export 'src/data/enums/live_photo_play_mode.dart';
export 'src/data/enums/play_state.dart';
export 'src/data/enums/player_lock_button_position.dart';
export 'src/data/enums/skip_second_type.dart';
export 'src/data/enums/video_cache_state.dart';
export 'src/data/models/live_photo_bundle.dart';
export 'src/data/models/live_photo_metadata.dart';
export 'src/data/models/navite_file.dart';
export 'src/data/models/video_cache_config.dart';
export 'src/data/models/video_cache_progress.dart';
export 'src/data/models/video_cache_status.dart';
export 'src/data/models/video_cover_frame.dart';

// Utilities
export 'src/utils/live_photo_parser.dart';

// Orientation
export 'src/orientation/method_channel_player_orientation.dart';
export 'src/orientation/player_orientation_controller.dart';
export 'src/orientation/player_orientation_platform.dart';
export 'src/orientation/web_player_orientation.dart';
export 'src/pigeon/orientation_api.g.dart' show DevicePhysicalOrientation, OrientationSensorEvent;

// Player
export 'src/player/video_player_controller.dart';

// UI
export 'src/ui/core_player.dart';
export 'src/ui/live_photo_player.dart';
export 'src/ui/player_gesture_hud_context.dart';
export 'src/ui/style/video_player_design_style.dart';
export 'src/ui/style/video_player_theme.dart';
export 'src/ui/video_player.dart';
export 'src/ui/video_player_slot_context.dart';
export 'src/ui/widgets/live_photo_badge.dart';
export 'src/ui/widgets/player_gesture_hud.dart';
export 'src/ui/widgets/player_lock_button.dart';
export 'src/ui/widgets/player_scrubber_slider.dart';
export 'src/ui/widgets/web_orientation_viewport.dart';

// App
export 'src/xue_hua_navite_video_player.dart';
