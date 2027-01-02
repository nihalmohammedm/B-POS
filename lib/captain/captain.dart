import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../models.dart';
import '../pos/item_amend.dart';
import '../store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/receipt.dart';
import '../link/captain_link.dart';
import 'captain_actions.dart';
import 'captain_tabs.dart';
import 'pair_screen.dart';


/// Hosts the captain app in its own navigator. On wide screens it is shown in a phone-sized frame.
class CaptainFrame extends StatefulWidget {
  const CaptainFrame({super.key});
  @override
  State<CaptainFrame> createState() => _CaptainFrameState();
}

class _CaptainFrameState extends State<CaptainFrame> {
  final _nav = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) {
    // The phone's back button goes to the root navigator; hand it on to this one.
    final nav = NavigatorPopHandler(
      onPopWithResult: (_) => _nav.currentState?.maybePop(),
      child: Navigator(key: _nav, onGenerateRoute: (_) => MaterialPageRoute(builder: (_) => const CaptainHome())),
    );
    return Scaffold(
      backgroundColor: const Color(0xFFDADADA),
      body: LayoutBuilder(builder: (c, cons) {
        if (cons.maxWidth < 600) return nav;
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(36),
              child: SizedBox(width: 420, height: math.min(cons.maxHeight - 48, 900), child: nav),
            ),
          ),
        );
      }),
    );
  }
}

// =====================================================================
// Home
// =====================================================================
class CaptainHome extends StatefulWidget {
  const CaptainHome({super.key});
  @override
  State<CaptainHome> createState() => _CaptainHomeState();
}

class _CaptainHomeState extends State<CaptainHome> {
  CaptainTab tab = CaptainTab.tables;
  bool everyone = false;
  String? floor;
  Timer? _clock;

  @override
  void initState() {
    super.initState();
    // Keep "12 min" labels moving while no update comes from the POS.
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  void _open(OrderRef r) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => CaptainOrderScreen(ref: r)));

  static OrderRef refOf(Order o) => o.tableId != null ? OrderRef.party(o.tableId!, o.partyKey!) : OrderRef.order(o.id);

  /// Opens a party's order. The order itself is created by the first KOT.
  void openParty(TableModel t, String partyKey) {
    final s = StoreScope.read(context);
    final p = s.party(t.id, partyKey);
    final o = p == null ? null : s.orderOfParty(t, p);
    if (o != null && o.billed) {
      billingSheet(o);
      return;
    }
    _open(OrderRef.party(t.id, partyKey));
  }

  /// Runs a captain action, turning a refusal or lost connection into a toast.
  Future<T?> _act<T>(Future<T> Function(CaptainActions a) f) async {
    try {
      return await f(CaptainActions.of(context));
    } on LinkError catch (e) {
      if (mounted) toast(context, e.message, error: true);
      return null;
    }
  }

  void openOrder(Order o) {
    if (o.type == OrderType.dineIn && o.billed) {
      billingSheet(o);
    } else {
      _open(refOf(o));
    }
  }

  Future<void> requestBill(Order o) async {
    final label = StoreScope.read(context).titleOf(o);
    final ok = await _act((a) async {
      await a.requestBill(o);
      return true;
    });
    if (ok == true && mounted) toast(context, 'Bill requested at the counter · $label');
  }

  void tapTable(Store s, TableModel t) {
    if (t.parties.length == 1 && t.free == 0) {
      openParty(t, t.parties.first.key);
      return;
    }
    seatSheet(t);
  }

  /// Rejections already announced.
  final _toldRejected = <String>{};

  void _tellRejected(Store s, String me) {
    for (final r in s.kotRequests) {
      if (!r.rejected || r.captain != me || !_toldRejected.add(r.id)) continue;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) toast(context, 'Counter did not accept · ${r.summary}', error: true);
      });
    }
  }

  // ---------------- move / merge (press and hold a table) ----------------
  void moveSheet(TableModel table) {
    showSheet(
        context,
        (ctx) => Builder(builder: (ctx) {
              final s = StoreScope.of(ctx);
              final t = s.tables.where((x) => x.id == table.id).firstOrNull;
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text('Table ${table.id}', style: ts(22, w: w6)),
                  if (t == null || t.parties.isEmpty) Text('Nobody is seated here now', style: ts(14, c: C.ink2)),
                  for (final p in t?.parties ?? <Party>[]) ...[
                    const SizedBox(height: 14),
                    Text('${s.partyLabel(t!, p.key)} · ${p.pax} pax · ${inr(s.orderOfParty(t, p)?.total ?? 0)}', style: ts(15, w: w5)),
                    const SizedBox(height: 8),
                    Row(children: [
                      Expanded(
                          child: Btn.outline('Move table', icon: Icons.swap_horiz, expand: true, onTap: () {
                        Navigator.pop(ctx);
                        _move(t, p);
                      })),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Btn.outline('Merge', icon: Icons.call_merge, expand: true, onTap: () {
                        Navigator.pop(ctx);
                        _merge(t, p);
                      })),
                    ]),
                  ],
                ]),
              );
            }));
  }

  Future<void> _move(TableModel t, Party p) async {
    final s = StoreScope.read(context);
    final label = s.partyLabel(t, p.key);
    final to = await _pickTarget<TableModel>('Move $label to…', [
      for (final x in s.tables)
        if (x.id != t.id)
          (x, 'Table ${x.id}', x.parties.isEmpty ? 'Free · ${x.seats} seats' : '${x.parties.length} seated · ${x.free} free'),
    ]);
    if (to == null || !mounted) return;
    await _change((a) => a.moveParty(t, p, to), '$label moved to table ${to.id}');
  }

  Future<void> _merge(TableModel t, Party p) async {
    final s = StoreScope.read(context);
    final label = s.partyLabel(t, p.key);
    final target = await _pickTarget<(TableModel, Party)>('Merge $label into…', [
      for (final x in s.tables)
        for (final q in x.parties)
          if (!(x.id == t.id && q.key == p.key))
            ((x, q), 'Table ${s.partyLabel(x, q.key)}', '${q.pax} pax · ${inr(s.orderOfParty(x, q)?.total ?? 0)}'),
    ]);
    if (target == null || !mounted) return;
    final (to, q) = target;
    final into = s.partyLabel(to, q.key);
    final ok = await confirmDialog(context,
        title: 'Merge $label into $into?', body: 'Both become one party with one bill at table ${to.id}. This can\'t be undone.', ok: 'Merge');
    if (!ok || !mounted) return;
    await _change((a) => a.mergeParties(t, p, to, q), '$label merged into $into');
  }

  Future<void> _change(Future<void> Function(CaptainActions a) f, String done) async {
    try {
      await f(CaptainActions.of(context));
      if (mounted) toast(context, done);
    } on LinkError catch (e) {
      if (mounted) toast(context, e.message, error: true);
    }
  }

  Future<T?> _pickTarget<T>(String title, List<(T, String, String)> options) => showSheet<T>(
      context,
      (ctx) => SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(title, style: ts(20, w: w5)),
              const SizedBox(height: 12),
              if (options.isEmpty) Text('Nowhere to go yet', style: ts(14, c: C.muted)),
              for (final (value, name, sub) in options)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Material(
                    color: C.soft2,
                    borderRadius: BorderRadius.circular(16),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => Navigator.pop(ctx, value),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Row(children: [
                          Expanded(child: Text(name, style: ts(16, w: w5))),
                          Text(sub, style: ts(13, c: C.muted)),
                        ]),
                      ),
                    ),
                  ),
                ),
            ]),
          ));

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final floors = s.floors;
    if (floor == null || !floors.contains(floor)) floor = floors.isEmpty ? null : floors.first;
    final ta = s.activeOrders.where((o) => o.type == OrderType.takeaway).toList();
    final link = CaptainLinkScope.maybeOf(context);
    final me = CaptainActions.of(context).name;
    _tellRejected(s, me);
    final ready = captainOrders(s).where((o) => isMine(o, me) && needOf(s, o) == OrderNeed.ready).length;
    final occupied = s.tables.where((t) => t.parties.isNotEmpty).length;
    final (title, sub) = switch (tab) {
      CaptainTab.tables => ('Tables', '$occupied occupied · ${s.tables.length - occupied} free'),
      CaptainTab.orders => (everyone ? 'All orders' : 'My orders', ready == 0 ? 'Nothing waiting to be served' : '$ready ready to serve'),
      CaptainTab.takeaway => ('Takeaway', '${ta.length} running'),
      CaptainTab.me => ('Me', s.outletName.isEmpty ? 'Loading…' : s.outletName),
    };
    return PopScope(
      canPop: tab == CaptainTab.tables,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => tab = CaptainTab.tables);
      },
      child: Scaffold(
        backgroundColor: C.bg,
        bottomNavigationBar: CaptainNavBar(
            tab: tab, readyCount: ready, takeawayCount: ta.length, onChanged: (v) => setState(() => tab = v)),
        body: SafeArea(
          bottom: false,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
              child: Row(children: [
                Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: ts(24, w: w6, h: 1.15)),
                  const SizedBox(height: 2),
                  Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(13, c: C.ink2)),
                ])),
                if (tab != CaptainTab.me) ...[
                  const SizedBox(width: 8),
                  ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 120),
                      child: Pill(me, bg: Colors.white, border: C.line, size: 13, pad: const EdgeInsets.symmetric(horizontal: 12, vertical: 8))),
                ],
                if (link != null) ...[
                  const SizedBox(width: 6),
                  RoundIcon(link.online ? Icons.wifi : Icons.wifi_off,
                      fg: link.online ? C.greenInk : C.redInk, tooltip: 'Connection to the POS', onTap: () => showConnectionSheet(context)),
                ],
              ]),
            ),
            Expanded(
              // All tabs stay alive, so each keeps its scroll position.
              child: IndexedStack(index: tab.index, sizing: StackFit.expand, children: [
                Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  if (floors.length > 1)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
                      child: Seg<String>(
                          expand: true,
                          items: [for (final f in floors) (f, f)],
                          value: floor!,
                          onChanged: (v) => setState(() => floor = v)),
                    ),
                  Expanded(child: _grid(s)),
                ]),
                CaptainOrdersTab(
                    everyone: everyone,
                    onEveryone: (v) => setState(() => everyone = v),
                    onOpen: openOrder,
                    onRequestBill: requestBill),
                _takeawayList(s, ta),
                const CaptainMeTab(),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _grid(Store s) {
    final onFloor = floor == null ? const <TableModel>[] : s.tablesOn(floor!);
    return ListView(padding: const EdgeInsets.fromLTRB(18, 4, 18, 40), children: [
        if (onFloor.isEmpty)
          Padding(
              padding: const EdgeInsets.symmetric(vertical: 40),
              child: Center(child: Text('No tables set up yet', style: ts(14, c: C.muted))))
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3, mainAxisExtent: 112, crossAxisSpacing: 10, mainAxisSpacing: 10),
            itemCount: onFloor.length,
            itemBuilder: (c, i) => _tableTile(s, onFloor[i]),
          ),
        const SizedBox(height: 18),
        Wrap(alignment: WrapAlignment.center, spacing: 14, runSpacing: 6, children: [
          for (final (l, bg, border) in const [
            ('Free', Colors.white, Color(0xFFCFCFCF)),
            ('Seated', seatedColor, seatedColor),
            ('Running', C.sky, C.sky),
            ('Shared', C.skyTint, C.sky),
            ('Reserved', C.green, C.green),
            ('Billing', C.amber, C.amber),
          ])
            Row(mainAxisSize: MainAxisSize.min, children: [
              Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(color: bg, shape: BoxShape.circle, border: Border.all(color: border))),
              const SizedBox(width: 5),
              Text(l, style: ts(12, c: const Color(0xFF6B6B6B))),
            ]),
        ]),
      ]);
  }

  Widget _tableTile(Store s, TableModel t) {
    final ps = t.parties;
    final allBilled = ps.isNotEmpty && ps.every((p) => s.orderOfParty(t, p)?.billed == true);
    final status = ps.isEmpty
        ? (t.reservedFor != null ? 'Reserved' : 'Free')
        : allBilled
            ? 'Billing'
            : (ps.length > 1 || t.free > 0 ? 'Shared' : (ps.every((p) => s.orderOfParty(t, p)?.lines.isEmpty ?? true) ? 'Seated' : 'Running'));
    final (bg, fg, border) = switch (status) {
      'Running' => (C.sky, Colors.white, C.sky),
      'Seated' => (seatedColor, Colors.white, seatedColor),
      'Shared' => (C.skyTint, C.skyInk, C.sky),
      'Reserved' => (C.green, Colors.white, C.green),
      'Billing' => (C.amber, Colors.white, C.amber),
      _ => (Colors.white, C.ink, C.line),
    };
    final total = ps.fold<double>(0, (a, p) => a + (s.orderOfParty(t, p)?.total ?? 0));
    final dots = <Color>[];
    for (var i = 0; i < ps.length; i++) {
      for (var j = 0; j < ps[i].pax; j++) {
        dots.add(status == 'Running' || status == 'Seated' ? const Color(0xD9FFFFFF) : partyColors[i % partyColors.length]);
      }
    }
    for (var j = 0; j < t.free; j++) {
      dots.add(status == 'Running' || status == 'Seated' ? const Color(0x59FFFFFF) : const Color(0xFFD6D6D6));
    }
    final line1 = switch (status) {
      'Free' => 'Free',
      'Reserved' => t.reservedFor!,
      _ => total > 0 ? inr(total) : 'Seated',
    };
    final line2 = switch (status) {
      'Shared' => '${ps.length} ${ps.length == 1 ? 'party' : 'parties'} · ${t.free} free',
      'Running' || 'Seated' => elapsed(ps.first.seatedAt),
      'Billing' => 'Bill printed',
      'Free' => 'Tap to seat',
      _ => 'Reserved',
    };
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => tapTable(s, t),
        onLongPress: t.parties.isEmpty ? null : () => moveSheet(t),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(20), border: Border.all(color: border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Text(t.id, style: ts(20, w: w6, c: fg)),
              const Spacer(),
              Text('${t.seats}p', style: ts(12, c: fg.withOpacity(.8))),
            ]),
            const Spacer(),
            if (t.seats <= 8 && status != 'Reserved' && status != 'Billing')
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Wrap(spacing: 3, runSpacing: 3, children: [for (final d in dots) Dot(color: d)]),
              ),
            Text(line1, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(14, w: w5, c: fg)),
            Text(line2, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(12, c: fg.withOpacity(.8))),
          ]),
        ),
      ),
    );
  }

  Widget _takeawayList(Store s, List<Order> ta) => ListView(padding: const EdgeInsets.fromLTRB(18, 4, 18, 40), children: [
        Material(
          color: C.purple,
          borderRadius: BorderRadius.circular(22),
          child: InkWell(
            borderRadius: BorderRadius.circular(22),
            onTap: () => _open(const OrderRef.newTakeaway()),
            child: Container(
              height: 88,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(children: [
                const CircleAvatar(radius: 24, backgroundColor: Color(0x38FFFFFF), child: Icon(Icons.add, color: Colors.white)),
                const SizedBox(width: 14),
                Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('New counter sale', style: ts(18, w: w5, c: Colors.white)),
                  Text('Next up ${s.nextTaToken}', style: ts(13, c: const Color(0xD9FFFFFF))),
                ]),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Btn.outline('Bill only · no KOT', icon: Icons.receipt_long_outlined, height: 52, expand: true,
            onTap: () => _open(const OrderRef.newTakeaway(billOnly: true))),
        const SizedBox(height: 18),
        for (final r in s.kotRequests)
          if (r.tableId == null && r.orderId == null) HeldCard(r),
        const Padding(padding: EdgeInsets.only(left: 4, bottom: 8), child: Label('Running counter sales')),
        if (ta.isEmpty)
          Padding(padding: const EdgeInsets.all(24), child: Text('No running counter sales', textAlign: TextAlign.center, style: ts(14, c: C.muted))),
        for (final o in ta) _taRow(s, o),
      ]);

  Widget _taRow(Store s, Order o) {
    final st = s.stageOf(o);
    final ready = st == OrderStage.ready;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: () => _open(OrderRef.order(o.id)),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), border: Border.all(color: C.line)),
            child: Row(children: [
              Container(
                width: 56,
                height: 46,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: C.purpleTint, borderRadius: BorderRadius.circular(14)),
                child: Text(o.token, style: ts(13, w: w6, c: C.purpleInk)),
              ),
              const SizedBox(width: 12),
              Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(o.customer.isEmpty ? 'Walk-in' : o.customer, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(16, w: w5)),
                Text('${o.phone.isNotEmpty ? '${o.phone} · ' : ''}${elapsed(o.at)} · ${o.itemCount} items',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(13, c: C.muted)),
              ])),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(inr(o.total), style: ts(15, w: w5)),
                const SizedBox(height: 4),
                Pill(ready ? 'Ready' : st.label,
                    bg: ready ? C.greenTint : C.amberTint, fg: ready ? C.greenInk : C.amberInk,
                    pad: const EdgeInsets.symmetric(horizontal: 8, vertical: 2)),
              ]),
            ]),
          ),
        ),
      ),
    );
  }

  // ---------------- seat / share sheet ----------------
  void seatSheet(TableModel table) {
    var pax = 2;
    showSheet(
        context,
        (ctx) => StatefulBuilder(builder: (ctx, set) {
              final s = StoreScope.of(ctx);
              // Every update from the POS replaces the tables, so look this one up again
              // each time: a held copy would keep showing guests who have left.
              final t = s.tables.where((x) => x.id == table.id).firstOrNull;
              if (t == null) {
                return Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text('Table ${table.id} was removed on the POS', textAlign: TextAlign.center, style: ts(15)));
              }
              final shared = t.parties.isNotEmpty;
              pax = math.max(1, math.min(pax, t.free));
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text('Table ${t.id}', style: ts(22, w: w6)),
                  const SizedBox(height: 2),
                  Text(
                      shared
                          ? '${t.used} of ${t.seats} seats taken'
                          : '${t.seats} seats${t.reservedFor != null ? ' · reserved ${t.reservedFor}' : ''}',
                      style: ts(14, c: C.ink2)),
                  if (shared) ...[
                    const SizedBox(height: 18),
                    Text('Seated now', style: ts(16, w: w6)),
                    const SizedBox(height: 8),
                    for (final p in t.parties) _partyCard(ctx, s, t, p),
                  ],
                  const SizedBox(height: 14),
                  if (t.free > 0) ...[
                    Text(shared ? 'Seat another group' : 'How many guests?', style: ts(16, w: w6)),
                    const SizedBox(height: 10),
                    GridView.count(
                      crossAxisCount: 4,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      childAspectRatio: 1.3,
                      children: [
                        for (var n = 1; n <= t.seats; n++)
                          n <= t.free
                              ? Choice('$n', on: n == pax, fontSize: 20, onTap: () => set(() => pax = n))
                              : _takenSeat(n),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Btn(shared ? 'Seat $pax new guest${pax == 1 ? '' : 's'}' : 'Seat $pax guest${pax == 1 ? '' : 's'} & take order',
                        expand: true, height: 56, fontSize: 16, onTap: () async {
                      Navigator.pop(ctx);
                      final key = await _act((a) => a.seat(t, pax));
                      if (key != null && mounted) openParty(t, key);
                    }),
                  ] else
                    Text('Table is full', textAlign: TextAlign.center, style: ts(14, c: C.ink2)),
                ]),
              );
            }));
  }

  /// A group size that no longer fits: those seats are taken.
  Widget _takenSeat(int n) => Semantics(
        label: '$n guests, not enough free seats',
        excludeSemantics: true,
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(color: C.soft, borderRadius: BorderRadius.circular(14)),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('$n', style: ts(18, w: w5, c: C.muted, h: 1.2)),
            Text('Taken', style: ts(12, c: C.muted, h: 1.2)),
          ]),
        ),
      );

  /// One seated group: who they are, then what can be done, as named buttons.
  Widget _partyCard(BuildContext ctx, Store s, TableModel t, Party p) {
    final o = s.orderOfParty(t, p);
    final billed = o?.billed == true;
    final hasItems = o != null && o.lines.isNotEmpty;
    final label = s.partyLabel(t, p.key);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: C.line)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Dot(color: s.partyStateColor(t, p), size: 10),
          const SizedBox(width: 10),
          Expanded(
              child: Text('$label · ${p.pax} guest${p.pax == 1 ? '' : 's'}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(16, w: w6))),
          if (hasItems) Text(inr(o.total), style: ts(16, w: w6)),
        ]),
        const SizedBox(height: 2),
        Text('${billed ? 'Bill printed' : hasItems ? 'Order running' : 'No order yet'} · seated ${elapsed(p.seatedAt)}',
            style: ts(13, c: C.ink2)),
        const SizedBox(height: 12),
        Row(children: [
          if (!hasItems && !billed) ...[
            Expanded(
              child: Btn.outline('Clear seats', height: 48, fontSize: 14, expand: true, onTap: () async {
                final ok = await _act((a) async {
                  await a.freeParty(t, p);
                  return true;
                });
                if (ok == true && mounted) toast(context, '$label cleared');
              }),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Btn(billed ? 'View bill' : hasItems ? 'Open order' : 'Take order', bg: C.ink, height: 48, fontSize: 14, expand: true,
                onTap: () {
              Navigator.pop(ctx);
              openParty(t, p.key);
            }),
          ),
        ]),
      ]),
    );
  }

  // ---------------- billing (locked) sheet ----------------
  void billingSheet(Order o) {
    showSheet(context, (ctx) {
      final s = StoreScope.of(ctx);
      final lbl = s.labelOf(o);
      Widget action(IconData i, String t, VoidCallback f) => Material(
            color: Colors.white,
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: f,
              child: Container(
                height: 56,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), border: Border.all(color: C.line)),
                child: Row(children: [
                  Icon(i, size: 20),
                  const SizedBox(width: 12),
                  Expanded(child: Text(t, style: ts(16, w: w5))),
                  const Icon(Icons.chevron_right, color: C.faint),
                ]),
              ),
            ),
          );
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Container(
              width: 52,
              height: 52,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: C.amber, borderRadius: BorderRadius.circular(16)),
              child: Text(lbl, style: ts(14, w: w6, c: Colors.white)),
            ),
            const SizedBox(width: 12),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Table $lbl · Billing', style: ts(20, w: w5)),
              Text('${o.itemCount} items · ${o.pax} pax · seated ${elapsed(o.at)}', style: ts(13, c: C.muted)),
            ])),
          ]),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(color: const Color(0xFFFCF3E2), borderRadius: BorderRadius.circular(18)),
            child: Row(children: [
              Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Bill ${o.billNo} printed', style: ts(14, w: w5, c: const Color(0xFF8A5A08))),
                Text('Awaiting payment at the main POS', style: ts(13, c: const Color(0xFFA8700F))),
              ])),
              Text(inr(o.total), style: ts(22, w: w6)),
            ]),
          ),
          const SizedBox(height: 16),
          action(Icons.receipt_long_outlined, 'View bill',
              () => showPrintPreview(ctx, bill: ReceiptData.bill(s, o), canPrint: CaptainLinkScope.read(context) == null)),
          const SizedBox(height: 10),
          action(Icons.add, 'Reopen to add items', () async {
            final ok = await confirmDialog(ctx,
                title: 'Reopen $lbl?',
                body: 'Bill ${o.billNo} (${inr(o.total)}) will be voided. Print a new bill after adding items.',
                ok: 'Reopen & add');
            if (!ok || !ctx.mounted || !mounted) return;
            final act = CaptainActions.of(context);
            Navigator.pop(ctx);
            final ref = refOf(o);
            try {
              final v = await act.reopen(o);
              if (!mounted) return;
              toast(context, '$lbl reopened · bill $v voided');
              _open(ref);
            } on LinkError catch (e) {
              if (mounted) toast(context, e.message, error: true);
            }
          }),
          const SizedBox(height: 14),
          Text('Mark as paid from the main POS', textAlign: TextAlign.center, style: ts(13, c: C.muted)),
        ]),
      );
    });
  }
}

// =====================================================================
// Order screen (typing-first)
// =====================================================================
class CaptainOrderScreen extends StatefulWidget {
  final OrderRef ref;
  const CaptainOrderScreen({super.key, required this.ref});
  @override
  State<CaptainOrderScreen> createState() => _CaptainOrderScreenState();
}

class _CaptainOrderScreenState extends State<CaptainOrderScreen> {
  /// Items shown under "Popular" when they exist on this menu.
  static const popular = ['g1', 'm1', 'p1', 'v2', 'b1', 's2', 'v1', 'd1'];
  String cat = 'Popular';
  String? subCat;
  /// Meal-period filter: null = follow the clock, '' = all day, otherwise a period id.
  String? periodSel;
  Timer? _clock;
  final cart = <OrderLine>[];
  /// An order with items on it opens as that order; the menu shows once the captain adds to it.
  bool adding = false;
  /// The ordered line showing Edit and Cancel, by position; they stay out of sight otherwise.
  int? openLine;
  bool sending = false;
  final focus = FocusNode();
  final qC = TextEditingController();
  late final nameC = TextEditingController(text: o.customer);
  late final phoneC = TextEditingController(text: o.phone);
  final _tick = ValueNotifier(0);

  /// Set once the first KOT creates a new takeaway order.
  int? _orderId;
  Order? _blank;

  /// Always the latest copy: on a paired phone the POS replaces orders with
  /// every snapshot, so the screen looks its order up instead of holding one.
  Order get o => CaptainActions.resolve(StoreScope.read(context), widget.ref,
      orderId: _orderId,
      blank: () => _blank ??= Order(
          id: 0,
          type: widget.ref.dineIn ? OrderType.dineIn : OrderType.takeaway,
          tableId: widget.ref.tableId,
          partyKey: widget.ref.partyKey,
          server: CaptainActions.of(context).name)
        ..noKot = widget.ref.billOnly);
  OrderRef get ref => widget.ref.dineIn || (_orderId ?? widget.ref.orderId) == null ? widget.ref : OrderRef.order(_orderId ?? widget.ref.orderId!);
  bool get isTA => o.type != OrderType.dineIn;
  String get q => qC.text.trim().toLowerCase();
  int get cartCount => cart.fold<int>(0, (a, l) => a + l.qty);
  double get cartTotal => cart.fold<double>(0, (a, l) => a + l.total);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _tick.value++;
  }

  @override
  void initState() {
    super.initState();
    focus.addListener(() => setState(() {}));
    // Re-evaluate the running meal period as the clock moves.
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    focus.dispose();
    qC.dispose();
    nameC.dispose();
    phoneC.dispose();
    _tick.dispose();
    super.dispose();
  }

  MealPeriod? _period(Store s) {
    if (s.mealPeriods.isEmpty || periodSel == '') return null;
    if (periodSel == null) return s.currentPeriod();
    for (final p in s.mealPeriods) {
      if (p.id == periodSel) return p;
    }
    return s.currentPeriod();
  }

  List<String> _cats(Store s) {
    final p = _period(s);
    return [for (final c in s.categoriesAz) if (s.itemsIn(c).any((m) => s.itemInPeriod(m, p))) c];
  }

  Widget _periodBar(Store s) {
    final now = s.currentPeriod();
    final sel = _period(s);
    Widget chip(String label, String? sub, bool on, VoidCallback tap) => Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Material(
            color: on ? C.ink : Colors.white,
            borderRadius: BorderRadius.circular(999),
            child: InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: tap,
              child: Container(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(borderRadius: BorderRadius.circular(999), border: Border.all(color: on ? C.ink : C.line)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(label, style: ts(14, w: w5, c: on ? Colors.white : C.ink)),
                  if (sub != null) ...[const SizedBox(width: 8), Text(sub, style: ts(12, c: on ? const Color(0xDDFFFFFF) : C.muted))],
                ]),
              ),
            ),
          ),
        );
    void pick(String? id) => setState(() {
          periodSel = id;
          cat = 'Popular';
          subCat = null;
        });
    return SizedBox(
      height: 40,
      child: ListView(scrollDirection: Axis.horizontal, children: [
        for (final p in s.mealPeriods) chip(p.name, p.range, sel?.id == p.id, () => pick(p.id == now?.id ? null : p.id)),
        chip('All day', null, sel == null, () => pick('')),
      ]),
    );
  }

  List<MenuItem> search(Store s) {
    final x = q;
    final per = _period(s);
    bool served(MenuItem m) => s.itemInPeriod(m, per);
    if (x.isEmpty) {
      if (cat != 'Popular') {
        final all = s.itemsIn(cat).where(served).toList();
        return subCat == null ? all : all.where((m) => m.subCat == subCat).toList();
      }
      final menu = s.menuAz.where(served).toList();
      final pop = [for (final id in popular) ...menu.where((m) => m.id == id)];
      return pop.isNotEmpty ? pop : menu.take(24).toList();
    }
    int score(MenuItem m) {
      final n = m.name.toLowerCase();
      if (m.code.startsWith(x)) return 0;
      if (m.searchInitials.startsWith(x)) return 1;
      if (n.startsWith(x)) return 2;
      if (n.split(RegExp(r'\s+')).any((w) => w.startsWith(x))) return 3;
      if (n.contains(x)) return 4;
      var i = 0;
      for (final ch in n.split('')) {
        if (i < x.length && ch == x[i]) i++;
      }
      return i == x.length ? 5 : 9;
    }

    final scored = s.menu.where(served).map((m) => (m, score(m))).where((e) => e.$2 < 9).toList()
      ..sort((a, b) => a.$2 != b.$2 ? a.$2 - b.$2 : a.$1.code.compareTo(b.$1.code));
    return scored.map((e) => e.$1).toList();
  }

  void _merge(OrderLine l) {
    for (final c in cart) {
      if (c.sameConfig(l) && c.unitPrice == l.unitPrice) {
        c.qty += l.qty;
        return;
      }
    }
    cart.add(l);
  }

  /// Adding this item opens a sheet first.
  bool _asks(MenuItem m) => m.customizable || m.openPrice || m.kitchenNotes.isNotEmpty;

  Future<void> tap(MenuItem m) async {
    final s = StoreScope.read(context);
    if (s.offReason(m) != null) return;
    final left = s.stockLeft(m, cart);
    if (left != null && left <= 0) {
      toast(context, 'No more ${m.name} in stock', error: true);
      return;
    }
    var l = m.customizable ? await _optionSheet(m) : m.kitchenNotes.isNotEmpty ? await _noteSheet(m) : OrderLine(item: m);
    if (l == null || !mounted) return;
    if (m.openPrice) {
      l = await askOpenPrice(context, l);
      if (l == null || !mounted) return;
    }
    final room = s.stockLeft(m, cart);
    if (room != null && l.qty > room) {
      if (room <= 0) return;
      l.qty = room;
      toast(context, 'Only $room ${m.name} left', error: true);
    }
    final line = l;
    setState(() {
      _merge(line);
      if (_asks(m)) qC.clear();
    });
  }

  void dec(MenuItem m) => setState(() {
        final i = cart.lastIndexWhere((l) => l.item.id == m.id);
        if (i < 0) return;
        cart[i].qty--;
        if (cart[i].qty <= 0) cart.removeAt(i);
      });

  /// Sends the cart to the main POS, which prints the KOTs. The cart is only
  /// cleared once the POS confirms, so a Wi-Fi drop never loses an order.
  Future<void> sendKot() async {
    if (cart.isEmpty || sending) return;
    final cur = o;
    if (cur.billed) {
      toast(context, 'Bill printed · reopen the table first');
      return;
    }
    final act = CaptainActions.of(context);
    final n = cartCount;
    setState(() => sending = true);
    try {
      final r = await act.sendKot(ref, [...cart], customer: nameC.text.trim(), phone: phoneC.text.trim());
      if (!mounted) return;
      if (r.held) {
        setState(() {
          cart.clear();
          qC.clear();
          adding = false;
        });
        toast(context, 'Sent to the counter · waiting to be accepted');
        // A new counter sale has no order to show yet.
        if (!widget.ref.dineIn && r.orderId == 0) Navigator.of(context).pop();
        return;
      }
      setState(() {
        if (!widget.ref.dineIn) _orderId = r.orderId;
        cart.clear();
        qC.clear();
        adding = false;
      });
      toast(context,
          r.kots.isEmpty
              ? 'Sent to the counter to bill · ${r.label} · $n items'
              : '${r.kots.length == 1 ? 'KOT' : 'KOTs'} #${r.kots.join(', #')} sent · ${r.label} · $n items');
    } on LinkError catch (e) {
      if (mounted) toast(context, 'Not sent · ${e.message}', error: true);
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  /// Asks the counter for the bill; the cashier prints it and takes payment.
  Future<void> requestBill() async {
    final s = StoreScope.read(context);
    final cur = o;
    if (cur.id == 0 || cur.liveLines.isEmpty) {
      toast(context, 'Nothing to bill yet');
      return;
    }
    if (cur.billed) {
      await showPrintPreview(context, bill: ReceiptData.bill(s, cur), canPrint: CaptainLinkScope.read(context) == null);
      return;
    }
    if (cart.isNotEmpty) {
      final ok = await confirmDialog(context,
          title: 'Request the bill?', body: '$cartCount unsent items are not on it. Send them first if the guest wants them.', ok: 'Request anyway');
      if (!ok || !mounted) return;
    }
    try {
      await CaptainActions.of(context).requestBill(cur);
      if (!mounted) return;
      toast(context, 'Bill requested at the counter · ${s.labelOf(cur)}');
      if (!isTA && cart.isEmpty) Navigator.of(context).pop();
    } on LinkError catch (e) {
      if (mounted) toast(context, e.message, error: true);
    }
  }

  Future<void> _paxTo(TableModel t, Party p, int pax) async {
    try {
      await CaptainActions.of(context).setPax(t, p, pax);
    } on LinkError catch (e) {
      if (mounted) toast(context, e.message, error: true);
    }
  }

  Future<void> editLine(OrderLine l) async {
    final cur = o;
    final e = await askItemEdit(context, l, kot: !cur.noKot);
    if (e == null || !mounted) return;
    await _amend((act) => act.editItem(cur, l, e.line, e.reason), 'Item changed');
  }

  Future<void> cancelLine(OrderLine l) async {
    final cur = o;
    final r = await askCancelItem(context, l, kot: !cur.noKot);
    if (r == null || !mounted) return;
    await _amend((act) => act.cancelItem(cur, l, r.qty, r.reason), 'Cancelled ${r.qty}× ${l.item.name}');
  }

  Future<void> _amend(Future<void> Function(CaptainActions act) change, String done) async {
    try {
      await change(CaptainActions.of(context));
      if (!mounted) return;
      setState(() => openLine = null);
      toast(context, o.noKot ? done : '$done · KOT sent');
    } on LinkError catch (e) {
      if (mounted) toast(context, e.message, error: true);
    }
  }

  void addItems() {
    if (o.billed) {
      toast(context, 'Bill printed · reopen the table first');
      return;
    }
    setState(() {
      adding = true;
      qC.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) focus.requestFocus();
    });
  }

  /// This order's requests the counter hasn't accepted (or turned down).
  List<KotRequest> _held(Store s, Order cur) => [
        for (final r in s.kotRequests)
          if (widget.ref.dineIn ? r.tableId == widget.ref.tableId && r.partyKey == widget.ref.partyKey : cur.id != 0 && r.orderId == cur.id) r
      ];

  Future<void> back() async {
    if (cart.isNotEmpty) {
      final ok = await confirmDialog(context,
          title: 'Discard new items?', body: '$cartCount unsent items will be removed.', ok: 'Discard', okColor: C.red, cancel: 'Keep');
      if (!ok) return;
    }
    if (!mounted) return;
    final cur = o;
    if (adding && (cur.lines.isNotEmpty || _held(StoreScope.read(context), cur).isNotEmpty)) {
      setState(() {
        cart.clear();
        qC.clear();
        adding = false;
      });
      return;
    }
    final name = nameC.text.trim(), phone = phoneC.text.trim();
    if (isTA && cur.id != 0 && (name != cur.customer || phone != cur.phone)) {
      CaptainActions.of(context).updateCustomer(cur, name, phone).catchError((_) {});
    }
    cart.clear();
    Navigator.of(context).pop();
  }

  Future<void> askClear() async {
    final ok = await confirmDialog(context,
        title: 'Clear new items?',
        body: '$cartCount unsent items (${inr(cartTotal)}) will be removed. Items already sent to the kitchen stay on the order.',
        ok: 'Clear items',
        okColor: C.red,
        cancel: 'Keep');
    if (ok) {
      setState(cart.clear);
      if (mounted) toast(context, 'New items cleared');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final res = search(s);
    final qtyBy = <String, int>{};
    for (final l in cart) {
      qtyBy[l.item.id] = (qtyBy[l.item.id] ?? 0) + l.qty;
    }
    final t = isTA ? null : s.table(o.tableId!);
    final p = isTA ? null : s.party(o.tableId!, o.partyKey!);
    final title = isTA ? (o.token.isEmpty ? 'New ${s.nextTaToken}' : o.token) : 'Table ${s.labelOf(o)}';
    final sub = isTA
        ? (o.lines.isEmpty ? 'New order' : '${elapsed(o.at)} · Running · ${inr(o.total)}')
        : '${t!.parties.length > 1 || t.free > 0 ? 'Shared · ${t.free} free' : '${t.seats} seats'} · ${o.lines.isEmpty ? 'New order' : 'Running · ${inr(o.total)}'}';
    final hasQ = q.isNotEmpty;
    final held = _held(s, o);
    final browsing = adding || cart.isNotEmpty || (o.lines.isEmpty && held.isEmpty);

    return PopScope(
      canPop: false,
      onPopInvoked: (didPop) {
        if (!didPop) back();
      },
      child: Scaffold(
        backgroundColor: C.bg,
        body: SafeArea(
          child: Stack(children: [
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    RoundIcon(Icons.arrow_back_ios_new, size: 44, onTap: back),
                    const SizedBox(width: 10),
                    Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(20, w: w6, h: 1.15)),
                      Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(13, c: C.muted)),
                    ])),
                    if (!isTA && p != null)
                      QtyStepper(
                        value: p.pax,
                        size: 34,
                        suffix: ' pax',
                        onDec: p.pax > 1 ? () => _paxTo(t!, p, p.pax - 1) : null,
                        onInc: () => _paxTo(t!, p, p.pax + 1),
                      ),
                    if (isTA) Pill(o.noKot ? 'BILL ONLY' : 'TAKEAWAY',
                        bg: o.noKot ? C.amberTint : C.purpleTint,
                        fg: o.noKot ? C.amberInk : C.purpleInk,
                        weight: w6,
                        pad: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
                  ]),
                  if (isTA) ...[
                    const SizedBox(height: 10),
                    Row(children: [
                      Expanded(child: TextField(controller: nameC, decoration: const InputDecoration(hintText: 'Customer name'))),
                      const SizedBox(width: 8),
                      Expanded(
                          child: TextField(
                              controller: phoneC, keyboardType: TextInputType.phone, decoration: const InputDecoration(hintText: 'Phone'))),
                    ]),
                  ],
                  if (browsing) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: qC,
                      focusNode: focus,
                      autocorrect: false,
                      textInputAction: TextInputAction.done,
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) {
                        if (res.isNotEmpty) {
                          final m = res.first;
                          tap(m);
                          if (!_asks(m) && s.offReason(m) == null) {
                            qC.clear();
                            toast(context, 'Added ${m.name}');
                          }
                          focus.requestFocus();
                        }
                      },
                      style: ts(17),
                      decoration: InputDecoration(
                        hintText: 'Type item name or code',
                        prefixIcon: const Icon(Icons.search),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 14),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: const BorderSide(color: C.line)),
                        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: const BorderSide(color: C.line)),
                        focusedBorder:
                            OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: const BorderSide(color: C.blue, width: 2)),
                        suffixIcon: hasQ ? IconButton(icon: const Icon(Icons.close), onPressed: () => setState(qC.clear)) : null,
                      ),
                    ),
                    if (s.mealPeriods.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      _periodBar(s),
                    ],
                    if (!hasQ) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 40,
                        child: ListView(scrollDirection: Axis.horizontal, children: [
                          for (final c in ['Popular', ..._cats(s)])
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: Material(
                                color: cat == c ? C.ink : Colors.white,
                                borderRadius: BorderRadius.circular(999),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(999),
                                  onTap: () => setState(() {
                                    cat = c;
                                    subCat = null;
                                  }),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 14),
                                    decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(999), border: Border.all(color: cat == c ? C.ink : C.line)),
                                    child: Row(children: [
                                      Dot(color: c == 'Popular' ? C.amber : colorForCategory(c).$1, size: 7),
                                      const SizedBox(width: 6),
                                      Text(c, style: ts(14, w: w5, c: cat == c ? Colors.white : C.ink)),
                                    ]),
                                  ),
                                ),
                              ),
                            ),
                        ]),
                      ),
                      if (cat != 'Popular' && s.subCatsIn(cat).isNotEmpty) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 34,
                          child: ListView(scrollDirection: Axis.horizontal, children: [
                            for (final sc in s.subCatsIn(cat))
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: Material(
                                  color: subCat == sc ? C.ink : Colors.white,
                                  borderRadius: BorderRadius.circular(999),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(999),
                                    onTap: () => setState(() => subCat = subCat == sc ? null : sc),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 12),
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(999),
                                          border: Border.all(color: subCat == sc ? C.ink : C.line)),
                                      child: Text(sc, style: ts(13, w: w5, c: subCat == sc ? Colors.white : C.ink2)),
                                    ),
                                  ),
                                ),
                              ),
                          ]),
                        ),
                      ],
                    ],
                  ],
                ]),
              ),
              Expanded(
                child: ListView(padding: const EdgeInsets.fromLTRB(14, 4, 14, 120), children: [
                  if (!browsing) for (final r in held) HeldCard(r),
                  if (!browsing && o.lines.isNotEmpty) ..._orderItems(),
                  if (browsing) Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Label(hasQ ? '${res.length} match${res.length == 1 ? '' : 'es'} · enter adds top result' : (subCat ?? cat)),
                  ),
                  if (browsing)
                    for (var i = 0; i < res.length; i++) _resultRow(s, res[i], qtyBy[res[i].id] ?? 0, hasQ && i == 0),
                  if (browsing && hasQ && res.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(32),
                      child: Column(children: [
                        Text('No match for “${qC.text}”', style: ts(16, w: w5)),
                        const SizedBox(height: 6),
                        Text('Try a code like 101, or initials like “cap”', style: ts(14, c: C.muted)),
                      ]),
                    ),
                ]),
              ),
            ]),
            Positioned(left: 12, right: 12, bottom: 16, child: _bottomBar()),
          ]),
        ),
      ),
    );
  }

  /// What's already with the kitchen, each item with Edit and Cancel until the bill is printed.
  List<Widget> _orderItems() => [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Row(children: [
            Expanded(child: Label('Ordered · ${o.itemCount} items')),
            Text(inr(o.subtotal), style: ts(14, w: w6)),
          ]),
        ),
        for (var i = 0; i < o.lines.length; i++) _sentRow(i, o.lines[i]),
      ];

  Widget _sentRow(int i, OrderLine l) {
    final gone = l.activeQty == 0;
    final strike = gone ? TextDecoration.lineThrough : null;
    final canChange = !gone && !o.billed;
    final open = canChange && openLine == i;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
          color: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: C.line)),
          child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: canChange ? () => setState(() => openLine = open ? null : i) : null,
              child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${gone ? l.qty : l.activeQty}× ${l.item.name}', style: ts(16, w: w5, c: gone ? C.muted : C.ink, deco: strike)),
            if (l.optText.isNotEmpty) Text(l.optText, style: ts(13, c: C.skyInk, deco: strike)),
            if (l.note.isNotEmpty) Text(l.note, style: ts(13, c: C.amberInk, deco: strike)),
            Wrap(spacing: 8, children: [
              if (!gone) Text(l.state.label, style: ts(12, c: lineStateColors(l.state).$2)),
              if (l.cancelledQty > 0) Text(gone ? 'Cancelled' : '${l.cancelledQty} cancelled', style: ts(12, w: w5, c: C.redInk)),
            ]),
          ])),
          const SizedBox(width: 8),
          Text(inr(l.total), style: ts(15, c: gone ? C.muted : C.ink)),
          if (canChange) ...[const SizedBox(width: 4), Icon(open ? Icons.expand_less : Icons.expand_more, size: 20, color: C.muted)],
        ]),
        if (open) ...[
          const SizedBox(height: 10),
          Row(children: [
            Expanded(child: Btn.outline('Edit', icon: Icons.edit_outlined, height: 44, expand: true, onTap: () => editLine(l))),
            const SizedBox(width: 8),
            Expanded(child: Btn.outline('Cancel', icon: Icons.block, height: 44, expand: true, onTap: () => cancelLine(l))),
          ]),
        ],
      ])))),
    );
  }

  Widget _resultRow(Store s, MenuItem m, int n, bool top) {
    final reason = s.offReason(m);
    final c = colorForCategory(m.cat);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Opacity(
        opacity: reason != null ? .5 : 1,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          decoration: BoxDecoration(
              color: Colors.white, borderRadius: BorderRadius.circular(18), border: Border.all(color: top ? C.blue : C.line, width: top ? 2 : 1)),
          child: Row(children: [
            Expanded(
              child: InkWell(
                onTap: () => tap(m),
                child: Row(children: [
                  Container(
                    width: 46,
                    height: 46,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: c.$2, borderRadius: BorderRadius.circular(14)),
                    child: Text(m.code, style: ts(13, w: w6, c: c.$1)),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Dot(color: m.veg ? C.green : C.red, square: true),
                      const SizedBox(width: 6),
                      Flexible(child: Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(16, w: w5))),
                    ]),
                    Text(
                        '${priceLabel(m)}${priceTags(m).map((t) => ' · $t').join()}${m.customizable ? ' · ${m.variants.isNotEmpty ? '${m.variants.length} sizes' : 'add-ons'}' : ''}${q.isNotEmpty ? ' · ${m.cat}' : ''}',
                        style: ts(13, c: C.muted)),
                  ])),
                ]),
              ),
            ),
            if (reason != null)
              Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Text(reason, style: ts(12, w: w5, c: C.muted)))
            else if (n > 0 && !m.customizable)
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(color: C.blue, borderRadius: BorderRadius.circular(14)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(onPressed: () => dec(m), icon: const Icon(Icons.remove, color: Colors.white)),
                  Text('$n', style: ts(16, w: w6, c: Colors.white)),
                  IconButton(onPressed: () => tap(m), icon: const Icon(Icons.add, color: Colors.white)),
                ]),
              )
            else
              Material(
                color: C.blue,
                borderRadius: BorderRadius.circular(14),
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => tap(m),
                  child: SizedBox(
                    width: 46,
                    height: 46,
                    child: n > 0
                        ? Center(child: Text('+$n', style: ts(14, w: w6, c: Colors.white)))
                        : const Icon(Icons.add, color: Colors.white),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
  }

  Widget _bottomBar() {
    if (cart.isNotEmpty) {
      return Row(children: [
        Material(
          color: Colors.white,
          elevation: 6,
          borderRadius: BorderRadius.circular(22),
          child: InkWell(
            borderRadius: BorderRadius.circular(22),
            onTap: askClear,
            child: const SizedBox(width: 64, height: 64, child: Icon(Icons.delete_outline, color: C.redInk)),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Material(
            color: C.ink,
            elevation: 6,
            borderRadius: BorderRadius.circular(22),
            child: InkWell(
              borderRadius: BorderRadius.circular(22),
              onTap: _cartSheet,
              child: Container(
                height: 64,
                padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                child: Row(children: [
                  CircleAvatar(radius: 16, backgroundColor: C.blue, child: Text('$cartCount', style: ts(13, w: w6, c: Colors.white))),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('New items', style: ts(15, w: w5, c: Colors.white)),
                    Text(inr(cartTotal), style: ts(13, c: const Color(0xFFBDBDBD))),
                  ])),
                  Container(
                    height: 48,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: C.blue, borderRadius: BorderRadius.circular(16)),
                    child: Text(o.noKot ? 'Review' : 'Review · KOT', style: ts(15, w: w5, c: Colors.white)),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ]);
    }
    final s = StoreScope.of(context);
    if ((o.lines.isEmpty && _held(s, o).isEmpty) || (focus.hasFocus && q.isNotEmpty)) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: C.line),
          boxShadow: const [BoxShadow(color: Color(0x24000000), blurRadius: 30, offset: Offset(0, 10))]),
      child: Row(children: [
        Expanded(
            child: Btn.outline(
                o.billed
                    ? 'View bill'
                    : StoreScope.of(context).requestedBills.contains(o.id)
                        ? 'Bill requested'
                        : 'Request bill',
                icon: o.billed ? Icons.receipt_long_outlined : Icons.notifications_active_outlined,
                expand: true,
                onTap: requestBill)),
        if (!adding) ...[
          const SizedBox(width: 8),
          Expanded(child: Btn('+ Add new items', expand: true, onTap: addItems)),
        ],
      ]),
    );
  }

  Future<OrderLine?> _optionSheet(MenuItem m) {
    String? variant = m.variants.isNotEmpty ? m.variants.first.name : null;
    final addons = <String>{};
    int qty = 1;
    final noteC = TextEditingController();
    return showSheet<OrderLine>(
        context,
        (ctx) => StatefulBuilder(builder: (ctx, set) {
              final line = OrderLine(item: m, variant: variant, addons: addons.toList(), qty: qty, note: noteC.text.trim());
              final c = colorForCategory(m.cat);
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    Container(
                      width: 48,
                      height: 48,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(color: c.$2, borderRadius: BorderRadius.circular(14)),
                      child: Text(m.code, style: ts(13, w: w6, c: c.$1)),
                    ),
                    const SizedBox(width: 12),
                    Expanded(child: Text(m.name, style: ts(19, w: w5, h: 1.25))),
                  ]),
                  if (m.variants.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const Label('Size'),
                    const SizedBox(height: 8),
                    // Two to a row, however many sizes: one shared row squeezed names into nothing.
                    LayoutBuilder(builder: (_, cons) {
                      final w = (cons.maxWidth - 8) / 2;
                      return Wrap(spacing: 8, runSpacing: 8, children: [
                        for (final v in m.variants)
                          SizedBox(
                            width: w,
                            child: Material(
                              color: variant == v.name ? Colors.white : C.soft2,
                              borderRadius: BorderRadius.circular(16),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(16),
                                onTap: () => set(() => variant = v.name),
                                child: Container(
                                  constraints: const BoxConstraints(minHeight: 68),
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(
                                          color: variant == v.name ? C.ink : C.line, width: variant == v.name ? 2 : 1)),
                                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                                    Text(v.name, maxLines: 2, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis, style: ts(15, w: w5)),
                                    const SizedBox(height: 2),
                                    Text(inr(v.price), style: ts(13, c: const Color(0xFF6B6B6B))),
                                  ]),
                                ),
                              ),
                            ),
                          ),
                      ]);
                    }),
                  ],
                  if (m.addons.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const Label('Add-ons'),
                    const SizedBox(height: 8),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      for (final a in m.addons)
                        Builder(builder: (_) {
                          final on = addons.contains(a.name);
                          return Material(
                            color: on ? const Color(0xFFEEF6FE) : Colors.white,
                            borderRadius: BorderRadius.circular(999),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(999),
                              onTap: () => set(() => on ? addons.remove(a.name) : addons.add(a.name)),
                              child: Container(
                                height: 44,
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                                decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(999), border: Border.all(color: on ? C.blue : C.line)),
                                child: Row(mainAxisSize: MainAxisSize.min, children: [
                                  Text('${on ? '✓' : '+'} ${a.name} ${inr(a.price)}', style: ts(14, w: w5, c: on ? C.skyInk : C.ink)),
                                ]),
                              ),
                            ),
                          );
                        }),
                    ]),
                  ],
                  if (m.kitchenNotes.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    ..._noteFields(m, noteC, () => set(() {})),
                  ],
                  const SizedBox(height: 20),
                  Row(children: [
                    QtyStepper(value: qty, size: 44, onDec: qty > 1 ? () => set(() => qty--) : null, onInc: () => set(() => qty++)),
                    const SizedBox(width: 10),
                    Expanded(
                        child: Btn(m.openPrice ? 'Next · enter price' : 'Add · ${inr(line.total)}', expand: true, height: 54, fontSize: 16,
                            // The note is read at the tap: typing alone doesn't rebuild the sheet.
                            onTap: () => Navigator.pop(ctx, line..note = noteC.text.trim()))),
                  ]),
                ]),
              );
            }));
  }

  List<Widget> _noteFields(MenuItem m, TextEditingController c, VoidCallback changed) => [
        const Label('Kitchen note'),
        const SizedBox(height: 8),
        NoteChips(presets: m.kitchenNotes, note: c.text, onChanged: (v) {
          c.text = v;
          changed();
        }),
        const SizedBox(height: 8),
        TextField(controller: c, decoration: const InputDecoration(hintText: 'Add kitchen note', fillColor: C.soft2)),
      ];

  /// Asked on every add, so two teas can go to the kitchen made two ways.
  Future<OrderLine?> _noteSheet(MenuItem m) {
    final noteC = TextEditingController();
    var qty = 1;
    return showSheet<OrderLine>(
        context,
        (ctx) => StatefulBuilder(
            builder: (ctx, set) => SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Text(m.name, style: ts(19, w: w5, h: 1.25)),
                    const SizedBox(height: 14),
                    ..._noteFields(m, noteC, () => set(() {})),
                    const SizedBox(height: 20),
                    Row(children: [
                      QtyStepper(value: qty, size: 44, onDec: qty > 1 ? () => set(() => qty--) : null, onInc: () => set(() => qty++)),
                      const SizedBox(width: 10),
                      Expanded(
                          child: Btn(m.openPrice ? 'Next · enter price' : 'Add',
                              expand: true,
                              height: 54,
                              fontSize: 16,
                              onTap: () => Navigator.pop(ctx, OrderLine(item: m, qty: qty, note: noteC.text.trim())))),
                    ]),
                  ]),
                )));
  }

  void _cartSheet() {
    showSheet(
        context,
        (ctx) => ValueListenableBuilder<int>(
            valueListenable: _tick,
            builder: (c, _, __) {
              final s = StoreScope.of(c);
              if (cart.isEmpty) {
                return Padding(
                    padding: const EdgeInsets.all(32), child: Text('No new items', textAlign: TextAlign.center, style: ts(15, c: C.muted)));
              }
              return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                  child: Row(children: [
                    Expanded(child: Text(o.noKot ? 'Bill only · no KOT' : 'New KOT · ${s.labelOf(o)}', style: ts(20, w: w5))),
                    OutlinedButton(
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await askClear();
                      },
                      style: OutlinedButton.styleFrom(foregroundColor: C.redInk, side: const BorderSide(color: Color(0xFFF0D0D2))),
                      child: const Text('Clear all'),
                    ),
                  ]),
                ),
                Flexible(
                  child: ListView(shrinkWrap: true, padding: const EdgeInsets.symmetric(horizontal: 18), children: [
                    for (final l in cart)
                      Container(
                        key: ObjectKey(l),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: C.soft))),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          Row(children: [
                            Expanded(
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(l.item.name, style: ts(16, w: w5)),
                              if (l.optText.isNotEmpty) Text(l.optText, style: ts(13, c: C.skyInk)),
                              Text(inr(l.total), style: ts(13, c: C.muted)),
                            ])),
                            QtyStepper(
                              value: l.qty,
                              size: 38,
                              onDec: () => setState(() {
                                l.qty--;
                                if (l.qty <= 0) cart.remove(l);
                              }),
                              onInc: () {
                                final left = StoreScope.read(context).stockLeft(l.item, cart);
                                if (left != null && left <= 0) {
                                  toast(context, 'No more ${l.item.name} in stock', error: true);
                                  return;
                                }
                                setState(() => l.qty++);
                              },
                            ),
                          ]),
                          const SizedBox(height: 8),
                          _CartNote(l),
                        ]),
                      ),
                  ]),
                ),
                Container(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                  decoration: const BoxDecoration(border: Border(top: BorderSide(color: C.line))),
                  child: Column(children: [
                    Row(children: [
                      Expanded(child: Text('$cartCount items', style: ts(15, c: const Color(0xFF6B6B6B)))),
                      Text(inr(cartTotal), style: ts(15, w: w6)),
                    ]),
                    const SizedBox(height: 12),
                    Row(children: [
                      Btn.outline('Add more', height: 56, onTap: () => Navigator.pop(ctx)),
                      const SizedBox(width: 10),
                      Expanded(
                          child: Btn(o.noKot ? 'Send to counter to bill' : 'Send KOT to kitchen', expand: true, height: 56, fontSize: 16, onTap: () {
                        Navigator.pop(ctx);
                        sendKot();
                      })),
                    ]),
                  ]),
                ),
              ]);
            }));
  }
}

/// Items sent to the counter that aren't on the order.
class HeldCard extends StatelessWidget {
  final KotRequest r;
  const HeldCard(this.r, {super.key});

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: r.rejected ? C.redTint : C.amberTint, borderRadius: BorderRadius.circular(18)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(r.rejected ? 'Not accepted by the counter' : 'Waiting for the counter',
              style: ts(15, w: w6, c: r.rejected ? C.redInk : C.amberInk)),
          const SizedBox(height: 4),
          Text(r.summary, style: ts(14, c: C.ink2)),
        ]),
      );
}

/// Kitchen note for one cart line: the item's preset notes as tap-to-select tiles, plus free text.
class _CartNote extends StatefulWidget {
  final OrderLine line;
  const _CartNote(this.line);
  @override
  State<_CartNote> createState() => _CartNoteState();
}

class _CartNoteState extends State<_CartNote> {
  late final c = TextEditingController(text: widget.line.note);

  @override
  void dispose() {
    c.dispose();
    super.dispose();
  }

  void _set(String v) => setState(() => widget.line.note = v);

  @override
  Widget build(BuildContext context) {
    final presets = widget.line.item.kitchenNotes;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (presets.isNotEmpty) ...[
        NoteChips(presets: presets, note: c.text, onChanged: (v) => _set(c.text = v)),
        const SizedBox(height: 8),
      ],
      TextField(
        controller: c,
        onChanged: _set,
        decoration: const InputDecoration(hintText: 'Add kitchen note', fillColor: C.soft2),
      ),
    ]);
  }
}
