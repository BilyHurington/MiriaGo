import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:miriago/map/localized_map_style.dart';

void main() {
  test('the OpenFreeMap source is pinned to the downloaded tiles', () {
    final style = jsonEncode({
      'version': 8,
      'sources': {
        'openmaptiles': {
          'type': 'vector',
          'url': openFreeMapTileJsonUrl,
          'attribution': 'OpenMapTiles',
        },
        'ne2_shaded': {
          'type': 'raster',
          'url': 'https://tiles.openfreemap.org/natural_earth/ne2sr',
        },
      },
      'layers': [],
    });
    const template =
        'https://tiles.openfreemap.org/planet/20261101_080013_pt/{z}/{x}/{y}.pbf';
    final pinned = jsonDecode(pinOpenFreeMapTiles(style, template)) as Map;
    final sources = pinned['sources'] as Map;
    expect(sources['openmaptiles'], {
      'type': 'vector',
      'tiles': [template],
      'minzoom': 0,
      'maxzoom': 14,
      'attribution': 'OpenMapTiles',
    });
    expect((sources['ne2_shaded'] as Map)['url'], isNotNull);
  });

  test('other styles are left alone', () {
    const other = '{"version":8,"sources":{"x":{"type":"vector","url":"u"}}}';
    expect(pinOpenFreeMapTiles(other, 't'), other);
    expect(pinOpenFreeMapTiles('not json', 't'), 'not json');
  });
}
