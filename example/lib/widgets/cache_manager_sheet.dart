import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';
import 'package:xue_hua_navite_video_player_example/models/demo_item.dart';

/// 磁盘媒体缓存管理 BottomSheet：支持多线程分片开关、并发线程数（1..8）与分片大小
/// （512 KiB / 1 MiB / 2 MiB / 4 MiB）热更新、每条目 [VideoCacheState] 状态徽章、
/// 实时 [precacheProgressStream] 进度条与速率显示，以及取消全部预缓存/清理过期/清空缓存操作。
///
/// Disk media cache management BottomSheet supporting live segmented-download tuning
/// (toggle, 1..8 threads, 512 KiB–4 MiB segment sizes), per-item [VideoCacheState] badges,
/// real-time [precacheProgressStream] progress & throughput bars, and bulk cache actions.
class CacheManagerSheet extends SignalStatefulWidget {
  /// 缓存内容变更后的外部刷新回调。
  ///
  /// Callback invoked after cache entries or settings change.
  final Future<void> Function() onChanged;

  /// 创建一个 [CacheManagerSheet] 组件。
  ///
  /// Creates a [CacheManagerSheet] with an [onChanged] notification hook.
  const CacheManagerSheet({super.key, required this.onChanged});

  @override
  State<CacheManagerSheet> createState() => _CacheManagerSheetState();
}

class _CacheManagerSheetState extends State<CacheManagerSheet> {
  static const List<int> _threadOptions = <int>[1, 2, 3, 4, 6, 8];
  static const List<int> _segmentSizeOptions = <int>[
    512 * 1024,
    1024 * 1024,
    2 * 1024 * 1024,
    4 * 1024 * 1024,
  ];

  final FlutterSignal<int> _cacheBytes = signal<int>(0);
  final FlutterSignal<Map<String, VideoCacheStatus>> _statuses =
      signal<Map<String, VideoCacheStatus>>(<String, VideoCacheStatus>{});
  final FlutterSignal<Map<String, VideoCacheProgress>> _liveProgress =
      signal<Map<String, VideoCacheProgress>>(<String, VideoCacheProgress>{});
  final FlutterSignal<bool> _segmentedEnabled = signal<bool>(
    XueHuaNaviteVideoPlayer.instance.cacheConfig.enableSegmentedDownload,
  );
  final FlutterSignal<int> _threadCount = signal<int>(
    XueHuaNaviteVideoPlayer.instance.cacheConfig.concurrentDownloadThreads,
  );
  final FlutterSignal<int> _segmentSizeBytes = signal<int>(
    XueHuaNaviteVideoPlayer.instance.cacheConfig.segmentSizeBytes,
  );
  final FlutterSignal<String?> _statusHint = signal<String?>(null);

  StreamSubscription<VideoCacheProgress>? _progressSub;

  @override
  void initState() {
    super.initState();
    _progressSub = XueHuaNaviteVideoPlayer.instance.precacheProgressStream.listen((progress) {
      if (!mounted || _liveProgress.disposed) return;
      final next = Map<String, VideoCacheProgress>.of(_liveProgress.peek());
      next[progress.url] = progress;
      _liveProgress.value = next;
      if (progress.state == VideoCacheState.complete || progress.errorMessage != null) {
        unawaited(_reload());
      }
    });
    unawaited(_reload());
  }

  @override
  void dispose() {
    unawaited(_progressSub?.cancel());
    _cacheBytes.dispose();
    _statuses.dispose();
    _liveProgress.dispose();
    _segmentedEnabled.dispose();
    _threadCount.dispose();
    _segmentSizeBytes.dispose();
    _statusHint.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final plugin = XueHuaNaviteVideoPlayer.instance;
    final size = await plugin.getCacheSize();
    if (!mounted || _cacheBytes.disposed || _statuses.disposed) return;
    final map = <String, VideoCacheStatus>{};
    for (final item in networkDemoPlaylist) {
      map[item.url] = await plugin.getCacheStatus(VideoSource.network(item.url));
      if (!mounted || _cacheBytes.disposed || _statuses.disposed) return;
    }
    if (!mounted || _cacheBytes.disposed || _statuses.disposed) return;
    batch(() {
      _cacheBytes.value = size;
      _statuses.value = map;
    });
  }

  Future<void> _applyCacheConfig({bool? segmented, int? threads, int? segmentBytes}) async {
    if (!mounted ||
        _segmentedEnabled.disposed ||
        _threadCount.disposed ||
        _segmentSizeBytes.disposed) {
      return;
    }
    final nextSegmented = segmented ?? _segmentedEnabled.peek();
    final nextThreads = threads ?? _threadCount.peek();
    final nextSegmentBytes = segmentBytes ?? _segmentSizeBytes.peek();
    batch(() {
      _segmentedEnabled.value = nextSegmented;
      _threadCount.value = nextThreads;
      _segmentSizeBytes.value = nextSegmentBytes;
    });

    final updated = XueHuaNaviteVideoPlayer.instance.cacheConfig.copyWith(
      enableSegmentedDownload: nextSegmented,
      concurrentDownloadThreads: nextThreads,
      segmentSizeBytes: nextSegmentBytes,
    );
    await XueHuaNaviteVideoPlayer.instance.configureCache(updated);
    if (!mounted || _liveProgress.disposed || _statusHint.disposed) return;
    await widget.onChanged();
  }

  Future<void> _precacheItem(DemoItem item) async {
    try {
      await XueHuaNaviteVideoPlayer.instance.precache(VideoSource.network(item.url));
    } finally {
      if (mounted && !_liveProgress.disposed && !_statusHint.disposed) {
        await _reload();
        if (mounted) {
          await widget.onChanged();
        }
      }
    }
  }

  Future<void> _cancelItem(DemoItem item) async {
    await XueHuaNaviteVideoPlayer.instance.cancelPrecache(VideoSource.network(item.url));
    if (!mounted || _liveProgress.disposed || _statusHint.disposed) return;
    final next = Map<String, VideoCacheProgress>.of(_liveProgress.peek())..remove(item.url);
    _liveProgress.value = next;
    await _reload();
    if (!mounted) return;
    await widget.onChanged();
  }

  Future<void> _removeItem(DemoItem item) async {
    await XueHuaNaviteVideoPlayer.instance.removeCache(VideoSource.network(item.url));
    if (!mounted || _liveProgress.disposed || _statusHint.disposed) return;
    final next = Map<String, VideoCacheProgress>.of(_liveProgress.peek())..remove(item.url);
    _liveProgress.value = next;
    await _reload();
    if (!mounted) return;
    await widget.onChanged();
  }

  Future<void> _cancelAllPrecaches() async {
    await XueHuaNaviteVideoPlayer.instance.cancelAllPrecaches();
    if (!mounted || _liveProgress.disposed || _statusHint.disposed) return;
    batch(() {
      _liveProgress.value = <String, VideoCacheProgress>{};
      _statusHint.value = '已取消全部后台预缓存任务';
    });
    await _reload();
    if (!mounted) return;
    await widget.onChanged();
  }

  Future<void> _clearExpired() async {
    final freed = await XueHuaNaviteVideoPlayer.instance.clearExpiredCache();
    if (!mounted || _liveProgress.disposed || _statusHint.disposed) return;
    _statusHint.value = '清理过期缓存释放 ${formatBytes(freed)}';
    await _reload();
    if (!mounted) return;
    await widget.onChanged();
  }

  Future<void> _clearAll() async {
    await XueHuaNaviteVideoPlayer.instance.clearCache();
    if (!mounted || _liveProgress.disposed || _statusHint.disposed) return;
    batch(() {
      _liveProgress.value = <String, VideoCacheProgress>{};
      _statusHint.value = '已清空全部非活跃缓存';
    });
    await _reload();
    if (!mounted) return;
    await widget.onChanged();
  }

  String _formatSegmentSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${bytes ~/ (1024 * 1024)} MiB';
    }
    return '${bytes ~/ 1024} KiB';
  }

  String _formatSpeed(double bps) {
    if (bps <= 0) return '0 B/s';
    return '${formatBytes(bps.round())}/s';
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SignalBuilder(
              builder: (context) {
                final cacheBytes = _cacheBytes.value;
                final hint = _statusHint.value;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text('v3.2 多线程分片磁盘缓存', style: Theme.of(context).textTheme.titleMedium),
                    Text(
                      '当前占用：${formatBytes(cacheBytes)}（边播边存 · 断点续传 · 二次秒开）',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: <Widget>[
                        OutlinedButton.icon(
                          onPressed: _cancelAllPrecaches,
                          icon: const Icon(Icons.stop_circle_outlined, size: 16),
                          label: const Text('取消全部预缓存'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _clearExpired,
                          icon: const Icon(Icons.auto_delete_outlined, size: 16),
                          label: const Text('清理过期'),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: cacheBytes > 0 ? _clearAll : null,
                          icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                          label: const Text('清空缓存'),
                        ),
                      ],
                    ),
                    if (hint != null) ...<Widget>[
                      const SizedBox(height: 6),
                      Text(
                        hint,
                        style: Theme.of(context).textTheme.labelSmall
                            ?.copyWith(color: Theme.of(context).colorScheme.primary),
                      ),
                    ],
                  ],
                );
              },
            ),
            const Divider(height: 16),
            SignalBuilder(
              builder: (context) {
                final segmented = _segmentedEnabled.value;
                final threads = _threadCount.value;
                final segSize = _segmentSizeBytes.value;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    SwitchListTile.adaptive(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启用多线程分片下载'),
                      subtitle: const Text('关闭后降级为单连接顺序流下载'),
                      value: segmented,
                      onChanged: (v) => _applyCacheConfig(segmented: v),
                    ),
                    if (segmented) ...<Widget>[
                      Row(
                        children: <Widget>[
                          Text('并发线程：', style: Theme.of(context).textTheme.labelMedium),
                          const SizedBox(width: 8),
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: _threadOptions.map((n) {
                                  return Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: ChoiceChip(
                                      label: Text('$n'),
                                      selected: threads == n,
                                      onSelected: (_) => _applyCacheConfig(threads: n),
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: <Widget>[
                          Text('分片大小：', style: Theme.of(context).textTheme.labelMedium),
                          const SizedBox(width: 8),
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: _segmentSizeOptions.map((bytes) {
                                  return Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: ChoiceChip(
                                      label: Text(_formatSegmentSize(bytes)),
                                      selected: segSize == bytes,
                                      onSelected: (_) => _applyCacheConfig(segmentBytes: bytes),
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                );
              },
            ),
            const Divider(height: 16),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: networkDemoPlaylist.length,
                itemBuilder: (context, index) {
                  final item = networkDemoPlaylist[index];
                  return SignalBuilder(
                    builder: (context) {
                      final status = _statuses.value[item.url];
                      final progress = _liveProgress.value[item.url];
                      final effectiveState = progress?.state == VideoCacheState.downloading
                          ? VideoCacheState.downloading
                          : (status?.state ?? VideoCacheState.notCached);
                      final isDownloading = effectiveState == VideoCacheState.downloading;
                      final isComplete = effectiveState == VideoCacheState.complete;
                      final ratio = progress?.progress ?? status?.progress;

                      return _CacheEntryTile(
                        title: item.title,
                        state: effectiveState,
                        ratio: ratio,
                        speedLabel: isDownloading && progress != null
                            ? '${_formatSpeed(progress.bytesPerSecond)} · ${progress.activeThreads} 线程'
                            : null,
                        bytesLabel: status != null && status.cachedBytes > 0
                            ? (status.totalBytes != null
                                  ? '${formatBytes(status.cachedBytes)} / ${formatBytes(status.totalBytes!)}'
                                  : formatBytes(status.cachedBytes))
                            : null,
                        onPrecache: () => _precacheItem(item),
                        onCancel: () => _cancelItem(item),
                        onRemove: isComplete || effectiveState == VideoCacheState.partial
                            ? () => _removeItem(item)
                            : null,
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 单条媒体缓存状态行组件：展示状态徽章、实时进度条、速度与操作按钮。
///
/// Single media cache entry row displaying [VideoCacheState] badge, progress bar,
/// live throughput, and precache/cancel/delete controls.
class _CacheEntryTile extends StatelessWidget {
  final String title;
  final VideoCacheState state;
  final double? ratio;
  final String? speedLabel;
  final String? bytesLabel;
  final VoidCallback onPrecache;
  final VoidCallback onCancel;
  final VoidCallback? onRemove;

  const _CacheEntryTile({
    required this.title,
    required this.state,
    required this.ratio,
    required this.speedLabel,
    required this.bytesLabel,
    required this.onPrecache,
    required this.onCancel,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (badgeText, badgeColor) = switch (state) {
      VideoCacheState.complete => ('已完整缓存', scheme.primary),
      VideoCacheState.downloading => ('下载中', scheme.tertiary),
      VideoCacheState.partial => ('部分缓存', scheme.secondary),
      VideoCacheState.notCached => ('未缓存', scheme.outline),
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: badgeColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badgeText,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(color: badgeColor),
                          ),
                        ),
                      ],
                    ),
                    if (speedLabel != null || bytesLabel != null)
                      Text(
                        <String>[?bytesLabel, ?speedLabel].join(' · '),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
              if (state == VideoCacheState.downloading)
                IconButton(
                  tooltip: '取消预缓存',
                  icon: const Icon(Icons.close_rounded, size: 20),
                  onPressed: onCancel,
                )
              else if (state == VideoCacheState.complete)
                IconButton(
                  tooltip: '移除此条缓存',
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: onRemove,
                )
              else
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (onRemove != null)
                      IconButton(
                        tooltip: '移除部分缓存',
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed: onRemove,
                      ),
                    TextButton(onPressed: onPrecache, child: const Text('预缓存')),
                  ],
                ),
            ],
          ),
          if (state == VideoCacheState.downloading ||
              (state == VideoCacheState.partial && ratio != null))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: LinearProgressIndicator(value: ratio?.clamp(0.0, 1.0), minHeight: 3),
            ),
        ],
      ),
    );
  }
}
