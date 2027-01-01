import 'dart:io';

import 'package:BPOS/models.dart';
import 'package:BPOS/pos/tables_screen.dart';
import 'package:BPOS/theme.dart';
import 'package:BPOS/widgets/common.dart';
import 'package:flutter/material.dart';
import 'package:BPOS/store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a party moves table with its order, and two parties merge into one bill', () async {
    final docs = Directory.systemTemp.createTempSync('bpos_move');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));
    final s = Store()..backofficeUrl = noBackend;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final item = MenuItem(id: 'p1', code: '001', cat: 'Bread', name: 'Porotta', price: 10, veg: true);
    final a1 = TableModel('A1', 'Ground', 4), a2 = TableModel('A2', 'Ground', 2);
    s.tables
      ..clear()
      ..addAll([a1, a2]);

    final first = s.seatParty(a1, 2);
    final order = s.ensurePartyOrder(a1, first);
    s.sendKot(order, [OrderLine(item: item, qty: 2)]);
    expect(s.moveParty(a1, first, a2), isNull);
    expect(a1.parties, isEmpty);
    expect(order.tableId, 'A2');
    expect(s.orderOfParty(a2, a2.parties.single), order);

    final second = s.seatParty(a1, 3);
    final other = s.ensurePartyOrder(a1, second);
    s.sendKot(other, [OrderLine(item: item, qty: 3)]);
    expect(s.mergeParties(a1, second, a2, a2.parties.single), isNull);
    expect(a1.parties, isEmpty);
    expect(a2.parties.single.pax, 5);
    expect(a2.free, 0);
    expect(s.orders, [order]);
    expect(order.subtotal, 50);
    expect(s.kots.map((k) => k.orderId).toSet(), {order.id});
    s.dispose();
  });

  test('a printed bill blocks merging', () async {
    final s = Store()..backofficeUrl = noBackend;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final item = MenuItem(id: 'p1', code: '001', cat: 'Bread', name: 'Porotta', price: 10, veg: true);
    final a1 = TableModel('A1', 'Ground', 4);
    s.tables
      ..clear()
      ..add(a1);
    final x = s.seatParty(a1, 1), y = s.seatParty(a1, 1);
    final o = s.ensurePartyOrder(a1, x);
    s.sendKot(o, [OrderLine(item: item)]);
    s.printBill(o);
    expect(s.mergeParties(a1, x, a1, y), contains('reopen'));
    expect(a1.parties, hasLength(2));
    s.dispose();
  });

  testWidgets('Move table on the table panel takes the order across', (t) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains('overflowed')) onError?.call(d);
    };
    await t.binding.setSurfaceSize(const Size(1400, 900));
    late Store s;
    await t.runAsync(() async {
      s = Store()..backofficeUrl = noBackend;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    final a1 = TableModel('A1', 'Ground', 4), a2 = TableModel('A2', 'Ground', 4);
    s.tables
      ..clear()
      ..addAll([a1, a2]);
    final order = s.ensurePartyOrder(a1, s.seatParty(a1, 2));
    s.sendKot(order, [OrderLine(item: MenuItem(id: 'p1', code: '001', cat: 'Bread', name: 'Porotta', price: 10, veg: true))]);

    await t.pumpWidget(StoreScope(store: s, child: MaterialApp(theme: buildTheme(), home: Scaffold(body: TablesScreen(onAddItems: (_) {})))));
    await t.pumpAndSettle();
    if (find.text('Move table').evaluate().isEmpty) {
      await t.tap(find.text('A1').first);
      await t.pumpAndSettle();
    }
    await t.scrollUntilVisible(find.text('Move table'), 200, scrollable: find.byType(Scrollable).last);
    await t.tap(find.text('Move table'));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Table A2  ·'));
    await t.pumpAndSettle();

    expect(order.tableId, 'A2');
    expect(find.text('Table A2'), findsWidgets);

    await t.pump(const Duration(seconds: 5));
    await t.pumpWidget(const SizedBox());
    s.dispose();
    FlutterError.onError = onError;
  });
}

