import 'dart:io';

import 'package:BPOS/captain/captain.dart';
import 'package:BPOS/captain/captain_actions.dart';
import 'package:BPOS/captain/pair_screen.dart';
import 'package:BPOS/link/captain_link.dart';
import 'package:BPOS/link/pos_host.dart';
import 'package:BPOS/models.dart';
import 'package:BPOS/store.dart';
import 'package:BPOS/theme.dart';
import 'package:BPOS/widgets/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'no_backend.dart';

/// The captain's real screens, paired over a real socket with a real POS:
/// tap a table, seat 2, add an item, send the KOT, and see it land on the POS.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('captain seats a table and sends a KOT that arrives on the POS', (t) async {
    final onError = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains('overflowed')) onError?.call(d); // test font is wider than real ones
    };
    await t.binding.setSurfaceSize(const Size(420, 900));
    final docs = Directory.systemTemp.createTempSync('bpos_capflow');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    m.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/connectivity'), (_) async => ['none']);
    m.setMockStreamHandler(const EventChannel('dev.fluttercommunity.plus/connectivity_status'), MockStreamHandler.inline(onListen: (_, __) {}));

    late Store pos, cap;
    late PosHost host;
    late CaptainLink link;
    Future<void> settle([int ms = 300]) async {
      await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await t.pump(const Duration(seconds: 1)); // page transitions run longer than 400 ms
      await t.pump();
    }

    await t.runAsync(() async {
      // Never the live backend: its menu sync would replace the tables below mid-test.
      pos = Store()..backofficeUrl = noBackend;
      cap = Store(mirror: true)..backofficeUrl = noBackend;
      await Future.wait([pos.ready, cap.ready]); // saved data loads over the lists set below
      pos.menu
        ..clear()
        ..add(const MenuItem(id: 'p-porotta', code: '003', cat: 'Bread', name: 'Porotta', price: 20));
      pos.categories = ['Bread'];
      pos.tables
        ..clear()
        ..add(TableModel('T1', 'Main', 4));
      pos.touch();
      host = PosHost(pos, port: 0);
      await host.start();
      link = CaptainLink(cap, creds: MemoryLinkCreds());
      await link.init();
      final err = await link.pair(hosts: ['127.0.0.1'], port: host.boundPort, secret: pos.startPairing().token, name: 'Arun');
      expect(err, isNull);
      for (var i = 0; i < 100 && cap.tables.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(cap.tables, isNotEmpty, reason: 'first snapshot arrived');
    });

    await t.pumpWidget(StoreScope(
        store: cap, child: CaptainLinkScope(link: link, child: MaterialApp(theme: buildTheme(), home: const CaptainGate()))));
    await settle();
    expect(find.byType(CaptainHome), findsOneWidget);
    expect(find.text('Arun'), findsWidgets, reason: 'captain name from pairing');

    await t.tap(find.text('T1').first);
    await settle();
    await t.tap(find.text('Seat 2 guests & take order'));
    await settle(600);
    expect(pos.tables.single.parties.single.pax, 2, reason: 'seated on the POS');
    expect(find.byType(CaptainOrderScreen), findsOneWidget);

    await t.enterText(find.byType(TextField).last, 'poro');
    await settle();
    await t.tap(find.text('Porotta').first);
    await settle();
    await t.tap(find.textContaining('Review'));
    await settle();
    await t.tap(find.text('Send KOT to kitchen'));
    await settle(800);

    final o = pos.orders.single;
    expect(o.server, 'Arun');
    expect(o.lines.single.item.name, 'Porotta');
    expect(pos.kots.length, 1);
    expect(find.textContaining('sent'), findsWidgets, reason: 'captain sees the confirmation');

    // The phone's back button leaves the order, not the app.
    await t.binding.handlePopRoute();
    await settle(600);
    expect(find.byType(CaptainOrderScreen), findsNothing);
    expect(find.byType(CaptainHome), findsOneWidget);

    // Someone else's order on the same floor.
    await t.runAsync(() async {
      pos.tables.add(TableModel('T2', 'Main', 4));
      final t2 = pos.table('T2');
      pos.sendKot(pos.ensurePartyOrder(t2, pos.seatParty(t2, 3), server: 'Devi'), [OrderLine(item: pos.menu.first)]);
      pos.touch();
    });
    await settle(600);

    await t.tap(find.text('My orders'));
    await settle();
    expect(find.text('Table T1·A'), findsOneWidget);
    expect(find.text('Table T2·A'), findsNothing, reason: 'Mine shows only this captain');
    expect(find.text('In the kitchen · 1'), findsOneWidget);

    // Kitchen finishes: the order moves up to "Ready to serve".
    await t.runAsync(() async => pos.readyKot(pos.kots.first));
    await settle(600);
    expect(find.text('Ready to serve · 1'), findsOneWidget);

    await t.tap(find.text('Everyone · 2'));
    await settle();
    expect(find.text('Table T2·A'), findsOneWidget, reason: 'captains can see each other\'s orders');
    await t.tap(find.text('Mine · 1'));
    await settle();

    await t.tap(find.text('Request bill'));
    await settle(600);
    expect(pos.billRequests.single.orderId, o.id);
    expect(find.text('Bill requested'), findsOneWidget);

    // The header folds the card down to table, order number and mode.
    final kotTitle = find.text('KOT #${pos.kots.first.no}');
    expect(kotTitle, findsOneWidget);
    expect(find.text('#${o.id}'), findsOneWidget);
    expect(find.text('Dine in'), findsOneWidget);
    await t.tap(find.text('Table T1·A'));
    await settle();
    expect(kotTitle, findsNothing);
    expect(find.text('Porotta'), findsNothing);
    expect(find.text('#${o.id}'), findsOneWidget);
    await t.tap(find.text('Table T1·A'));
    await settle();
    expect(kotTitle, findsOneWidget);

    await t.tap(find.text('Open order'));
    await settle(600);
    expect(find.byType(CaptainOrderScreen), findsOneWidget);

    // An open order shows its items, not the menu.
    expect(find.text('1× Porotta'), findsOneWidget);
    expect(find.text('Type item name or code'), findsNothing);

    // Edit and Cancel are folded away until the item is tapped.
    expect(find.text('Edit'), findsNothing);
    expect(find.text('Cancel'), findsNothing);
    await t.tap(find.text('1× Porotta'));
    await settle();

    // Edit: one more Porotta is a fresh KOT for just the extra one.
    await t.tap(find.text('Edit'));
    await settle();
    await t.tap(find.byIcon(Icons.add).last);
    await settle();
    await t.tap(find.textContaining('Save').last);
    await settle(800);
    expect(pos.orderById(o.id)!.itemCount, 2);
    expect(pos.kots.length, 3);

    // Cancel one of them with a reason.
    await t.tap(find.text('1× Porotta').first);
    await settle();
    await t.tap(find.text('Cancel').first);
    await settle();
    await t.tap(find.text(pos.cancelReasons.first));
    await settle();
    await t.tap(find.text('Cancel 1 & print KOT'));
    await settle(800);
    expect(pos.orderById(o.id)!.itemCount, 1);
    expect(pos.orderById(o.id)!.cancellations.single.by, 'Arun');

    // Adding shows the menu without the sent items; back returns to the order.
    await t.tap(find.text('+ Add new items'));
    await settle();
    expect(find.text('Type item name or code'), findsOneWidget);
    expect(find.text('Edit'), findsNothing, reason: 'sent items are hidden while adding');
    await t.binding.handlePopRoute();
    await settle();
    expect(find.byType(CaptainOrderScreen), findsOneWidget);
    expect(find.text('Type item name or code'), findsNothing);
    await t.binding.handlePopRoute();
    await settle(600);

    await t.tap(find.text('Me'));
    await settle();
    expect(find.text('Connected'), findsOneWidget);
    await t.binding.handlePopRoute(); // back from another tab returns to Tables
    await settle();
    expect(find.text('Tap to seat'), findsNothing); // T1 and T2 are both taken
    expect(find.text('2 occupied · 0 free'), findsOneWidget);

    // A shared table: sizes that no longer fit are disabled, and clearing a
    // group updates the sheet while it is still open.
    await t.runAsync(() async {
      pos.tables.add(TableModel('T3', 'Main', 4));
      pos.seatParty(pos.table('T3'), 1);
      pos.touch();
    });
    await settle(600);
    await t.tap(find.text('T3'));
    await settle();
    expect(find.text('1 of 4 seats taken'), findsOneWidget);
    expect(find.text('Taken'), findsOneWidget, reason: '4 is disabled, 1-3 are not');
    await t.tap(find.text('Taken'));
    await t.tap(find.text('3'));
    await settle();
    expect(find.text('Seat 3 new guests'), findsOneWidget);
    await t.tap(find.text('Clear seats'));
    await settle(600);
    expect(pos.table('T3').parties, isEmpty);
    expect(find.text('Seated now'), findsNothing);
    expect(find.text('Taken'), findsNothing);
    expect(find.text('Seat 3 guests & take order'), findsOneWidget);

    // Press and hold a table to move its order, then merge it with another.
    await t.binding.handlePopRoute(); // close the seating sheet
    await settle();
    await t.longPress(find.text('T1').first);
    await settle();
    await t.tap(find.text('Move table'));
    await settle();
    await t.tap(find.text('Table T3'));
    await settle(800);
    expect(pos.table('T1').parties, isEmpty);
    expect(pos.orderById(o.id)!.tableId, 'T3');

    await t.longPress(find.text('T3').first);
    await settle();
    await t.tap(find.text('Merge'));
    await settle();
    await t.tap(find.textContaining('Table T2'));
    await settle();
    await t.tap(find.text('Merge').last);
    await settle(800);
    expect(pos.table('T3').parties, isEmpty);
    expect(pos.orders.single.tableId, 'T2');

    // With approval on, a captain's items wait at the counter: no KOT until accepted.
    await t.runAsync(() async => pos.setApproveCaptainKots(true));
    await settle(600);
    final kotsBefore = pos.kots.length, itemsBefore = pos.orders.single.itemCount;
    await t.runAsync(() async {
      final table = cap.tables.firstWhere((x) => x.id == 'T2');
      final line = OrderLine(item: cap.menu.first, qty: 2);
      final sent = await RemoteCaptainActions(link).sendKot(OrderRef.party('T2', table.parties.first.key), [line]);
      expect(sent.held, isTrue);
      expect(sent.kots, isEmpty);
    });
    await settle(600);
    expect(pos.kots.length, kotsBefore);
    expect(cap.kotRequests.single.count, 2, reason: 'the captain sees it waiting');
    final accepted = pos.acceptKotRequest(pos.kotRequests.single.id);
    expect(accepted.error, isNull);
    expect(accepted.kots.single.lines.single.qty, 2);
    expect(pos.orders.single.itemCount, itemsBefore + 2);
    expect(pos.kotRequests, isEmpty);

    // Edit can't be used to slip extra units past the counter.
    await settle(600);
    await t.runAsync(() async {
      final order = cap.orders.single;
      final line = order.lines.firstWhere((l) => l.activeQty > 0);
      await expectLater(
          RemoteCaptainActions(link).editItem(order, line, line.copy()..qty = line.activeQty + 1, ''), throwsA(isA<LinkError>()));
    });

    // Bill only: no KOT and no approval, and the counter is asked to take the money.
    final kotsNow = pos.kots.length;
    await t.runAsync(() async {
      final sent = await RemoteCaptainActions(link)
          .sendKot(const OrderRef.newTakeaway(billOnly: true), [OrderLine(item: cap.menu.first)]);
      expect(sent.held, isFalse);
      expect(sent.kots, isEmpty);
      final sale = pos.orderById(sent.orderId)!;
      expect(sale.noKot, isTrue);
      expect(pos.billRequests.any((r) => r.orderId == sale.id), isTrue);
    });
    expect(pos.kots.length, kotsNow);
    expect(pos.kotRequests, isEmpty);

    await t.pump(const Duration(seconds: 5)); // let toasts and debounced saves finish
    await t.runAsync(() async {
      link.dispose();
      await host.stop();
    });
    await t.pumpWidget(const SizedBox());
    FlutterError.onError = onError;
  });
}
