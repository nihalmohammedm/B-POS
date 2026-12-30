import 'dart:io';

import 'package:BPOS/link/web_assets.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('serves index.html at / and nested files, nothing else', () {
    final a = Archive()
      ..addFile(ArchiveFile.bytes('index.html', '<html></html>'.codeUnits))
      ..addFile(ArchiveFile.bytes('canvaskit/canvaskit.wasm', [0, 97, 115, 109]));
    final web = WebAssets.fromZip(ZipEncoder().encode(a))!;
    expect(String.fromCharCodes(web.find('/')!), '<html></html>');
    expect(web.find('/canvaskit/canvaskit.wasm'), [0, 97, 115, 109]);
    expect(web.find('/nope.js'), isNull);
    expect(web.find('/../pubspec.yaml'), isNull);
  });

  test('a zip without index.html is not a Captain bundle', () {
    final a = Archive()..addFile(ArchiveFile.bytes('x.txt', [1]));
    expect(WebAssets.fromZip(ZipEncoder().encode(a)), isNull);
  });

  test('content types the browser needs', () {
    expect(WebAssets.contentType('/main.dart.js'), startsWith('text/javascript'));
    expect(WebAssets.contentType('/canvaskit/canvaskit.wasm'), 'application/wasm');
    expect(WebAssets.contentType('/manifest.json'), startsWith('application/json'));
    expect(WebAssets.contentType('/'), startsWith('text/html'));
  });

  test('the built bundle (if present) opens and has the app files', () {
    final f = File('assets/captain_web/captain_web.zip');
    if (!f.existsSync()) return;
    final web = WebAssets.fromZip(f.readAsBytesSync())!;
    for (final p in ['/', '/main.dart.js', '/flutter_bootstrap.js', '/manifest.json', '/canvaskit/canvaskit.js', '/canvaskit/canvaskit.wasm']) {
      expect(web.find(p), isNotNull, reason: p);
    }
  });
}
