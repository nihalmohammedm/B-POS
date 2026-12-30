import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart' show rootBundle;

/// The Captain web app (PWA) bundled inside the POS app (assets/captain_web/captain_web.zip,
/// made by tool/build_captain_web.sh). The POS serves it so a phone can open
/// http://<pos-ip>:<port>/ and take orders without installing an APK.
class WebAssets {
  final Map<String, Uint8List> _files;
  WebAssets._(this._files);

  /// Loads the bundle, or null when this build doesn't include it.
  static Future<WebAssets?> load() async {
    try {
      final data = await rootBundle.load('assets/captain_web/captain_web.zip');
      return fromZip(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
    } catch (_) {
      return null;
    }
  }

  static WebAssets? fromZip(List<int> zip) {
    final files = <String, Uint8List>{};
    for (final f in ZipDecoder().decodeBytes(zip)) {
      if (f.isFile) files[f.name] = Uint8List.fromList(f.content as List<int>);
    }
    return files.containsKey('index.html') ? WebAssets._(files) : null;
  }

  /// The file for a request path (`/` is the app itself), or null.
  Uint8List? find(String path) {
    var p = path.startsWith('/') ? path.substring(1) : path;
    if (p.isEmpty) p = 'index.html';
    return _files[p];
  }

  static String contentType(String path) {
    final ext = path.contains('.') ? path.substring(path.lastIndexOf('.') + 1).toLowerCase() : '';
    return switch (ext) {
      'html' || '' => 'text/html; charset=utf-8',
      'js' || 'mjs' => 'text/javascript; charset=utf-8',
      'json' => 'application/json; charset=utf-8',
      'wasm' => 'application/wasm',
      'css' => 'text/css; charset=utf-8',
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'svg' => 'image/svg+xml',
      'ico' => 'image/x-icon',
      'otf' => 'font/otf',
      'ttf' => 'font/ttf',
      'woff2' => 'font/woff2',
      _ => 'application/octet-stream',
    };
  }
}
