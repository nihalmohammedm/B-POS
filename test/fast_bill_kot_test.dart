import 'dart:convert';
import 'dart:io';

import 'package:BPOS/models.dart';
import 'package:BPOS/store.dart';
import 'package:BPOS/widgets/receipt.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a fast bill KOT says Fast Bill, and shows the table once assigned', () async {
    final docs = Directory.systemTemp.createTempSync('bpos_fast');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));
    final s = Store()..backofficeUrl = noBackend;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final table = TableModel('A2', 'Ground', 4);
    s.tables
      ..clear()
      ..add(table);
    final o = s.draft(OrderType.takeaway)..fastBilled = true;
    final kots = s.sendKot(o, [OrderLine(item: MenuItem(id: 'p', code: '1', cat: 'X', name: 'Porotta', price: 10, veg: true))]);
    Future<String> paper(ReceiptData d) async => latin1.decode(await receiptBytes(d, layout: s.printLayout));

    final no = ReceiptData.fastBillNo(s, o);
    expect(await paper(ReceiptData.kot(s, o, kots.single)), contains('FAST BILL $no'));

    final from = 'FAST BILL $no';
    expect(s.assignToTable(o, table, s.seatParty(table, 4)), isNull);
    expect(await paper(ReceiptData.kot(s, o, kots.single)), allOf(contains('DINE IN - A2'), isNot(contains('FAST BILL'))));
    final slip = await paper(ReceiptData.tableSlip(s, o, kots, from));
    expect(slip, allOf(contains('TABLE A2'), contains('Was: $from'), contains('do not make again')));
    expect(slip, isNot(contains('Porotta')));
    s.dispose();
  });
}
