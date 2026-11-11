import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:file_selector/file_selector.dart' as file_selector;

import '../map/route_leg_cache.dart';
import '../app_theme.dart';
import '../data/pilgrimage_repository.dart';
import '../platform/platform_flags_stub.dart'
    if (dart.library.io) '../platform/platform_flags_io.dart';
import '../plan/pilgrimage_models.dart';
import '../widgets/confirm_action_dialog.dart';
import '../widgets/route_planner_skill_hint.dart';
import '../widgets/snackbar_helper.dart';
import '../widgets/app_back_button.dart';
import 'my_maps_csv_export.dart';
import 'plan_export_delivery.dart';
import 'plan_export_delivery_result.dart';
import 'plan_export_size_estimator.dart';
import 'plan_export_v2.dart';
import 'plan_import_file_stub.dart'
    if (dart.library.io) 'plan_import_file_io.dart';
import 'plan_import_package.dart';
import 'plan_import_preview_screen.dart';
import 'plan_link_import_screen.dart';
import 'plan_import_stream.dart';
import 'plan_package.dart' show seichiPlanFileExtension, seichiPlanMimeType;
import 'plan_transfer_background.dart';

class ImportExportScreen extends StatefulWidget {
  const ImportExportScreen({
    required this.plan,
    required this.repository,
    super.key,
  });

  final PilgrimagePlan plan;
  final PilgrimageRepository repository;

  @override
  State<ImportExportScreen> createState() => _ImportExportScreenState();
}

class _ImportExportScreenState extends State<ImportExportScreen> {
  var _mode = PlanExportV2Mode.planOnly;
  var _includeFullReferenceCache = false;
  var _exporting = false;
  var _importing = false;
  var _exportGeneration = 0;
  var _estimateGeneration = 0;
  PlanExportSizeEstimate? _sizeEstimate;
  var _estimatingSize = false;
  PlanTransferCancellation? _importCancellation;
  PlanTransferCancellation? _exportCancellation;

  bool get _usesExternalIosImport => isIosPlatform;

  @override
  void initState() {
    super.initState();
    _refreshSizeEstimate();
  }

  @override
  void dispose() {
    _exportGeneration++;
    _estimateGeneration++;
    _importCancellation?.cancel();
    _exportCancellation?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_exporting,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          return;
        }
        _handleBack();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: AppBackButton(onPressed: _handleBack),
          title: const Text('导入导出'),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            _PlanExportSummary(plan: widget.plan),
            const SizedBox(height: 16),
            _SectionTitle(
              icon: LucideIcons.import,
              title: '导入',
              subtitle: _usesExternalIosImport
                  ? '从文件、聊天、浏览器或网盘等位置用 MiriaGo 打开 .sjhplan。'
                  : '选择 .sjhplan 文件，先预览内容再导入。',
            ),
            const SizedBox(height: 10),
            _ActionTile(
              icon: _importing
                  ? LucideIcons.hourglass
                  : _usesExternalIosImport
                  ? LucideIcons.externalLink
                  : LucideIcons.import,
              title: _importing
                  ? '读取中...'
                  : _usesExternalIosImport
                  ? '从其他 App 打开 .sjhplan'
                  : '导入 MiriaGo 文件',
              subtitle: _usesExternalIosImport
                  ? '在文件、聊天、浏览器下载页或网盘中选择 .sjhplan，然后分享或用 MiriaGo 打开。'
                  : '支持 v2 数据包和旧版 v1 JSON 计划包。',
              enabled: !_exporting && !_importing,
              onTap: _usesExternalIosImport
                  ? _showExternalIosImportHelp
                  : _importFromFile,
            ),
            const SizedBox(height: 10),
            _ActionTile(
              icon: LucideIcons.link,
              title: '从链接导入',
              subtitle: '粘贴 GitHub 发布或 .sjhplan / .zip 下载链接，下载后预览导入。',
              enabled: !_exporting && !_importing,
              onTap: _importFromLink,
            ),
            const SizedBox(height: 10),
            RoutePlannerSkillCard(repository: widget.repository),
            const SizedBox(height: 20),
            _SectionTitle(
              icon: LucideIcons.share2,
              title: '导出',
              subtitle: '保存 MiriaGo 数据包，或导出 Google My Maps CSV。',
            ),
            const SizedBox(height: 10),
            _BackupOptions(
              mode: _mode,
              includeFullReferenceCache: _includeFullReferenceCache,
              sizeEstimate: _sizeEstimate,
              estimatingSize: _estimatingSize,
              exporting: _exporting || _importing,
              onModeChanged: (mode) {
                setState(() => _mode = mode);
                _refreshSizeEstimate();
              },
              onFullReferenceChanged: (value) {
                setState(() => _includeFullReferenceCache = value);
                _refreshSizeEstimate();
              },
              onExport: _exportV2,
            ),
            const SizedBox(height: 10),
            _ActionTile(
              icon: _exporting ? LucideIcons.hourglass : LucideIcons.table2,
              title: '导出 My Maps CSV',
              subtitle: '导出点位 CSV。图片写成链接，可按 Type 列设置样式。',
              enabled: !_exporting && !_importing,
              onTap: _exportMyMapsCsv,
            ),
          ],
        ),
      ),
    );
  }

  void _handleBack() {
    final messenger = ScaffoldMessenger.of(context);
    if (_exporting) {
      _exportGeneration++;
      _exportCancellation?.cancel();
      setState(() => _exporting = false);
      messenger.showReplacingSnackBar(
        appStatusSnackBar(
          kind: AppStatusBannerKind.running,
          title: '已取消导出',
          icon: LucideIcons.circleX,
        ),
      );
    }
    Navigator.of(context).pop();
  }

  Future<void> _importFromFile() async {
    if (_usesExternalIosImport) {
      _showExternalIosImportHelp();
      return;
    }

    final messenger = ScaffoldMessenger.of(context);
    final cancellation = PlanTransferCancellation();
    _importCancellation = cancellation;
    setState(() => _importing = true);
    try {
      final file = await file_selector.openFile(
        acceptedTypeGroups: const [
          file_selector.XTypeGroup(
            label: 'MiriaGo plan package',
            extensions: [seichiPlanFileExtension],
            mimeTypes: [
              miriagoExportPackageMimeType,
              'application/zip',
              'application/x-zip-compressed',
              seichiPlanMimeType,
              'application/octet-stream',
              'application/json',
              'text/json',
              'text/plain',
            ],
          ),
        ],
      );
      if (file == null) {
        return;
      }
      final PlanImportPackage importPackage;
      if (canReadPlanImportFromPath(file.path)) {
        // Native pickers hand over a local file: the worker isolate reads it
        // (with the same size limit) instead of receiving a copy of up to
        // 128 MiB from the UI isolate.
        importPackage = await readPlanImportPackageFromPath(
          file.path,
          sourceName: file.name,
          cancellation: cancellation,
        );
      } else {
        const limits = PlanImportLimits();
        final size = await file.length();
        if (size > limits.maxCompressedBytes) {
          throw PlanImportLimitException(
            '压缩包字节数',
            size,
            limits.maxCompressedBytes,
          );
        }
        final bytes = await readBoundedPlanImportStream(file.openRead());
        if (!mounted || cancellation.isCancelled) {
          return;
        }
        importPackage = await readPlanImportPackageInBackground(
          bytes,
          sourceName: file.name,
          cancellation: cancellation,
        );
      }
      if (!mounted) {
        return;
      }
      final imported = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => PlanImportPreviewScreen(
            importPackage: importPackage,
            repository: widget.repository,
          ),
        ),
      );
      if (imported == true && mounted) {
        Navigator.of(context).pop(true);
      }
    } on PlanTransferCancelledException {
      return;
    } catch (error) {
      if (!mounted) {
        return;
      }
      messenger.showStatusSnack(
        kind: AppStatusBannerKind.error,
        title: error is PlanImportLimitException ? error.message : '导入文件读取失败',
      );
    } finally {
      if (identical(_importCancellation, cancellation)) {
        _importCancellation = null;
      }
      if (mounted) {
        setState(() => _importing = false);
      }
    }
  }

  Future<void> _importFromLink() async {
    final imported = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => PlanLinkImportScreen(repository: widget.repository),
      ),
    );
    if (imported == true && mounted) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _showExternalIosImportHelp() async {
    await showInfoActionDialog(
      context,
      title: '从其他 App 打开 .sjhplan',
      message:
          '请在文件、聊天、浏览器下载页、网盘或其他保存位置找到 .sjhplan 文件，然后点开文件，或使用分享/更多菜单选择 MiriaGo。\n\n'
          'MiriaGo 收到文件后会自动进入导入预览页面。若列表里没有 MiriaGo，可以先把文件保存到“文件”App，再长按文件选择分享或打开方式。',
    );
  }

  /// Walking legs cached on this phone for the plan, shared with it.
  Future<List<CachedRouteLeg>> _cachedRouteLegs() async {
    final cache = RouteLegCache.instance;
    if (!cache.isSupported) return const [];
    try {
      await cache.ensureLoaded().timeout(const Duration(seconds: 3));
    } on Object {
      return const [];
    }
    return planRouteLegs(widget.plan, cache);
  }

  Future<void> _exportV2() async {
    await _runExport((generation) async {
      final exportedAt = DateTime.now();
      final options = PlanExportV2Options(
        mode: _mode,
        includeFullReferenceCache: _includeFullReferenceCache,
      );
      final records = await widget.repository.loadVisitRecords(widget.plan.id);
      if (!_isCurrentExport(generation)) {
        throw const _ExportAbortedException();
      }
      final shouldContinue = await _confirmExportResourceRisks(
        records: records,
        options: options,
      );
      if (!_isCurrentExport(generation)) {
        throw const _ExportAbortedException();
      }
      if (!shouldContinue) {
        throw const PlanExportCanceledException();
      }
      final fileName = suggestPlanExportV2FileName(
        plan: widget.plan,
        exportedAt: exportedAt,
      );
      final destination = await preparePlanExportDestination(
        fileName: fileName,
        mimeType: miriagoExportPackageMimeType,
        extension: seichiPlanFileExtension,
      );
      if (!_isCurrentExport(generation)) {
        throw const _ExportAbortedException();
      }
      final cancellation = PlanTransferCancellation();
      _exportCancellation?.cancel();
      _exportCancellation = cancellation;
      final PlanExportV2Result package;
      try {
        package = await buildPlanExportV2Package(
          plan: widget.plan,
          visitRecords: records,
          options: options,
          exportedAt: exportedAt,
          cancellation: cancellation,
          routeLegs: await _cachedRouteLegs(),
        );
      } on PlanTransferCancelledException {
        throw const _ExportAbortedException();
      } finally {
        if (identical(_exportCancellation, cancellation)) {
          _exportCancellation = null;
        }
      }
      if (!_isCurrentExport(generation)) {
        throw const _ExportAbortedException();
      }
      final result = await deliverPlanExport(
        bytes: package.bytes,
        fileName: package.fileName,
        mimeType: miriagoExportPackageMimeType,
        shareSubject: widget.plan.name,
        shareText: 'MiriaGo数据包：${widget.plan.name}',
        extension: seichiPlanFileExtension,
        destination: destination,
      );
      return _PlanExportRunResult(
        result,
        package.warnings,
        package.warningCounts,
      );
    }, successMessage: '数据包已导出');
  }

  Future<bool> _confirmExportResourceRisks({
    required List<PilgrimageVisitRecord> records,
    required PlanExportV2Options options,
  }) async {
    final estimate = await estimatePlanExportV2Size(
      plan: widget.plan,
      visitRecords: records,
      options: options,
    );
    if (mounted) {
      setState(() => _sizeEstimate = estimate);
    }
    if (!estimate.hasMissingCriticalAssets || !mounted) {
      return true;
    }

    final messages = estimate.detailMessages
        .where(
          (message) =>
              message.contains('本地上传参考图') ||
              message.contains('巡礼照片') ||
              message.contains('调色照片'),
        )
        .toList(growable: false);
    final shouldExport = await showConfirmActionDialog(
      context,
      title: '部分本地资源缺失',
      message: messages.join('\n'),
      confirmLabel: '继续导出',
      notice: '缺失资源不会进入数据包，导入后对应图片可能无法显示',
    );
    return shouldExport;
  }

  Future<void> _refreshSizeEstimate() async {
    final generation = ++_estimateGeneration;
    setState(() {
      _estimatingSize = true;
    });
    try {
      final records = _mode == PlanExportV2Mode.planWithRecords
          ? await widget.repository.loadVisitRecords(widget.plan.id)
          : const <PilgrimageVisitRecord>[];
      final estimate = await estimatePlanExportV2Size(
        plan: widget.plan,
        visitRecords: records,
        options: PlanExportV2Options(
          mode: _mode,
          includeFullReferenceCache: _includeFullReferenceCache,
        ),
      );
      if (!mounted || generation != _estimateGeneration) {
        return;
      }
      setState(() {
        _sizeEstimate = estimate;
        _estimatingSize = false;
      });
    } catch (_) {
      if (!mounted || generation != _estimateGeneration) {
        return;
      }
      setState(() {
        _sizeEstimate = null;
        _estimatingSize = false;
      });
    }
  }

  Future<void> _exportMyMapsCsv() async {
    await _runExport((generation) async {
      final export = buildMyMapsCsvExport(plan: widget.plan);
      if (!_isCurrentExport(generation)) {
        throw const _ExportAbortedException();
      }
      final destination = await preparePlanExportDestination(
        fileName: export.fileName,
        mimeType: export.mimeType,
        extension: myMapsCsvExtension,
      );
      if (!_isCurrentExport(generation)) {
        throw const _ExportAbortedException();
      }
      final result = await deliverPlanExport(
        bytes: export.bytes,
        fileName: export.fileName,
        mimeType: export.mimeType,
        shareSubject: widget.plan.name,
        shareText: 'MiriaGo My Maps CSV：${widget.plan.name}',
        extension: myMapsCsvExtension,
        destination: destination,
      );
      return _PlanExportRunResult(
        result,
        export.skippedPointCount == 0 ? const [] : const ['存在坐标待补充的点位'],
        export.skippedPointCount == 0
            ? const {}
            : {'pendingCoordinate': export.skippedPointCount},
      );
    }, successMessage: 'My Maps CSV 已导出');
  }

  Future<void> _runExport(
    Future<_PlanExportRunResult> Function(int generation) action, {
    required String successMessage,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final generation = ++_exportGeneration;
    setState(() => _exporting = true);
    messenger.showReplacingSnackBar(
      appStatusSnackBar(
        kind: AppStatusBannerKind.running,
        title: '正在导出...',
        icon: LucideIcons.share2,
      ),
    );
    try {
      final result = await action(generation);
      if (!_isCurrentExport(generation)) {
        return;
      }
      if (result.delivery.action == PlanExportDeliveryAction.canceled) {
        messenger.showReplacingSnackBar(
          appStatusSnackBar(
            kind: AppStatusBannerKind.running,
            title: '已取消导出',
            icon: LucideIcons.circleX,
          ),
        );
        return;
      }
      messenger.showReplacingSnackBar(result.statusSnackBar(successMessage));
    } on PlanExportCanceledException {
      if (!_isCurrentExport(generation)) {
        return;
      }
      messenger.showReplacingSnackBar(
        appStatusSnackBar(
          kind: AppStatusBannerKind.running,
          title: '已取消导出',
          icon: LucideIcons.circleX,
        ),
      );
    } on _ExportAbortedException {
      return;
    } catch (error, stackTrace) {
      debugPrint('Plan export failed: $error');
      debugPrint(stackTrace.toString());
      if (!_isCurrentExport(generation)) {
        return;
      }
      messenger.showReplacingSnackBar(
        appStatusSnackBar(
          kind: AppStatusBannerKind.error,
          title: '导出失败',
          subtitle: '请稍后重试',
        ),
      );
    } finally {
      if (_isCurrentExport(generation)) {
        setState(() => _exporting = false);
      }
    }
  }

  bool _isCurrentExport(int generation) {
    return mounted && generation == _exportGeneration;
  }
}

class _ExportAbortedException implements Exception {
  const _ExportAbortedException();
}

class _PlanExportRunResult {
  const _PlanExportRunResult(
    this.delivery, [
    this.warnings = const <String>[],
    this.warningCounts = const <String, int>{},
  ]);

  final PlanExportDeliveryResult delivery;
  final List<String> warnings;
  final Map<String, int> warningCounts;

  SnackBar statusSnackBar(String title) {
    if (warnings.isEmpty) {
      return appStatusSnackBar(
        kind: AppStatusBannerKind.success,
        title: title,
        subtitle: switch (delivery.action) {
          PlanExportDeliveryAction.saved => '已保存到本地',
          PlanExportDeliveryAction.shared => '已通过系统分享送出',
          PlanExportDeliveryAction.canceled => null,
        },
      );
    }
    final summary = _warningSummary(warningCounts);
    return appStatusSnackBar(
      kind: AppStatusBannerKind.warning,
      title: title,
      subtitle: summary.isEmpty ? '部分资源未能加入' : summary,
    );
  }
}

String _warningSummary(Map<String, int> counts) {
  final parts = <String>[];

  void add(PlanExportWarningType type, String label) {
    final count = counts[type.key] ?? 0;
    if (count > 0) {
      parts.add('$count $label');
    }
  }

  add(PlanExportWarningType.userReferenceMissing, '张本地上传参考图缺失');
  add(PlanExportWarningType.thumbnailMissing, '张缩略图未加入');
  add(PlanExportWarningType.fullReferenceDownloadFailed, '张完整参考图下载失败');
  add(PlanExportWarningType.fullReferenceMissing, '张完整参考图缺失');
  add(PlanExportWarningType.visitPhotoMissing, '张巡礼照片缺失');
  add(PlanExportWarningType.gradedPhotoMissing, '张调色照片缺失');
  final pendingCoordinateCount = counts['pendingCoordinate'] ?? 0;
  if (pendingCoordinateCount > 0) {
    parts.add('$pendingCoordinateCount 个坐标待补充点位未导出');
  }

  return parts.isEmpty ? '' : parts.join('，');
}

class _PlanExportSummary extends StatelessWidget {
  const _PlanExportSummary({required this.plan});

  final PilgrimagePlan plan;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: AppColors.accent.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(LucideIcons.archive, color: AppColors.accentDark),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  plan.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${plan.groups.length} 个片区 / ${plan.points.length} 个点位',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                    letterSpacing: 0,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: AppColors.accentDark, size: 20),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 12,
                  letterSpacing: 0,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _BackupOptions extends StatelessWidget {
  const _BackupOptions({
    required this.mode,
    required this.includeFullReferenceCache,
    required this.sizeEstimate,
    required this.estimatingSize,
    required this.exporting,
    required this.onModeChanged,
    required this.onFullReferenceChanged,
    required this.onExport,
  });

  final PlanExportV2Mode mode;
  final bool includeFullReferenceCache;
  final PlanExportSizeEstimate? sizeEstimate;
  final bool estimatingSize;
  final bool exporting;
  final ValueChanged<PlanExportV2Mode> onModeChanged;
  final ValueChanged<bool> onFullReferenceChanged;
  final VoidCallback onExport;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _SectionTitle(
            icon: LucideIcons.package,
            title: 'MiriaGo 数据包',
            subtitle: '新版 .sjhplan，内部为 zip，包含 manifest.json。',
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              final textScale = MediaQuery.textScalerOf(context).scale(1);
              return SegmentedButton<PlanExportV2Mode>(
                direction: constraints.maxWidth < 260 * textScale
                    ? Axis.vertical
                    : Axis.horizontal,
                segments: const [
                  ButtonSegment(
                    value: PlanExportV2Mode.planOnly,
                    icon: Icon(LucideIcons.route),
                    label: Text('纯计划'),
                  ),
                  ButtonSegment(
                    value: PlanExportV2Mode.planWithRecords,
                    icon: Icon(LucideIcons.folders),
                    label: Text('计划+记录'),
                  ),
                ],
                selected: {mode},
                onSelectionChanged: exporting
                    ? null
                    : (values) => onModeChanged(values.first),
              );
            },
          ),
          const SizedBox(height: 10),
          Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              key: const ValueKey('export-include-reference-cache'),
              thumbColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.disabled)) return null;
                return states.contains(WidgetState.selected)
                    ? AppColors.onAccent
                    : AppColors.accentForeground;
              }),
              trackOutlineColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.disabled)) return null;
                return AppColors.accentForeground;
              }),
              contentPadding: EdgeInsets.zero,
              title: const Text(
                '包含完整参考图缓存',
                style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 0),
              ),
              subtitle: const Text('开启后才会把完整参考图写入数据包；默认仍会包含缩略图和用户自己添加的参考图。'),
              value: includeFullReferenceCache,
              onChanged: exporting ? null : onFullReferenceChanged,
            ),
          ),
          const SizedBox(height: 2),
          _ExportSizeEstimateRow(
            estimate: sizeEstimate,
            estimating: estimatingSize,
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: exporting ? null : onExport,
            icon: exporting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(LucideIcons.share2, size: 18),
            label: Text(exporting ? '导出中...' : '导出 MiriaGo 数据包'),
          ),
        ],
      ),
    );
  }
}

class _ExportSizeEstimateRow extends StatelessWidget {
  const _ExportSizeEstimateRow({
    required this.estimate,
    required this.estimating,
  });

  final PlanExportSizeEstimate? estimate;
  final bool estimating;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        if (estimating)
          const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        else
          Icon(LucideIcons.package, size: 18, color: AppColors.textSecondary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            estimating ? '正在估算数据包大小...' : estimate?.label ?? '预计数据包大小：暂时无法估算',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
          ),
        ),
      ],
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: enabled ? AppColors.surface : AppColors.surfaceMuted,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: enabled ? onTap : null,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                color: enabled
                    ? AppColors.accentStrongForeground
                    : AppColors.textSecondary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        color: enabled
                            ? AppColors.textPrimary
                            : AppColors.textSecondary,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        letterSpacing: 0,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                LucideIcons.chevronRight,
                color: enabled ? AppColors.textSecondary : AppColors.border,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
