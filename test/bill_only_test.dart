import 'dart:io';

import 'package:BPOS/models.dart';
import 'package:BPOS/store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a bill-only sale never makes a KOT, even when changed or cancelled', () async {
    final docs = Directory.systemTemp.createTempSync('bpos_billonly');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));
    final s = Store()..backofficeUrl = noBackend;
    await s.ready;
    final o = s.draft(OrderType.takeaway)..noKot = true;
    s.addWithoutKot(o, [OrderLine(item: const MenuItem(id: 'w', code: '1', cat: 'X', name: 'Water', price: 20, veg: true), qty: 2)]);
    expect(s.kots, isEmpty);
    expect(o.itemCount, 2);

    final line = o.lines.single;
    expect(s.editItem(o, line, line.copy()..qty = 3, ''), isEmpty);
    expect(o.itemCount, 3);
    expect(s.cancelItem(o, line, 1, 'Wrong item'), isEmpty);
    expect(o.itemCount, 2);
    expect(s.kots, isEmpty);
    expect(Order.fromJson(o.toJson()).noKot, isTrue);

    s.settle(o, payments: [Payment('Cash', o.total)]);
    expect(s.orders, isEmpty);
    s.dispose();
  });
}
