import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../app_theme.dart';
import '../map/offline_map_regions.dart';
import 'offline_prep.dart';
import 'pilgrimage_models.dart';

/// Lets the user prepare each group of a plan for use without a
/// connection: reference images, walking routes and the map around it.
Future<void> showOfflinePrepSheet({
  required BuildContext context,
  required OfflinePrepTask task,
  required OfflinePrepServices services,
  required PilgrimagePlan Function() currentPlan,
  required Listenable planChanges,
}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: AppColors.overlaySurface,
    builder: (_) => OfflinePrepSheet(
      task: task,
      services: services,
      currentPlan: currentPlan,
      planChanges: planChanges,
    ),
  );
}

class OfflinePrepSheet extends StatefulWidget {
  const OfflinePrepSheet({
    required this.task,
    required this.services,
    required this.currentPlan,
    required this.planChanges,
    super.key,
  });

  final OfflinePrepTask task;
  final OfflinePrepServices services;
  final PilgrimagePlan Function() currentPlan;
  final Listenable planChanges;

  @override
  State<OfflinePrepSheet> createState() => _OfflinePrepSheetState();
}

class _OfflinePrepSheetState extends State<OfflinePrepSheet> {
  /// Null until listed (only where maps are supported).
  List<OfflineGroupMap>? _maps;
  int _mapsGeneration = -1;
  int _mapsRequest = 0;

  /// The current OpenFreeMap data version, when it could be read.
  String? _tileTemplate;

  /// Statuses are recomputed only when what they depend on changes: they
  /// check image files on disk, and the task notifies often.
  List<GroupOfflineStatus>? _statuses;
  Object? _statusesKey;

  OfflinePrepServices get _services => widget.services;

  bool get _mapsSupported =>
      _services.mapStore.isSupported &&
      offlineMapStyleUrl(_services.settings) != null;

  @override
  void initState() {
    super.initState();
    unawaited(_services.legCache.ensureLoaded());
    widget.task.addListener(_onTaskChanged);
    _loadMaps();
    if (_mapsSupported) {
      unawaited(
        _services.tileTemplate().then((template) {
          if (mounted && template != null) {
            setState(() => _tileTemplate = template);
          }
        }),
      );
    }
  }

  @override
  void dispose() {
    widget.task.removeListener(_onTaskChanged);
    super.dispose();
  }

  void _onTaskChanged() {
    if (widget.task.mapsGeneration != _mapsGeneration) _loadMaps();
  }

  Future<void> _loadMaps() async {
    _mapsGeneration = widget.task.mapsGeneration;
    if (!_services.mapStore.isSupported) return;
    final request = ++_mapsRequest;
    try {
      final maps = await _services.mapStore.groupMaps();
      if (mounted && request == _mapsRequest) setState(() => _maps = maps);
    } on Object catch (error) {
      debugPrint('Offline maps could not be listed: $error');
      if (mounted && request == _mapsRequest) {
        setState(() => _maps = const []);
      }
    }
  }

  List<GroupOfflineStatus> _currentStatuses(String? styleUrl) {
    final plan = widget.currentPlan();
    final maps = _maps ?? const <OfflineGroupMap>[];
    final key = (
      plan,
      _services.legCache.revision,
      maps,
      _tileTemplate,
      styleUrl,
    );
    if (_statuses == null || _statusesKey != key) {
      _statusesKey = key;
      _statuses = offlineStatusesFor(
        plan: plan,
        legCache: _services.legCache,
        maps: maps,
        mapStyleUrl: styleUrl,
        mapsSupported: _services.mapStore.isSupported,
        currentTileTemplate: _tileTemplate,
      );
    }
    return _statuses!;
  }

  @override
  Widget build(BuildContext context) {
    // Leaves room above to tap and close it.
    final maxHeight = MediaQuery.sizeOf(context).height * 0.78;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: ListenableBuilder(
          listenable: Listenable.merge([
            widget.task,
            widget.planChanges,
            _services.legCache,
          ]),
          builder: (context, _) => _content(context),
        ),
      ),
    );
  }

  Widget _content(BuildContext context) {
    final task = widget.task;
    final styleUrl = offlineMapStyleUrl(_services.settings);
    final mapsSupported = _services.mapStore.isSupported;
    final mapsLoading = mapsSupported && _maps == null;
    final statuses = _currentStatuses(styleUrl);
    final pending = [
      for (final status in statuses)
        if (!status.ready) status.group.id,
    ];

    return Column(
      key: const ValueKey('offline-prep-sheet'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '离线准备',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _services.legCache.isSupported
                    ? '按片区缓存参考图、步行路线和周边地图，巡礼途中没有网络也能查看和导航。'
                    : '按片区缓存完整参考图。桌面端不缓存步行路线和地图。',
                style: _secondary(13),
              ),
              if (_services.legCache.isSupported &&
                  (!mapsSupported || styleUrl == null)) ...[
                const SizedBox(height: 6),
                _Notice(
                  icon: LucideIcons.mapPinOff,
                  text: mapsSupported
                      ? '当前地图源不支持离线下载，只缓存参考图和路线；可在设置中切换为 OpenFreeMap。'
                      : '此设备不支持离线地图，只缓存参考图和路线。',
                ),
              ],
            ],
          ),
        ),
        Flexible(
          child: mapsLoading
              ? const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                )
              : statuses.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    '当前计划没有片区。先在计划里把点位分到片区，再进行离线准备。',
                    textAlign: TextAlign.center,
                    style: _secondary(13),
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  itemCount: statuses.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) => _GroupRow(
                    status: statuses[index],
                    task: task,
                    onPrepare: task.isRunning && task.isCancelled
                        ? null
                        : () => task.prepare([
                            statuses[index].group.id,
                          ], _services),
                  ),
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: task.isRunning
              ? OutlinedButton.icon(
                  key: const ValueKey('offline-prep-cancel'),
                  onPressed: task.isCancelled ? null : task.cancel,
                  icon: const Icon(LucideIcons.circleStop, size: 18),
                  label: Text(task.isCancelled ? '正在停止…' : '停止'),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('offline-prep-all'),
                      onPressed: pending.isEmpty || mapsLoading
                          ? null
                          : () => task.prepare(pending, _services),
                      icon: const Icon(LucideIcons.cloudDownload, size: 18),
                      label: Text(
                        pending.isEmpty
                            ? '全部片区已就绪'
                            : '准备全部未就绪片区（${pending.length}）',
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '建议在 Wi-Fi 下、出发前一两天进行（地图数据每周更新）。关闭此面板不会中断。',
                      textAlign: TextAlign.center,
                      style: _secondary(11),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}

class _GroupRow extends StatelessWidget {
  const _GroupRow({
    required this.status,
    required this.task,
    required this.onPrepare,
  });

  final GroupOfflineStatus status;
  final OfflinePrepTask task;
  final VoidCallback? onPrepare;

  @override
  Widget build(BuildContext context) {
    final id = status.group.id;
    final running = task.groupId == id;
    final queued = task.queued.contains(id);
    final error = task.errors[id];
    final cachedReferences = status.referencesTotal - status.referencesMissing;
    final cachedLegs = status.legsTotal - status.legsMissing;

    final Widget trailing;
    if (running) {
      trailing = _RunningIndicator(task: task);
    } else if (queued) {
      trailing = Text('排队中', style: _secondary(12));
    } else if (status.ready) {
      trailing = _ReadyBadge(
        key: ValueKey('offline-prep-ready-$id'),
        label: status.hasOfflineMap ? '可离线' : '已缓存',
      );
    } else {
      trailing = TextButton(
        key: ValueKey('offline-prep-group-$id'),
        onPressed: onPrepare,
        child: const Text('准备'),
      );
    }

    return Container(
      key: ValueKey('offline-prep-row-$id'),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  status.group.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              trailing,
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _Chip(
                icon: LucideIcons.image,
                label: status.referencesTotal == 0
                    ? '无在线参考图'
                    : '参考图 $cachedReferences/${status.referencesTotal}',
                done: status.referencesMissing == 0,
              ),
              if (status.routesSupported)
                _Chip(
                  icon: LucideIcons.footprints,
                  label: status.legsTotal == 0
                      ? '无需路线'
                      : '路线 $cachedLegs/${status.legsTotal}',
                  done: status.legsMissing == 0,
                ),
              if (status.mapState != OfflineMapState.unsupported)
                _Chip(
                  icon: LucideIcons.map,
                  label: _mapLabel(status),
                  done: status.mapState == OfflineMapState.ready,
                ),
            ],
          ),
          if (error != null) ...[
            const SizedBox(height: 6),
            Text(
              error,
              style: TextStyle(
                color: AppColors.error,
                fontSize: 12,
                height: 1.3,
                letterSpacing: 0,
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _mapLabel(GroupOfflineStatus status) {
    switch (status.mapState) {
      case OfflineMapState.ready:
        return '地图已下载';
      case OfflineMapState.outdated:
        return '地图需更新 · 约 ${_megabytes(status.estimatedMapBytes)} 起';
      case OfflineMapState.missing:
        return '地图 约 ${_megabytes(status.estimatedMapBytes)} 起';
      case OfflineMapState.tooLarge:
        return '范围过大，不下载地图';
      case OfflineMapState.unsupported:
        return '';
    }
  }
}

String _megabytes(int bytes) {
  final mb = bytes / (1024 * 1024);
  return mb < 0.1 ? '0.1 MB' : '${mb.toStringAsFixed(1)} MB';
}

class _RunningIndicator extends StatelessWidget {
  const _RunningIndicator({required this.task});

  final OfflinePrepTask task;

  @override
  Widget build(BuildContext context) {
    final label = switch (task.step) {
      OfflinePrepStep.references => '参考图',
      OfflinePrepStep.routes => '路线',
      OfflinePrepStep.map => '地图',
      null => '',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: _secondary(12)),
          const SizedBox(width: 6),
          SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              value: task.fraction,
            ),
          ),
        ],
      ),
    );
  }
}

class _ReadyBadge extends StatelessWidget {
  const _ReadyBadge({required this.label, super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    final color = AppColors.accentForeground;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(LucideIcons.circleCheck, size: 16, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
          ),
        ],
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({required this.icon, required this.label, required this.done});

  final IconData icon;
  final String label;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final color = done ? AppColors.accentForeground : AppColors.textSecondary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: AppColors.surfaceMuted,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(done ? LucideIcons.check : icon, size: 13, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
            ),
          ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 15, color: AppColors.warning),
        const SizedBox(width: 6),
        Expanded(child: Text(text, style: _secondary(12))),
      ],
    );
  }
}

TextStyle _secondary(double size) => TextStyle(
  color: AppColors.textSecondary,
  fontSize: size,
  height: 1.35,
  letterSpacing: 0,
);
