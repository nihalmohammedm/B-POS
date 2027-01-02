import 'dart:io';

import 'package:BPOS/captain/captain.dart';
import 'package:BPOS/captain/captain_actions.dart';
import 'package:BPOS/models.dart';
import 'package:BPOS/store.dart';
import 'package:BPOS/theme.dart';
import 'package:BPOS/widgets/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('two teas can carry two different kitchen notes', (t) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains('overflowed')) onError?.call(d); // test font is wider than real ones
    };
    await t.binding.setSurfaceSize(const Size(420, 900));
    final docs = Directory.systemTemp.createTempSync('bpos_note');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));

    late Store s;
    await t.runAsync(() async {
      s = Store()..backofficeUrl = noBackend;
      await s.ready;
    });
    s.menu
      ..clear()
      ..add(const MenuItem(id: 'tea', code: '001', cat: 'Drinks', name: 'Tea', price: 15, kitchenNotes: ['Without Sugar', 'Strong']));
    s.categories = ['Drinks'];
    await t.pumpWidget(StoreScope(store: s, child: MaterialApp(theme: buildTheme(), home: const CaptainOrderScreen(ref: OrderRef.newTakeaway()))));
    await t.pumpAndSettle();

    for (final note in ['Without Sugar', 'Strong']) {
      await t.tap(find.text('Tea').first);
      await t.pumpAndSettle();
      await t.tap(find.text(note).last);
      await t.pumpAndSettle();
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
    }
    await t.tap(find.textContaining('Review'));
    await t.pumpAndSettle();
    await t.tap(find.text('Send KOT to kitchen'));
    await t.pump(const Duration(seconds: 5));

    expect([for (final l in s.orders.single.lines) (l.qty, l.note)], [(1, 'Without Sugar'), (1, 'Strong')]);

    await t.pumpWidget(const SizedBox());
    s.dispose();
    await t.pump(const Duration(seconds: 10)); // debounced saves
    FlutterError.onError = onError;
  });
}
