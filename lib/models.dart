import 'package:flutter/foundation.dart';

enum OrderType { dineIn, takeaway, delivery }

extension OrderTypeLabel on OrderType {
  String get label => switch (this) {
        OrderType.dineIn => 'Dine in',
        OrderType.takeaway => 'Takeaway',
        OrderType.delivery => 'Delivery',
      };
}

enum LineState { queued, preparing, ready, served }

extension LineStateLabel on LineState {
  String get label => switch (this) {
        LineState.queued => 'Queued',
        LineState.preparing => 'Preparing',
        LineState.ready => 'Ready',
        LineState.served => 'Served',
      };
}

enum OrderStage { placed, preparing, ready, served, outForDelivery, billing }

extension OrderStageLabel on OrderStage {
  String get label => switch (this) {
        OrderStage.placed => 'Placed',
        OrderStage.preparing => 'Preparing',
        OrderStage.ready => 'Ready',
        OrderStage.served => 'Served',
        OrderStage.outForDelivery => 'Out for delivery',
        OrderStage.billing => 'Billing',
      };
}

enum KotStage { fresh, preparing, ready, done }
/// A kitchen section (Grill, Bread, Drinks…) from the backoffice `kot_groups`.
/// Each group gets its own KOT; which printer(s) it prints on is set per device.
class KotGroup {
  final String id, code, name;
  final int order;
  const KotGroup(this.id, this.code, this.name, this.order);

  Map<String, dynamic> toJson() => {'id': id, 'code': code, 'name': name, 'order': order};
  factory KotGroup.fromJson(Map<String, dynamic> j) =>
      KotGroup(j['id'] as String, j['code'] as String? ?? '', j['name'] as String, j['order'] as int? ?? 0);
}

class Variant {
  final String name;
  final double price;
  /// KOT group for this size, overriding the product's own group.
  final String? kotGroup;
  /// `product_variants.id`; null for a size not saved to the backoffice yet.
  final String? id;
  const Variant(this.name, this.price, {this.kotGroup, this.id});

  @override
  bool operator ==(Object other) => other is Variant && name == other.name && price == other.price && kotGroup == other.kotGroup;
  @override
  int get hashCode => Object.hash(name, price, kotGroup);

  Map<String, dynamic> toJson() => {'name': name, 'price': price, 'kotGroup': kotGroup, 'id': id};
  factory Variant.fromJson(Map<String, dynamic> j) =>
      Variant(j['name'] as String, (j['price'] as num).toDouble(), kotGroup: j['kotGroup'] as String?, id: j['id'] as String?);
}

class Addon {
  final String name;
  final double price;
  /// `modifiers.id`, when it came from the backoffice.
  final String? id;
  /// True when it lives in this item's own add-on group, so the menu editor may change it.
  /// Add-ons from a shared modifier group are shown but left to the backoffice.
  final bool own;
  /// The modifier group it belongs to (`modifiers.modifier_group_id`).
  final String? groupId;
  const Addon(this.name, this.price, {this.id, this.own = false, this.groupId});

  @override
  bool operator ==(Object other) => other is Addon && name == other.name && price == other.price;
  @override
  int get hashCode => Object.hash(name, price);

  Map<String, dynamic> toJson() => {'name': name, 'price': price, 'id': id, 'own': own, 'groupId': groupId};
  factory Addon.fromJson(Map<String, dynamic> j) => Addon(j['name'] as String, (j['price'] as num).toDouble(),
      id: j['id'] as String?, own: j['own'] as bool? ?? false, groupId: j['groupId'] as String?);
}

/// A reusable set of add-ons (a shared modifier group, e.g. "Alfaham extras") that any number of
/// items can use. Changing it changes every item that uses it.
class AddonGroup {
  final String id, name;
  final List<Addon> addons;
  const AddonGroup(this.id, this.name, this.addons);

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'addons': addons.map((a) => a.toJson()).toList()};
  factory AddonGroup.fromJson(Map<String, dynamic> j) => AddonGroup(j['id'] as String, j['name'] as String,
      (j['addons'] as List? ?? []).map((e) => Addon.fromJson(e as Map<String, dynamic>)).toList());
}

/// A named time-of-day window (Morning, Lunch, Evening, Dinner…) and the categories
/// served in it. Categories that appear in no period are served all day. A window
/// that ends before it starts (e.g. 22:00–02:00) runs past midnight.
class MealPeriod {
  final String id, name;
  final int startMin, endMin; // minutes after midnight, 0..1439
  final Set<String> cats;
  const MealPeriod({required this.id, required this.name, required this.startMin, required this.endMin, this.cats = const {}});

  bool covers(DateTime t) {
    final m = t.hour * 60 + t.minute;
    if (startMin == endMin) return true;
    return startMin < endMin ? (m >= startMin && m < endMin) : (m >= startMin || m < endMin);
  }

  String get range => '${fmt(startMin)} – ${fmt(endMin)}';

  static String fmt(int m) {
    final h = m ~/ 60, mm = m % 60;
    final h12 = h % 12 == 0 ? 12 : h % 12;
    return '$h12:${mm.toString().padLeft(2, '0')} ${h < 12 ? 'AM' : 'PM'}';
  }

  MealPeriod copyWith({String? name, int? startMin, int? endMin, Set<String>? cats}) =>
      MealPeriod(id: id, name: name ?? this.name, startMin: startMin ?? this.startMin, endMin: endMin ?? this.endMin, cats: cats ?? this.cats);

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'start': startMin, 'end': endMin, 'cats': cats.toList()};
  factory MealPeriod.fromJson(Map<String, dynamic> j) => MealPeriod(
      id: j['id'] as String,
      name: j['name'] as String,
      startMin: (j['start'] as num).toInt(),
      endMin: (j['end'] as num).toInt(),
      cats: {...(j['cats'] as List? ?? []).cast<String>()});
}

class MenuItem {
  final String id, code, cat, name, desc;
  /// Optional grouping label within [cat], shown as a sub-category tile once the
  /// category is opened. Empty string = no sub-category.
  final String subCat;
  final double price;
  final bool veg, bestseller;
  final List<Variant> variants;
  final List<Addon> addons;
  /// Per-item quick-tap kitchen note presets (e.g. "Dry", "Juicy" for a grilled item),
  /// configured on the product in the backoffice — not a global list.
  final List<String> kitchenNotes;
  /// KOT group id from `product_kot_groups`; null = no group (prints on the counter printer unless routed).
  final String? kotGroup;
  /// `products.type` as stored: veg, non-veg or egg. Empty = not known, fall back to [veg].
  final String foodType;
  /// Packaged item sold at its printed price (`products.is_mrp`): takeaway adds no parcel charge for it.
  final bool isMrp;
  /// Priced when ordered (`products.is_open_price`), e.g. fish by size: staff type the
  /// price for each line, and [price] is only a hint.
  final bool openPrice;
  /// Price changes day to day (`products.is_daily_price`): listed on Today's prices so a
  /// manager can update it each morning without opening the menu editor.
  final bool dailyPrice;
  /// Ids of the [MealPeriod]s this item is served in (`products.meal_periods`). Empty = follow its
  /// category's periods (all day if none).
  final Set<String> meals;
  /// Ids of the shared [AddonGroup]s this item uses. Their add-ons are part of [addons] too.
  final Set<String> addonGroupIds;
  const MenuItem({
    required this.id,
    required this.code,
    required this.cat,
    required this.name,
    required this.price,
    this.subCat = '',
    this.veg = false,
    this.desc = '',
    this.bestseller = false,
    this.variants = const [],
    this.addons = const [],
    this.kitchenNotes = const [],
    this.kotGroup,
    this.foodType = '',
    this.isMrp = false,
    this.openPrice = false,
    this.dailyPrice = false,
    this.meals = const {},
    this.addonGroupIds = const {},
  });

  /// This item with a new base [price] and [variants] (everything else unchanged).
  MenuItem withPrice(double price, List<Variant> variants) => MenuItem(
        id: id,
        code: code,
        cat: cat,
        name: name,
        price: price,
        subCat: subCat,
        veg: veg,
        desc: desc,
        bestseller: bestseller,
        variants: variants,
        addons: addons,
        kitchenNotes: kitchenNotes,
        kotGroup: kotGroup,
        foodType: foodType,
        isMrp: isMrp,
        openPrice: openPrice,
        dailyPrice: dailyPrice,
        meals: meals,
        addonGroupIds: addonGroupIds,
      );

  /// This item with a different add-on list and shared-group set (everything else unchanged).
  MenuItem withAddons(List<Addon> addons, Set<String> groupIds) => MenuItem(
        id: id,
        code: code,
        cat: cat,
        name: name,
        price: price,
        subCat: subCat,
        veg: veg,
        desc: desc,
        bestseller: bestseller,
        variants: variants,
        addons: addons,
        kitchenNotes: kitchenNotes,
        kotGroup: kotGroup,
        foodType: foodType,
        isMrp: isMrp,
        openPrice: openPrice,
        dailyPrice: dailyPrice,
        meals: meals,
        addonGroupIds: groupIds,
      );

  /// No takeaway parcel charge: packaged MRP items and anything in the Extra(s) category.
  bool get noParcel => isMrp || const {'extra', 'extras'}.contains(cat.trim().toLowerCase());

  String get type => foodType.isNotEmpty ? foodType : (veg ? 'veg' : 'non-veg');

  bool get customizable => variants.isNotEmpty || addons.isNotEmpty;

  /// Menu price of one unit of [variant] (or the item itself), before add-ons. For an
  /// open-price item it's the minimum staff can type.
  double basePrice(String? variant) {
    for (final v in variants) {
      if (v.name == variant) return v.price;
    }
    return price;
  }
  double get fromPrice => variants.isNotEmpty ? variants.first.price : price;
  String get initials {
    final w = name.split(RegExp(r'\s+'));
    return (w.length == 1 ? w.first.substring(0, 2) : '${w[0][0]}${w[1][0]}').toUpperCase();
  }

  String get searchInitials =>
      name.toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).map((w) => w[0]).join();

  @override
  bool operator ==(Object other) =>
      other is MenuItem &&
      id == other.id &&
      code == other.code &&
      cat == other.cat &&
      subCat == other.subCat &&
      name == other.name &&
      desc == other.desc &&
      price == other.price &&
      veg == other.veg &&
      bestseller == other.bestseller &&
      listEquals(variants, other.variants) &&
      listEquals(addons, other.addons) &&
      listEquals(kitchenNotes, other.kitchenNotes) &&
      kotGroup == other.kotGroup &&
      foodType == other.foodType &&
      isMrp == other.isMrp &&
      openPrice == other.openPrice &&
      dailyPrice == other.dailyPrice &&
      setEquals(meals, other.meals) &&
      setEquals(addonGroupIds, other.addonGroupIds);

  @override
  int get hashCode => Object.hash(id, code, cat, subCat, name, desc, price, veg, bestseller);

  Map<String, dynamic> toJson() => {
        'id': id,
        'code': code,
        'cat': cat,
        'subCat': subCat,
        'name': name,
        'desc': desc,
        'price': price,
        'veg': veg,
        'bestseller': bestseller,
        'variants': variants.map((v) => v.toJson()).toList(),
        'addons': addons.map((a) => a.toJson()).toList(),
        'kitchenNotes': kitchenNotes,
        'kotGroup': kotGroup,
        'foodType': foodType,
        'isMrp': isMrp,
        'openPrice': openPrice,
        'dailyPrice': dailyPrice,
        'meals': meals.toList(),
        'addonGroupIds': addonGroupIds.toList(),
      };

  factory MenuItem.fromJson(Map<String, dynamic> j) => MenuItem(
        id: j['id'] as String,
        code: j['code'] as String,
        cat: j['cat'] as String,
        subCat: j['subCat'] as String? ?? '',
        name: j['name'] as String,
        desc: j['desc'] as String? ?? '',
        price: (j['price'] as num).toDouble(),
        veg: j['veg'] as bool? ?? false,
        bestseller: j['bestseller'] as bool? ?? false,
        variants: (j['variants'] as List? ?? []).map((e) => Variant.fromJson(e as Map<String, dynamic>)).toList(),
        addons: (j['addons'] as List? ?? []).map((e) => Addon.fromJson(e as Map<String, dynamic>)).toList(),
        kitchenNotes: (j['kitchenNotes'] as List? ?? []).map((e) => e as String).toList(),
        kotGroup: j['kotGroup'] as String?,
        foodType: j['foodType'] as String? ?? '',
        isMrp: j['isMrp'] as bool? ?? false,
        openPrice: j['openPrice'] as bool? ?? false,
        dailyPrice: j['dailyPrice'] as bool? ?? false,
        meals: {...(j['meals'] as List? ?? []).cast<String>()},
        addonGroupIds: {...(j['addonGroupIds'] as List? ?? []).cast<String>()},
      );
}

class OrderLine {
  final MenuItem item;
  String? variant;
  List<String> addons;
  int qty;
  String note;
  LineState state;
  int? kotNo;
  /// Units of [qty] cancelled after being sent to the kitchen. [qty] stays the
  /// ordered quantity so history keeps "ordered 4, cancelled 1, remaining 3".
  int cancelledQty;
  /// KOT group this line was routed to, frozen when the line is created so a later
  /// menu change can't re-route a reprint or cancellation of an old item.
  final String? kotGroup;
  /// The per-unit price at the moment this line was created — captured once, never
  /// recomputed from [item], so a later menu price change can't reprice a past order.
  /// Editable only through Store.changeLinePrices (price changed while billing).
  double unitPrice;

  OrderLine({
    required this.item,
    this.variant,
    List<String>? addons,
    this.qty = 1,
    this.note = '',
    this.state = LineState.queued,
    this.kotNo,
    this.cancelledQty = 0,
    String? kotGroup,
    double? unitPrice,
  })  : addons = addons ?? [],
        kotGroup = kotGroup ?? _resolveGroup(item, variant),
        unitPrice = unitPrice ?? _resolveUnit(item, variant, addons ?? []);

  static String? _resolveGroup(MenuItem item, String? variant) {
    for (final v in item.variants) {
      if (v.name == variant && v.kotGroup != null) return v.kotGroup;
    }
    return item.kotGroup;
  }

  static double _resolveUnit(MenuItem item, String? variant, List<String> addons) {
    double b = item.price;
    if (variant != null) {
      for (final v in item.variants) {
        if (v.name == variant) b = v.price;
      }
    }
    for (final a in addons) {
      for (final x in item.addons) {
        if (x.name == a) b += x.price;
      }
    }
    return b;
  }

  /// This line at a typed price: [base] for one unit of the item (or chosen size), add-ons on top.
  OrderLine priced(double base) => OrderLine(
      item: item,
      variant: variant,
      addons: [...addons],
      qty: qty,
      note: note,
      unitPrice: base + _resolveUnit(item, variant, addons) - _resolveUnit(item, variant, const []));

  double get unit => unitPrice;
  int get activeQty => qty - cancelledQty;
  double get total => unit * activeQty;
  String get optText => [if (variant != null) variant!, ...addons.map((a) => '+ $a')].join(' · ');
  List<String> get mods => [if (variant != null) '> $variant', ...addons.map((a) => '+ $a')];

  bool sameConfig(OrderLine o) =>
      o.item.id == item.id && o.variant == variant && setEquals(o.addons.toSet(), addons.toSet()) && o.note == note;

  OrderLine copy() => OrderLine(
      item: item,
      variant: variant,
      addons: [...addons],
      qty: qty,
      note: note,
      state: state,
      kotNo: kotNo,
      cancelledQty: cancelledQty,
      kotGroup: kotGroup,
      unitPrice: unitPrice);

  /// A frozen snapshot — [item] is reconstructed from stored fields, not looked up in the
  /// live menu, so a deleted/renamed product can't break loading a historical order.
  Map<String, dynamic> toJson() => {
        'itemId': item.id,
        'itemCode': item.code,
        'itemCat': item.cat,
        'itemName': item.name,
        'itemVeg': item.veg,
        'variant': variant,
        'addons': addons,
        'qty': qty,
        'note': note,
        'state': state.name,
        'kotNo': kotNo,
        'cancelledQty': cancelledQty,
        'kotGroup': kotGroup,
        'unitPrice': unitPrice,
      };

  factory OrderLine.fromJson(Map<String, dynamic> j) => OrderLine(
        item: MenuItem(
          id: j['itemId'] as String,
          code: j['itemCode'] as String? ?? '',
          cat: j['itemCat'] as String? ?? '',
          name: j['itemName'] as String,
          price: (j['unitPrice'] as num).toDouble(),
          veg: j['itemVeg'] as bool? ?? false,
        ),
        variant: j['variant'] as String?,
        addons: (j['addons'] as List? ?? []).map((e) => e as String).toList(),
        qty: j['qty'] as int? ?? 1,
        note: j['note'] as String? ?? '',
        state: LineState.values.byName(j['state'] as String),
        kotNo: j['kotNo'] as int?,
        cancelledQty: j['cancelledQty'] as int? ?? 0,
        kotGroup: j['kotGroup'] as String?,
        unitPrice: (j['unitPrice'] as num).toDouble(),
      );
}

enum KotKind { order, cancel, modify }

class Kot {
  final int no;
  final int orderId;
  final DateTime at;
  /// Items the kitchen should make. Shared with the order's own lines, so kitchen
  /// progress and later cancellations show up here too.
  final List<OrderLine> lines;
  /// Items the kitchen should stop making: frozen snapshots, `qty` = units cancelled.
  final List<OrderLine> voided;
  final String reason;
  final String by;
  /// KOT group this ticket is for (null = items with no group).
  final String? group;
  /// Numbers of every KOT sent in the same go (this one included), in print
  /// order, so each ticket can say "1 of 3" and name the others.
  final List<int> batch;
  Kot(this.no, this.orderId, this.at, this.lines,
      {List<OrderLine>? voided, this.reason = '', this.by = '', this.group, List<int>? batch})
      : voided = voided ?? [],
        batch = batch ?? [];

  /// No voided lines: a normal KOT. Only voided: a cancellation. Both: an edited item.
  KotKind get kind => voided.isEmpty ? KotKind.order : (lines.isEmpty ? KotKind.cancel : KotKind.modify);

  KotStage get stage {
    final live = lines.where((l) => l.activeQty > 0);
    if (live.every((l) => l.state == LineState.served)) return KotStage.done;
    if (live.every((l) => l.state.index >= LineState.ready.index)) return KotStage.ready;
    if (live.any((l) => l.state != LineState.queued)) return KotStage.preparing;
    return KotStage.fresh;
  }

  Map<String, dynamic> toJson() => {
        'no': no,
        'orderId': orderId,
        'at': at.toIso8601String(),
        'lines': lines.map((l) => l.toJson()).toList(),
        'voided': voided.map((l) => l.toJson()).toList(),
        'reason': reason,
        'by': by,
        'group': group,
        'batch': batch,
      };

  factory Kot.fromJson(Map<String, dynamic> j) => Kot(
        j['no'] as int,
        j['orderId'] as int,
        DateTime.parse(j['at'] as String),
        (j['lines'] as List? ?? []).map((e) => OrderLine.fromJson(e as Map<String, dynamic>)).toList(),
        voided: (j['voided'] as List? ?? []).map((e) => OrderLine.fromJson(e as Map<String, dynamic>)).toList(),
        reason: j['reason'] as String? ?? '',
        by: j['by'] as String? ?? '',
        group: j['group'] as String?,
        batch: (j['batch'] as List? ?? []).cast<int>(),
      );
}

/// Audit record of units cancelled from a sent line. Kept on the order so it
/// survives into history with who, what, why and which cancellation KOT.
class ItemCancellation {
  final String itemName, optText, reason, by;
  final int qty, kotNo;
  final double unitPrice;
  final DateTime at;
  /// Index of the cancelled line within [Order.lines] at the moment this was
  /// recorded — lines are only ever appended there, never removed/reordered,
  /// so this stays a stable reference. Used to link this cancellation back to
  /// the right `order_item` when syncing to Supabase (lib/sync/bill_sync_api.dart).
  /// -1 on records from before this field existed (nothing to link to).
  final int lineIndex;
  const ItemCancellation(
      {required this.itemName,
      required this.optText,
      required this.qty,
      required this.unitPrice,
      required this.reason,
      required this.by,
      required this.kotNo,
      required this.at,
      this.lineIndex = -1});

  Map<String, dynamic> toJson() => {
        'itemName': itemName,
        'optText': optText,
        'qty': qty,
        'unitPrice': unitPrice,
        'reason': reason,
        'by': by,
        'kotNo': kotNo,
        'at': at.toIso8601String(),
        'lineIndex': lineIndex,
      };

  factory ItemCancellation.fromJson(Map<String, dynamic> j) => ItemCancellation(
        itemName: j['itemName'] as String,
        optText: j['optText'] as String? ?? '',
        qty: j['qty'] as int,
        unitPrice: (j['unitPrice'] as num).toDouble(),
        reason: j['reason'] as String? ?? '',
        by: j['by'] as String? ?? '',
        kotNo: j['kotNo'] as int,
        at: DateTime.parse(j['at'] as String),
        lineIndex: j['lineIndex'] as int? ?? -1,
      );
}

/// Default reasons offered when cancelling an item; the outlet can't edit these
/// locally yet (backoffice `cancellation_reasons` is not synced).
const defaultCancelReasons = [
  'Customer changed mind',
  'Wrong item entered',
  'Out of stock',
  'Kitchen unable to prepare',
  'Duplicate order',
  'Captain mistake',
  'Other',
];

class Payment {
  final String method; // Cash / UPI
  final double amount;
  final double tendered;
  /// UPI only: which of the restaurant's UPI IDs the guest paid to, and who on
  /// the staff confirmed the money had arrived.
  final String upiLabel, confirmedBy;
  const Payment(this.method, this.amount, [this.tendered = 0, this.upiLabel = '', this.confirmedBy = '']);
  double get change => method == 'Cash' && tendered > amount ? tendered - amount : 0;

  Map<String, dynamic> toJson() => {'method': method, 'amount': amount, 'tendered': tendered, 'upiLabel': upiLabel, 'confirmedBy': confirmedBy};
  factory Payment.fromJson(Map<String, dynamic> j) =>
      Payment(j['method'] as String, (j['amount'] as num).toDouble(), (j['tendered'] as num?)?.toDouble() ?? 0,
          j['upiLabel'] as String? ?? '', j['confirmedBy'] as String? ?? '');
}

/// Default reasons offered when settling a bill as complimentary.
const defaultComplimentaryReasons = [
  "Owner's guest",
  'Staff meal',
  'Service recovery',
  'Manager discretion',
  'Other',
];

/// Default reasons offered when applying a discount.
const defaultDiscountReasons = [
  'Loyal customer',
  'Service issue',
  'Bulk order',
  'Promotional offer',
  'Manager discretion',
  'Other',
];

/// Audit record of money handed back on an already-settled order. The
/// original [Payment] it refunds is never edited — this is its own record,
/// same principle as [ItemCancellation] for cancelled items.
class Refund {
  /// Index into [Order.payments] of the payment this refunds.
  final int paymentIndex;
  final double amount;
  final String reason, by;
  final DateTime at;
  const Refund({required this.paymentIndex, required this.amount, required this.reason, required this.by, required this.at});

  Map<String, dynamic> toJson() =>
      {'paymentIndex': paymentIndex, 'amount': amount, 'reason': reason, 'by': by, 'at': at.toIso8601String()};
  factory Refund.fromJson(Map<String, dynamic> j) => Refund(
        paymentIndex: j['paymentIndex'] as int,
        amount: (j['amount'] as num).toDouble(),
        reason: j['reason'] as String? ?? '',
        by: j['by'] as String? ?? '',
        at: DateTime.parse(j['at'] as String),
      );
}

/// The unsent "Current order" of one order screen, kept so that leaving the page
/// doesn't lose it. Removed once sent to the kitchen or cleared.
/// A captain's new items waiting for the counter to accept them; no KOT exists yet.
class KotRequest {
  final String id, captain;
  /// Dine-in: the party. Otherwise [orderId] of a running counter sale, or neither for a new one.
  final String? tableId, partyKey;
  final int? orderId;
  final String customer, phone;
  final List<OrderLine> lines;
  final DateTime at;
  /// Set once the counter turns it down, so the captain hears about it.
  final DateTime? rejectedAt;
  const KotRequest({
    required this.id,
    required this.captain,
    this.tableId,
    this.partyKey,
    this.orderId,
    this.customer = '',
    this.phone = '',
    required this.lines,
    required this.at,
    this.rejectedAt,
  });

  bool get rejected => rejectedAt != null;
  int get count => lines.fold<int>(0, (a, l) => a + l.qty);
  String get summary => lines.map((l) => '${l.qty}× ${l.item.name}${l.optText.isEmpty ? '' : ' (${l.optText})'}').join(', ');

  KotRequest copyWith({String? tableId, String? partyKey, DateTime? rejectedAt}) => KotRequest(
      id: id,
      captain: captain,
      tableId: tableId ?? this.tableId,
      partyKey: partyKey ?? this.partyKey,
      orderId: orderId,
      customer: customer,
      phone: phone,
      lines: lines,
      at: at,
      rejectedAt: rejectedAt ?? this.rejectedAt);

  Map<String, dynamic> toJson() => {
        'id': id,
        'captain': captain,
        'tableId': tableId,
        'partyKey': partyKey,
        'orderId': orderId,
        'customer': customer,
        'phone': phone,
        'lines': [for (final l in lines) l.toJson()],
        'at': at.toIso8601String(),
        'rejectedAt': rejectedAt?.toIso8601String(),
      };

  factory KotRequest.fromJson(Map<String, dynamic> j) => KotRequest(
      id: j['id'] as String,
      captain: j['captain'] as String? ?? '',
      tableId: j['tableId'] as String?,
      partyKey: j['partyKey'] as String?,
      orderId: j['orderId'] as int?,
      customer: j['customer'] as String? ?? '',
      phone: j['phone'] as String? ?? '',
      lines: [for (final l in j['lines'] as List? ?? const []) OrderLine.fromJson(l as Map<String, dynamic>)],
      at: DateTime.parse(j['at'] as String),
      rejectedAt: DateTime.tryParse(j['rejectedAt'] as String? ?? ''));
}

class OrderDraft {
  final OrderType type;
  final String? tableId, partyKey;
  /// Still adding to the takeaway/delivery order the screen was opened on.
  final bool attached;
  final String customer, phone, address;
  /// Typed parcel charge; null = automatic.
  final String? parcel;
  final List<OrderLine> lines;

  OrderDraft({
    required this.type,
    this.tableId,
    this.partyKey,
    this.attached = false,
    this.customer = '',
    this.phone = '',
    this.address = '',
    this.parcel,
    required this.lines,
  });

  /// This draft after its party changed table, or joined another party ([more] = that party's cart).
  OrderDraft at(String? tableId, String? partyKey, [List<OrderLine> more = const []]) => OrderDraft(
      type: type,
      tableId: tableId,
      partyKey: partyKey,
      attached: attached,
      customer: customer,
      phone: phone,
      address: address,
      parcel: parcel,
      lines: [...lines, ...more]);

  Map<String, dynamic> toJson() => {
        'type': type.name,
        'tableId': tableId,
        'partyKey': partyKey,
        'attached': attached,
        'customer': customer,
        'phone': phone,
        'address': address,
        'parcel': parcel,
        'lines': lines.map((l) => l.toJson()).toList(),
      };

  /// [menu] rebinds each line to its live item (parcel, MRP and stock rules live there);
  /// the price stays the one captured when it was added.
  factory OrderDraft.fromJson(Map<String, dynamic> j, Iterable<MenuItem> menu) {
    final byId = {for (final m in menu) m.id: m};
    return OrderDraft(
      type: OrderType.values.byName(j['type'] as String),
      tableId: j['tableId'] as String?,
      partyKey: j['partyKey'] as String?,
      attached: j['attached'] as bool? ?? false,
      customer: j['customer'] as String? ?? '',
      phone: j['phone'] as String? ?? '',
      address: j['address'] as String? ?? '',
      parcel: j['parcel'] as String?,
      lines: [
        for (final e in j['lines'] as List) _line(OrderLine.fromJson(e as Map<String, dynamic>), byId),
      ],
    );
  }

  static OrderLine _line(OrderLine l, Map<String, MenuItem> byId) {
    final item = byId[l.item.id];
    return item == null
        ? l
        : OrderLine(
            item: item,
            variant: l.variant,
            addons: l.addons,
            qty: l.qty,
            note: l.note,
            kotGroup: l.kotGroup,
            unitPrice: l.unitPrice);
  }
}

class Order {
  int id;
  // Not final: a Fast-billed counter order can later be assigned to a table (Store.assignToTable).
  OrderType type;
  String? tableId;
  String? partyKey;
  String token;
  /// Created through Fast billing (counter sale, no table). Stays flagged after being assigned to a table.
  bool fastBilled = false;
  /// Billed straight off the counter: nothing on it ever goes to the kitchen.
  bool noKot = false;
  String get kindLabel => noKot ? 'Bill only' : fastBilled && type == OrderType.takeaway ? 'Fast billed' : type.label;
  String customer, phone, address;
  final DateTime at;
  final List<OrderLine> lines = [];
  final List<Payment> payments = [];
  final List<ItemCancellation> cancellations = [];
  final List<Refund> refunds = [];
  int pax;
  bool billed = false;
  /// Bill printed and the table cleared while the guest still has to pay: the
  /// order stays open under Payments, detached from its table ([Store.holdBill]).
  bool held = false;
  DateTime? heldAt;
  /// Table label as it was when held — the table may be re-seated meanwhile.
  String? heldLabel;
  /// When the current bill was printed (null before billing, or for bills
  /// printed before this was tracked).
  DateTime? billedAt;
  /// Whole order voided (every item cancelled); kept in history for audit.
  bool voided = false;
  String? billNo;
  bool dispatched = false;
  String? rider;
  String server;
  String payNote;
  /// Settled with nothing charged, explicitly (never just a normal bill with
  /// the amount manually zeroed — CLAUDE.md §18). Set only by
  /// Store.settleComplimentary.
  bool complimentary = false;
  String? complimentaryReason;
  /// Resolved to a flat ₹ amount regardless of how staff entered it (fixed
  /// amount or % of subtotal) — see Store.setDiscount.
  double discountAmount = 0;
  /// Outlet-wide GST switch (Settings › GST), stamped on the order so a later change never alters a settled bill.
  /// Off = no tax charged (and MRP prices are not carved up).
  static bool outletGst = true;
  bool gstEnabled = Order.outletGst;
  String? discountReason;
  /// Audit trail of item prices changed while billing: what, from/to, who, when.
  final List<String> priceChanges = [];
  /// Takeaway parcel charge per non-MRP item, frozen on the order. 0 for delivery/dine-in and for
  /// orders saved before the charge existed, so history never changes.
  double parcelRate = 0;
  /// Parcel charge typed in by staff for the whole order; replaces rate × items when set.
  double? parcelOverride;
  /// Charged once per distinct item (Porotta x3 = one parcel), not per unit. Frozen on the order:
  /// orders saved before this keep charging per unit, so their bills never change.
  bool parcelPerItem = false;

  Order({
    required this.id,
    required this.type,
    this.tableId,
    this.partyKey,
    this.token = '',
    this.customer = '',
    this.phone = '',
    this.address = '',
    DateTime? at,
    this.pax = 1,
    this.server = '',
    this.payNote = 'Unpaid',
  }) : at = at ?? DateTime.now();

  double get subtotal => lines.fold<double>(0, (a, l) => a + l.total);
  /// Subtotal after the discount — tax and the final total are computed on
  /// this, not the raw subtotal, so a discount also reduces tax collected.
  double get discountedSubtotal => (subtotal - discountAmount).clamp(0, subtotal);
  /// MRP lines already include GST in their price: the tax is carved out of it (price × 5/105),
  /// not added on top. [mrpGross] is the post-discount MRP amount; a discount is spread
  /// proportionally across MRP and non-MRP lines.
  double get mrpGross {
    final sub = subtotal;
    if (sub <= 0) return 0;
    final mrp = lines.where((l) => l.item.isMrp).fold<double>(0, (a, l) => a + l.total);
    return discountedSubtotal * mrp / sub;
  }
  /// GST already inside the MRP prices (not charged on top).
  double get includedTax => gstEnabled ? mrpGross * 0.05 / 1.05 : 0;
  /// Total GST on the bill: 5% added on non-MRP items plus the GST inside MRP prices.
  double get tax => gstEnabled ? (discountedSubtotal - mrpGross) * 0.05 + includedTax : 0;
  /// Subtotal shown on bills: listed prices less the GST already inside MRP items.
  double get netSubtotal => subtotal - subtotalMrpTax;
  double get subtotalMrpTax =>
      gstEnabled ? lines.where((l) => l.item.isMrp).fold<double>(0, (a, l) => a + l.total) * 0.05 / 1.05 : 0;
  /// Parcel charge: [parcelRate] × the items still live on a takeaway order, skipping MRP and Extra
  /// items. One per item, or (older orders) one per unit.
  double get parcelCharge => type == OrderType.takeaway || fastBilled ? parcelOverride ?? parcelRate * _parcelCount : 0;
  int get _parcelCount => parcelPerItem
      ? {for (final l in lines) if (l.activeQty > 0 && !l.item.noParcel) l.item.id}.length
      : lines.where((l) => !l.item.isMrp).fold<int>(0, (a, l) => a + l.activeQty);
  double get fee => type == OrderType.delivery ? 40 : parcelCharge;
  String get feeLabel => type == OrderType.delivery ? 'Delivery charge' : 'Parcel charge';
  double get raw => discountedSubtotal + tax - includedTax + fee;
  double get total => raw.roundToDouble();
  /// Lines with anything left after cancellations.
  List<OrderLine> get liveLines => lines.where((l) => l.activeQty > 0).toList();
  int get itemCount => lines.fold<int>(0, (a, l) => a + l.activeQty);
  double get paid => payments.fold<double>(0, (a, p) => a + p.amount);
  double get refunded => refunds.fold<double>(0, (a, r) => a + r.amount);
  double get netPaid => paid - refunded;
  /// Paid in full: taken up front (takeaway "Pay now"), marked paid, or
  /// settled as complimentary (nothing to collect by design).
  bool get isPaid => complimentary || payNote.startsWith('Paid') || (payments.isNotEmpty && paid >= total - .005);

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type.name,
        'tableId': tableId,
        'partyKey': partyKey,
        'token': token,
        'customer': customer,
        'phone': phone,
        'address': address,
        'at': at.toIso8601String(),
        'pax': pax,
        'fastBilled': fastBilled,
        'noKot': noKot,
        'billed': billed,
        'held': held,
        'heldAt': heldAt?.toIso8601String(),
        'heldLabel': heldLabel,
        'billNo': billNo,
        'billedAt': billedAt?.toIso8601String(),
        'dispatched': dispatched,
        'rider': rider,
        'server': server,
        'payNote': payNote,
        'lines': lines.map((l) => l.toJson()).toList(),
        'payments': payments.map((p) => p.toJson()).toList(),
        'cancellations': cancellations.map((c) => c.toJson()).toList(),
        'refunds': refunds.map((r) => r.toJson()).toList(),
        'voided': voided,
        'complimentary': complimentary,
        'complimentaryReason': complimentaryReason,
        'discountAmount': discountAmount,
        'gstEnabled': gstEnabled,
        'discountReason': discountReason,
        'priceChanges': priceChanges,
        'parcelRate': parcelRate,
        'parcelOverride': parcelOverride,
        'parcelPerItem': parcelPerItem,
      };

  factory Order.fromJson(Map<String, dynamic> j) {
    final o = Order(
      id: j['id'] as int,
      type: OrderType.values.byName(j['type'] as String),
      tableId: j['tableId'] as String?,
      partyKey: j['partyKey'] as String?,
      token: j['token'] as String? ?? '',
      customer: j['customer'] as String? ?? '',
      phone: j['phone'] as String? ?? '',
      address: j['address'] as String? ?? '',
      at: DateTime.parse(j['at'] as String),
      pax: j['pax'] as int? ?? 1,
      server: j['server'] as String? ?? '',
      payNote: j['payNote'] as String? ?? 'Unpaid',
    )
      ..fastBilled = j['fastBilled'] as bool? ?? false
      ..noKot = j['noKot'] as bool? ?? false
      ..billed = j['billed'] as bool? ?? false
      ..held = j['held'] as bool? ?? false
      ..heldAt = DateTime.tryParse(j['heldAt'] as String? ?? '')
      ..heldLabel = j['heldLabel'] as String?
      ..billNo = j['billNo'] as String?
      ..billedAt = DateTime.tryParse(j['billedAt'] as String? ?? '')
      ..dispatched = j['dispatched'] as bool? ?? false
      ..rider = j['rider'] as String?
      ..voided = j['voided'] as bool? ?? false
      ..complimentary = j['complimentary'] as bool? ?? false
      ..complimentaryReason = j['complimentaryReason'] as String?
      ..discountAmount = (j['discountAmount'] as num?)?.toDouble() ?? 0
      ..gstEnabled = j['gstEnabled'] as bool? ?? true
      ..discountReason = j['discountReason'] as String?
      ..priceChanges.addAll((j['priceChanges'] as List?)?.cast<String>() ?? const [])
      ..parcelRate = (j['parcelRate'] as num?)?.toDouble() ?? 0
      ..parcelOverride = (j['parcelOverride'] as num?)?.toDouble()
      ..parcelPerItem = j['parcelPerItem'] as bool? ?? false;
    o.lines.addAll((j['lines'] as List? ?? []).map((e) => OrderLine.fromJson(e as Map<String, dynamic>)));
    o.payments.addAll((j['payments'] as List? ?? []).map((e) => Payment.fromJson(e as Map<String, dynamic>)));
    o.cancellations
        .addAll((j['cancellations'] as List? ?? []).map((e) => ItemCancellation.fromJson(e as Map<String, dynamic>)));
    o.refunds.addAll((j['refunds'] as List? ?? []).map((e) => Refund.fromJson(e as Map<String, dynamic>)));
    return o;
  }
}

class Party {
  final String key;
  int pax;
  final DateTime seatedAt;
  int? orderId;
  Party(this.key, this.pax, {DateTime? seatedAt, this.orderId}) : seatedAt = seatedAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {'key': key, 'pax': pax, 'seatedAt': seatedAt.toIso8601String(), 'orderId': orderId};
  factory Party.fromJson(Map<String, dynamic> j) => Party(j['key'] as String, j['pax'] as int,
      seatedAt: DateTime.parse(j['seatedAt'] as String), orderId: j['orderId'] as int?);
}

class MenuSyncResult {
  final int added, updated, removed;
  final DateTime at;
  MenuSyncResult({required this.added, required this.updated, this.removed = 0, required this.at});
  int get changed => added + updated + removed;
}

enum PrinterConn { usb, bluetooth, lan }

extension PrinterConnLabel on PrinterConn {
  String get label => switch (this) {
        PrinterConn.usb => 'USB',
        PrinterConn.bluetooth => 'Bluetooth',
        PrinterConn.lan => 'Network (LAN)',
      };
}

/// A configured KOT/bill printer, reached over USB / Bluetooth (Classic or BLE) / raw LAN
/// socket depending on [conn] (see [Store.testPrint]).
class PosPrinter {
  String id;
  String name;
  PrinterConn conn;
  String station;
  bool forBill;
  bool forKot;
  String? ip;
  int port;
  String? btAddress;
  String? usbIdentifier;
  DateTime? lastTestAt;
  bool? lastTestOk;

  PosPrinter({
    required this.id,
    required this.name,
    required this.conn,
    this.station = '',
    this.forBill = false,
    this.forKot = false,
    this.ip,
    this.port = 9100,
    this.btAddress,
    this.usbIdentifier,
    this.lastTestAt,
    this.lastTestOk,
  });

  String get connSummary => switch (conn) {
        PrinterConn.lan => '${ip?.isNotEmpty == true ? ip : '—'}:$port',
        PrinterConn.bluetooth => btAddress?.isNotEmpty == true ? btAddress! : 'Not paired',
        PrinterConn.usb => usbIdentifier?.isNotEmpty == true ? usbIdentifier! : 'Not selected',
      };

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'conn': conn.name,
        'station': station,
        'forBill': forBill,
        'forKot': forKot,
        'ip': ip,
        'port': port,
        'btAddress': btAddress,
        'usbIdentifier': usbIdentifier,
        'lastTestAt': lastTestAt?.toIso8601String(),
        'lastTestOk': lastTestOk,
      };

  factory PosPrinter.fromJson(Map<String, dynamic> j) => PosPrinter(
        id: j['id'] as String,
        name: j['name'] as String,
        conn: PrinterConn.values.byName(j['conn'] as String),
        station: j['station'] as String? ?? '',
        forBill: j['forBill'] as bool? ?? false,
        forKot: j['forKot'] as bool? ?? false,
        ip: j['ip'] as String?,
        port: j['port'] as int? ?? 9100,
        btAddress: j['btAddress'] as String?,
        usbIdentifier: j['usbIdentifier'] as String?,
        lastTestAt: j['lastTestAt'] == null ? null : DateTime.tryParse(j['lastTestAt'] as String),
        lastTestOk: j['lastTestOk'] as bool?,
      );
}

class TableModel {
  final String id;
  String floor;
  int seats, w, h;
  String? reservedFor;
  /// `bpos.tables.id` for this table (table_number [id] is the join key used
  /// when syncing menu/tables) — null until a menu sync has populated it.
  /// Needed by background bill sync to open a `table_sessions` row.
  String? remoteId;
  /// Where the table sits on the floor plan, in grid cells (null until first placed).
  /// Set by the layout editor and kept across menu syncs.
  int? gx, gy;
  final List<Party> parties = [];
  TableModel(this.id, this.floor, this.seats, {this.w = 1, this.h = 1, this.reservedFor, this.remoteId});
  int get used => parties.fold<int>(0, (a, p) => a + p.pax);
  /// Never negative: moving or merging can put more people at a table than it seats.
  int get free => seats > used ? seats - used : 0;

  Map<String, dynamic> toJson() => {
        'id': id,
        'floor': floor,
        'seats': seats,
        'w': w,
        'h': h,
        'remoteId': remoteId,
        'gx': gx,
        'gy': gy,
        'parties': parties.map((p) => p.toJson()).toList(),
      };
  factory TableModel.fromJson(Map<String, dynamic> j) {
    final t = TableModel(
      j['id'] as String,
      j['floor'] as String,
      j['seats'] as int,
      w: j['w'] as int? ?? 1,
      h: j['h'] as int? ?? 1,
      remoteId: j['remoteId'] as String?,
    )
      ..gx = j['gx'] as int?
      ..gy = j['gy'] as int?;
    t.parties.addAll((j['parties'] as List? ?? []).map((e) => Party.fromJson(e as Map<String, dynamic>)));
    return t;
  }
}

enum PrinterHealth { unknown, checking, online, offline }

/// Last known reachability of a printer (see Store.checkPrinters).
class PrinterStatus {
  final PrinterHealth health;
  final String? error;
  final DateTime? at;
  const PrinterStatus(this.health, {this.error, this.at});
}
