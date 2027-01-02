import 'dart:async';
import 'package:flutter/material.dart' hide Thumb;
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';
import '../models.dart';
import '../store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/keys.dart';
import '../widgets/receipt.dart';
import 'dialogs.dart';
import 'item_amend.dart';
import 'payment.dart';

/// [Store.orderDrafts] key of the order screen opened on [target].
String orderDraftKey(Order? target, bool fastBilling, [bool billOnly = false]) =>
    target != null ? 'order:${target.id}' : (billOnly ? 'bill' : fastBilling ? 'fast' : 'new');

class OrderTakingScreen extends StatefulWidget {
  final Order? target;
  final VoidCallback? onDone;
  /// Which order type to open on when there's no [target] to resume — e.g.
  /// jumping straight into a takeaway sale from "Fast billing" instead of
  /// landing on dine-in and having to switch.
  final OrderType startType;
  /// Opened from Fast billing (counter sale, often back-filling bills): the parcel charge starts at
  /// ₹0 instead of the automatic ₹5 per item; staff type one only if wanted.
  final bool fastBilling;
  /// Counter billing with no KOT: takeaway only, paid and printed straight away.
  final bool billOnly;
  const OrderTakingScreen(
      {super.key, this.target, this.onDone, this.startType = OrderType.dineIn, this.fastBilling = false, this.billOnly = false});
  @override
  State<OrderTakingScreen> createState() => _OrderTakingState();
}

class _OrderTakingState extends State<OrderTakingScreen> {
  String? cat;
  String? subCat;
  String query = '';
  bool vegOnly = false;
  /// Meal-period filter: null = follow the clock, '' = all day, otherwise a period id.
  String? periodSel;
  Timer? _clock;
  late OrderType type = widget.startType;
  String? tableId, partyKey;
  bool tableError = false;
  Order? existing;
  bool _sheetOpen = false;
  final nameC = TextEditingController(), phoneC = TextEditingController(), addrC = TextEditingController();
  // Delivery defaults: shown pre-filled, and wiped the moment a field is tapped so staff
  // type straight over them instead of deleting first.
  static const _defName = 'Swiggy', _defAddr = 'Swiggy', _defPhone = '0000000000';
  late final nameF = _clearOnFocus(nameC, _defName),
      phoneF = _clearOnFocus(phoneC, _defPhone),
      addrF = _clearOnFocus(addrC, _defAddr);
  // Takeaway parcel charge: ₹5 per item (not per unit) by default, none for MRP or Extra items,
  // and the total is what staff can edit.
  static const _parcelPerItem = 5.0;
  final parcelC = TextEditingController();
  bool _parcelEdited = false;
  double get _parcelAuto {
    final prior = existing?.liveLines ?? const <OrderLine>[];
    return _parcelPerItem * {for (final l in [...prior, ...cart]) if (l.qty > 0 && !l.item.noParcel) l.item.id}.length;
  }

  double get _parcelAmount => type != OrderType.takeaway
      ? 0
      : _parcelEdited
          ? (double.tryParse(parcelC.text.trim()) ?? 0)
          : _parcelAuto;
  double? get _parcelOverride => type == OrderType.takeaway && _parcelEdited ? _parcelAmount : null;
  final searchC = TextEditingController();
  final searchF = FocusNode(debugLabel: 'menu search');
  final cart = <OrderLine>[];
  final _tick = ValueNotifier(0);
  final _menuScroll = ScrollController();
  // Section headers of the open category's sub-categories, for the jump chips.
  final _subKeys = <String, GlobalKey>{};
  static const _subBarH = 56.0;

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _tick.value++;
    _saveDraft();
  }

  late final Store _store = StoreScope.read(context);
  /// Which [Store.orderDrafts] entry this screen is editing.
  late String _draftKey = orderDraftKey(widget.target, widget.fastBilling, widget.billOnly);
  bool get _noKot => widget.billOnly || (widget.target?.noKot ?? false);

  void _saveDraft() => _store.saveDraft(
      _draftKey,
      cart.isEmpty
          ? null
          : OrderDraft(
              type: type,
              tableId: tableId,
              partyKey: partyKey,
              attached: existing != null,
              customer: nameC.text,
              phone: phoneC.text,
              address: addrC.text,
              parcel: _parcelEdited ? parcelC.text : null,
              lines: [...cart]));

  /// Brings back what was left unsent on this screen.
  void _restoreDraft() {
    var d = _store.orderDrafts[_draftKey];
    // Items picked for a table on "New order", then reopened from Tables: same cart.
    final t = widget.target;
    final fresh = _store.orderDrafts['new'];
    if (d == null &&
        t?.type == OrderType.dineIn &&
        fresh?.type == OrderType.dineIn &&
        fresh?.tableId == t?.tableId &&
        fresh?.partyKey == t?.partyKey) {
      d = fresh;
      _store.saveDraft('new', null);
      _store.saveDraft(_draftKey, d);
    }
    if (d == null) return;
    type = d.type;
    // The table may have been cleared since; keep the items and ask again.
    final seated = d.tableId != null && d.partyKey != null && _store.party(d.tableId!, d.partyKey!) != null;
    tableId = seated ? d.tableId : null;
    partyKey = seated ? d.partyKey : null;
    if (!d.attached) existing = null;
    nameC.text = d.customer;
    phoneC.text = d.phone;
    addrC.text = d.address;
    _parcelEdited = d.parcel != null;
    parcelC.text = d.parcel ?? '';
    cart.addAll(d.lines);
  }

  @override
  void initState() {
    super.initState();
    // Re-evaluate the running meal period as the clock moves.
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
    final t = widget.target;
    if (t == null && widget.fastBilling) _parcelEdited = true;
    if (t != null) {
      type = t.type;
      if (t.type == OrderType.dineIn) {
        tableId = t.tableId;
        partyKey = t.partyKey;
      } else {
        existing = t;
        if (t.parcelOverride != null) {
          _parcelEdited = true;
          parcelC.text = t.parcelOverride!.toStringAsFixed(0);
        }
        nameC.text = t.customer;
        phoneC.text = t.phone;
        addrC.text = t.address;
      }
    }
    _restoreDraft();
    for (final c in [nameC, phoneC, addrC]) {
      c.addListener(_saveDraft);
    }
  }

  FocusNode _clearOnFocus(TextEditingController c, String def) {
    final f = FocusNode();
    f.addListener(() {
      if (f.hasFocus && c.text == def) c.clear();
    });
    return f;
  }

  /// Most delivery orders come through Swiggy, so switching to Delivery
  /// prefills the required name/address fields with it instead of leaving
  /// staff to type it every time — still editable for the rare non-Swiggy order.
  void _switchType(OrderType t) {
    if (_noKot) return;
    type = t;
    existing = null;
    if (t == OrderType.delivery) {
      if (nameC.text.trim().isEmpty) nameC.text = _defName;
      if (addrC.text.trim().isEmpty) addrC.text = _defAddr;
      if (phoneC.text.trim().isEmpty) phoneC.text = _defPhone;
    }
  }

  @override
  void dispose() {
    nameC.dispose();
    phoneC.dispose();
    addrC.dispose();
    parcelC.dispose();
    nameF.dispose();
    phoneF.dispose();
    addrF.dispose();
    searchC.dispose();
    searchF.dispose();
    _menuScroll.dispose();
    _clock?.cancel();
    _tick.dispose();
    super.dispose();
  }

  Future<void> add(MenuItem m) async {
    final s = StoreScope.read(context);
    if (s.offReason(m) != null) return;
    final left = s.stockLeft(m, cart);
    if (left != null && left <= 0) {
      toast(context, 'No more ${m.name} in stock', error: true);
      return;
    }
    var l = m.customizable ? await showCustomizeDialog(context, m) : OrderLine(item: m);
    if (l == null || !mounted) return;
    if (m.openPrice) {
      l = await askOpenPrice(context, l);
      if (l == null || !mounted) return;
    }
    // Stock may have moved while a dialog was open; never take more than is left.
    final room = s.stockLeft(m, cart);
    if (room != null && l.qty > room) {
      if (room <= 0) return;
      l.qty = room;
      toast(context, 'Only $room ${m.name} left', error: true);
    }
    final line = l;
    setState(() => _merge(line));
  }

  /// One more of [l] if stock allows, else says so. Used by the + button and the + key.
  void _incLine(Store s, OrderLine l) {
    final left = s.stockLeft(l.item, cart);
    if (left != null && left <= 0) {
      toast(context, 'No more ${l.item.name} in stock', error: true);
      return;
    }
    setState(() => l.qty++);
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

  Future<void> editLine(OrderLine l) async {
    // Same gate as changing prices at billing.
    final editPrice = StoreScope.read(context).can('discount.apply');
    final r = l.item.customizable
        ? await showCustomizeDialog(context, l.item, initial: l, editPrice: editPrice)
        : await showNoteDialog(context, l, editPrice: editPrice);
    if (r != null) {
      setState(() {
        final i = cart.indexOf(l);
        if (i >= 0) cart[i] = r;
      });
    }
  }

  Future<void> pickTable() async {
    final r = await showTablePicker(context);
    if (r != null) {
      setState(() {
        tableId = r.$1;
        partyKey = r.$2;
        tableError = false;
      });
    }
  }

  /// Sends the cart to the kitchen. With [payNow] (takeaway only, optional)
  /// the full amount is collected first, then the KOTs and a paid invoice print;
  /// the order stays open until it's handed over.
  Future<void> confirm({bool payNow = false}) async {
    final s = StoreScope.read(context);
    if (cart.isEmpty) return;
    final noKot = _noKot;
    if (noKot) payNow = false;
    Order o;
    if (type == OrderType.dineIn) {
      final p = tableId == null || partyKey == null ? null : s.party(tableId!, partyKey!);
      if (p == null) {
        setState(() => tableError = true);
        pickTable();
        return;
      }
      o = s.ensurePartyOrder(s.table(tableId!), p);
      if (o.billed) {
        toast(context, 'Bill already printed · reopen ${s.labelOf(o)} from Tables first');
        return;
      }
    } else {
      if (type == OrderType.delivery && (phoneC.text.trim().isEmpty || addrC.text.trim().isEmpty)) {
        toast(context, 'Add phone and address for delivery');
        return;
      }
      o = existing ?? s.draft(type);
      if (existing == null && noKot) {
        o.noKot = true;
      } else if (existing == null && widget.fastBilling && type == OrderType.takeaway) {
        o.fastBilled = true;
      }
      if (o.billed) {
        toast(context, o.isPaid ? 'Already paid · start a new takeaway order' : 'Bill already printed · reopen it first', error: true);
        return;
      }
    }

    List<Payment>? pays;
    if (payNow) {
      // What the invoice will total: anything already on the order plus this cart.
      final whole = Order(id: 0, type: type)
        ..parcelRate = type == OrderType.takeaway ? _parcelPerItem : 0
        ..parcelPerItem = true
        ..parcelOverride = _parcelOverride
        ..lines.addAll([for (final l in [...o.liveLines, ...cart]) l.copy()]);
      pays = await showPaymentDialog(context,
          title: 'Take payment · ${nameC.text.trim().isEmpty ? type.label : nameC.text.trim()}',
          subtitle: '${whole.itemCount} items · the order stays open until it\'s handed over',
          total: whole.total);
      if (pays == null || !mounted) return;
    }

    if (type != OrderType.dineIn) {
      o
        ..customer = nameC.text.trim()
        ..phone = phoneC.text.trim() == _defPhone ? '' : phoneC.text.trim()
        ..address = addrC.text.trim()
        ..parcelRate = type == OrderType.takeaway ? _parcelPerItem : 0
        ..parcelPerItem = true
        ..parcelOverride = _parcelOverride;
    }
    final List<Kot> ks;
    if (noKot) {
      s.addWithoutKot(o, cart);
      ks = const [];
    } else {
      ks = s.sendKot(o, cart);
    }
    final kotData = [for (final k in ks) ReceiptData.kot(s, o, k)];
    // Takeaway hands the guest a bill with the order: paid invoice if they paid
    // now, otherwise the unpaid bill (it then waits on the Payments page).
    final billNo = pays != null
        ? s.prepay(o, pays)
        : (!noKot && type == OrderType.takeaway && s.printLayout.takeawayBillWithKot ? s.printBill(o) : null);
    if (_sheetOpen) Navigator.of(context).pop();
    setState(() {
      cart.clear();
      existing = null;
      tableId = null;
      partyKey = null;
      nameC.clear();
      phoneC.clear();
      addrC.clear();
    });
    // Sent from "Add items": the screen is a new order again, so show any cart left there.
    final base = orderDraftKey(null, widget.fastBilling, widget.billOnly);
    if (_draftKey != base) {
      _draftKey = base;
      if (_store.orderDrafts.containsKey(base)) setState(_restoreDraft);
    }
    widget.onDone?.call();
    // Nothing for the kitchen, so go straight to taking the money; cancelling leaves it under Orders.
    if (noKot) {
      if (mounted) await settleFlow(context, o);
      return;
    }
    final kotsOk = await printKotsWithToast(context, s, kotData);
    if (billNo == null || !mounted) return;
    try {
      await printReceipt(s, ReceiptData.bill(s, o, no: billNo));
      // Keep a KOT failure on screen rather than covering it with good news.
      if (kotsOk && mounted) {
        toast(context, 'KOT and ${pays != null ? 'paid invoice' : 'bill'} $billNo printed · ${s.labelOf(o)}');
      }
    } catch (e) {
      if (mounted) {
        toast(context, '${pays != null ? 'Paid · invoice' : 'Bill'} $billNo not printed · $e · reprint it from Orders', error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    return KeyScope(autofocus: true, keys: _keys(s), child: _layout(s));
  }

  // ---------------- keyboard ----------------
  List<Hotkey> _keys(Store s) {
    void setType(OrderType t) => setState(() => _switchType(t));
    void bump(int d) {
      if (cart.isEmpty) return;
      final l = cart.last;
      if (d > 0) {
        _incLine(s, l);
        return;
      }
      setState(() {
        l.qty += d;
        if (l.qty <= 0) cart.removeLast();
      });
    }

    void stepCat(int d) {
      final all = <String?>[null, ...s.categories];
      final i = all.indexOf(cat);
      setState(() {
        cat = all[(i + d) % all.length];
        subCat = null;
      });
    }

    Future<void> clearCart() async {
      if (cart.isEmpty) return;
      final ok = await confirmDialog(context,
          title: 'Clear the cart?', body: '${cart.length} unsent items will be removed.', ok: 'Clear', okColor: C.red);
      if (ok) setState(cart.clear);
    }

    return [
      Hotkey(const CharacterActivator('/'), searchF.requestFocus),
      Hotkey(const SingleActivator(LogicalKeyboardKey.keyF, control: true), searchF.requestFocus),
      Hotkey(const SingleActivator(LogicalKeyboardKey.digit1, alt: true), () => setType(OrderType.dineIn)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.digit2, alt: true), () => setType(OrderType.takeaway)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.digit3, alt: true), () => setType(OrderType.delivery)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.keyT, control: true), pickTable, when: () => type == OrderType.dineIn),
      Hotkey(const SingleActivator(LogicalKeyboardKey.pageDown), () => stepCat(1)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.pageUp), () => stepCat(-1)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.keyV, alt: true), () => setState(() => vegOnly = !vegOnly)),
      Hotkey(const CharacterActivator('+'), () => bump(1)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.numpadAdd), () => bump(1)),
      Hotkey(const CharacterActivator('-'), () => bump(-1)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.numpadSubtract), () => bump(-1)),
      Hotkey(const SingleActivator(LogicalKeyboardKey.delete), () => bump(-(cart.isEmpty ? 0 : cart.last.qty))),
      Hotkey(const SingleActivator(LogicalKeyboardKey.delete, control: true), clearCart),
      Hotkey(const SingleActivator(LogicalKeyboardKey.enter, control: true), () => confirm(), when: () => cart.isNotEmpty),
      Hotkey(const SingleActivator(LogicalKeyboardKey.enter, control: true, shift: true), () => confirm(payNow: true),
          when: () => cart.isNotEmpty && type == OrderType.takeaway),
    ];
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

  int _count(Store s, String? c) {
    final p = _period(s);
    return (c == null ? s.menu : s.itemsIn(c)).where((m) => s.itemInPeriod(m, p)).length;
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
                padding: const EdgeInsets.symmetric(horizontal: 16),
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
          cat = null;
          subCat = null;
        });
    return SizedBox(
      height: 40,
      child: ListView(scrollDirection: Axis.horizontal, children: [
        for (final p in s.mealPeriods)
          chip(p.name, p.range, sel?.id == p.id, () => pick(p.id == now?.id ? null : p.id)),
        chip('All day', null, sel == null, () => pick('')),
      ]),
    );
  }

  List<MenuItem> _matches(Store s) {
    final q = query.trim().toLowerCase();
    final p = _period(s);
    return s.menuAz
        .where((m) =>
            s.itemInPeriod(m, p) &&
            (cat == null || m.cat == cat) &&
            (subCat == null || m.subCat == subCat) &&
            (!vegOnly || m.veg) &&
            (q.isEmpty || m.name.toLowerCase().contains(q) || m.code.startsWith(q)))
        .toList();
  }

  /// Search field with an autocomplete list of matching item names (A–Z; code / prefix matches first).
  Widget _searchBox(Store s) {
    List<MenuItem> options(String raw) {
      final q = raw.trim().toLowerCase();
      if (q.isEmpty) return const [];
      final p = _period(s);
      int rank(MenuItem m) {
        final n = m.name.toLowerCase();
        if (m.code.toLowerCase() == q) return 0;
        if (n.startsWith(q)) return 1;
        if (n.split(RegExp(r'\s+')).any((w) => w.startsWith(q))) return 2;
        return 3;
      }

      return [
        for (final m in s.menuAz)
          if (s.itemInPeriod(m, p) &&
              (!vegOnly || m.veg) &&
              (m.name.toLowerCase().contains(q) || m.code.startsWith(q)))
            m
      ]
        ..sort((a, b) => rank(a) - rank(b));
    }

    return RawAutocomplete<MenuItem>(
      textEditingController: searchC,
      focusNode: searchF,
      displayStringForOption: (m) => m.name,
      optionsBuilder: (v) => options(v.text),
      onSelected: (m) async {
        if (s.offReason(m) != null) {
          toast(context, '${m.name} is not available', error: true);
          return;
        }
        await add(m);
        if (!mounted) return;
        setState(() {
          query = '';
          searchC.clear();
        });
        searchF.requestFocus();
      },
      fieldViewBuilder: (context, controller, focusNode, onSubmit) => TextField(
        controller: controller,
        focusNode: focusNode,
        onChanged: (v) => setState(() => query = v),
        onSubmitted: (_) => _addTopMatch(s),
        decoration: InputDecoration(
            hintText: hasKeyboard ? 'Search items or code   /' : 'Search items or code',
            prefixIcon: const Icon(Icons.search, size: 20)),
      ),
      optionsViewBuilder: (context, onSelected, opts) => Align(
        alignment: Alignment.topLeft,
        child: Material(
          elevation: 6,
          borderRadius: BorderRadius.circular(10),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360, maxHeight: 320),
            child: ListView.builder(
              padding: EdgeInsets.zero,
              shrinkWrap: true,
              itemCount: opts.length,
              itemBuilder: (c, i) {
                final m = opts.elementAt(i);
                final hi = AutocompleteHighlightedOption.of(c) == i;
                final off = s.offReason(m) != null;
                return InkWell(
                  onTap: () => onSelected(m),
                  child: Container(
                    color: hi ? C.soft2 : null,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(children: [
                      Expanded(
                          child: Text(m.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(14, w: w5, c: off ? C.muted : C.ink))),
                      Text(m.code, style: ts(12, c: C.muted)),
                    ]),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// Enter in the search box: add the best match (an exact item code wins),
  /// then clear the box so the next code can be typed straight away.
  Future<void> _addTopMatch(Store s) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return;
    final found = _matches(s).where((m) => s.offReason(m) == null).toList();
    if (found.isEmpty) {
      toast(context, 'No item matches "$q"', error: true);
      searchF.requestFocus();
      return;
    }
    final exact = found.where((m) => m.code.toLowerCase() == q);
    await add(exact.isNotEmpty ? exact.first : found.first);
    if (!mounted) return;
    setState(() {
      query = '';
      searchC.clear();
    });
    searchF.requestFocus();
  }

  Widget _layout(Store s) {
    return LayoutBuilder(builder: (c, cons) {
      final wide = cons.maxWidth >= 980;
      if (wide) {
        return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(child: _menu(s, true)),
          const SizedBox(width: 20),
          SizedBox(width: 390, child: _cartPanel(s)),
        ]);
      }
      return Stack(children: [
        Positioned.fill(child: _menu(s, false)),
        if (cart.isNotEmpty) Positioned(left: 0, right: 0, bottom: 8, child: _cartBar()),
      ]);
    });
  }

  // ---------------- menu ----------------
  Widget _menu(Store s, bool wide) {
    final items = _matches(s);
    final qtyBy = <String, int>{};
    for (final l in cart) {
      qtyBy[l.item.id] = (qtyBy[l.item.id] ?? 0) + l.qty;
    }
    final subs = _subsWithItems(s, items);
    return CustomScrollView(controller: _menuScroll, slivers: [
      SliverToBoxAdapter(
        child: Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
          Text('Menu', style: ts(22, w: w5)),
          SizedBox(width: 280, child: _searchBox(s)),
          FilterChip(
            label: const Text('Veg only'),
            selected: vegOnly,
            onSelected: (v) => setState(() => vegOnly = v),
            avatar: const Dot(color: C.green, square: true),
          ),
          Text('Long-press an item or category to turn it off', style: ts(12, c: C.muted)),
        ]),
      ),
      const SliverToBoxAdapter(child: SizedBox(height: 16)),
      if (s.mealPeriods.isNotEmpty) ...[
        SliverToBoxAdapter(child: _periodBar(s)),
        const SliverToBoxAdapter(child: SizedBox(height: 12)),
      ],
      if (cat == null)
        SliverGrid(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 200, mainAxisExtent: 104, crossAxisSpacing: 12, mainAxisSpacing: 12),
          delegate: SliverChildListDelegate([_catTile(s, null), for (final c in _cats(s)) _catTile(s, c)]),
        )
      else
        // A category is open: shrink the tiles to a slim strip so the items get the space.
        SliverToBoxAdapter(
          child: SizedBox(
            height: 46,
            child: ListView(scrollDirection: Axis.horizontal, children: [
              _catChip(s, null),
              for (final c in _cats(s)) _catChip(s, c),
            ]),
          ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 18, 4, 12),
          child: Row(children: [
            Text(cat ?? 'All items', style: ts(18, w: w5)),
            const SizedBox(width: 8),
            Text('${items.length}', style: ts(14, c: C.muted)),
          ]),
        ),
      ),
      if (subs.isNotEmpty)
        SliverPersistentHeader(pinned: true, delegate: _PinnedBar(_subBarH, _subBar(items, subs))),
      ..._itemSlivers(s, items, qtyBy),
      if (items.isEmpty)
        SliverToBoxAdapter(
            child: Padding(
                padding: const EdgeInsets.all(40), child: Center(child: Text('No items match', style: ts(14, c: C.muted))))),
      SliverToBoxAdapter(child: SizedBox(height: wide ? 12 : 96)),
    ]);
  }

  /// Items as one grid, or — inside a category that has sub-categories — as groups, each under
  /// its sub-category name (items without one come first, unlabelled).
  List<Widget> _itemSlivers(Store s, List<MenuItem> items, Map<String, int> qtyBy) {
    SliverGrid grid(List<MenuItem> list) => SliverGrid(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 250, mainAxisExtent: 204, crossAxisSpacing: 12, mainAxisSpacing: 12),
          delegate: SliverChildBuilderDelegate((c, i) => _itemCard(s, list[i], qtyBy[list[i].id] ?? 0), childCount: list.length),
        );
    if (cat == null || s.subCatsIn(cat!).isEmpty) return [grid(items)];
    final out = <Widget>[];
    final loose = items.where((m) => m.subCat.isEmpty).toList();
    if (loose.isNotEmpty) out.add(grid(loose));
    for (final sc in _subsWithItems(s, items)) {
      final list = items.where((m) => m.subCat == sc).toList();
      out.add(SliverToBoxAdapter(
        child: Padding(
          key: _subKeys.putIfAbsent(sc, GlobalKey.new),
          padding: const EdgeInsets.fromLTRB(4, 20, 4, 10),
          child: Row(children: [
            Text(sc, style: ts(15, w: w6, c: C.ink2)),
            const SizedBox(width: 8),
            Text('${list.length}', style: ts(13, c: C.muted)),
            const SizedBox(width: 12),
            const Expanded(child: Divider(height: 1, color: C.line)),
          ]),
        ),
      ));
      out.add(grid(list));
    }
    return out;
  }

  /// Sub-categories of the open category that have items on screen, in section order.
  List<String> _subsWithItems(Store s, List<MenuItem> items) {
    if (cat == null) return const [];
    final shown = {for (final m in items) m.subCat};
    return [for (final sc in s.subCatsIn(cat!)) if (shown.contains(sc)) sc]
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  /// Scrolls the menu so [sc]'s section header sits just under the pinned chip bar.
  void _jumpToSub(String sc) {
    final ro = _subKeys[sc]?.currentContext?.findRenderObject();
    if (ro == null || !_menuScroll.hasClients) return;
    final p = _menuScroll.position;
    final to = (RenderAbstractViewport.of(ro).getOffsetToReveal(ro, 0).offset - _subBarH)
        .clamp(p.minScrollExtent, p.maxScrollExtent);
    _menuScroll.animateTo(to, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
  }

  Widget _subBar(List<MenuItem> items, List<String> subs) => Container(
        color: C.bg,
        alignment: Alignment.centerLeft,
        child: SizedBox(
          height: 44,
          child: ListView(scrollDirection: Axis.horizontal, children: [
            for (final sc in subs)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Material(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(999),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => _jumpToSub(sc),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(borderRadius: BorderRadius.circular(999), border: Border.all(color: C.ink2)),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Text(sc, style: ts(14, w: w5)),
                        const SizedBox(width: 6),
                        Text('${items.where((m) => m.subCat == sc).length}', style: ts(12, c: C.muted)),
                      ]),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      );

  Widget _catChip(Store s, String? c) {
    final on = cat == c;
    final off = c != null && s.catOff.contains(c);
    final color = c == null ? C.ink : (off ? const Color(0xFFB5B5B5) : colorForCategory(c).$1);
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Material(
        color: color,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() {
            cat = on ? null : c;
            subCat = null;
          }),
          onLongPress: c == null ? null : () => showCategoryManage(context, c, onAdd: add),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            alignment: Alignment.center,
            decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12), border: Border.all(color: on ? Colors.white : Colors.transparent, width: 3)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(c ?? 'All', style: ts(14, w: w5, c: Colors.white)),
              const SizedBox(width: 6),
              Text('${_count(s, c)}', style: ts(12, c: const Color(0xDDFFFFFF))),
              if (off) ...[const SizedBox(width: 6), const Pill('OFF', bg: Colors.white, fg: C.ink2, size: 10)],
            ]),
          ),
        ),
      ),
    );
  }

  Widget _catTile(Store s, String? c) {
    final on = cat == c;
    final off = c != null && s.catOff.contains(c);
    final color = c == null ? C.ink : (off ? const Color(0xFFB5B5B5) : colorForCategory(c).$1);
    final count = _count(s, c);
    return Material(
      color: color,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => setState(() {
          cat = on ? null : c;
          subCat = null;
        }),
        onLongPress: c == null ? null : () => showCategoryManage(context, c, onAdd: add),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18), border: Border.all(color: on ? Colors.white : Colors.transparent, width: 3)),
          child: Column(mainAxisSize: MainAxisSize.max, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: const BoxDecoration(color: Color(0x33FFFFFF), shape: BoxShape.circle),
                child: Text((c ?? 'All')[0], style: ts(13, w: w6, c: Colors.white)),
              ),
              const Spacer(),
              if (off)
                const Pill('OFF', bg: Colors.white, fg: C.ink2, size: 11)
              else if (on)
                const Icon(Icons.check_circle, color: Colors.white, size: 20),
            ]),
            const Spacer(),
            Text(c ?? 'All', maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(17, w: w5, c: Colors.white)),
            Text('$count items', style: ts(12, c: const Color(0xDDFFFFFF))),
          ]),
        ),
      ),
    );
  }

  Widget _itemCard(Store s, MenuItem m, int qty) {
    final reason = s.offReason(m);
    return Opacity(
      opacity: reason != null ? .5 : 1,
      child: Material(
        color: reason != null ? C.soft : Colors.white,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: reason != null ? null : () => add(m),
          onLongPress: () => showItemManage(context, m, onAdd: () => add(m)),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: qty > 0 ? C.sky : C.line, width: qty > 0 ? 2 : 1)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Thumb(m, size: 44),
                const Spacer(),
                if (reason != null)
                  Pill(reason, bg: Colors.white, fg: C.ink2, size: 11, border: C.line)
                else if (qty > 0)
                  Container(
                    constraints: const BoxConstraints(minWidth: 26),
                    height: 26,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: C.sky, borderRadius: BorderRadius.circular(999)),
                    child: Text('$qty', style: ts(13, w: w6, c: Colors.white)),
                  ),
              ]),
              const SizedBox(height: 8),
              Text(m.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: ts(15, w: w5, h: 1.25)),
              const SizedBox(height: 4),
              Row(children: [
                Dot(color: m.veg ? C.green : C.red, square: true),
                const SizedBox(width: 6),
                Flexible(child: Text(m.cat, overflow: TextOverflow.ellipsis, style: ts(12, c: C.muted))),
                if (m.customizable) ...[
                  const SizedBox(width: 6),
                  Pill(m.variants.isNotEmpty ? '${m.variants.length} sizes' : 'Add-ons',
                      bg: C.skyTint, fg: C.blueDeep, size: 11, pad: const EdgeInsets.symmetric(horizontal: 7, vertical: 2)),
                ],
              ]),
              const Spacer(),
              if (priceTags(m).isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Wrap(spacing: 4, runSpacing: 4, children: [
                    for (final t in priceTags(m))
                      Pill(t, bg: C.skyTint, fg: C.blueDeep, size: 11, pad: const EdgeInsets.symmetric(horizontal: 7, vertical: 2)),
                  ]),
                ),
              Row(children: [
                Text(priceLabel(m), style: ts(15, w: w6)),
                const Spacer(),
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: C.line)),
                  child: const Icon(Icons.add, size: 18),
                ),
              ]),
            ]),
          ),
        ),
      ),
    );
  }

  // ---------------- cart ----------------
  Widget _cartBar() {
    final n = cart.fold<int>(0, (a, l) => a + l.qty);
    final sub = cart.fold<double>(0, (a, l) => a + l.total);
    return Material(
      color: C.ink,
      elevation: 6,
      borderRadius: BorderRadius.circular(22),
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: _openCartSheet,
        child: Container(
          height: 64,
          padding: const EdgeInsets.fromLTRB(18, 8, 8, 8),
          child: Row(children: [
            CircleAvatar(radius: 16, backgroundColor: C.blue, child: Text('$n', style: ts(13, w: w6, c: Colors.white))),
            const SizedBox(width: 12),
            Expanded(child: Text('Current order · ${inr(sub)}', style: ts(15, w: w5, c: Colors.white))),
            Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              alignment: Alignment.center,
              decoration: BoxDecoration(color: C.blue, borderRadius: BorderRadius.circular(16)),
              child: Text('Review', style: ts(15, w: w5, c: Colors.white)),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _openCartSheet() async {
    _sheetOpen = true;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * .88,
          child: ValueListenableBuilder<int>(valueListenable: _tick, builder: (c, _, __) => _cartPanel(StoreScope.of(c))),
        ),
      ),
    );
    _sheetOpen = false;
  }

  Widget _cartPanel(Store s) {
    // Items already sent to the kitchen for this table/party/order, shown above the unsent cart.
    Order? sentOrder = type == OrderType.dineIn
        ? (tableId == null || partyKey == null
            ? null
            : (() {
                final p = s.party(tableId!, partyKey!);
                return p == null ? null : s.orderOfParty(s.table(tableId!), p);
              })())
        : existing;
    if (sentOrder != null && sentOrder.lines.isEmpty) sentOrder = null;
    final sub = cart.fold<double>(0, (a, l) => a + l.total);
    final fee = type == OrderType.delivery ? 40.0 : _parcelAmount;
    // Keep the box showing the live default until staff type their own amount.
    if (type == OrderType.takeaway && !_parcelEdited) {
      final t = _parcelAuto.toStringAsFixed(0);
      if (parcelC.text != t) WidgetsBinding.instance.addPostFrameCallback((_) => parcelC.text = t);
    }
    final mrpSub = cart.where((l) => l.item.isMrp).fold<double>(0, (a, l) => a + l.total);
    final gstOn = Order.outletGst;
    final included = gstOn ? mrpSub * .05 / 1.05 : 0.0; // MRP prices already include GST
    final tax = gstOn ? (sub - mrpSub) * .05 + included : 0.0;
    final total = (sub + tax - included + fee).roundToDouble();
    // Short landscape tablets: shrink chrome so the item list gets the room.
    final d = MediaQuery.of(context).size.height < 800;
    final gap = d ? 8.0 : 14.0;
    final pad = d ? 12.0 : 18.0;
    return Panel(
      padding: EdgeInsets.zero,
      child: Column(children: [
        Padding(
          padding: EdgeInsets.fromLTRB(pad, d ? 10 : 18, pad, d ? 8 : 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Text('Current order', style: ts(d ? 16 : 20, w: w5)),
              const Spacer(),
              Pill(_noKot ? 'No KOT' : 'KOT #${s.nextKotNo}', bg: _noKot ? C.amberTint : Colors.white, border: C.line),
            ]),
            SizedBox(height: gap),
            if (!_noKot)
              Seg<OrderType>(
                expand: true,
                items: const [(OrderType.dineIn, 'Dine in'), (OrderType.takeaway, 'Takeaway'), (OrderType.delivery, 'Delivery')],
                value: type,
                onChanged: (v) => setState(() => _switchType(v)),
              ),
            SizedBox(height: gap),
            _typeFields(s),
          ]),
        ),
        const Divider(height: 1),
        Expanded(
          child: sentOrder == null && cart.isEmpty
              ? Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.receipt_long_outlined, color: C.faint, size: 36),
                  const SizedBox(height: 8),
                  Text('No items yet', style: ts(15, w: w5)),
                  const SizedBox(height: 4),
                  Text('Tap an item to add it to the order', style: ts(13, c: C.muted)),
                ]))
              : ListView(
                  padding: EdgeInsets.symmetric(horizontal: pad, vertical: 2),
                  children: [
                    if (sentOrder != null) ...[
                      Padding(padding: const EdgeInsets.only(top: 10, bottom: 2), child: const Label('Already sent')),
                      for (final l in sentOrder.lines) SentLineRow(sentOrder, l),
                      const Divider(height: 1),
                    ],
                    if (cart.isNotEmpty)
                      Padding(padding: const EdgeInsets.only(top: 10, bottom: 2), child: const Label('New items')),
                    for (var i = 0; i < cart.length; i++) ...[
                      if (i > 0) const Divider(height: 1),
                      d ? _lineRowDense(cart[i]) : _lineRow(cart[i]),
                    ],
                  ],
                ),
        ),
        const Divider(height: 1),
        Padding(
          padding: EdgeInsets.all(d ? 10 : 18),
          child: Column(children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: d ? 6 : 14),
              decoration: BoxDecoration(color: const Color(0xFFF5F5F5), borderRadius: BorderRadius.circular(d ? 10 : 14)),
              child: Column(children: [
                if (d)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                        'Sub ${inr(sub - included, decimals: true)} · Tax ${inr(tax, decimals: true)}${fee > 0 ? ' · ${type == OrderType.delivery ? 'Delivery' : 'Parcel'} ${inr(fee, decimals: true)}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ts(11, c: C.muted)),
                  )
                else ...[
                  SumRow('Subtotal', inr(sub - included, decimals: true)),
                  SumRow('Tax (5%)', inr(tax, decimals: true)),
                  if (fee > 0) SumRow(type == OrderType.delivery ? 'Delivery fee' : 'Parcel charge', inr(fee, decimals: true)),
                  const SizedBox(height: 4),
                ],
                SumRow('Total', inr(total), big: true),
              ]),
            ),
            SizedBox(height: d ? 8 : 12),
            Row(children: [
              Btn.outline('Clear', height: d ? 42 : 52, onTap: cart.isEmpty ? null : () => setState(cart.clear)),
              const SizedBox(width: 10),
              Expanded(
                  child: Btn(height: d ? 42 : 52, _noKot ? 'Bill & take payment' : type == OrderType.takeaway && s.printLayout.takeawayBillWithKot ? 'Print KOT + Bill' : 'Confirm & Print KOT', icon: Icons.print_outlined, expand: true, onTap: cart.isEmpty ? null : confirm)),
            ]),
            // Optional for takeaway: collect now, or leave it for hand-over.
            if (type == OrderType.takeaway && !_noKot) ...[
              SizedBox(height: d ? 6 : 10),
              Builder(builder: (_) {
                final prior = existing?.liveLines ?? const <OrderLine>[];
                final whole = Order(id: 0, type: type)
                  ..parcelRate = _parcelPerItem
                  ..parcelPerItem = true
                  ..parcelOverride = _parcelOverride
                  ..lines.addAll([for (final l in [...prior, ...cart]) l.copy()]);
                return Btn(
                  'Pay now ${inr(whole.total)} & Print KOT + Bill',
                  icon: Icons.payments_outlined,
                  bg: C.green,
                  height: d ? 42 : 52,
                  expand: true,
                  onTap: cart.isEmpty ? null : () => confirm(payNow: true),
                );
              }),
            ],
          ]),
        ),
      ]),
    );
  }

  Widget _typeFields(Store s) {
    if (type == OrderType.dineIn) {
      String label = 'Select table', sub = '';
      if (tableId != null && partyKey != null) {
        final t = s.table(tableId!);
        final p = s.party(tableId!, partyKey!);
        if (p != null) {
          final running = s.orderOfParty(t, p)?.lines.isNotEmpty == true;
          label = 'Table ${s.partyLabel(t, p.key)}';
          sub = '${p.pax} pax · ${t.floor}${running ? ' · adding to running order' : ''}';
        }
      }
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        InkWell(
          onTap: pickTable,
          borderRadius: BorderRadius.circular(14),
          child: Container(
            height: MediaQuery.of(context).size.height < 800 ? 44 : 54,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: tableError ? C.red : C.line)),
            child: Row(children: [
              const Icon(Icons.table_restaurant_outlined, size: 20),
              const SizedBox(width: 10),
              Expanded(
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(label, style: ts(15, w: w5, c: sub.isEmpty ? C.muted : C.ink)),
                if (sub.isNotEmpty) Text(sub, overflow: TextOverflow.ellipsis, style: ts(12, c: C.muted)),
              ])),
              Text(sub.isEmpty ? 'Choose' : 'Change', style: ts(13, w: w5, c: C.blueDeep)),
            ]),
          ),
        ),
        if (tableError)
          Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Select a table before sending the KOT', style: ts(12, c: C.red))),
      ]);
    }
    return Column(children: [
      Row(children: [
        Expanded(child: TextField(controller: nameC, focusNode: nameF, decoration: const InputDecoration(hintText: 'Customer name'))),
        const SizedBox(width: 8),
        Expanded(
            child: TextField(
                controller: phoneC, focusNode: phoneF, keyboardType: TextInputType.phone, decoration: const InputDecoration(hintText: 'Phone'))),
      ]),
      if (type == OrderType.takeaway) ...[
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: Text(widget.fastBilling ? 'Parcel charge (type if needed)' : 'Parcel charge (₹5 per item)', style: ts(13, c: C.muted))),
          SizedBox(
            width: 90,
            child: TextField(
              controller: parcelC,
              keyboardType: TextInputType.number,
              textAlign: TextAlign.right,
              onChanged: (_) => setState(() => _parcelEdited = true),
              decoration: const InputDecoration(prefixText: '₹ ', hintText: '0', isDense: true),
            ),
          ),
        ]),
      ],
      if (type == OrderType.delivery) ...[
        const SizedBox(height: 8),
        TextField(controller: addrC, focusNode: addrF, decoration: const InputDecoration(hintText: 'Delivery address')),
      ],
    ]);
  }

  // One-row-per-item variant for short screens.
  Widget _lineRowDense(OrderLine l) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          Expanded(
            child: InkWell(
              onTap: () => editLine(l),
              borderRadius: BorderRadius.circular(8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(l.item.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: ts(14, w: w5)),
                if (l.optText.isNotEmpty) Text(l.optText, maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(12, c: C.skyInk)),
                if (l.note.isNotEmpty) Text('Note: ${l.note}', maxLines: 1, overflow: TextOverflow.ellipsis, style: ts(12, c: C.amberInk)),
                if (l.note.isEmpty && l.item.kitchenNotes.isNotEmpty) Text('Tap to add note', style: ts(12, c: C.muted)),
              ]),
            ),
          ),
          const SizedBox(width: 8),
          QtyStepper(
            value: l.qty,
            size: 30,
            onDec: () => setState(() {
              l.qty--;
              if (l.qty <= 0) cart.remove(l);
            }),
            onInc: () => _incLine(StoreScope.read(context), l),
          ),
          SizedBox(width: 62, child: Text(inr(l.total), textAlign: TextAlign.right, style: ts(14, w: w5))),
          RoundIcon(Icons.delete_outline, size: 34, fg: C.red, onTap: () => setState(() => cart.remove(l)), tooltip: 'Delete'),
        ]),
      );

  Widget _lineRow(OrderLine l) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          InkWell(
            onTap: () => editLine(l),
            borderRadius: BorderRadius.circular(8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: Text(l.item.name, style: ts(15, w: w5))),
                Text(inr(l.total), style: ts(15, w: w5)),
              ]),
              if (l.optText.isNotEmpty)
                Padding(padding: const EdgeInsets.only(top: 3), child: Text(l.optText, style: ts(13, c: C.skyInk))),
              if (l.note.isNotEmpty)
                Padding(padding: const EdgeInsets.only(top: 3), child: Text('Note: ${l.note}', style: ts(13, c: C.amberInk))),
              if (l.note.isEmpty && l.item.kitchenNotes.isNotEmpty)
                Padding(padding: const EdgeInsets.only(top: 3), child: Text('Tap to add note', style: ts(13, c: C.muted))),
            ]),
          ),
          const SizedBox(height: 8),
          Row(children: [
            QtyStepper(
              value: l.qty,
              size: 32,
              onDec: () => setState(() {
                l.qty--;
                if (l.qty <= 0) cart.remove(l);
              }),
              onInc: () => _incLine(StoreScope.read(context), l),
            ),
            const Spacer(),
            Text('${inr(l.unit)} ea', style: ts(12, c: C.muted)),
            const SizedBox(width: 8),
            RoundIcon(Icons.delete_outline, size: 36, fg: C.red, onTap: () => setState(() => cart.remove(l)), tooltip: 'Delete'),
          ]),
        ]),
      );
}

/// A fixed-height bar that stays pinned to the top of the menu while it scrolls.
class _PinnedBar extends SliverPersistentHeaderDelegate {
  final double height;
  final Widget child;
  _PinnedBar(this.height, this.child);
  @override
  double get minExtent => height;
  @override
  double get maxExtent => height;
  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => child;
  @override
  bool shouldRebuild(_PinnedBar old) => true;
}
