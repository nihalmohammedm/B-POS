import 'dart:io';
import 'dart:ui' as ui;

import 'package:BPOS/pos/payment.dart';
import 'package:BPOS/store.dart';
import 'package:BPOS/theme.dart';
import 'package:BPOS/widgets/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> font(String family, List<String> files) async {
  final l = FontLoader(family);
  for (final f in files) {
    l.addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
  }
  await l.load();
}

void main() {
  testWidgets('capture the payment dialog', (t) async {
    const mf = '/opt/homebrew/share/flutter/bin/cache/artifacts/material_fonts';
    await t.runAsync(() async {
      await font('Roboto', ['$mf/Roboto-Regular.ttf', '$mf/Roboto-Medium.ttf', '$mf/Roboto-Bold.ttf']);
      await font('MaterialIcons', ['$mf/MaterialIcons-Regular.otf']);
    });
    final docs = Directory.systemTemp.createTempSync('bpos_pay');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['wifi']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));
    late Store s;
    await t.runAsync(() async {
      s = Store()..backofficeUrl = 'http://127.0.0.1:1';
      await s.ready;
    });
    t.view.devicePixelRatio = 3;
    t.view.physicalSize = const Size(1170, 2700);
    final key = GlobalKey();
    late BuildContext ctx;
    await t.pumpWidget(RepaintBoundary(
        key: key,
        child: StoreScope(
            store: s,
            child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: buildTheme(),
                home: Builder(builder: (c) {
                  ctx = c;
                  return const Scaffold();
                })))));
    showPaymentDialog(ctx, title: 'Table T12·A', subtitle: '2 guests', total: 179);
    Future<void> settle() async {
      for (var k = 0; k < 4; k++) {
        await t.pump(const Duration(milliseconds: 400));
      }
    }

    Future<void> shot(String name) async {
      await settle();
      final r = key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      await t.runAsync(() async {
        final img = await r.toImage(pixelRatio: 3);
        final png = await img.toByteData(format: ui.ImageByteFormat.png);
        File('brag-output-vertical/work/shots/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
      });
    }

    await shot('pay');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
