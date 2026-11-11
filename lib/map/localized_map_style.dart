import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import 'map_style_store_stub.dart'
    if (dart.library.io) 'map_style_store_io.dart'
    as style_store;
import 'offline_map_registry_stub.dart'
    if (dart.library.io) 'offline_map_registry_io.dart'
    as offline_registry;
import 'synced_maplibre_layer.dart';

/// Rewrites OpenFreeMap label expressions so the local script is shown first.
///
/// OpenFreeMap styles label places as `name:latin` above `name:nonlatin`, so
/// Japanese places read "Ujibashi nishizume" above "宇治橋西詰". Pilgrims match
/// labels against local signs, so the local name goes on top and the romanised
/// name below. Returns [styleJson] unchanged when nothing needed rewriting or
/// the document cannot be parsed.
String localizeMapStyleLabels(String styleJson) {
  Object? decoded;
  try {
    decoded = jsonDecode(styleJson);
  } on FormatException {
    return styleJson;
  }
  if (decoded is! Map<String, dynamic>) return styleJson;
  final layers = decoded['layers'];
  if (layers is! List) return styleJson;
  var changed = false;
  for (final layer in layers) {
    if (layer is! Map) continue;
    final layout = layer['layout'];
    if (layout is! Map || !layout.containsKey('text-field')) continue;
    final rewritten = _swapLatinFirst(layout['text-field']);
    if (rewritten.changed) {
      layout['text-field'] = rewritten.value;
      changed = true;
    }
  }
  return changed ? jsonEncode(decoded) : styleJson;
}

({Object? value, bool changed}) _swapLatinFirst(Object? expression) {
  if (expression is! List) return (value: expression, changed: false);
  if (expression.length == 4 &&
      expression[0] == 'concat' &&
      _isGet(expression[1], 'name:latin') &&
      _isGet(expression[3], 'name:nonlatin')) {
    return (
      value: ['concat', expression[3], expression[2], expression[1]],
      changed: true,
    );
  }
  var changed = false;
  final children = [
    for (final child in expression)
      () {
        final result = _swapLatinFirst(child);
        changed = changed || result.changed;
        return result.value;
      }(),
  ];
  return (value: changed ? children : expression, changed: changed);
}

bool _isGet(Object? expression, String property) =>
    expression is List &&
    expression.length == 2 &&
    expression[0] == 'get' &&
    expression[1] == property;

typedef MapStyleSourceLoader = Future<String> Function(String style);

/// The TileJSON every OpenFreeMap style uses for its vector tiles.
const openFreeMapTileJsonUrl = 'https://tiles.openfreemap.org/planet';

/// [styleJson] with its OpenFreeMap vector source pointing straight at
/// [tileTemplate] instead of the TileJSON. Returns [styleJson] unchanged
/// when it has no such source or cannot be parsed.
String pinOpenFreeMapTiles(String styleJson, String tileTemplate) {
  try {
    final style = jsonDecode(styleJson);
    final sources = (style as Map)['sources'];
    if (sources is! Map) return styleJson;
    var pinned = false;
    for (final entry in sources.entries.toList()) {
      final source = entry.value;
      if (source is Map &&
          source['type'] == 'vector' &&
          source['url'] == openFreeMapTileJsonUrl) {
        sources[entry.key] = {
          'type': 'vector',
          'tiles': [tileTemplate],
          'minzoom': 0,
          'maxzoom': 14,
          if (source['attribution'] != null)
            'attribution': source['attribution'],
        };
        pinned = true;
      }
    }
    return pinned ? jsonEncode(style) : styleJson;
  } on Object {
    return styleJson;
  }
}

/// Loads OpenFreeMap styles (remote URL or bundled asset) and localizes their
/// labels. Results are cached per style for the app session; a failed load
/// falls back to the original style reference so the map still renders.
class LocalizedMapStyleCache {
  LocalizedMapStyleCache({MapStyleSourceLoader? loader})
    : _loader = loader ?? _defaultLoader;

  static final instance = LocalizedMapStyleCache();

  final MapStyleSourceLoader _loader;
  final _resolved = <String, String>{};
  final _pending = <String, Future<String>>{};

  /// Already localized style, if loaded before.
  String? resolved(String style) => _resolved[style];

  Future<String> load(String style) {
    final done = _resolved[style];
    if (done != null) return SynchronousFuture(done);
    return _pending[style] ??= () async {
      try {
        final source = await _loader(style);
        final localized = localizeMapStyleLabels(source);
        _resolved[style] = localized;
        return localized;
      } on Object {
        // Keep the unmodified URL/asset; do not cache so a later map retries.
        return style;
      } finally {
        _pending.remove(style);
      }
    }();
  }

  static Future<String> _defaultLoader(String style) async {
    final uri = Uri.tryParse(style);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      try {
        final response = await http
            .get(uri, headers: const {'Accept': 'application/json'})
            .timeout(const Duration(seconds: 3));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw StateError('style ${response.statusCode}');
        }
        final source = utf8.decode(response.bodyBytes);
        // Kept for the next time there is no connection.
        unawaited(
          style_store.storeMapStyle(style, source).catchError((Object _) {}),
        );
        return source;
      } on Object {
        final stored = await style_store
            .readStoredMapStyle(style)
            .catchError((Object _) => null);
        if (stored == null) rethrow;
        // Without a connection, draw the tiles downloaded for offline use:
        // the TileJSON cached by MapLibre may already name a newer weekly
        // version whose tiles were never downloaded.
        final template = await offline_registry
            .readOfflineMapRegistry()
            .then((registry) => registry.tileTemplate)
            .catchError((Object _) => null);
        return template == null
            ? stored
            : pinOpenFreeMapTiles(stored, template);
      }
    }
    return rootBundle.loadString(style);
  }
}

/// A [SyncedMapLibreLayer] whose OpenFreeMap style shows local-script labels
/// first.
class LocalizedMapLibreLayer extends StatefulWidget {
  const LocalizedMapLibreLayer({required this.style, this.cache, super.key});

  final String style;
  final LocalizedMapStyleCache? cache;

  @override
  State<LocalizedMapLibreLayer> createState() => _LocalizedMapLibreLayerState();
}

class _LocalizedMapLibreLayerState extends State<LocalizedMapLibreLayer> {
  LocalizedMapStyleCache get _cache =>
      widget.cache ?? LocalizedMapStyleCache.instance;
  String? _style;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant LocalizedMapLibreLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.style != widget.style) _resolve();
  }

  void _resolve() {
    final requested = widget.style;
    _style = _cache.resolved(requested);
    if (_style != null) return;
    unawaited(
      _cache.load(requested).then((style) {
        if (mounted && widget.style == requested) {
          setState(() => _style = style);
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = _style;
    if (style == null) return const SizedBox.shrink();
    // The native map reads its style once; a new key recreates it if the
    // localized document arrives for a different style.
    return SyncedMapLibreLayer(key: ValueKey(style.hashCode), initStyle: style);
  }
}
