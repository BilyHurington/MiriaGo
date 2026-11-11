import 'dart:async';

import 'package:flutter/material.dart';

import '../app_theme.dart';
import '../map/offline_map_regions.dart';
import '../map/route_leg_cache.dart';
import '../plan/offline_prep.dart';
import '../widgets/confirm_action_dialog.dart';

/// Cached walking routes and downloaded group maps, with a way to remove
/// each. Shown only where they are kept (phones).
class OfflineDataCleanupCard extends StatefulWidget {
  const OfflineDataCleanupCard({this.legCache, this.mapStore, super.key});

  final RouteLegCache? legCache;
  final OfflineMapStore? mapStore;

  @override
  State<OfflineDataCleanupCard> createState() => _OfflineDataCleanupCardState();
}

class _OfflineDataCleanupCardState extends State<OfflineDataCleanupCard> {
  RouteLegCache get _legs => widget.legCache ?? RouteLegCache.instance;
  OfflineMapStore get _maps =>
      widget.mapStore ?? MapLibreOfflineMapStore.instance;

  int? _legBytes;
  List<OfflineGroupMap>? _groupMaps;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    OfflinePrepTask.running.addListener(_onPrepChanged);
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    try {
      await _legs.ensureLoaded();
      final bytes = await _legs.byteCount();
      if (mounted) setState(() => _legBytes = bytes);
    } on Object catch (error) {
      debugPrint('Route leg cache size unavailable: $error');
    }
    if (!_maps.isSupported) return;
    try {
      final maps = await _maps.groupMaps();
      if (mounted) setState(() => _groupMaps = maps);
    } on Object catch (error) {
      debugPrint('Offline maps could not be listed: $error');
    }
  }

  Future<void> _clearLegs() async {
    final confirmed = await showConfirmActionDialog(
      context,
      title: '清除步行路线缓存？',
      message: '将删除 ${_legs.length} 段已缓存的步行路线。无网络时将无法使用这些路线导航，可在「离线准备」中重新缓存。',
      confirmLabel: '清除',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    try {
      await _legs.clear();
    } on Object catch (error) {
      _failed('步行路线缓存清除失败', error);
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<void> _clearMaps() async {
    final maps = _groupMaps ?? const [];
    final confirmed = await showConfirmActionDialog(
      context,
      title: '删除全部离线地图？',
      message: '将删除 ${maps.length} 个片区的离线地图，可在「离线准备」中重新下载。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    setState(() => _busy = true);
    Object? failure;
    try {
      for (final map in maps) {
        try {
          await _maps.delete(map.regionId);
        } on Object catch (error) {
          failure ??= error;
        }
      }
      if (failure != null) _failed('部分离线地图删除失败', failure);
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  void _failed(String message, Object error) {
    debugPrint('$message: $error');
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    OfflinePrepTask.running.removeListener(_onPrepChanged);
    super.dispose();
  }

  void _onPrepChanged() {
    if (!mounted) return;
    setState(() {});
    if (!OfflinePrepTask.anyRunning) unawaited(_refresh());
  }

  @override
  Widget build(BuildContext context) {
    if (!_legs.isSupported) return const SizedBox.shrink();
    // Deleting while a group is being prepared would break its download.
    final busy = _busy || OfflinePrepTask.anyRunning;
    final legBytes = _legBytes;
    final maps = _groupMaps;
    return Material(
      key: const ValueKey('offline-data-cleanup'),
      color: AppColors.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: AppColors.border.withValues(alpha: 0.65)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
            child: Text(
              '离线路线与地图',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w700,
                letterSpacing: 0,
              ),
            ),
          ),
          _row(
            key: const ValueKey('offline-data-legs'),
            title: '步行路线缓存',
            subtitle: legBytes == null
                ? '…'
                : '${_legs.length} 段 · ${formatOfflineBytes(legBytes)}',
            actionLabel: '清除',
            onAction: busy || _legs.length == 0 ? null : _clearLegs,
          ),
          if (_maps.isSupported)
            _row(
              key: const ValueKey('offline-data-maps'),
              title: '离线地图',
              subtitle: maps == null ? '…' : '${maps.length} 个片区',
              actionLabel: '全部删除',
              onAction: busy || maps == null || maps.isEmpty
                  ? null
                  : _clearMaps,
            ),
          if (OfflinePrepTask.anyRunning)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
              child: Text(
                '正在进行离线准备，完成或停止后才能删除。',
                style: TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 12,
                  letterSpacing: 0,
                ),
              ),
            ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Widget _row({
    required Key key,
    required String title,
    required String subtitle,
    required String actionLabel,
    required VoidCallback? onAction,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 15,
                    letterSpacing: 0,
                  ),
                ),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                    letterSpacing: 0,
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: onAction,
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            child: Text(actionLabel),
          ),
        ],
      ),
    );
  }
}

String formatOfflineBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb < 10 ? 1 : 0)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}
