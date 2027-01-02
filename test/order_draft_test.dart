import 'dart:io';

import 'package:BPOS/models.dart';
import 'package:BPOS/pos/order_taking.dart';
import 'package:BPOS/pos/pos_shell.dart';
import 'package:BPOS/store.dart';
import 'package:BPOS/theme.dart';
import 'package:BPOS/widgets/common.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('bpos_draft');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));
  });

  testWidgets('unsent items survive leaving New order and restarting', (t) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains('overflowed')) onError?.call(d);
    };
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await t.binding.setSurfaceSize(const Size(1400, 900));
    late Store store;
    Future<void> boot() => t.runAsync(() async {
          store = Store()..backofficeUrl = noBackend;
          await Future<void>.delayed(const Duration(milliseconds: 500));
        });
    await boot();
    store.menu
      ..clear()
      ..add(MenuItem(id: 'p1', code: '001', cat: 'Bread', name: 'Porotta', price: 15, veg: true));
    store.categories = ['Bread'];
    Future<void> show() async {
      await t.pumpWidget(StoreScope(store: store, child: MaterialApp(theme: buildTheme(), home: const PosShell())));
      await t.pump();
      await t.pump();
    }

    Future<void> press(LogicalKeyboardKey k) async {
      await t.sendKeyEvent(k);
      await t.pump();
      await t.pump();
    }

    await show();
    await t.tap(find.text('Takeaway').first);
    await t.pump();
    await t.tap(find.text('Porotta').first);
    await t.pump();
    expect(find.text('NEW ITEMS'), findsOneWidget);

    await press(LogicalKeyboardKey.f3);
    expect(find.text('NEW ITEMS'), findsNothing);
    await press(LogicalKeyboardKey.f1);
    expect(find.text('NEW ITEMS'), findsOneWidget, reason: 'cart is back after a page change');
    expect(find.textContaining('Pay now'), findsOneWidget, reason: 'still a takeaway order');

    // Let the debounced write land, then start over from disk.
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await t.pump(const Duration(seconds: 1));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
    await t.pumpWidget(const SizedBox());
    store.dispose();
    await boot();
    expect(store.orderDrafts['new']?.lines.single.item.name, 'Porotta');
    await show();
    expect(find.text('NEW ITEMS'), findsOneWidget, reason: 'cart is back after a restart');

    await t.tap(find.text('Clear'));
    await t.pump();
    expect(store.orderDrafts, isEmpty);

    await t.pumpWidget(const SizedBox());
    store.dispose();
    debugDefaultTargetPlatformOverride = null;
    FlutterError.onError = onError;
  });

  testWidgets('reopening a printed bill lands on New order, ready for more items', (t) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains('overflowed')) onError?.call(d);
    };
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await t.binding.setSurfaceSize(const Size(1400, 900));
    late Store store;
    await t.runAsync(() async {
      store = Store()..backofficeUrl = noBackend;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    final porotta = MenuItem(id: 'p1', code: '001', cat: 'Bread', name: 'Porotta', price: 15, veg: true);
    store.menu
      ..clear()
      ..add(porotta);
    store.categories = ['Bread'];
    final order = store.draft(OrderType.takeaway);
    store.sendKot(order, [OrderLine(item: porotta, qty: 2)]);
    store.printBill(order);

    await t.pumpWidget(StoreScope(store: store, child: MaterialApp(theme: buildTheme(), home: const PosShell())));
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.f4);
    await t.pumpAndSettle();
    await t.tap(find.text('Reopen'));
    await t.pumpAndSettle();
    await t.tap(find.text('Reopen').last);
    await t.pumpAndSettle();

    expect(find.byType(OrderTakingScreen), findsOneWidget);
    expect(find.text('ALREADY SENT'), findsOneWidget);
    await t.tap(find.text('Porotta').first);
    await t.pump();
    expect(find.text('NEW ITEMS'), findsOneWidget);

    await t.pump(const Duration(seconds: 5));
    await t.pumpWidget(const SizedBox());
    store.dispose();
    debugDefaultTargetPlatformOverride = null;
    FlutterError.onError = onError;
  });

  testWidgets('Bill only goes from items to payment without a KOT', (t) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains('overflowed')) onError?.call(d);
    };
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await t.binding.setSurfaceSize(const Size(1400, 900));
    late Store store;
    await t.runAsync(() async {
      store = Store()..backofficeUrl = noBackend;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    store.menu
      ..clear()
      ..add(MenuItem(id: 'w1', code: '001', cat: 'Drinks', name: 'Water', price: 20, veg: true));
    store.categories = ['Drinks'];
    await t.pumpWidget(StoreScope(store: store, child: MaterialApp(theme: buildTheme(), home: const PosShell())));
    await t.pump();

    await t.tap(find.text('Bill only'));
    await t.pumpAndSettle();
    expect(find.text('Dine in'), findsNothing);
    await t.tap(find.text('Water').first);
    await t.pump();
    await t.tap(find.text('Bill & take payment'));
    await t.pumpAndSettle();

    expect(find.textContaining('Settle payment'), findsOneWidget);
    expect(store.kots, isEmpty);
    expect(store.orders.single.noKot, isTrue);

    await t.pump(const Duration(seconds: 5));
    await t.pumpWidget(const SizedBox());
    store.dispose();
    debugDefaultTargetPlatformOverride = null;
    FlutterError.onError = onError;
  });
}
