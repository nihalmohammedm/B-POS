import 'plain_error.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'models.dart';
import 'sync/menu_admin_api.dart';

class BackofficeException implements Exception {
  final String message;
  BackofficeException(this.message);
  @override
  String toString() => message;
}

class OutletInfo {
  final String name, address, phone;
  const OutletInfo({this.name = '', this.address = '', this.phone = ''});
}

class BackofficeMenu {
  final List<String> categories;
  final List<MenuItem> items;
  final OutletInfo outlet;
  final List<TableModel> tables;
  final List<KotGroup> kotGroups;
  /// Top-level category name -> its sub-category names (including ones with no items yet).
  final Map<String, List<String>> subCats;
  /// Reusable add-on groups of the active menu (not the per-item ones).
  final List<AddonGroup> addonGroups;
  BackofficeMenu(this.categories, this.items, this.outlet, this.tables, this.kotGroups, [this.subCats = const {}, this.addonGroups = const []]);
}

/// Talks to the `bpos` schema of a self-hosted Supabase/PostgREST backend.
class BackofficeApi {
  final String baseUrl;
  final String apiKey;
  BackofficeApi({required this.baseUrl, required this.apiKey});

  Uri _u(String path, Map<String, String> qp) =>
      Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/rest/v1/$path').replace(queryParameters: qp);

  Map<String, String> get _headers => {
        'apikey': apiKey,
        'Authorization': 'Bearer $apiKey',
        'Accept-Profile': 'bpos',
      };

  Future<List<dynamic>> _get(String path, Map<String, String> qp) async {
    final res = await http.get(_u(path, qp), headers: _headers).timeout(const Duration(seconds: 15));
    if (res.statusCode >= 300) throw BackofficeException(plainHttpError(res.statusCode));
    return jsonDecode(res.body) as List<dynamic>;
  }

  /// [_get] for `column in (ids)`, in batches: a whole menu's ids in one URL is rejected by the
  /// server (414 URI too long). Rows keep their `order` within a batch, so all rows of one id stay sorted.
  Future<List<dynamic>> _getIn(String path, Map<String, String> qp, String column, Iterable<String> ids) async {
    final all = ids.toList();
    final batches = [
      for (var i = 0; i < all.length; i += _idsPerRequest)
        all.sublist(i, i + _idsPerRequest > all.length ? all.length : i + _idsPerRequest),
    ];
    final rows = await Future.wait([for (final b in batches) _get(path, {...qp, column: 'in.(${b.join(',')})'})]);
    return [for (final r in rows) ...r];
  }

  static const _idsPerRequest = 100;

  /// Pulls the active menu for one outlet: categories, products, their variants and modifiers
  /// (product- and variant-level modifier groups are flattened into a single add-on list per item).
  Future<BackofficeMenu> fetchMenu({required String outletCode}) async {
    final outlets = await _get('outlets', {'select': 'id,name,address,phone', 'code': 'eq.$outletCode', 'limit': '1'});
    if (outlets.isEmpty) throw BackofficeException('No outlet found with code "$outletCode"');
    final outletRow = outlets.first as Map<String, dynamic>;
    final outletId = outletRow['id'] as String;
    final outlet = OutletInfo(
      name: outletRow['name'] as String? ?? '',
      address: outletRow['address'] as String? ?? '',
      phone: outletRow['phone'] as String? ?? '',
    );

    // Only the active menu version is live: items, categories and modifiers from older
    // (archived/draft) versions never show. With no readable active version the sync fails
    // and the POS keeps the menu it already has, rather than loading every version's rows.
    final vers = await _get('menu_versions', {'select': 'id', 'outlet_id': 'eq.$outletId', 'status': 'eq.active', 'limit': '1'});
    if (vers.isEmpty) throw BackofficeException('No active menu found for this outlet. Activate the new menu in the backoffice, then sync again.');
    final versionId = vers.first['id'] as String;
    final versionFilter = <String, String>{'menu_version_id': 'eq.$versionId'};

    final cats = await _get('categories', {
      'select': 'id,name,display_order,parent_id',
      'outlet_id': 'eq.$outletId',
      ...versionFilter,
      'is_active': 'eq.true',
      'order': 'display_order.asc',
    });
    final catNameById = {for (final c in cats) c['id'] as String: c['name'] as String};
    // A category with a `parent_id` is a sub-category (e.g. "Alfaham" under "Grill") — it
    // shows up as a chip inside its parent on the POS, not as its own top-level tile.
    final parentIdByCat = {for (final c in cats) c['id'] as String: c['parent_id'] as String?};
    final categoryNames = [for (final c in cats) if (c['parent_id'] == null) c['name'] as String];
    final subCatsByParent = <String, List<String>>{};
    for (final c in cats) {
      final pid = c['parent_id'] as String?;
      final parent = pid == null ? null : catNameById[pid];
      if (parent != null) subCatsByParent.putIfAbsent(parent, () => []).add(c['name'] as String);
    }

    // Floor, size and floor-plan position live in bpos.tables since supabase_tables_config.sql. A
    // backend that has not run that migration yet still works: tables fall back to one "Tables"
    // floor with a size guessed from the seat count.
    List<dynamic> tableRows;
    var hasLayout = true;
    try {
      tableRows = await _get('tables', {
        'select': 'id,table_number,maximum_occupancy,display_order,floor,grid_x,grid_y,grid_w,grid_h',
        'outlet_id': 'eq.$outletId',
        'is_active': 'eq.true',
        'order': 'display_order.asc',
      });
    } on BackofficeException {
      hasLayout = false;
      tableRows = await _get('tables', {
        'select': 'id,table_number,maximum_occupancy,display_order',
        'outlet_id': 'eq.$outletId',
        'is_active': 'eq.true',
        'order': 'display_order.asc',
      });
    }
    final tables = [
      for (final t in tableRows)
        () {
          final seats = t['maximum_occupancy'] as int;
          final (gw, gh) = switch (seats) { <= 4 => (1, 1), <= 8 => (2, 1), _ => (2, 2) };
          final floor = hasLayout ? (t['floor'] as String?)?.trim() : null;
          final tm = TableModel(t['table_number'] as String, floor == null || floor.isEmpty ? 'Tables' : floor, seats,
              w: hasLayout ? (t['grid_w'] as num?)?.toInt() ?? gw : gw,
              h: hasLayout ? (t['grid_h'] as num?)?.toInt() ?? gh : gh,
              remoteId: t['id'] as String?);
          if (hasLayout && t['grid_x'] != null && t['grid_y'] != null) {
            tm.gx = (t['grid_x'] as num).toInt();
            tm.gy = (t['grid_y'] as num).toInt();
          }
          return tm;
        }()
    ];

    final groupRows = await _get('kot_groups', {
      'select': 'id,code,name,display_order',
      'outlet_id': 'eq.$outletId',
      'is_active': 'eq.true',
      'order': 'display_order.asc',
    });
    final kotGroups = [
      for (final g in groupRows)
        KotGroup(g['id'] as String, g['code'] as String? ?? '', g['name'] as String, g['display_order'] as int? ?? 0),
    ];
    final activeGroups = {for (final g in kotGroups) g.id};

    final products = await _get('products', {
      'select': '*',
      'outlet_id': 'eq.$outletId',
      ...versionFilter,
      'is_active': 'eq.true',
      'order': 'display_order.asc',
    });
    if (products.isEmpty) return BackofficeMenu(categoryNames, [], outlet, tables, kotGroups, subCatsByParent);
    final productIds = [for (final p in products) p['id'] as String];

    final variants = await _getIn('product_variants', {
      'select': '*',
      'is_active': 'eq.true',
      'order': 'display_order.asc',
    }, 'product_id', productIds);
    final variantsByProduct = <String, List<dynamic>>{};
    for (final v in variants) {
      variantsByProduct.putIfAbsent(v['product_id'] as String, () => []).add(v);
    }

    // One group per product; a product mapped to several keeps the first by group order.
    final pkg = await _getIn('product_kot_groups', {'select': 'product_id,kot_group_id'}, 'product_id', productIds);
    final groupOrder = {for (final g in kotGroups) g.id: g.order};
    final groupByProduct = <String, String>{};
    for (final r in pkg) {
      final pid = r['product_id'] as String, gid = r['kot_group_id'] as String;
      if (!activeGroups.contains(gid)) continue;
      final cur = groupByProduct[pid];
      if (cur == null || (groupOrder[gid] ?? 0) < (groupOrder[cur] ?? 0)) groupByProduct[pid] = gid;
    }

    final pmg = await _getIn('product_modifier_groups', {'select': '*'}, 'product_id', productIds);
    final variantIds = [for (final v in variants) v['id'] as String];
    final vmg = await _getIn('variant_modifier_groups', {'select': '*'}, 'variant_id', variantIds);

    final groupIds = {
      for (final r in pmg) r['modifier_group_id'] as String,
      for (final r in vmg) r['modifier_group_id'] as String,
    };
    final modsByGroup = <String, List<dynamic>>{};
    final ownGroups = <String>{};
    // The outlet's modifier groups in the active menu: tells an item's own add-ons from the reusable
    // groups. If this table isn't readable the menu still loads, with every add-on shown as shared.
    var modGroupRows = <dynamic>[];
    try {
      modGroupRows = await _get('modifier_groups', {
        'select': 'id,name,description',
        'outlet_id': 'eq.$outletId',
        ...versionFilter,
        'is_active': 'eq.true',
        'order': 'display_order.asc',
      });
    } on BackofficeException {
      // keep going without group info
    }
    for (final g in modGroupRows) {
      if (((g['description'] as String?) ?? '').startsWith(MenuAdminApi.addonMarker)) ownGroups.add(g['id'] as String);
    }
    // A switched-off group stops contributing add-ons (only when the table is readable to tell).
    final liveGroups = {for (final g in modGroupRows) g['id'] as String};
    final sharedGroupRows = [for (final g in modGroupRows) if (!ownGroups.contains(g['id'])) g];
    final sharedIds = {for (final g in sharedGroupRows) g['id'] as String};
    final modGroupIds = {...groupIds, ...sharedIds};
    if (modGroupIds.isNotEmpty) {
      final mods = await _getIn('modifiers', {
        'select': '*',
        'is_active': 'eq.true',
        'order': 'display_order.asc',
      }, 'modifier_group_id', modGroupIds);
      for (final m in mods) {
        modsByGroup.putIfAbsent(m['modifier_group_id'] as String, () => []).add(m);
      }
    }

    bool live(String gid) => liveGroups.isEmpty || liveGroups.contains(gid);
    final variantToProduct = {for (final v in variants) v['id'] as String: v['product_id'] as String};
    final groupsByProduct = <String, Set<String>>{};
    for (final r in pmg) {
      if (live(r['modifier_group_id'] as String)) groupsByProduct.putIfAbsent(r['product_id'] as String, () => {}).add(r['modifier_group_id'] as String);
    }
    for (final r in vmg) {
      final pid = variantToProduct[r['variant_id']];
      if (pid != null && live(r['modifier_group_id'] as String)) groupsByProduct.putIfAbsent(pid, () => {}).add(r['modifier_group_id'] as String);
    }

    final items = <MenuItem>[];
    for (final p in products) {
      final pid = p['id'] as String;
      final itemVariants = [
        for (final v in variantsByProduct[pid] ?? const []) Variant(v['name'] as String, (v['price'] as num).toDouble(),
              kotGroup: activeGroups.contains(v['kot_group_id']) ? v['kot_group_id'] as String : null,
              id: v['id'] as String)
      ];
      final itemAddons = <Addon>[];
      for (final gid in groupsByProduct[pid] ?? const <String>{}) {
        for (final m in modsByGroup[gid] ?? const []) {
          itemAddons.add(Addon(m['name'] as String, (m['price'] as num).toDouble(), id: m['id'] as String?, own: ownGroups.contains(gid), groupId: gid));
        }
      }
      final basePrice = (p['base_price'] as num?)?.toDouble();
      final kitchenNotes = ((p['kitchen_notes'] as String?) ?? '')
          .split('|')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      // A product's category_id may point straight at a sub-category (e.g. "Alfaham");
      // resolve up to its parent for the top-level tile, keeping the leaf as subCat.
      final rawCatId = p['category_id'] as String?;
      final parentId = parentIdByCat[rawCatId];
      items.add(MenuItem(
        id: pid,
        code: p['item_code'] as String? ?? '',
        cat: catNameById[parentId ?? rawCatId] ?? 'Uncategorised',
        subCat: parentId == null ? '' : (catNameById[rawCatId] ?? ''),
        name: p['name'] as String,
        desc: p['description'] as String? ?? '',
        price: basePrice ?? (itemVariants.isNotEmpty ? itemVariants.first.price : 0),
        veg: (p['type'] as String?) == 'veg',
        variants: itemVariants,
        addons: itemAddons,
        kitchenNotes: kitchenNotes,
        kotGroup: groupByProduct[pid],
        foodType: ((p['type'] as String?) ?? '').replaceAll('_', '-'),
        isMrp: p['is_mrp'] as bool? ?? false,
        openPrice: p['is_open_price'] as bool? ?? false,
        dailyPrice: p['is_daily_price'] as bool? ?? false,
        meals: {...(p['meal_periods'] as List? ?? []).cast<String>()},
        addonGroupIds: {for (final g in groupsByProduct[pid] ?? const <String>{}) if (sharedIds.contains(g)) g},
      ));
    }

    // An uploaded menu can leave categories no product points at; showing them gives dead tiles.
    final used = {for (final i in items) i.cat};
    final addonGroups = [
      for (final g in sharedGroupRows)
        AddonGroup(g['id'] as String, g['name'] as String, [
          for (final m in modsByGroup[g['id']] ?? const [])
            Addon(m['name'] as String, (m['price'] as num).toDouble(), id: m['id'] as String?, groupId: g['id'] as String),
        ]),
    ];
    return BackofficeMenu([for (final c in categoryNames) if (used.contains(c)) c], items, outlet, tables, kotGroups, subCatsByParent, addonGroups);
  }
}
