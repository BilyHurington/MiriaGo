import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:miriago/app_theme.dart';
import 'package:miriago/data/sample_pilgrimage_repository.dart';
import 'package:miriago/plan/pilgrimage_models.dart';
import 'package:miriago/plan/reference_full_cache_runner.dart';
import 'package:miriago/plan/reference_image_status.dart';
import 'package:miriago/plan_transfer/plan_import_package.dart';
import 'package:miriago/plan_transfer/plan_package.dart';
import 'package:miriago/point_detail/point_detail_sheet.dart';
import 'package:miriago/widgets/image_viewer_screen.dart';

const _url = 'https://image.anitabi.cn/points/1/abc.jpg?plan=h160';

PilgrimagePoint _point({
  PointSource source = PointSource.manual,
  String? url = _url,
  String? thumbnail,
  String? full,
}) => samplePilgrimagePlan.points.first.copyWith(
  source: source,
  referenceImageUrl: url,
  referenceThumbnailPath: thumbnail,
  referenceFullImagePath: full,
);

void main() {
  group('isLocalUploadedReference', () {
    test('a manual point keeps its image URL once a thumbnail is cached', () {
      // Plan packages (e.g. from Google My Maps) carry manual points with an
      // image URL; the app then caches their thumbnails.
      final point = _point(thumbnail: '/app/reference_thumbnails/abc.jpg');
      expect(isLocalUploadedReference(point), isFalse);
      expect(hasRemoteReferenceImage(point), isTrue);
      expect(pointsNeedingFullReferenceCache([point]), [point]);
      expect(
        referenceImageStatusForPoint(point, fullCacheIsCurrent: false),
        ReferenceImageStatus.remote,
      );
    });

    test('a manual point with an image but no URL is the user\'s own', () {
      final point = _point(url: null, thumbnail: '/app/somewhere/abc.jpg');
      expect(isLocalUploadedReference(point), isTrue);
      expect(hasRemoteReferenceImage(point), isFalse);
    });

    test('files in the user reference folders are uploads for any source', () {
      for (final path in [
        '/docs/user_reference_images/a/full.jpg',
        '/app/imported_plan_assets/p/assets/user_references/a/reference.jpg',
      ]) {
        final point = _point(source: PointSource.anitabi, full: path);
        expect(isLocalUploadedReference(point), isTrue, reason: path);
        expect(hasRemoteReferenceImage(point), isFalse, reason: path);
      }
    });

    test('a point without any image has none', () {
      final point = _point(url: null);
      expect(isLocalUploadedReference(point), isFalse);
      expect(hasAnyReferenceImage(point), isFalse);
    });
  });

  test('an imported manual point with a URL and a thumbnail stays remote', () {
    final point = _point(url: _url);
    final package = PlanImportPackage(
      kind: PlanImportPackageKind.miriagoZip,
      package: PlanPackage(
        plan: samplePilgrimagePlan.copyWith(points: [point]),
        visitRecords: const [],
      ),
      sourceName: 'my-maps.sjhplan',
      manifest: const {},
      assetCounts: const {},
      assetEntries: const {},
      pointAssetRefsById: {
        point.id: const PlanImportPointAssetRefs(
          referenceThumbnailAsset: 'assets/thumbnails/p/thumbnail.jpg',
        ),
      },
      recordAssetRefsById: const {},
      warnings: const [],
      exportedAt: null,
      appVersion: null,
      schemaVersion: 2,
      exportMode: 'plan_only',
    );
    final restored = applyRestoredAssetPaths(
      importPackage: package,
      restoredPaths: const {
        'assets/thumbnails/p/thumbnail.jpg':
            '/app/imported_plan_assets/p/assets/thumbnails/p/thumbnail.jpg',
      },
      includeRecords: false,
    ).plan.points.single;
    expect(restored.referenceThumbnailPath, isNotNull);
    expect(restored.referenceImageUrl, isNotNull);
    expect(hasRemoteReferenceImage(restored), isTrue);
  });

  testWidgets('the detail opens the full image of such a point', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: PointDetailSheet(
            point: _point(thumbnail: '/app/reference_thumbnails/missing.jpg'),
            status: VisitStatus.pending,
            onReplaceReference: (_, _) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final opener = find.ancestor(
      of: find.byType(ClipRRect).first,
      matching: find.byType(GestureDetector),
    );
    await tester.tap(opener.first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final viewer = tester.widget<ImageViewerScreen>(
      find.byType(ImageViewerScreen),
    );
    expect(viewer.imageUrl, _url);
  });
}
