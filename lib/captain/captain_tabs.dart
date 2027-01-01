import 'package:flutter/material.dart';

import '../link/captain_link.dart';
import '../models.dart';
import '../store.dart';
import '../theme.dart';
import '../updater.dart';
import '../widgets/common.dart';
import 'captain_actions.dart';
import 'pair_screen.dart';

enum CaptainTab { tables, orders, takeaway, me }

/// What the captain has to do next about an order, most urgent first.
enum OrderNeed {
  ready('Ready to serve', C.green, C.greenTint, C.greenInk),
  bill('Bill', C.amber, C.amberTint, C.amberInk),
  kitchen('In the kitchen', C.sky, C.skyTint, C.skyInk),
  served('Served', C.faint, C.soft, C.ink2);

  final String label;
  final Color color, tint, ink;
  const OrderNeed(this.label, this.color, this.tint, this.ink);
}

bool billRequested(Store s, Order o) => s.requestedBills.contains(o.id) || s.billRequests.any((r) => r.orderId == o.id);

int _units(Order o, bool Function(LineState st) test) =>
    o.liveLines.where((l) => test(l.state)).fold<int>(0, (a, l) => a + l.activeQty);
int _readyUnits(Order o) => _units(o, (st) => st == LineState.ready);
int _cookingUnits(Order o) => _units(o, (st) => st.index < LineState.ready.index);

OrderNeed needOf(Store s, Order o) {
  if (_readyUnits(o) > 0) return OrderNeed.ready;
  if (o.type == OrderType.dineIn && (o.billed || billRequested(s, o))) return OrderNeed.bill;
  return _cookingUnits(o) > 0 ? OrderNeed.kitchen : OrderNeed.served;
}

/// Open orders a captain can act on. Held bills have left their table and wait
/// at the counter, so they are not a captain's job any more.
List<Order> captainOrders(Store s) =>
    s.activeOrders.where((o) => !o.held && o.type != OrderType.delivery && o.liveLines.isNotEmpty).toList();

/// Orders this captain opened (the server name the POS put on them).
bool isMine(Order o, String captain) => o.server.trim().toLowerCase() == captain.trim().toLowerCase();

class CaptainNavBar extends StatelessWidget {
  final CaptainTab tab;
  final int readyCount, takeawayCount;
  final ValueChanged<CaptainTab> onChanged;
  const CaptainNavBar({super.key, required this.tab, required this.readyCount, required this.takeawayCount, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    NavigationDestination dest(IconData icon, IconData on, String label, {int count = 0, Color color = C.ink2}) {
      Widget badge(Widget child) => Badge(isLabelVisible: count > 0, label: Text('$count'), backgroundColor: color, child: child);
      return NavigationDestination(icon: badge(Icon(icon, color: C.ink2)), selectedIcon: badge(Icon(on, color: Colors.white)), label: label);
    }

    return DecoratedBox(
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: C.line))),
      child: NavigationBarTheme(
        data: NavigationBarThemeData(
            labelTextStyle: WidgetStateProperty.resolveWith((st) =>
                st.contains(WidgetState.selected) ? ts(12, w: w6) : ts(12, w: w5, c: C.ink2))),
        child: NavigationBar(
          height: 68,
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          indicatorColor: C.ink,
          selectedIndex: tab.index,
          onDestinationSelected: (i) => onChanged(CaptainTab.values[i]),
          destinations: [
            dest(Icons.table_restaurant_outlined, Icons.table_restaurant, 'Tables'),
            dest(Icons.receipt_long_outlined, Icons.receipt_long, 'My orders', count: readyCount, color: C.green),
            dest(Icons.shopping_bag_outlined, Icons.shopping_bag, 'Takeaway', count: takeawayCount, color: C.purple),
            dest(Icons.person_outline, Icons.person, 'Me'),
          ],
        ),
      ),
    );
  }
}

/// The captain's own open orders, grouped by what needs doing. Other captains'
/// orders are one tap away under "Everyone": taking an order never hides it.
class CaptainOrdersTab extends StatefulWidget {
  final bool everyone;
  final ValueChanged<bool> onEveryone;
  final ValueChanged<Order> onOpen, onRequestBill;
  const CaptainOrdersTab(
      {super.key, required this.everyone, required this.onEveryone, required this.onOpen, required this.onRequestBill});

  @override
  State<CaptainOrdersTab> createState() => _CaptainOrdersTabState();
}

class _CaptainOrdersTabState extends State<CaptainOrdersTab> {
  /// Ids of the orders folded down to their header.
  final _collapsed = <int>{};

  @override
  Widget build(BuildContext context) {
    final everyone = widget.everyone;
    final s = StoreScope.of(context);
    final me = CaptainActions.of(context).name;
    final all = captainOrders(s);
    final mine = all.where((o) => isMine(o, me)).toList();
    final shown = everyone ? all : mine;
    final groups = <OrderNeed, List<Order>>{};
    for (final o in shown) {
      (groups[needOf(s, o)] ??= []).add(o);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
        child: Seg<bool>(
            expand: true,
            items: [(false, 'Mine · ${mine.length}'), (true, 'Everyone · ${all.length}')],
            value: everyone,
            onChanged: widget.onEveryone),
      ),
      Expanded(
        child: shown.isEmpty
            ? Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.receipt_long_outlined, size: 40, color: C.faint),
                const SizedBox(height: 10),
                Text(everyone ? 'No open orders' : 'You have no open orders', style: ts(16, w: w5)),
                const SizedBox(height: 4),
                Text('Orders show here once a KOT is sent', style: ts(14, c: C.muted)),
              ]))
            : ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 24), children: [
                for (final need in OrderNeed.values)
                  if (groups[need] case final list?) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
                      child: Row(children: [
                        Dot(color: need.color),
                        const SizedBox(width: 8),
                        Text('${need.label} · ${list.length}', style: ts(14, w: w6, c: C.ink2)),
                      ]),
                    ),
                    for (final o in list) _card(s, o),
                  ],
              ]),
      ),
    ]);
  }

  Widget _card(Store s, Order o) {
    final dineIn = o.type == OrderType.dineIn;
    final open = !_collapsed.contains(o.id);
    final status = o.isPaid
        ? 'Paid'
        : o.billed
            ? 'Bill printed'
            : billRequested(s, o)
                ? 'Bill requested'
                : null;
    final (modeBg, modeFg) = typeTint(o.type);
    // One block per kitchen ticket, in the order they were sent.
    final kots = <int?, List<OrderLine>>{};
    for (final l in o.liveLines) {
      (kots[l.kotNo] ??= []).add(l);
    }
    return Padding(
      key: ValueKey(o.id),
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: C.line)),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Semantics(
            button: true,
            expanded: open,
            child: InkWell(
              onTap: () => setState(() => open ? _collapsed.add(o.id) : _collapsed.remove(o.id)),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 14, 10, 14),
                child: Row(children: [
                  Expanded(
                      child: Text(dineIn ? 'Table ${s.labelOf(o)}' : o.token,
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(18, w: w6))),
                  const SizedBox(width: 8),
                  Text('#${o.id}', style: ts(15, w: w5, c: C.ink2)),
                  const SizedBox(width: 8),
                  Pill(o.type.label, bg: modeBg, fg: modeFg, size: 13),
                  const SizedBox(width: 4),
                  Icon(open ? Icons.expand_less : Icons.expand_more, color: C.ink2),
                ]),
              ),
            ),
          ),
          if (open) ...[
            const Divider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Expanded(
                    child: Text(
                        [
                          if (dineIn) '${o.pax} pax' else if (o.customer.isNotEmpty) o.customer,
                          elapsed(o.at),
                          if (widget.everyone && o.server.isNotEmpty) o.server,
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ts(13, c: C.ink2)),
                  ),
                  const SizedBox(width: 8),
                  Text(inr(o.total), style: ts(16, w: w6)),
                ]),
                for (final MapEntry(key: no, value: lines) in kots.entries) _kot(s, no, lines),
                if (status != null) ...[
                  const SizedBox(height: 12),
                  Align(alignment: Alignment.centerLeft, child: Pill(status, bg: C.amberTint, fg: C.amberInk, size: 13)),
                ],
                const SizedBox(height: 12),
                Row(children: [
                  if (dineIn && status == null) ...[
                    Expanded(child: Btn.outline('Request bill', height: 48, fontSize: 14, expand: true, onTap: () => widget.onRequestBill(o))),
                    const SizedBox(width: 8),
                  ],
                  Expanded(child: Btn('Open order', height: 48, fontSize: 14, expand: true, onTap: () => widget.onOpen(o))),
                ]),
              ]),
            ),
          ],
        ]),
      ),
    );
  }

  Widget _kot(Store s, int? no, List<OrderLine> lines) {
    final group = s.kotGroup(lines.first.kotGroup)?.name;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('${no == null ? 'No KOT' : 'KOT #$no'}${group == null ? '' : ' · $group'}', style: ts(13, w: w6, c: C.ink2)),
        for (final l in lines)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 34, child: Text('${l.activeQty}×', style: ts(15, w: w6))),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(l.item.name, style: ts(15)),
                  if (l.optText.isNotEmpty) Text(l.optText, style: ts(13, c: C.skyInk)),
                  if (l.note.isNotEmpty) Text(l.note, style: ts(13, c: C.ink2)),
                  if (l.cancelledQty > 0) Text('${l.cancelledQty} cancelled', style: ts(13, c: C.redInk)),
                ]),
              ),
              const SizedBox(width: 8),
              Pill(l.state.label, bg: lineStateColors(l.state).$1, fg: lineStateColors(l.state).$2),
            ]),
          ),
      ]),
    );
  }
}

/// Who is signed in, what they have open, and this phone's settings.
class CaptainMeTab extends StatelessWidget {
  const CaptainMeTab({super.key});

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final link = CaptainLinkScope.maybeOf(context);
    final me = CaptainActions.of(context).name;
    final mine = captainOrders(s).where((o) => isMine(o, me)).toList();
    final dineIn = mine.where((o) => o.type == OrderType.dineIn);

    Widget stat(String value, String label) => Expanded(
            child: Column(children: [
          FittedBox(child: Text(value, style: ts(22, w: w6))),
          const SizedBox(height: 2),
          Text(label, style: ts(13, c: C.muted)),
        ]));
    Widget row(IconData icon, String title, String sub, VoidCallback onTap, {Color color = C.ink}) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Material(
            color: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: C.line)),
            clipBehavior: Clip.antiAlias,
            child: ListTile(
              onTap: onTap,
              minTileHeight: 64,
              leading: Icon(icon, color: color),
              title: Text(title, style: ts(16, w: w5)),
              subtitle: Text(sub, style: ts(13, c: C.muted)),
              trailing: const Icon(Icons.chevron_right, color: C.faint),
            ),
          ),
        );

    return ListView(padding: const EdgeInsets.fromLTRB(18, 0, 18, 24), children: [
      Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(me, style: ts(20, w: w6)),
          Text('Captain${s.outletName.isEmpty ? '' : ' · ${s.outletName}'}', style: ts(14, c: C.muted)),
          const SizedBox(height: 18),
          const Label('My open orders'),
          const SizedBox(height: 10),
          Row(children: [
            stat('${mine.length}', 'Orders'),
            stat('${dineIn.fold<int>(0, (a, o) => a + o.pax)}', 'Guests'),
            stat(inr(mine.fold<double>(0, (a, o) => a + o.total)), 'Value'),
          ]),
        ]),
      ),
      const SizedBox(height: 14),
      if (link != null)
        row(link.online ? Icons.wifi : Icons.wifi_off, 'Main POS', link.online ? 'Connected' : 'Not connected',
            () => showConnectionSheet(context),
            color: link.online ? C.greenInk : C.redInk),
      if (Updater.supported) row(Icons.system_update, 'App update', 'Check for a new version', () => showUpdateSheet(context)),
      if (link == null)
        // pop, not maybePop: on this tab the back button means "go to Tables".
        row(Icons.logout, 'Exit captain', 'Back to the launcher', () => Navigator.of(context, rootNavigator: true).pop()),
    ]);
  }
}
