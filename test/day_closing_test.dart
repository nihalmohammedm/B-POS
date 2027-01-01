import 'dart:convert';
import 'dart:io';

import 'package:BPOS/store.dart';
import 'package:BPOS/sync/day_report_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the business day turns over at 03:00 IST', () {
    expect(businessDayKey(DateTime.parse('2027-01-02T02:59:00+05:30')), '2027-01-01');
    expect(businessDayKey(DateTime.parse('2027-01-02T03:00:00+05:30')), '2027-01-02');
  });

  test('items turned off come back on the next day, not before', () async {
    final docs = Directory.systemTemp.createTempSync('bpos_day');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));
    final store = Store()..backofficeUrl = noBackend;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    store.setItemOn('a', false);
    store.setCatOn('Grill', false);
    await store.turnItemsOnForNewDay(DateTime.now());
    expect(store.itemOff, {'a'});
    await store.turnItemsOnForNewDay(DateTime.now().add(const Duration(days: 1)));
    expect(store.itemOff, isEmpty);
    expect(store.catOff, isEmpty);
    store.dispose();
  });

  test('a closing becomes the BOPS daily report, and never silently replaces one', () async {
    // The test binding fails every request unless its HTTP override is lifted.
    HttpOverrides.global = null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    Map<String, dynamic>? sent;
    var hasReport = false;
    server.listen((r) async {
      final table = r.uri.pathSegments.last;
      if (r.method == 'POST') {
        sent = jsonDecode(await utf8.decoder.bind(r).join()) as Map<String, dynamic>;
        r.response.statusCode = 201;
      } else {
        r.response.write(jsonEncode(switch (table) {
          'outlets' => [{'id': 'o1', 'store_key': 'bollgattea'}],
          'daily_reports' => hasReport ? [{'upi_2': 40, 'cash': 1}] : [],
          'expenses' => [{'amount': 100, 'source': 'Shop'}, {'amount': 999, 'source': 'fund'}],
          _ => [],
        }));
      }
      await r.response.close();
    });
    final api = DayReportApi(baseUrl: 'http://127.0.0.1:${server.port}', anonKey: 'k', accessToken: 't');
    DayClosing closing({bool replace = false}) => DayClosing(
        date: '2027-01-01', outletCode: 'X', cash: 500, amounts: {'upi_1': 250}, closedAt: DateTime(2027), replace: replace);

    await api.save(closing(), bposOutletId: 'p1', userId: 'u1');
    expect(sent!['cash'], 500);
    expect(sent!['expense_from_shop'], 100);
    expect(sent!['total_revenue'], 850);

    hasReport = true;
    sent = null;
    await expectLater(api.save(closing(), bposOutletId: 'p1'), throwsA(isA<DayReportConflict>()));
    expect(sent, isNull);
    await api.save(closing(replace: true), bposOutletId: 'p1');
    expect(sent!['total_revenue'], 890, reason: 'a source the till did not send stays counted');
    await server.close();
  });
}
