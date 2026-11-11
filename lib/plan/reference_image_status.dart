import 'pilgrimage_models.dart';

enum ReferenceImageStatus { none, localUpload, fullCached, remote }

bool hasRemoteReferenceImage(PilgrimagePoint point) {
  final url = point.referenceImageUrl?.trim();
  return url != null && url.isNotEmpty && !isLocalUploadedReference(point);
}

bool hasAnyReferenceImage(PilgrimagePoint point) {
  return hasRemoteReferenceImage(point) ||
      isLocalUploadedReference(point) ||
      _hasNonEmptyPath(point.referenceThumbnailPath) ||
      _hasNonEmptyPath(point.referenceFullImagePath);
}

/// Whether the point's reference image is the user's own (uploaded in the
/// app, or bundled as one in a plan package) rather than a remote image.
///
/// Uploaded images live in the user-reference folders, and uploading clears
/// the point's image URL. A manual point with an image URL is a remote
/// reference even once its thumbnail is cached: plan packages (e.g. from
/// Google My Maps) carry such points, and treating the cached thumbnail as an
/// upload hid the URL, so the full image could not open or be cached.
bool isLocalUploadedReference(PilgrimagePoint point) {
  final url = point.referenceImageUrl?.trim();
  if (point.source == PointSource.manual &&
      (url == null || url.isEmpty) &&
      (_hasNonEmptyPath(point.referenceThumbnailPath) ||
          _hasNonEmptyPath(point.referenceFullImagePath))) {
    return true;
  }

  return _isLocalUploadPath(point.referenceThumbnailPath) ||
      _isLocalUploadPath(point.referenceFullImagePath);
}

ReferenceImageStatus referenceImageStatusForPoint(
  PilgrimagePoint point, {
  required bool fullCacheIsCurrent,
}) {
  if (isLocalUploadedReference(point)) {
    return ReferenceImageStatus.localUpload;
  }
  if (!hasAnyReferenceImage(point)) {
    return ReferenceImageStatus.none;
  }
  if (fullCacheIsCurrent) {
    return ReferenceImageStatus.fullCached;
  }
  return ReferenceImageStatus.remote;
}

bool _hasNonEmptyPath(String? path) {
  return path != null && path.trim().isNotEmpty;
}

bool _isLocalUploadPath(String? path) {
  final normalized = path?.replaceAll(r'\', '/').toLowerCase();
  if (normalized == null || normalized.trim().isEmpty) {
    return false;
  }

  return normalized.contains('/user_reference_images/') ||
      normalized.startsWith('assets/user_reference_images/') ||
      normalized.contains('/user_references/') ||
      normalized.startsWith('assets/user_references/');
}
