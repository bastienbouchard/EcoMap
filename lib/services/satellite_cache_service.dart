import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

class SatelliteCacheService {
  static Database? _db;
  static bool isOnline = true;

  static Future<Database> get _database async {
    if (_db != null) return _db!;
    final dir = await getDatabasesPath();
    _db = await openDatabase(
      '$dir/sat_tiles.db',
      version: 1,
      onCreate: (db, _) => db.execute(
        'CREATE TABLE tiles(url TEXT PRIMARY KEY, data BLOB, ts INTEGER)',
      ),
    );
    return _db!;
  }

  static Future<Uint8List?> getTile(String url) async {
    final db = await _database;
    final rows = await db.query('tiles', columns: ['data'], where: 'url = ?', whereArgs: [url]);
    if (rows.isEmpty) return null;
    return rows.first['data'] as Uint8List;
  }

  static Future<void> putTile(String url, Uint8List data) async {
    final db = await _database;
    await db.insert(
      'tiles',
      {'url': url, 'data': data, 'ts': DateTime.now().millisecondsSinceEpoch},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  static int _lonToX(double lon, int z) => ((lon + 180) / 360 * (1 << z)).floor();
  static int _latToY(double lat, int z) {
    final r = lat * math.pi / 180;
    return ((1 - math.log(math.tan(r) + 1 / math.cos(r)) / math.pi) / 2 * (1 << z)).floor();
  }

  // Grille EPSG:4326 (équirectangulaire) pour les couches WMS LiDAR
  static int _lonToX4326(double lon, int z) => ((lon + 180) / 360 * (1 << z)).floor();
  static int _latToY4326(double lat, int z) => ((90 - lat) / 180 * (1 << z)).floor();

  static String _tileToEpsg4326Bbox(int z, int x, int y) {
    final n = 1 << z;
    final minLon = x / n * 360.0 - 180.0;
    final maxLon = (x + 1) / n * 360.0 - 180.0;
    final maxLat = 90.0 - y / n * 180.0;
    final minLat = 90.0 - (y + 1) / n * 180.0;
    return '$minLat,$minLon,$maxLat,$maxLon';
  }

  static int estimateTileCount(
    double minLat, double minLon, double maxLat, double maxLon, {
    int minZoom = 10, int maxZoom = 17,
  }) {
    int total = 0;
    for (int z = minZoom; z <= maxZoom; z++) {
      final x0 = _lonToX(minLon, z), x1 = _lonToX(maxLon, z);
      final y0 = _latToY(maxLat, z), y1 = _latToY(minLat, z);
      total += (x1 - x0 + 1) * (y1 - y0 + 1);
    }
    return total;
  }

  static Future<void> downloadTiles({
    required String urlTemplate,
    required double minLat,
    required double minLon,
    required double maxLat,
    required double maxLon,
    int minZoom = 10,
    int maxZoom = 16,
    void Function(int done, int total, String status)? onProgress,
  }) async {
    final urls = <String>[];
    for (int z = minZoom; z <= maxZoom; z++) {
      final x0 = _lonToX(minLon, z), x1 = _lonToX(maxLon, z);
      final y0 = _latToY(maxLat, z), y1 = _latToY(minLat, z);
      for (int x = x0; x <= x1; x++) {
        for (int y = y0; y <= y1; y++) {
          urls.add(urlTemplate
              .replaceAll('{z}', '$z')
              .replaceAll('{x}', '$x')
              .replaceAll('{y}', '$y'));
        }
      }
    }

    final total = urls.length;
    int done = 0;
    int errors = 0;
    final client = http.Client();
    try {
      for (final url in urls) {
        final existing = await getTile(url);
        if (existing != null) {
          done++;
          onProgress?.call(done, total, 'Tuile $done/$total');
          continue;
        }
        try {
          final resp = await client
              .get(Uri.parse(url))
              .timeout(const Duration(seconds: 15));
          if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
            await putTile(url, resp.bodyBytes);
          } else {
            errors++;
          }
        } catch (_) {
          errors++;
        }
        done++;
        onProgress?.call(
          done,
          total,
          errors > 0 ? 'Tuile $done/$total ($errors erreurs)' : 'Tuile $done/$total',
        );
      }
    } finally {
      client.close();
    }
  }

  /// Télécharge des tuiles WMS (EPSG:4326) pour usage hors-ligne LiDAR.
  /// Le template doit contenir `{bbox}` → remplacé par `minLat,minLon,maxLat,maxLon`.
  static Future<void> downloadWmsTiles4326({
    required String urlTemplate,
    required double minLat,
    required double maxLon,
    required double maxLat,
    required double minLon,
    int minZoom = 10,
    int maxZoom = 13,
    void Function(int done, int total, String status)? onProgress,
  }) async {
    final urls = <String>[];
    for (int z = minZoom; z <= maxZoom; z++) {
      final x0 = _lonToX4326(minLon, z), x1 = _lonToX4326(maxLon, z);
      final y0 = _latToY4326(maxLat, z), y1 = _latToY4326(minLat, z);
      for (int x = x0; x <= x1; x++) {
        for (int y = y0; y <= y1; y++) {
          urls.add(urlTemplate.replaceAll('{bbox}', _tileToEpsg4326Bbox(z, x, y)));
        }
      }
    }
    final total = urls.length;
    int done = 0;
    int errors = 0;
    final client = http.Client();
    try {
      for (final url in urls) {
        final existing = await getTile(url);
        if (existing != null) {
          done++;
          onProgress?.call(done, total, 'Tuile $done/$total');
          continue;
        }
        try {
          final resp = await client.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
          if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
            await putTile(url, resp.bodyBytes);
          } else {
            errors++;
          }
        } catch (_) {
          errors++;
        }
        done++;
        onProgress?.call(done, total,
            errors > 0 ? 'Tuile $done/$total ($errors erreurs)' : 'Tuile $done/$total');
      }
    } finally {
      client.close();
    }
  }

  static int estimateWmsTileCount4326(
    double minLat, double minLon, double maxLat, double maxLon, {
    int minZoom = 10, int maxZoom = 13,
  }) {
    int total = 0;
    for (int z = minZoom; z <= maxZoom; z++) {
      final x0 = _lonToX4326(minLon, z), x1 = _lonToX4326(maxLon, z);
      final y0 = _latToY4326(maxLat, z), y1 = _latToY4326(minLat, z);
      total += (x1 - x0 + 1) * (y1 - y0 + 1);
    }
    return total;
  }

  /// Assemble des tuiles WMS EPSG:4326 cachées en une image composite pour
  /// l'analyse hors-ligne (l'image résultante est équirectangulaire).
  static Future<Map<String, dynamic>?> stitchWmsTiles4326({
    required String urlTemplate,
    required double minLat,
    required double maxLat,
    required double minLon,
    required double maxLon,
    required int zoom,
  }) async {
    const tileSize = 256;
    final x0 = _lonToX4326(minLon, zoom);
    final x1 = _lonToX4326(maxLon, zoom);
    final y0 = _latToY4326(maxLat, zoom);
    final y1 = _latToY4326(minLat, zoom);
    final cols = x1 - x0 + 1;
    final rows = y1 - y0 + 1;
    final outW = cols * tileSize;
    final outH = rows * tileSize;
    final output = Uint8List(outW * outH * 4);
    int found = 0;
    for (int x = x0; x <= x1; x++) {
      for (int y = y0; y <= y1; y++) {
        final url = urlTemplate.replaceAll('{bbox}', _tileToEpsg4326Bbox(zoom, x, y));
        final cached = await getTile(url);
        if (cached == null) continue;
        try {
          final codec = await ui.instantiateImageCodec(cached);
          final frame = await codec.getNextFrame();
          final img = frame.image;
          final bytes = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!
              .buffer.asUint8List();
          img.dispose();
          final gx = x - x0;
          final gy = y - y0;
          for (int row = 0; row < tileSize; row++) {
            final srcOff = row * tileSize * 4;
            final dstRow = gy * tileSize + row;
            final dstOff = (dstRow * outW + gx * tileSize) * 4;
            output.setRange(dstOff, dstOff + tileSize * 4, bytes, srcOff);
          }
          found++;
        } catch (_) {}
      }
    }
    if (found == 0) return null;
    final n = 1 << zoom;
    return {
      'bytes': output,
      'width': outW,
      'height': outH,
      'minLat': 90.0 - (y1 + 1) / n * 180.0,
      'maxLat': 90.0 - y0 / n * 180.0,
      'minLon': x0 / n * 360.0 - 180.0,
      'maxLon': (x1 + 1) / n * 360.0 - 180.0,
    };
  }

  static Future<int> countCachedTiles() async {
    final db = await _database;
    final r = await db.rawQuery('SELECT COUNT(*) AS c FROM tiles');
    return (r.first['c'] as int?) ?? 0;
  }

  static Future<void> clearCache() async {
    final db = await _database;
    await db.delete('tiles');
  }
}

// ── Semaphore pour limiter les requêtes réseau simultanées ──────────────────

class _Semaphore {
  final int _max;
  int _available;
  final _queue = <Completer<void>>[];

  _Semaphore(int max)
      : _max = max,
        _available = max;

  Future<void> acquire() async {
    if (_available > 0) {
      _available--;
      return;
    }
    final c = Completer<void>();
    _queue.add(c);
    await c.future;
  }

  void release() {
    if (_queue.isNotEmpty) {
      _queue.removeAt(0).complete();
    } else {
      _available++;
    }
  }
}

// ── Custom TileProvider qui sert les tuiles pré-chargées hors-ligne ─────────

class SatelliteTileProvider extends TileProvider {
  SatelliteTileProvider();

  @override
  ImageProvider<Object> getImage(TileCoordinates coordinates, TileLayer options) {
    return _CachedTileImageProvider(
      url: getTileUrl(coordinates, options),
      template: options.urlTemplate ?? '',
      z: coordinates.z,
      x: coordinates.x,
      y: coordinates.y,
    );
  }
}

class _CachedTileImageProvider extends ImageProvider<_CachedTileImageProvider> {
  final String url;
  final String template;
  final int z;
  final int x;
  final int y;

  const _CachedTileImageProvider({
    required this.url,
    required this.template,
    required this.z,
    required this.x,
    required this.y,
  });

  static final _sem = _Semaphore(6);

  static Future<ui.Codec> _emptyCodec() async {
    final bytes = Uint8List(4); // 1×1 pixel RGBA transparent
    final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
    final desc = await ui.ImageDescriptor.raw(
      buf,
      width: 1,
      height: 1,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    return desc.instantiateCodec();
  }

  @override
  Future<_CachedTileImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
          _CachedTileImageProvider key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(
        codec: _loadAsync(decode),
        scale: 1.0,
        debugLabel: url,
      );

  Future<ui.Codec> _loadAsync(ImageDecoderCallback decode) async {
    final isMern = url.contains('mern.gouv.qc.ca');
    try {
      final cached = await SatelliteCacheService.getTile(url);
      if (cached != null) {
        final buffer = await ui.ImmutableBuffer.fromUint8List(cached);
        return decode(buffer);
      }
      // Hors réseau : tuile non cachée → transparent immédiatement, aucune requête
      if (!SatelliteCacheService.isOnline) return _emptyCodec();
      await _sem.acquire();
      Uint8List? tileData;
      try {
        final client = http.Client();
        try {
          final timeout = isMern ? const Duration(seconds: 4) : const Duration(seconds: 6);
          final resp = await client.get(Uri.parse(url)).timeout(timeout);
          if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
            tileData = resp.bodyBytes;
          }
        } finally {
          client.close();
        }
      } finally {
        _sem.release();
      }
      if (tileData != null) {
        SatelliteCacheService.putTile(url, tileData);
        final buffer = await ui.ImmutableBuffer.fromUint8List(tileData);
        return decode(buffer);
      }
      // Tuile MRNF manquante → erreur pour déclencher le fallback ESRI
      if (isMern) throw Exception('MRNF tile unavailable');
    } catch (_) {
      if (isMern) rethrow;
    }
    return _emptyCodec();
  }

  @override
  bool operator ==(Object other) => other is _CachedTileImageProvider && url == other.url;

  @override
  int get hashCode => url.hashCode;
}
