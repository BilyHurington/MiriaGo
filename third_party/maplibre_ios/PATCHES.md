# maplibre_ios 0.3.5 (patched for MiriaGo)

Copied from pub.dev `maplibre_ios` 0.3.5 and used through
`dependency_overrides` in the app's `pubspec.yaml`. Changes:

- `lib/src/offline_manager.dart`: the offline pack progress, error and
  tile-limit callbacks return early for a pack whose state is
  `MLNOfflinePackStateInvalid`. The callbacks run asynchronously, so a
  notification can reach Dart after the pack was removed (deleting a
  download in progress); reading its `context` then raised
  `MLNInvalidOfflinePackException` and terminated the app.
  Checking `state` before reading the pack relies on the callbacks running
  on the platform thread, which Flutter merges with the UI thread on iOS
  by default (3.29+); keep that setting.
- `pubspec.yaml`: dropped `resolution: workspace` and dev dependencies so
  the package resolves outside its monorepo.

Remove this copy once an upstream release includes the fix.
When upgrading `maplibre`, update or drop this copy and its override.
