import 'dart:io';
import 'dart:ui' as ui;

import 'package:BPOS/captain/captain.dart';
import 'package:BPOS/captain/captain_actions.dart';
import 'package:BPOS/models.dart';
import 'package:BPOS/pos/pos_shell.dart';
import 'package:BPOS/store.dart';
import 'package:BPOS/theme.dart';
import 'package:BPOS/widgets/common.dart';
import 'package:BPOS/widgets/receipt.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const out = 'brag-output/work/shots';
var rootKey = GlobalKey();

Future<void> font(String family, List<String> files) async {
  final l = FontLoader(family);
  for (final f in files) {
    l.addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
  }
  await l.load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture real screens with demo data', (t) async {
    const mf = '/opt/homebrew/share/flutter/bin/cache/artifacts/material_fonts';
    const sup = '/System/Library/Fonts/Supplemental';
    await t.runAsync(() async {
      await font('Roboto', ['$mf/Roboto-Regular.ttf', '$mf/Roboto-Medium.ttf', '$mf/Roboto-Bold.ttf']);
      await font('MaterialIcons', ['$mf/MaterialIcons-Regular.otf']);
      await font('Courier', ['$mf/Roboto-Regular.ttf']);
      await font('Sym', ['$sup/Arial Unicode.ttf']);
      await font('monospace', ['$sup/Courier New.ttf', '$sup/Courier New Bold.ttf']);
    });
    debugDisableShadows = false;
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      debugPrint('LAYOUT ${d.exceptionAsString().split('\n').first}');
    };
    final docs = Directory.systemTemp.createTempSync('bpos_brag');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['wifi']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));

    late Store s;
    await t.runAsync(() async {
      s = Store()..backofficeUrl = 'http://127.0.0.1:1';
      await s.ready;
    });
    s.outletName = 'Demo Restaurant';
    s.kotGroups = const [KotGroup('grill', 'GRL', 'Grill', 0), KotGroup('bread', 'BRD', 'Bread', 1), KotGroup('rice', 'RIC', 'Rice', 2), KotGroup('drinks', 'DRK', 'Drinks', 3)];
    MenuItem mi(String code, String cat, String name, double price, String g, {bool veg = false, List<Variant> v = const []}) =>
        MenuItem(id: code, code: code, cat: cat, name: name, price: price, veg: veg, kotGroup: g, variants: v);
    final alfaham = mi('001', 'Grill', 'Alfaham', 150, 'grill', v: const [Variant('1 Quarter', 150), Variant('1 Half', 300), Variant('1 Full', 550)]);
    final shawarma = mi('002', 'Grill', 'Shawarma', 90, 'grill');
    final porotta = mi('003', 'Bread', 'Porotta', 20, 'bread', veg: true);
    final kubboos = mi('006', 'Bread', 'Kubboos', 10, 'bread', veg: true);
    final rice = mi('004', 'Rice', 'Chicken Fried Rice', 180, 'rice');
    final biryani = mi('007', 'Rice', 'Chicken Biryani', 200, 'rice');
    final lime = mi('005', 'Drinks', 'Fresh Lime', 40, 'drinks', veg: true);
    final mint = mi('008', 'Drinks', 'Mint Lime', 50, 'drinks', veg: true);
    s.menu
      ..clear()
      ..addAll([alfaham, shawarma, porotta, kubboos, rice, biryani, lime, mint]);
    s.categories = ['Grill', 'Bread', 'Rice', 'Drinks'];
    s.tables.clear();
    var i = 0;
    for (final id in ['T9', 'T10', 'T11', 'T12', 'T13', 'T14', 'T15', 'T16']) {
      final tb = TableModel(id, 'Main', id == 'T12' ? 6 : 4, w: id == 'T12' ? 2 : 1);
      tb.gx = [0, 1, 2, 0, 2, 3, 0, 1][i];
      tb.gy = [0, 0, 0, 1, 1, 1, 2, 2][i];
      s.tables.add(tb);
      i++;
    }
    TableModel tb(String id) => s.tables.firstWhere((x) => x.id == id);

    // Other tables, already busy.
    final o9 = s.ensurePartyOrder(tb('T9'), s.seatParty(tb('T9'), 2), server: 'Arun');
    s.sendKot(o9, [OrderLine(item: biryani, qty: 2), OrderLine(item: lime, qty: 2)]);
    final o14 = s.ensurePartyOrder(tb('T14'), s.seatParty(tb('T14'), 4), server: 'Bina');
    s.sendKot(o14, [OrderLine(item: shawarma, qty: 3)]);
    s.seatParty(tb('T11'), 2);
    // Two unrelated parties share table 12.
    final a = s.seatParty(tb('T12'), 2);
    final b = s.seatParty(tb('T12'), 3);
    final ob = s.ensurePartyOrder(tb('T12'), b, server: 'Bina');
    s.sendKot(ob, [OrderLine(item: rice, qty: 2), OrderLine(item: mint, qty: 3)]);
    s.touch();

    Future<void> settle() async {
      for (var k = 0; k < 4; k++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 400));
      }
    }

    Future<void> shot(String name) async {
      debugPrint('SHOT $name');
      await settle();
      final r = rootKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
      await t.runAsync(() async {
        final img = await r.toImage(pixelRatio: t.view.devicePixelRatio);
        final png = await img.toByteData(format: ui.ImageByteFormat.png);
        File('$out/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
      });
    }

    Future<void> mount(Widget home, Size size, double dpr, TargetPlatform p) async {
      debugPrint('MOUNT $size');
      await t.pumpWidget(const SizedBox());
      rootKey = GlobalKey();
      debugDefaultTargetPlatformOverride = null;
      t.view.devicePixelRatio = dpr;
      t.view.physicalSize = size * dpr;
      final theme = buildTheme();
      await t.pumpWidget(RepaintBoundary(
          key: rootKey,
          child: StoreScope(store: s, child: MaterialApp(debugShowCheckedModeBanner: false, theme: theme.copyWith(platform: p, textTheme: theme.textTheme.apply(fontFamilyFallback: const ['Sym'])), home: home))));
      await settle();
    }

    // ---- Captain phone ----
    await mount(CaptainOrderScreen(ref: OrderRef.party('T12', a.key)), const Size(390, 820), 3, TargetPlatform.android);
    await shot('cap_0');
    Future<void> type(String q) async {
      await t.enterText(find.byType(TextField).last, q);
      await settle();
    }
    Future<void> tapText(String x) async {
      await t.tap(find.text(x).first, warnIfMissed: false);
      await settle();
    }
    await type('po');
    await shot('cap_1');
    await tapText('Porotta');
    await type('po');
    await tapText('Porotta');
    await type('sha');
    await shot('cap_2');
    await tapText('Shawarma');
    await type('lime');
    await tapText('Fresh Lime');
    await type('');
    await shot('cap_3');
    await t.tap(find.textContaining('Review'), warnIfMissed: false);
    await shot('cap_4');
    await t.tapAt(const Offset(20, 40));
    await settle();

    // ---- the send: one order, several KOTs ----
    final oa = s.ensurePartyOrder(tb('T12'), a, server: 'Arun');
    debugPrint('SEND');
    final kots = s.sendKot(oa, [OrderLine(item: shawarma, qty: 1), OrderLine(item: porotta, qty: 2), OrderLine(item: lime, qty: 1)]);
    for (final k in kots) {
      await mount(
          Material(color: Colors.white, child: Align(alignment: Alignment.topCenter, child: SingleChildScrollView(child: ReceiptView(ReceiptData.kot(s, oa, k))))),
          const Size(340, 560), 3, TargetPlatform.android);
      await shot('kot_${k.group}');
    }

    // ---- Main POS ----
    await mount(const PosShell(), const Size(1440, 810), 2, TargetPlatform.windows);
    await shot('pos_order');
    Future<void> nav(String label) async {
      debugPrint('NAV $label ${find.text(label).evaluate().length}');
      await t.tap(find.text(label).first, warnIfMissed: false);
      await settle();
    }
    Future<void> pick(String id) async {
      final f = find.text(id);
      debugPrint('PICK $id ${f.evaluate().length}');
      if (f.evaluate().isNotEmpty) await t.tap(f.first, warnIfMissed: false);
      await settle();
    }
    await nav('Tables');
    await pick('T12·A');
    await shot('pos_tables');
    await nav('Kitchen');
    await shot('pos_kitchen');
    await nav('Tables');
    await pick('T12·A');
    s.requestBill(oa, 'Arun');
    await shot('pos_billreq');
    final bill = ReceiptData.bill(s, oa);
    await mount(
        Material(color: Colors.white, child: Align(alignment: Alignment.topCenter, child: SingleChildScrollView(child: ReceiptView(bill)))),
        const Size(340, 760), 3, TargetPlatform.android);
    await shot('bill');

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
    debugDisableShadows = true;
    FlutterError.onError = onError;
  }, timeout: const Timeout(Duration(minutes: 3)));
}
