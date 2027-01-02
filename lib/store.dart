import 'package:flutter/painting.dart' show Color;
import 'plain_error.dart';
import 'theme.dart' show seatedColor, orderedColor, billedColor;
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:unified_esc_pos_printer/unified_esc_pos_printer.dart' as esc;
import 'auth/supabase_auth_api.dart';
import 'backoffice_api.dart';
import 'db/app_database.dart';
import 'models.dart';
import 'link/link_models.dart';
import 'print_layout.dart';
import 'dart:io' show Platform;
import 'sync/bill_sync_api.dart';
import 'sync/day_report_api.dart';
import 'sync/device_api.dart';
import 'updater.dart';
import 'sync/menu_admin_api.dart';
import 'sync/outlet_config_api.dart';
import 'sync/tables_api.dart';
import 'sync/web_order_api.dart';

class Store extends ChangeNotifier {
  /// [mirror]: a captain device's copy of the main POS. Its data comes from the
  /// POS over the restaurant Wi-Fi (see lib/link), so it never syncs the menu
  /// from the backoffice or talks to printers itself, and it keeps its own
  /// database file ([dbName], e.g. the kitchen display's own).
  Store({this.mirror = false, String? dbName}) : _db = AppDatabase(name: dbName ?? (mirror ? 'bpos_captain' : 'bistro_pos')) {
    _loadPersisted().catchError((Object e) => debugPrint('Loading saved data failed: $e')).whenComplete(_markReady);
  }

  final bool mirror;

  final _ready = Completer<void>();
  void _markReady() {
    if (!_ready.isCompleted) _ready.complete();
  }

  /// Completes once saved data (menu, tables, paired captains…) is loaded from
  /// this device, without waiting on the network. The captain link waits on it,
  /// so a captain reconnecting while the POS is still starting up isn't told
  /// it's unknown and sent back to pairing.
  Future<void> get ready => _ready.future;

  // ---------- signed-in session (BPOS only; Captain stays unauthenticated) ----------
  String? authUserId;
  String? sessionEmail;
  String? sessionFullName;
  String? sessionAccessToken;
  String? roleCode;
  String? roleName;
  Set<String> permissions = {};

  bool get isSignedIn => authUserId != null;
  bool can(String permission) => permissions.contains(permission);

  void applySession({
    required String authUserId,
    required String email,
    required String fullName,
    required String accessToken,
    required String roleCode,
    required String roleName,
    required Set<String> permissions,
  }) {
    this.authUserId = authUserId;
    sessionEmail = email;
    sessionFullName = fullName;
    // An empty token means the PIN unlocked this till offline: no server session yet, so everything
    // that needs one waits (null token) until AuthGate gets a real one.
    sessionAccessToken = accessToken.isEmpty ? null : accessToken;
    this.roleCode = roleCode;
    this.roleName = roleName;
    this.permissions = permissions;
    notifyListeners();
    syncOutletConfig();
    heartbeat();
  }

  void clearSession() {
    authUserId = null;
    sessionEmail = null;
    sessionFullName = null;
    sessionAccessToken = null;
    roleCode = null;
    roleName = null;
    permissions = {};
    notifyListeners();
  }

  List<String> categories = [];
  List<String> get floors => {for (final t in tables) t.floor}.toList()..sort();

  final List<MenuItem> menu = [];
  final Set<String> itemOff = {};
  final Set<String> catOff = {};
  final Map<String, int> stock = {};
  final List<TableModel> tables = [];
  final List<Order> orders = [];
  final List<Order> history = [];
  final List<Kot> kots = [];
  final List<PosPrinter> printers = [];
  int _orderSeq = 0, _kotSeq = 0, _billSeq = 0, _taSeq = 0;

  void touch() => notifyListeners();

  // ---------- items turned off for the day ----------
  String? _offDay;

  /// Items and categories turned off come back on with the next business day.
  /// Only the POS decides; captain and kitchen devices mirror it.
  Future<void> turnItemsOnForNewDay([DateTime? now]) async {
    if (mirror) return;
    final day = businessDayKey(now ?? DateTime.now());
    if (day == _offDay) return;
    // No stored day (first run with this): leave things as staff set them.
    if (_offDay != null && (itemOff.isNotEmpty || catOff.isNotEmpty)) {
      itemOff.clear();
      catOff.clear();
      notifyListeners();
    }
    _offDay = day;
    await _setSetting('offDay', day);
  }

  // ---------- day closing (BOPS daily report) ----------
  /// Closings entered on this till, by business date.
  final Map<String, DayClosing> dayClosings = {};
  /// BOPS's UPI and other sources, remembered so a day can be closed offline.
  List<ReportSource> reportSources = [];
  bool _sendingClosings = false;

  DayReportApi? dayReportApi() {
    final token = sessionAccessToken;
    return token == null || token.isEmpty ? null : DayReportApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token);
  }

  /// This till's takings for a business day: cash, and UPI by the UPI ID paid to.
  ({double cash, Map<String, double> upi, int bills}) dayTakings(String date) {
    var cash = 0.0, bills = 0;
    final upi = <String, double>{};
    void add(Payment p, double amount) {
      if (p.method == 'Cash') {
        cash += amount;
      } else {
        upi[p.upiLabel] = (upi[p.upiLabel] ?? 0) + amount;
      }
    }

    for (final o in [...orders, ...history]) {
      if (o.voided) continue;
      if (o.payments.isNotEmpty && businessDayKey(o.billedAt ?? o.at) == date) {
        bills++;
        for (final p in o.payments) {
          add(p, p.amount);
        }
      }
      for (final r in o.refunds) {
        if (businessDayKey(r.at) == date) add(o.payments[r.paymentIndex], -r.amount);
      }
    }
    return (cash: cash, upi: upi, bills: bills);
  }

  Future<void> _saveClosings() async {
    await _setSetting('dayClosings', jsonEncode({for (final e in dayClosings.entries) e.key: e.value.toJson()}));
    await _setSetting('reportSources', jsonEncode(reportSources.map((s) => s.toJson()).toList()));
  }

  void rememberReportSources(List<ReportSource> sources) {
    reportSources = sources;
    _saveClosings();
  }

  /// Saves the closing on the till first, then tries to send it to BOPS.
  Future<DayClosing> closeDay(DayClosing c) async {
    dayClosings[c.date] = c;
    await _saveClosings();
    notifyListeners();
    await sendDayClosings();
    return dayClosings[c.date]!;
  }

  /// Sends whatever is still waiting; offline or signed out, it stays waiting.
  Future<void> sendDayClosings() async {
    final api = dayReportApi();
    if (mirror || api == null || _sendingClosings) return;
    _sendingClosings = true;
    try {
      for (final c in dayClosings.values.where((c) => c.status == 'pending' && c.outletCode == backofficeOutletCode).toList()) {
        DayClosing next;
        try {
          await api.save(c, bposOutletId: await _resolveOutletId(), userId: authUserId);
          next = c.withStatus('synced');
        } on DayReportConflict catch (e) {
          next = c.withStatus('conflict', '$e');
        } on DayReportException catch (e) {
          next = c.withStatus('pending', e.message);
        } catch (_) {
          next = c.withStatus('pending', 'Could not reach BOPS');
        }
        // Closed again while this one was on its way: send the newer one next time.
        if (identical(dayClosings[c.date], c)) dayClosings[c.date] = next;
      }
      await _saveClosings();
      notifyListeners();
    } finally {
      _sendingClosings = false;
    }
  }

  // ---------- unsent order drafts ----------
  /// Unsent carts by order screen ('new', 'fast' or 'order:<id>'). Deliberately
  /// not a [notifyListeners] change: only the screen that owns one shows it.
  final Map<String, OrderDraft> orderDrafts = {};
  Timer? _draftDebounce;

  void saveDraft(String key, OrderDraft? draft) {
    if (draft == null) {
      if (orderDrafts.remove(key) == null) return;
    } else {
      orderDrafts[key] = draft;
    }
    _draftDebounce?.cancel();
    _draftDebounce = Timer(const Duration(milliseconds: 500), _saveDrafts);
  }

  Future<void> _saveDrafts() =>
      _setSetting('orderDrafts', jsonEncode({for (final e in orderDrafts.entries) e.key: e.value.toJson()}));

  // ---------- debounced operational save ----------
  Timer? _saveDebounce;
  @override
  void notifyListeners() {
    // Async work (loading, connectivity, a captain dropping off) can finish
    // after the store is gone; there's nobody left to tell or anything to save.
    if (_disposed) return;
    super.notifyListeners();
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 500), _saveOperational);
  }

  // ---------- local persistence (Drift/SQLite) ----------
  // A real local database, not just a bag of shared_preferences strings — every
  // collection is its own table (one row per entity, id + JSON payload, see
  // lib/db/app_database.dart), so a single changed order no longer means
  // re-serializing every order. Keeps a synced menu/printer/order setup across
  // app restarts, so re-opening the app doesn't fall back to empty state.
  final AppDatabase _db;

  Future<String?> _getSetting(String key) async {
    final row = await (_db.select(_db.settingsRows)..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  Future<void> _setSetting(String key, String value) async {
    await _db.into(_db.settingsRows).insertOnConflictUpdate(SettingsRowsCompanion.insert(key: key, value: value));
  }

  Future<void> _loadPersisted() async {
    backofficeUrl = await _getSetting('backofficeUrl') ?? backofficeUrl;
    backofficeKey = await _getSetting('backofficeKey') ?? backofficeKey;
    final savedOutlet = await _getSetting('backofficeOutletCode');
    backofficeOutletCode = savedOutlet ?? backofficeOutletCode;
    // Tills set up before the outlet picker existed already belong to their outlet.
    outletBound = savedOutlet != null || await _getSetting('lastMenuSync') != null;
    webMenuBaseUrl = await _getSetting('webMenuBaseUrl') ?? webMenuBaseUrl;
    priceChangeScope = await _getSetting('priceChangeScope') ?? priceChangeScope;
    outletName = await _getSetting('outletName') ?? outletName;
    outletAddress = await _getSetting('outletAddress') ?? outletAddress;
    outletPhone = await _getSetting('outletPhone') ?? outletPhone;
    outletConfigDirty = await _getSetting('outletConfigDirty') == '1';
    await _loadKotConfig();
    await _loadCaptains();
    final groupsStr = await _getSetting('addonGroups');
    if (groupsStr != null) {
      try {
        addonGroups = (jsonDecode(groupsStr) as List).map((e) => AddonGroup.fromJson(e as Map<String, dynamic>)).toList();
      } catch (_) {
        // Corrupt value: no shared groups until the next menu sync.
      }
    }
    final periodsStr = await _getSetting('mealPeriods');
    if (periodsStr != null) {
      try {
        mealPeriods = (jsonDecode(periodsStr) as List).map((e) => MealPeriod.fromJson(e as Map<String, dynamic>)).toList();
      } catch (_) {
        // Corrupt value: no meal periods rather than failing startup.
      }
    }
    final layoutStr = await _getSetting('printLayout');
    if (layoutStr != null) {
      try {
        printLayout = PrintLayout.fromJson(jsonDecode(layoutStr) as Map<String, dynamic>);
      } catch (_) {
        // Corrupt value: keep the defaults rather than failing startup.
      }
    }

    final menuRows = await _db.select(_db.menuItemRows).get();
    final catRows = await (_db.select(_db.categoryRows)
          ..orderBy([(t) => OrderingTerm(expression: t.displayOrder)]))
        .get();
    final hasMenuCache = menuRows.isNotEmpty;
    if (hasMenuCache) {
      menu
        ..clear()
        ..addAll(menuRows.map((r) => MenuItem.fromJson(jsonDecode(r.json) as Map<String, dynamic>)));
      categories = catRows.map((r) => r.name).toList();
    }
    final syncStr = await _getSetting('lastMenuSync');
    if (syncStr != null) lastMenuSync = DateTime.tryParse(syncStr);

    final printerRows = await _db.select(_db.printerRows).get();
    printers
      ..clear()
      ..addAll(printerRows.map((r) => PosPrinter.fromJson(jsonDecode(r.json) as Map<String, dynamic>)));

    final tableRows = await _db.select(_db.diningTableRows).get();
    tables
      ..clear()
      ..addAll(tableRows.map((r) => TableModel.fromJson(jsonDecode(r.json) as Map<String, dynamic>)));

    final orderRows = await _db.select(_db.orderRows).get();
    orders.addAll(orderRows.map((r) => Order.fromJson(jsonDecode(r.json) as Map<String, dynamic>)));

    final kotRows = await _db.select(_db.kotRows).get();
    kots.addAll(kotRows.map((r) => Kot.fromJson(jsonDecode(r.json) as Map<String, dynamic>)));
    _relinkKotLines();

    final historyRows = await _db.select(_db.historyRows).get();
    history.addAll(historyRows.map((r) => Order.fromJson(jsonDecode(r.json) as Map<String, dynamic>)));
    await _loadBillSyncStatus();

    final itemOffRows = await _db.select(_db.itemOffRows).get();
    itemOff.addAll(itemOffRows.map((r) => r.id));
    final catOffRows = await _db.select(_db.catOffRows).get();
    catOff.addAll(catOffRows.map((r) => r.id));

    final stockRows = await _db.select(_db.stockRows).get();
    for (final r in stockRows) {
      stock[r.itemId] = r.qty;
    }

    _orderSeq = int.tryParse(await _getSetting('orderSeq') ?? '') ?? _orderSeq;
    _kotSeq = int.tryParse(await _getSetting('kotSeq') ?? '') ?? _kotSeq;
    _billSeq = int.tryParse(await _getSetting('billSeq') ?? '') ?? _billSeq;
    _taSeq = int.tryParse(await _getSetting('taSeq') ?? '') ?? _taSeq;
    _offDay = await _getSetting('offDay');
    await turnItemsOnForNewDay();
    try {
      final closings = jsonDecode(await _getSetting('dayClosings') ?? '{}') as Map<String, dynamic>;
      for (final e in closings.entries) {
        dayClosings[e.key] = DayClosing.fromJson(e.value as Map<String, dynamic>);
      }
      reportSources = [
        for (final e in jsonDecode(await _getSetting('reportSources') ?? '[]') as List)
          ReportSource.fromJson(e as Map<String, dynamic>)
      ];
    } catch (_) {
      // Corrupt value: BOPS still has everything already sent.
    }
    approveCaptainKots = await _getSetting('approveCaptainKots') == '1';
    try {
      kotRequests.addAll([
        for (final e in jsonDecode(await _getSetting('kotRequests') ?? '[]') as List) KotRequest.fromJson(e as Map<String, dynamic>)
      ]);
    } catch (_) {
      // Corrupt value: the captain sends those items again.
    }
    final draftStr = await _getSetting('orderDrafts');
    if (draftStr != null) {
      try {
        for (final e in (jsonDecode(draftStr) as Map<String, dynamic>).entries) {
          orderDrafts.putIfAbsent(e.key, () => OrderDraft.fromJson(e.value as Map<String, dynamic>, menu));
        }
      } catch (_) {
        // Corrupt value: lose the unsent carts rather than failing startup.
      }
    }
    notifyListeners();
    _markReady();

    // First-ever launch (nothing cached yet): pull the real menu straight away instead
    // of sitting empty until someone finds Settings.
    if (mirror) return;
    if (!hasMenuCache) {
      try {
        await syncMenu();
      } catch (_) {
        // Stays empty with lastSyncError set; Settings surfaces it for a manual retry.
      }
    }

    _wireBackgroundSync();
    checkPrinters();
  }

  Future<void> _saveMenu() async {
    await _db.batch((b) {
      b.deleteAll(_db.menuItemRows);
      b.insertAll(_db.menuItemRows,
          menu.map((m) => MenuItemRowsCompanion.insert(id: m.id, json: jsonEncode(m.toJson()))));
      b.deleteAll(_db.categoryRows);
      b.insertAll(_db.categoryRows, [
        for (var i = 0; i < categories.length; i++) CategoryRowsCompanion.insert(name: categories[i], displayOrder: i),
      ]);
    });
    if (lastMenuSync != null) await _setSetting('lastMenuSync', lastMenuSync!.toIso8601String());
    await _setSetting('outletName', outletName);
    await _setSetting('outletAddress', outletAddress);
    await _setSetting('outletPhone', outletPhone);
  }

  Future<void> _savePrinters({bool upload = true}) async {
    if (upload) _markOutletConfigDirty();
    await _db.batch((b) {
      b.deleteAll(_db.printerRows);
      b.insertAll(
          _db.printerRows, printers.map((p) => PrinterRowsCompanion.insert(id: p.id, json: jsonEncode(p.toJson()))));
    });
  }

  Future<void> _saveTables() async {
    await _db.batch((b) {
      b.deleteAll(_db.diningTableRows);
      b.insertAll(_db.diningTableRows,
          tables.map((t) => DiningTableRowsCompanion.insert(id: t.id, json: jsonEncode(t.toJson()))));
    });
  }

  /// Everything that changes during a shift — active/settled orders, KOTs, seated
  /// parties, availability toggles, stock, sequence counters — saved as one
  /// debounced bundle (see the `notifyListeners` override) so nothing needs its
  /// own explicit save call at every call site.
  Future<void> _saveOperational() async {
    await _db.batch((b) {
      b.deleteAll(_db.orderRows);
      b.insertAll(_db.orderRows,
          orders.map((o) => OrderRowsCompanion.insert(id: Value(o.id), json: jsonEncode(o.toJson()))));

      b.deleteAll(_db.kotRows);
      b.insertAll(
          _db.kotRows, kots.map((k) => KotRowsCompanion.insert(no: Value(k.no), json: jsonEncode(k.toJson()))));

      b.deleteAll(_db.historyRows);
      b.insertAll(_db.historyRows,
          history.map((o) => HistoryRowsCompanion.insert(id: Value(o.id), json: jsonEncode(o.toJson()))));

      b.deleteAll(_db.diningTableRows);
      b.insertAll(_db.diningTableRows,
          tables.map((t) => DiningTableRowsCompanion.insert(id: t.id, json: jsonEncode(t.toJson()))));

      b.deleteAll(_db.itemOffRows);
      b.insertAll(_db.itemOffRows, itemOff.map((id) => ItemOffRowsCompanion.insert(id: id)));

      b.deleteAll(_db.catOffRows);
      b.insertAll(_db.catOffRows, catOff.map((id) => CatOffRowsCompanion.insert(id: id)));

      b.deleteAll(_db.stockRows);
      b.insertAll(_db.stockRows, stock.entries.map((e) => StockRowsCompanion.insert(itemId: e.key, qty: e.value)));
    });
    await _setSetting('orderSeq', '$_orderSeq');
    await _setSetting('kotSeq', '$_kotSeq');
    await _setSetting('billSeq', '$_billSeq');
    await _setSetting('taSeq', '$_taSeq');
  }

  Future<void> _saveBackofficeConfig() async {
    await _setSetting('backofficeUrl', backofficeUrl);
    await _setSetting('backofficeKey', backofficeKey);
    await _setSetting('backofficeOutletCode', backofficeOutletCode);
  }

  // ---------- background sync ----------
  bool isOnline = true;
  bool autoSyncEnabled = true;
  DateTime? lastSyncAttempt;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _periodicSyncTimer;

  void _wireBackgroundSync() {
    Connectivity().checkConnectivity().then((r) => _applyConnectivity(r, triggerSync: false));
    _connectivitySub = Connectivity().onConnectivityChanged.listen(_applyConnectivity);
    _periodicSyncTimer = Timer.periodic(const Duration(minutes: 15), (_) => _backgroundSync());
    // Only the Main POS watches the web-order inbox; captain mirrors never talk to the backoffice.
    if (!mirror) _webOrderTimer = Timer.periodic(const Duration(seconds: 20), (_) => pollWebOrders());
    if (!mirror) _heartbeatTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      turnItemsOnForNewDay();
      heartbeat();
    });
  }

  void _applyConnectivity(List<ConnectivityResult> result, {bool triggerSync = true}) {
    final wasOnline = isOnline;
    isOnline = result.any((r) => r != ConnectivityResult.none);
    notifyListeners();
    if (triggerSync && isOnline && !wasOnline) _backgroundSync();
    // LAN printers sit on the same network: re-check them when it comes back.
    if (triggerSync && isOnline && !wasOnline) checkPrinters();
  }

  Future<void> _backgroundSync() async {
    if (!autoSyncEnabled || !isOnline || syncingMenu) return;
    try {
      await syncMenu();
    } catch (_) {
      // lastSyncError is already set by syncMenu; Settings surfaces it.
    }
    await syncOutletConfig();
    await _flushTables();
    await _syncPendingBills();
    await sendDayClosings();
  }

  // ---------- settled-bill sync (Supabase) ----------
  // Pushes every settled bill (table session + party + order + items + bill +
  // payments) to the bpos schema in the background — see settle() for where
  // an order is queued, and lib/sync/bill_sync_api.dart for the actual push.
  // The push itself is entirely silent (no dialog/toast); [billSyncStatus]
  // below is read by Settings → Settled bills so the state is visible without
  // interrupting anyone.

  bool _syncingBills = false;
  String? _cachedOutletId;
  String? _cachedOutletIdForCode;

  /// Local order id → where its push to Supabase stands. In memory only
  /// (reloaded from [_db] at startup); kept live so the settled-bills screen
  /// just rebuilds on [notifyListeners] like everything else in this Store.
  final Map<int, BillSyncStatus> billSyncStatus = {};

  /// Settled, non-voided orders — what Settings → Settled bills lists,
  /// newest first.
  List<Order> get settledBills => history.where((o) => !o.voided).toList()
    ..sort((a, b) => (b.billedAt ?? b.at).compareTo(a.billedAt ?? a.at));

  Future<void> _loadBillSyncStatus() async {
    final rows = await _db.select(_db.pendingBillSyncRows).get();
    billSyncStatus
      ..clear()
      ..addEntries(rows.map((r) => MapEntry(r.orderId, _statusOf(r))));
  }

  BillSyncStatus _statusOf(PendingBillSyncRow r) => BillSyncStatus(
      switch (r.status) { 'synced' => BillSyncState.synced, 'failed' => BillSyncState.failed, _ => BillSyncState.pending },
      attempts: r.attempts,
      lastError: r.lastError);

  Future<void> _setBillSyncStatus(int orderId, String status, int attempts, String? error) async {
    await _db.into(_db.pendingBillSyncRows).insertOnConflictUpdate(PendingBillSyncRowsCompanion.insert(
        orderId: Value(orderId), status: Value(status), attempts: Value(attempts), lastError: Value(error)));
    billSyncStatus[orderId] = _statusOf(PendingBillSyncRow(orderId: orderId, status: status, attempts: attempts, lastError: error));
    notifyListeners();
  }

  Future<String> resolveOutletId() => _resolveOutletId();

  Future<String> _resolveOutletId() async {
    if (_cachedOutletId != null && _cachedOutletIdForCode == backofficeOutletCode) return _cachedOutletId!;
    final id = await SupabaseAuthApi(baseUrl: backofficeUrl, anonKey: backofficeKey).resolveOutletId(backofficeOutletCode);
    _cachedOutletId = id;
    _cachedOutletIdForCode = backofficeOutletCode;
    return id;
  }

  Order? _historyById(int id) {
    for (final o in history) {
      if (o.id == id) return o;
    }
    return null;
  }

  Future<void> _enqueueBillSync(Order o) async {
    // Only the Main POS pushes to Supabase; a captain mirror's own copy of
    // this Store never talks to the backoffice directly (CLAUDE.md §21).
    if (mirror) return;
    await _setBillSyncStatus(o.id, 'pending', 0, null);
  }

  /// A bad order (wrong role, no configured payment method, no synced table)
  /// fails the same way every retry — stop trying it instead of looping.
  static const _maxBillSyncAttempts = 20;

  /// Resets a failed (or stuck) push back to pending — the retry button on
  /// the settled-bills screen.
  void retryBillSync(Order o) {
    _setBillSyncStatus(o.id, 'pending', 0, null).then((_) {
      if (isOnline) _syncPendingBills();
    });
  }

  Future<void> _syncPendingBills() async {
    if (_syncingBills || !isOnline) return;
    final token = sessionAccessToken;
    if (token == null || token.isEmpty) return; // nobody signed in on this device right now
    _syncingBills = true;
    try {
      final pending = await (_db.select(_db.pendingBillSyncRows)..where((t) => t.status.equals('pending'))).get();
      if (pending.isEmpty) return;

      String? outletId;
      Map<String, String>? paymentMethodIds;
      try {
        outletId = await _resolveOutletId();
      } catch (_) {
        return; // can't reach the backoffice right now; try again next cycle
      }
      final api = BillSyncApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token);

      for (final row in pending) {
        final o = _historyById(row.orderId);
        if (o == null) {
          // Order no longer exists locally (e.g. cleared data) — nothing left to push.
          await (_db.delete(_db.pendingBillSyncRows)..where((t) => t.orderId.equals(row.orderId))).go();
          billSyncStatus.remove(row.orderId);
          continue;
        }
        String? tableRemoteId;
        if (o.type == OrderType.dineIn) {
          if (o.tableId == null) {
            await _setBillSyncStatus(o.id, 'failed', row.attempts, 'Dine-in order has no table');
            continue;
          }
          final tIdx = tables.indexWhere((t) => t.id == o.tableId);
          tableRemoteId = tIdx == -1 ? null : tables[tIdx].remoteId;
        }
        if (o.type == OrderType.dineIn && tableRemoteId == null) {
          // Table hasn't been through a menu sync since this feature shipped
          // (or isn't in the backoffice) — retryable, a menu sync may fix it.
          await _setBillSyncStatus(o.id, 'pending', row.attempts + 1, 'Table not yet synced from backoffice');
          continue;
        }
        try {
          paymentMethodIds ??= await api.fetchPaymentMethodIds(outletId);
          await api.pushSettledOrder(o, outletId: outletId, tableRemoteId: tableRemoteId, paymentMethodIds: paymentMethodIds);
          await _setBillSyncStatus(o.id, 'synced', row.attempts + 1, null);
        } catch (e) {
          final retryable = e is! BillSyncException || e.retryable;
          final attempts = row.attempts + 1;
          final message = '$e';
          await _setBillSyncStatus(o.id, !retryable || attempts >= _maxBillSyncAttempts ? 'failed' : 'pending', attempts, message);
        }
      }
    } finally {
      _syncingBills = false;
    }
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _connectivitySub?.cancel();
    _periodicSyncTimer?.cancel();
    _webOrderTimer?.cancel();
    _heartbeatTimer?.cancel();
    _saveDebounce?.cancel();
    _draftDebounce?.cancel();
    _notices.close();
    _revoked.close();
    super.dispose();
  }

  // ---------- reusable add-on groups ----------
  /// Shared add-on groups (e.g. "Alfaham extras") of the active menu; items pick them in the editor.
  List<AddonGroup> addonGroups = [];

  /// Items using the group.
  int itemsUsingGroup(String id) => menu.where((m) => m.addonGroupIds.contains(id)).length;

  /// The add-ons an item should carry: its own, any from shared groups it doesn't manage here
  /// (variant-level ones from the backoffice), then those of the [groupIds] it uses.
  List<Addon> addonsFor(MenuItem m, Set<String> groupIds, {List<Addon>? own}) => [
        for (final a in own ?? m.addons)
          if (a.own) a,
        for (final a in m.addons)
          if (!a.own && !m.addonGroupIds.contains(a.groupId) && !groupIds.contains(a.groupId)) a,
        for (final g in addonGroups)
          if (groupIds.contains(g.id)) ...g.addons,
      ];

  Future<void> _afterGroupChange() async {
    for (final (i, m) in menu.indexed.toList()) {
      if (m.addonGroupIds.isEmpty) continue;
      final ids = {for (final id in m.addonGroupIds) if (addonGroups.any((g) => g.id == id)) id};
      menu[i] = m.withAddons(addonsFor(m, ids), ids);
    }
    await _setSetting('addonGroups', jsonEncode(addonGroups.map((g) => g.toJson()).toList()));
    await _saveMenu();
    notifyListeners();
  }

  /// Creates ([g].id empty) or updates a reusable add-on group in the backoffice, then refreshes
  /// the add-ons of every item that uses it.
  Future<AddonGroup> saveAddonGroup(AddonGroup g) async {
    final i = addonGroups.indexWhere((x) => x.id == g.id);
    final saved = await (await _menuAdmin()).saveAddonGroup(g, i < 0 ? const [] : addonGroups[i].addons);
    i < 0 ? addonGroups = [...addonGroups, saved] : addonGroups[i] = saved;
    await _afterGroupChange();
    return saved;
  }

  /// Makes [itemIds] the items offering the group, changing only those that differ. Items saved before
  /// a failure stay saved, here and in the backoffice.
  Future<void> setGroupItems(String groupId, Set<String> itemIds) async {
    final changed = [
      for (final m in menu)
        if (m.addonGroupIds.contains(groupId) != itemIds.contains(m.id)) m.id
    ];
    if (changed.isEmpty) return;
    final api = await _menuAdmin();
    try {
      for (final id in changed) {
        final on = itemIds.contains(id);
        await api.setGroupLink(id, groupId, on);
        final i = menu.indexWhere((m) => m.id == id);
        if (i < 0) continue;
        final m = menu[i];
        final ids = on ? {...m.addonGroupIds, groupId} : m.addonGroupIds.difference({groupId});
        menu[i] = m.withAddons(addonsFor(m, ids), ids);
      }
    } finally {
      await _saveMenu();
      notifyListeners();
    }
  }

  Future<void> removeAddonGroup(String id) async {
    await (await _menuAdmin()).deactivateAddonGroup(id);
    addonGroups = [for (final g in addonGroups) if (g.id != id) g];
    await _afterGroupChange();
  }

  // ---------- meal periods ----------
  List<MealPeriod> mealPeriods = [];

  void setMealPeriods(List<MealPeriod> v) {
    mealPeriods = List.of(v);
    notifyListeners();
    _setSetting('mealPeriods', jsonEncode(mealPeriods.map((p) => p.toJson()).toList()));
    _markOutletConfigDirty();
  }

  // ---------- outlet config (Supabase bpos.outlet_settings) ----------
  // Print layout (with the payment-QR UPI IDs) and meal periods are outlet-wide, so they
  // live in Supabase and every till of the outlet shares them. A local edit is saved here
  // first and uploaded as soon as possible; until it is, [outletConfigDirty] holds it and
  // downloads don't overwrite it. Printers and KOT routing stay per device.

  /// Local print layout / meal period edits not uploaded yet.
  bool outletConfigDirty = false;
  String? outletConfigError;
  bool _syncingOutletConfig = false;

  void _markOutletConfigDirty() {
    if (mirror) return;
    outletConfigDirty = true;
    _setSetting('outletConfigDirty', '1');
    syncOutletConfig();
  }

  /// Uploads local edits if there are any, otherwise takes the outlet's saved config.
  /// Needs a signed-in user; quietly waits for the next try when offline.
  Future<void> syncOutletConfig() async {
    final token = sessionAccessToken;
    if (mirror || token == null || !isOnline || _syncingOutletConfig) return;
    _syncingOutletConfig = true;
    try {
      final api = OutletConfigApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token);
      final outletId = await _resolveOutletId();
      if (outletConfigDirty) {
        await api.save(outletId, {
          'print_layout': printLayout.toJson(),
          'meal_periods': mealPeriods.map((p) => p.toJson()).toList(),
          'pos_config': _posConfigJson(),
        });
        outletConfigDirty = false;
        await _setSetting('outletConfigDirty', '0');
      } else {
        final row = await api.fetch(outletId);
        // Nothing saved for the outlet yet (tills set up before this lived in Supabase):
        // this till's setup becomes the outlet's, if the user may change settings.
        final missing = {
          if (row?['print_layout'] == null) 'print_layout': printLayout.toJson(),
          if (row?['meal_periods'] == null) 'meal_periods': mealPeriods.map((p) => p.toJson()).toList(),
          if (row?['pos_config'] == null) 'pos_config': _posConfigJson(),
        };
        if (missing.isNotEmpty && can('settings.manage')) await api.save(outletId, missing);
        // A newer local edit made while the download was in flight wins.
        if (row != null && !outletConfigDirty) {
          if (row['print_layout'] case final Map<String, dynamic> l) {
            printLayout = PrintLayout.fromJson(l);
            await _setSetting('printLayout', jsonEncode(printLayout.toJson()));
          }
          if (row['meal_periods'] case final List<dynamic> p) {
            mealPeriods = p.map((e) => MealPeriod.fromJson(e as Map<String, dynamic>)).toList();
            await _setSetting('mealPeriods', jsonEncode(mealPeriods.map((m) => m.toJson()).toList()));
          }
          if (row['pos_config'] case final Map<String, dynamic> c) await _applyPosConfig(c);
        }
      }
      outletConfigError = null;
    } catch (e) {
      outletConfigError = plainError(e);
    } finally {
      _syncingOutletConfig = false;
      notifyListeners();
    }
  }

  /// Outlet-wide settings that used to live only on each till: the web menu address, which
  /// printer each KOT group prints on, and the LAN printers. Bluetooth/USB printers belong to the
  /// one device they are paired with, so they are never uploaded.
  Map<String, dynamic> _posConfigJson() => {
        'web_menu_base_url': webMenuBaseUrl,
        'kot_routes': {for (final e in kotRoutes.entries) e.key: e.value.toList()},
        'printers': [for (final p in printers) if (p.conn == PrinterConn.lan) p.toJson()],
      };

  Future<void> _applyPosConfig(Map<String, dynamic> c) async {
    if (c['web_menu_base_url'] case final String u) {
      webMenuBaseUrl = u;
      await _setSetting('webMenuBaseUrl', u);
    }
    if (c['printers'] case final List<dynamic> remote) {
      final lan = <PosPrinter>[];
      for (final e in remote) {
        try {
          lan.add(PosPrinter.fromJson(e as Map<String, dynamic>));
        } catch (_) {}
      }
      // Keep this device's own Bluetooth/USB printers; the outlet's LAN printers replace local LAN ones.
      final keep = printers.where((p) => p.conn != PrinterConn.lan && !lan.any((l) => l.id == p.id)).toList();
      final before = jsonEncode([for (final p in printers) p.toJson()]);
      final merged = [...lan, ...keep];
      if (jsonEncode([for (final p in merged) p.toJson()]) != before) {
        printers
          ..clear()
          ..addAll(merged);
        await _savePrinters(upload: false);
        checkPrinters();
      }
    }
    if (c['kot_routes'] case final Map<String, dynamic> r) {
      final remote = r.map((k, v) => MapEntry(k, {...(v as List).cast<String>().take(1)}));
      // Groups the outlet has no route for keep this device's own (e.g. a Bluetooth printer).
      for (final e in kotRoutes.entries) {
        remote.putIfAbsent(e.key, () => e.value);
      }
      kotRoutes
        ..clear()
        ..addAll(remote);
      await _saveKotConfig(upload: false);
    }
  }

  /// The period running at [now], or null when none is set up / none covers this time.
  MealPeriod? currentPeriod([DateTime? now]) {
    final t = now ?? DateTime.now();
    for (final p in mealPeriods) {
      if (p.covers(t)) return p;
    }
    return null;
  }

  /// Whether [cat] is served in [p]. No period (all day) or a category that no period
  /// claims means yes.
  bool catInPeriod(String cat, MealPeriod? p) => p == null || !mealPeriods.any((x) => x.cats.contains(cat)) || p.cats.contains(cat);

  /// Whether [m] is served in [p]. An item marked with meal periods follows those; otherwise
  /// it follows its category.
  bool itemInPeriod(MenuItem m, MealPeriod? p) => p == null || (m.meals.isNotEmpty ? m.meals.contains(p.id) : catInPeriod(m.cat, p));

  // ---------- print layout ----------
  PrintLayout _printLayout = PrintLayout();
  PrintLayout get printLayout => _printLayout;
  set printLayout(PrintLayout l) {
    _printLayout = l;
    _applyGst();
  }

  /// GST on/off is an outlet-wide setting (kept in the synced print layout). New orders
  /// pick it up; orders still open follow a change; settled orders keep what they were billed with.
  void _applyGst() {
    Order.outletGst = _printLayout.gstEnabled;
    for (final o in orders) {
      if (!o.isPaid) o.gstEnabled = _printLayout.gstEnabled;
    }
  }

  void setGstEnabled(bool on) => editPaymentQr((l) => l.gstEnabled = on);

  void setPrintLayout(PrintLayout l) {
    printLayout = l.copy();
    notifyListeners();
    _setSetting('printLayout', jsonEncode(printLayout.toJson()));
    _markOutletConfigDirty();
  }

  /// Edits the UPI IDs / pay-QR switch on its own, straight from Settings, and
  /// saves at once. They live in the print layout so bills and previews read
  /// them from one place.
  void editPaymentQr(void Function(PrintLayout l) f) {
    final l = printLayout.copy();
    f(l);
    setPrintLayout(l);
  }

  // ---------- captain link (main POS side) ----------
  // Captain devices pair with this POS and talk to it over the restaurant Wi-Fi
  // (lib/link/pos_host.dart). Only hashes of pairing and session tokens are kept.

  final List<CaptainDevice> captainDevices = [];
  PairingOffer? pairing;

  /// Stable id of this POS, created on first run. Captains remember it so they
  /// can find this POS again on the Wi-Fi after its IP address changes.
  String posId = '';

  /// Captain device ids with a live connection right now.
  final Set<String> connectedCaptains = {};

  /// Whether this POS is accepting captains, and why not if it isn't.
  bool linkRunning = false;
  String? linkError;
  List<String> linkAddresses = const [];

  /// The port the link server actually bound (the next free one if the default is taken).
  int linkPortInUse = linkPort;

  void setLinkState({required bool running, String? error, List<String>? addresses, int? port}) {
    linkRunning = running;
    linkError = error;
    if (port != null) linkPortInUse = port;
    if (addresses != null) linkAddresses = addresses;
    notifyListeners();
  }

  PairingOffer startPairing() {
    pairing = PairingOffer(newToken(), newPairCode(), DateTime.now().add(pairingTtl));
    notifyListeners();
    return pairing!;
  }

  void cancelPairing() {
    pairing = null;
    notifyListeners();
  }

  /// Checks a QR token or typed code against the open offer. One use only;
  /// five wrong tries void the offer.
  bool consumePairing(String secret) {
    final p = pairing;
    if (p == null || p.expired) return false;
    final h = hashToken(secret), hc = hashToken(normalizeCode(secret));
    if (h == p.tokenHash || hc == p.codeHash) {
      pairing = null;
      notifyListeners();
      return true;
    }
    p.failures++;
    return false;
  }

  /// Registers a newly paired device; returns it with the raw session token,
  /// which is handed to the device once and never stored here.
  (CaptainDevice, String) registerCaptain(String name, String deviceInfo, {String kind = deviceCaptain}) {
    final session = newToken();
    final d = CaptainDevice(
        id: newToken(9),
        name: name,
        deviceInfo: deviceInfo,
        kind: kind,
        sessionHash: hashToken(session),
        pairedAt: DateTime.now());
    captainDevices.add(d);
    notifyListeners();
    _saveCaptains();
    return (d, session);
  }

  CaptainDevice? captainBySession(String session) {
    final h = hashToken(session);
    for (final d in captainDevices) {
      if (d.sessionHash == h) return d;
    }
    return null;
  }

  void captainSeen(CaptainDevice d, {required bool connected}) {
    d.lastSeenAt = DateTime.now();
    connected ? connectedCaptains.add(d.id) : connectedCaptains.remove(d.id);
    notifyListeners();
    _saveCaptains();
  }

  final _revoked = StreamController<String>.broadcast();

  /// Device ids removed from this POS; the link host disconnects them.
  Stream<String> get revokedCaptains => _revoked.stream;

  /// Session hashes of phones removed by hand on this POS. A phone is only told
  /// to forget its pairing when its session is in here; a POS that merely doesn't
  /// recognise a session (data loss, restore) never makes a phone unpair itself.
  final Set<String> _revokedSessions = {};

  bool isRevokedSession(String session) => _revokedSessions.contains(hashToken(session));

  void removeCaptain(String id) {
    for (final d in captainDevices.where((d) => d.id == id)) {
      _revokedSessions.add(d.sessionHash);
    }
    _setSetting('revokedSessions', jsonEncode(_revokedSessions.toList()));
    captainDevices.removeWhere((d) => d.id == id);
    connectedCaptains.remove(id);
    _revoked.add(id);
    notifyListeners();
    _saveCaptains();
  }

  Future<void> _saveCaptains() =>
      _setSetting('captainDevices', jsonEncode(captainDevices.map((d) => d.toJson()).toList()));

  Future<void> _loadCaptains() async {
    posId = await _getSetting('posId') ?? '';
    if (posId.isEmpty) {
      posId = newToken(9);
      await _setSetting('posId', posId);
    }
    linkPosId = await _getSetting('linkPosId') ?? posId;
    try {
      final r = await _getSetting('revokedSessions');
      if (r != null) _revokedSessions.addAll((jsonDecode(r) as List).cast<String>());
    } catch (_) {}
    try {
      final v = await _getSetting('captainDevices');
      if (v != null) {
        captainDevices
          ..clear()
          ..addAll((jsonDecode(v) as List).map((e) => CaptainDevice.fromJson(e as Map<String, dynamic>)));
      }
    } catch (_) {
      // Corrupt value: captains re-pair.
    }
  }

  // ---------- web orders (public menu) ----------
  // Customers order from the public web menu (web_menu/index.html). Those land in
  // bpos.web_orders as "pending"; the counter accepts one here, which turns it into a
  // normal takeaway order + KOT, or rejects it. Polled, not pushed: offline just means
  // the inbox doesn't refresh until the connection returns.

  final List<WebOrder> webOrders = [];

  /// Where web_menu/index.html is hosted, e.g. https://menu.example.com — set in Settings → Web ordering.
  String webMenuBaseUrl = '';

  /// Public menu switched on for this outlet; null until read from the backoffice.
  bool? webMenuEnabled;

  /// The customer link for [tableLabel] (adds `&table=` so a table QR pre-fills it), or '' until a host is set.
  String webMenuLink({String tableLabel = ''}) {
    final base = webMenuBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return '';
    final t = tableLabel.trim();
    return '$base/?o=${Uri.encodeQueryComponent(backofficeOutletCode)}${t.isEmpty ? '' : '&table=${Uri.encodeQueryComponent(t)}'}';
  }

  void setWebMenuBaseUrl(String v) {
    webMenuBaseUrl = v.trim();
    notifyListeners();
    _setSetting('webMenuBaseUrl', webMenuBaseUrl);
    _markOutletConfigDirty();
  }

  Future<void> refreshWebMenuEnabled() async {
    try {
      webMenuEnabled = await WebOrderApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: sessionAccessToken ?? backofficeKey)
          .fetchEnabled(backofficeOutletCode);
      notifyListeners();
    } catch (_) {
      // Offline: leave the last known value.
    }
  }

  Future<void> setWebMenuEnabled(bool on) async {
    final api = _webApi();
    if (api == null || !isOnline) throw WebOrderException('Go online to change this');
    await api.setEnabled(backofficeOutletCode, on);
    webMenuEnabled = on;
    notifyListeners();
  }
  Timer? _webOrderTimer;
  bool _pollingWebOrders = false;

  WebOrderApi? _webApi() {
    final token = sessionAccessToken;
    if (token == null || token.isEmpty) return null;
    return WebOrderApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token);
  }

  Future<void> pollWebOrders() async {
    if (mirror || _pollingWebOrders || !isOnline || !can('order.view')) return;
    final api = _webApi();
    if (api == null) return;
    _pollingWebOrders = true;
    try {
      final fresh = await api.fetchPending(await _resolveOutletId());
      final changed = fresh.length != webOrders.length || fresh.any((w) => !webOrders.any((x) => x.id == w.id));
      if (changed) {
        webOrders
          ..clear()
          ..addAll(fresh);
        notifyListeners();
      }
    } catch (_) {
      // Offline or backend unreachable: keep what we have, retry next tick.
    } finally {
      _pollingWebOrders = false;
    }
  }

  /// Accepts [w]: claims it on the backoffice first (so two counters can't both take it), then
  /// creates a takeaway order and its KOTs. Returns the order and KOTs to print, or null when
  /// someone else already decided it. Throws if it can't be accepted (item missing from this
  /// POS's menu, offline, no permission) before anything is changed.
  Future<(Order, List<Kot>)?> acceptWebOrder(WebOrder w) async {
    final api = _webApi();
    if (api == null || !isOnline) throw WebOrderException('Go online to accept web orders');
    if (!can('order.create')) throw WebOrderException('Your role cannot accept orders');

    // Build and validate everything locally first, so a menu mismatch can't strand a claimed order.
    final lines = <OrderLine>[];
    for (final l in w.lines) {
      final item = menu.where((m) => m.id == l.productId).firstOrNull;
      if (item == null) throw WebOrderException('"${l.name}" is not on this POS menu · sync the menu first');
      if (l.variant != null && !item.variants.any((v) => v.name == l.variant)) {
        throw WebOrderException('"${l.name} · ${l.variant}" changed on the menu · sync the menu first');
      }
      lines.add(OrderLine(item: item, variant: l.variant, addons: [...l.addons], qty: l.qty));
    }
    final note = w.notes.trim();
    if (note.isNotEmpty && lines.isNotEmpty) lines.first.note = note;

    final claimed = await api.decide(w.id, accept: true);
    webOrders.removeWhere((x) => x.id == w.id);
    if (!claimed) {
      notifyListeners();
      return null;
    }
    final o = draft(OrderType.takeaway, server: 'Web')
      ..customer = w.customer
      ..phone = w.phone
      ..address = [if (w.dineIn) 'Dine in${w.table.isEmpty ? '' : ' · Table ${w.table}'}' else 'Takeaway', if (note.isNotEmpty) note]
          .join(' · ');
    final ks = sendKot(o, lines);
    return (o, ks);
  }

  Future<void> rejectWebOrder(WebOrder w, {String? reason}) async {
    final api = _webApi();
    if (api == null || !isOnline) throw WebOrderException('Go online to reject web orders');
    await api.decide(w.id, accept: false, reason: reason);
    webOrders.removeWhere((x) => x.id == w.id);
    notifyListeners();
  }

  // ---------- Main POS devices (Supabase bpos.pos_devices) ----------
  // Every Main POS registers itself under its posId and sends a heartbeat each minute, so the
  // outlet can see how many are running. Needs a signed-in user; skipped while offline.

  Timer? _heartbeatTimer;
  bool _beating = false;

  /// This POS was removed by a manager; it keeps working locally but is no longer listed.
  bool deviceRemoved = false;

  /// Why the last registration/heartbeat failed, or null when it worked.
  String? heartbeatError;

  /// Shown in the outlet's device list. Default: this machine's name.
  String get deviceName {
    if (kIsWeb) return 'Main POS (browser)';
    try {
      final h = Platform.localHostname.trim();
      if (h.isNotEmpty) return h;
    } catch (_) {}
    return 'Main POS';
  }

  DeviceApi? _deviceApi() {
    final token = sessionAccessToken;
    if (token == null || token.isEmpty) return null;
    return DeviceApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token);
  }

  Future<void> heartbeat({bool synced = false}) async {
    final api = _deviceApi();
    if (mirror || api == null || !isOnline || _beating || posId.isEmpty || backofficeOutletCode.isEmpty) return;
    _beating = true;
    try {
      // First contact this run: sign in as the outlet's POS. Another active POS stops us here
      // until someone confirms the takeover (see PosTakeoverGate).
      if (!posClaimed && takeoverFrom == null) await _claim(api, force: false);
      if (!posClaimed) return;
      final active = await api.register(
          outletCode: backofficeOutletCode,
          deviceCode: posId,
          name: deviceName,
          appVersion: await _appVersion(),
          platform: kIsWeb ? 'web' : Platform.operatingSystem,
          synced: synced);
      heartbeatError = null;
      if (active == deviceRemoved) {
        deviceRemoved = !active;
        if (deviceRemoved) posClaimed = false;
        notifyListeners();
      }
      if (active) await _uploadHandover(api);
    } catch (e) {
      // Offline or backend unreachable: the next beat retries. Kept so Settings can say why.
      heartbeatError = plainError(e);
    } finally {
      _beating = false;
    }
  }

  // ---------- one POS per outlet: takeover + handover ----------
  // Signing in on a device makes it THE POS of the outlet (bpos.claim_pos_device). If another
  // device holds it, nothing changes until staff confirm on this device; then the other one is
  // retired and this one downloads the working state the old POS last uploaded (open orders,
  // KOTs, bills not yet uploaded, captain pairings, counters). The old POS uploads that
  // snapshot whenever it changes, on each heartbeat. Menu, tables, printers and settings
  // already live in Supabase.

  /// This device is the outlet's active POS (confirmed by the server this run).
  bool posClaimed = false;

  /// Set while another device holds the POS and this one is waiting for staff to decide.
  PosHolder? takeoverFrom;
  String? takeoverError;
  bool takeoverBusy = false;

  /// What captains and discovery know this POS as. Starts as [posId]; after a takeover it
  /// becomes the previous POS's id, so paired captains keep recognising "their" POS.
  String linkPosId = '';

  String? _appVersionCache;
  Future<String?> _appVersion() async {
    if (_appVersionCache != null || kIsWeb) return _appVersionCache;
    try {
      _appVersionCache = (await Updater.appInfo()).versionName;
    } catch (_) {}
    return _appVersionCache;
  }

  Future<void> _claim(DeviceApi api, {required bool force}) async {
    final r = await api.claim(
        outletCode: backofficeOutletCode,
        deviceCode: posId,
        name: deviceName,
        appVersion: await _appVersion(),
        platform: kIsWeb ? 'web' : Platform.operatingSystem,
        model: kIsWeb ? 'browser' : Platform.localHostname,
        osVersion: kIsWeb ? null : Platform.operatingSystemVersion,
        userName: sessionFullName,
        force: force);
    if (r.conflict != null) {
      takeoverFrom = r.conflict;
      posClaimed = false;
      notifyListeners();
      return;
    }
    posClaimed = true;
    takeoverFrom = null;
    deviceRemoved = false;
    if (r.tookOver || force) await _downloadHandover(api);
    notifyListeners();
  }

  /// Runs the claim now (after sign-in). Offline: skipped; the first heartbeat online does it.
  Future<void> claimPosNow() async {
    final api = _deviceApi();
    if (mirror || api == null || !isOnline || backofficeOutletCode.isEmpty || posClaimed) return;
    try {
      await _claim(api, force: false);
    } catch (e) {
      heartbeatError = plainError(e);
    }
  }

  /// Staff confirmed: make this device the POS and pull the old POS's working state.
  Future<void> takePosHere() async {
    final api = _deviceApi();
    if (api == null || !isOnline) {
      takeoverError = 'Go online to move the POS here';
      notifyListeners();
      return;
    }
    takeoverBusy = true;
    takeoverError = null;
    notifyListeners();
    try {
      await _claim(api, force: true);
    } catch (e) {
      takeoverError = plainError(e);
    } finally {
      takeoverBusy = false;
      notifyListeners();
    }
  }

  Map<String, dynamic> _handoverSnapshot() => {
        'v': 1,
        'linkPosId': linkPosId,
        'orders': [for (final o in orders) o.toJson()],
        'kots': [for (final k in kots) k.toJson()],
        // Settled bills Supabase has not received yet; the rest of history is already there.
        'pendingBills': [
          for (final o in history)
            if (billSyncStatus[o.id] != null && billSyncStatus[o.id]!.state != BillSyncState.synced) o.toJson()
        ],
        'tables': [for (final t in tables) t.toJson()],
        'itemOff': itemOff.toList(),
        'catOff': catOff.toList(),
        'stock': stock,
        'seq': {'order': _orderSeq, 'kot': _kotSeq, 'bill': _billSeq, 'ta': _taSeq},
        'captainDevices': [for (final d in captainDevices) d.toJson()],
        'revokedSessions': _revokedSessions.toList(),
        'priceChangeScope': priceChangeScope,
      };

  String? _lastHandover;

  Future<void> _uploadHandover(DeviceApi api) async {
    final snap = _handoverSnapshot();
    final enc = jsonEncode(snap);
    if (enc == _lastHandover) return;
    await api.saveHandover(backofficeOutletCode, posId, snap);
    _lastHandover = enc;
  }

  Future<void> _downloadHandover(DeviceApi api) async {
    final r = await api.getHandover(backofficeOutletCode, posId);
    final snap = r?['snapshot'];
    if (snap is Map<String, dynamic>) await _applyHandover(snap);
  }

  Future<void> _applyHandover(Map<String, dynamic> j) async {
    List<Map<String, dynamic>> list(String k) => ((j[k] as List?) ?? const []).cast<Map<String, dynamic>>();
    orders
      ..clear()
      ..addAll(list('orders').map(Order.fromJson));
    kots
      ..clear()
      ..addAll(list('kots').map(Kot.fromJson));
    _relinkKotLines();
    final tbl = list('tables');
    if (tbl.isNotEmpty) {
      tables
        ..clear()
        ..addAll(tbl.map(TableModel.fromJson));
    }
    for (final raw in list('pendingBills')) {
      final o = Order.fromJson(raw);
      if (history.every((h) => h.id != o.id)) history.add(o);
      await _setBillSyncStatus(o.id, 'pending', 0, null);
    }
    itemOff
      ..clear()
      ..addAll(((j['itemOff'] as List?) ?? const []).cast<String>());
    catOff
      ..clear()
      ..addAll(((j['catOff'] as List?) ?? const []).cast<String>());
    stock
      ..clear()
      ..addAll(((j['stock'] as Map?) ?? const {}).map((k, v) => MapEntry(k as String, (v as num).toInt())));
    final seq = (j['seq'] as Map?)?.cast<String, dynamic>() ?? const {};
    _orderSeq = math.max(_orderSeq, (seq['order'] as num?)?.toInt() ?? 0);
    _kotSeq = math.max(_kotSeq, (seq['kot'] as num?)?.toInt() ?? 0);
    _billSeq = math.max(_billSeq, (seq['bill'] as num?)?.toInt() ?? 0);
    _taSeq = math.max(_taSeq, (seq['ta'] as num?)?.toInt() ?? 0);
    captainDevices
      ..clear()
      ..addAll(list('captainDevices').map(CaptainDevice.fromJson));
    _revokedSessions
      ..clear()
      ..addAll(((j['revokedSessions'] as List?) ?? const []).cast<String>());
    final link = j['linkPosId'] as String?;
    if (link != null && link.isNotEmpty) {
      linkPosId = link;
      await _setSetting('linkPosId', link);
    }
    priceChangeScope = j['priceChangeScope'] as String? ?? priceChangeScope;
    await _setSetting('priceChangeScope', priceChangeScope);
    await _setSetting('revokedSessions', jsonEncode(_revokedSessions.toList()));
    await _saveCaptains();
    await _saveOperational();
    _lastHandover = jsonEncode(_handoverSnapshot());
  }

  Future<List<PosDeviceInfo>> fetchPosDevices() async {
    final api = _deviceApi();
    if (api == null) throw Exception('Sign in to see devices');
    return api.list(await _resolveOutletId());
  }

  Future<void> removePosDevice(String id) async {
    final api = _deviceApi();
    if (api == null || !isOnline) throw Exception('Go online to change this');
    await api.remove(id);
  }

  Future<void> makePosPrimary(String id) async {
    final api = _deviceApi();
    if (api == null || !isOnline) throw Exception('Go online to change this');
    await api.setPrimary(id);
  }

  // ---------- bill requests & notices ----------

  final List<BillRequest> billRequests = [];

  /// A captain asks the counter for a bill. One open request per order.
  BillRequest requestBill(Order o, String captain) {
    for (final r in billRequests) {
      if (r.orderId == o.id) return r;
    }
    final r = BillRequest(id: newToken(6), orderId: o.id, label: titleOf(o), captain: captain, at: DateTime.now());
    billRequests.add(r);
    notifyListeners();
    return r;
  }

  void dismissBillRequest(String id) {
    billRequests.removeWhere((r) => r.id == id);
    notifyListeners();
  }

  // ---------- captain orders held for the counter ----------

  /// When on, a captain's items wait here and print only once the counter accepts them.
  bool approveCaptainKots = false;
  final List<KotRequest> kotRequests = [];
  /// How long a turned-down request stays visible to the captain.
  static const rejectedShowFor = Duration(minutes: 20);

  Future<void> setApproveCaptainKots(bool on) async {
    approveCaptainKots = on;
    notifyListeners();
    await _setSetting('approveCaptainKots', on ? '1' : '0');
  }

  Future<void> _saveKotRequests() => _setSetting('kotRequests', jsonEncode([for (final r in kotRequests) r.toJson()]));

  void _kotRequestsChanged() {
    final old = DateTime.now().subtract(rejectedShowFor);
    kotRequests.removeWhere((r) => r.rejected && r.rejectedAt!.isBefore(old));
    unawaited(_saveKotRequests());
    notifyListeners();
  }

  void addKotRequest(KotRequest r) {
    kotRequests.add(r);
    _kotRequestsChanged();
  }

  void rejectKotRequest(String id) {
    final i = kotRequests.indexWhere((r) => r.id == id);
    if (i < 0) return;
    kotRequests[i] = kotRequests[i].copyWith(rejectedAt: DateTime.now());
    _kotRequestsChanged();
  }

  /// Puts a held request on its order and returns the KOTs to print, or why it can't.
  ({String? error, Order? order, List<Kot> kots}) acceptKotRequest(String id) {
    ({String? error, Order? order, List<Kot> kots}) no(String e) => (error: e, order: null, kots: const []);
    final r = kotRequests.where((x) => x.id == id && !x.rejected).firstOrNull;
    if (r == null) return no('That request is already dealt with');

    final lines = <OrderLine>[];
    for (final l in r.lines) {
      // The live item carries tax and MRP flags the saved line doesn't.
      final m = menu.where((x) => x.id == l.item.id).firstOrNull;
      if (m == null) return no('${l.item.name} is no longer on the menu · reject this');
      final off = offReason(m);
      if (off != null) return no('${m.name}: $off · reject this or turn it on');
      lines.add(OrderLine(
          item: m, variant: l.variant, addons: [...l.addons], qty: l.qty, note: l.note, kotGroup: l.kotGroup, unitPrice: l.unitPrice));
    }

    final Order o;
    if (r.tableId != null) {
      final t = tables.where((x) => x.id == r.tableId).firstOrNull;
      final p = t == null ? null : party(t.id, r.partyKey!);
      if (t == null || p == null) return no('Nobody is seated there now · reject this');
      if (orderOfParty(t, p)?.billed == true) return no('A bill is printed · reopen it first');
      o = ensurePartyOrder(t, p, server: r.captain);
    } else {
      if (r.orderId != null) {
        final running = orderById(r.orderId!);
        if (running == null) return no('That order is closed · reject this');
        o = running;
      } else {
        o = draft(OrderType.takeaway, server: r.captain);
      }
      if (o.billed) return no('A bill is printed · reopen it first');
      o
        ..customer = r.customer
        ..phone = r.phone;
    }
    kotRequests.removeWhere((x) => x.id == id);
    final ks = sendKot(o, lines);
    _kotRequestsChanged();
    return (error: null, order: o, kots: ks);
  }

  /// KOTs a kitchen display marked ready, for the counter; newest last.
  final List<ServedNotice> servedNotices = [];

  /// A kitchen display marked [k] ready: tell the counter. One notice per KOT,
  /// so a recall and re-ready doesn't stack a second one.
  void kitchenReady(Kot k, String station) {
    final o = orderById(k.orderId);
    if (o == null) return;
    servedNotices.removeWhere((n) => n.kotNo == k.no);
    final items = [
      for (final l in k.lines)
        if (l.activeQty > 0) '${l.activeQty}× ${l.item.name}'
    ].join(', ');
    servedNotices.add(ServedNotice(
        id: newToken(6),
        orderId: o.id,
        kotNo: k.no,
        label: titleOf(o),
        // The kitchen section (Grill, Bread…) reads better than the display's device name.
        station: kotGroup(k.group)?.name ?? station,
        items: items,
        handedOver: o.type != OrderType.dineIn,
        at: DateTime.now()));
    notifyListeners();
  }

  /// [k] left the ready state (served or recalled): its notice is stale.
  void clearReadyNotice(Kot k) {
    if (servedNotices.any((n) => n.kotNo == k.no)) {
      servedNotices.removeWhere((n) => n.kotNo == k.no);
      notifyListeners();
    }
  }

  void dismissServed(String id) {
    servedNotices.removeWhere((n) => n.id == id);
    notifyListeners();
  }

  void dismissAllServed() {
    servedNotices.clear();
    notifyListeners();
  }

  final _notices = StreamController<(String, bool)>.broadcast();

  /// Messages for the POS screen from work done in the background (a captain's
  /// KOT printed or failed): (text, isError). The POS shell shows them as toasts.
  Stream<(String, bool)> get notices => _notices.stream;
  void notice(String msg, {bool error = false}) => _notices.add((msg, error));

  // ---------- snapshot: what captains see ----------

  /// Everything a captain needs, sent by the POS on connect and after changes.
  /// All active orders go to every captain: assignment isn't a visibility filter.
  Map<String, dynamic> linkSnapshot() => {
        'outlet': {'name': outletName, 'address': outletAddress, 'phone': outletPhone},
        'categories': categories,
        'menu': menu.map((m) => m.toJson()).toList(),
        'itemOff': itemOff.toList(),
        'catOff': catOff.toList(),
        'stock': stock,
        'tables': tables.map((t) => t.toJson()).toList(),
        'orders': orders.map((o) => o.toJson()).toList(),
        'kotGroups': kotGroups.map((g) => g.toJson()).toList(),
        'printLayout': printLayout.toJson(),
        'mealPeriods': mealPeriods.map((p) => p.toJson()).toList(),
        'nextKot': _kotSeq + 1,
        'nextTa': _taSeq + 1,
        'billRequests': billRequests.map((r) => r.orderId).toList(),
        'kotRequests': [for (final r in kotRequests) r.toJson()],
        'cancelReasons': cancelReasons,
        'kots': kitchenKots.map((k) => k.toJson()).toList(),
      };

  /// How long a cancellation KOT stays on kitchen displays: it has nothing
  /// left to cook, so it never goes "active", but the cook has to see it.
  static const cancelShowFor = Duration(minutes: 20);

  /// KOTs a kitchen display needs: every ticket still being worked on, plus
  /// recent cancellations/changes. Finished tickets stay off the wire.
  List<Kot> get kitchenKots {
    final now = DateTime.now();
    return kots
        .where((k) =>
            orderById(k.orderId) != null &&
            (k.stage != KotStage.done || (k.kind != KotKind.order && now.difference(k.at) < cancelShowFor)))
        .toList();
  }

  /// Order ids a captain has asked the bill for (mirror side).
  Set<int> requestedBills = {};

  /// Captain side: replace the local copy with the POS's.
  void applyLinkSnapshot(Map<String, dynamic> j) {
    final o = j['outlet'] as Map<String, dynamic>? ?? const {};
    outletName = o['name'] as String? ?? '';
    outletAddress = o['address'] as String? ?? '';
    outletPhone = o['phone'] as String? ?? '';
    categories = (j['categories'] as List? ?? []).cast<String>();
    menu
      ..clear()
      ..addAll((j['menu'] as List? ?? []).map((e) => MenuItem.fromJson(e as Map<String, dynamic>)));
    itemOff
      ..clear()
      ..addAll((j['itemOff'] as List? ?? []).cast<String>());
    catOff
      ..clear()
      ..addAll((j['catOff'] as List? ?? []).cast<String>());
    stock
      ..clear()
      ..addAll((j['stock'] as Map? ?? {}).map((k, v) => MapEntry(k as String, (v as num).toInt())));
    tables
      ..clear()
      ..addAll((j['tables'] as List? ?? []).map((e) => TableModel.fromJson(e as Map<String, dynamic>)));
    orders
      ..clear()
      ..addAll((j['orders'] as List? ?? []).map((e) => Order.fromJson(e as Map<String, dynamic>)));
    kotGroups = (j['kotGroups'] as List? ?? []).map((e) => KotGroup.fromJson(e as Map<String, dynamic>)).toList();
    mealPeriods = (j['mealPeriods'] as List? ?? []).map((e) => MealPeriod.fromJson(e as Map<String, dynamic>)).toList();
    if (j['printLayout'] is Map<String, dynamic>) printLayout = PrintLayout.fromJson(j['printLayout'] as Map<String, dynamic>);
    _kotSeq = ((j['nextKot'] as num?) ?? 1).toInt() - 1;
    _taSeq = ((j['nextTa'] as num?) ?? 1).toInt() - 1;
    cancelReasons = (j['cancelReasons'] as List?)?.cast<String>() ?? cancelReasons;
    requestedBills = {...(j['billRequests'] as List? ?? []).map((e) => (e as num).toInt())};
    kotRequests
      ..clear()
      ..addAll((j['kotRequests'] as List? ?? []).map((e) => KotRequest.fromJson(e as Map<String, dynamic>)));
    kots
      ..clear()
      ..addAll((j['kots'] as List? ?? []).map((e) => Kot.fromJson(e as Map<String, dynamic>)));
    lastMenuSync = DateTime.now();
    notifyListeners();
    _saveMenu();
    _saveKotConfig();
  }

  // ---------- KOT groups & routing ----------
  // Groups and which item goes to which group come from the backoffice menu.
  // Which printer each group prints on is set on this device (printers are
  // local hardware). One printer per group; one printer can take several groups.

  List<KotGroup> kotGroups = [];

  /// Group id → printer ids. Key [noGroupKey] routes items with no group.
  final Map<String, Set<String>> kotRoutes = {};
  static const noGroupKey = '';

  KotGroup? kotGroup(String? id) {
    for (final g in kotGroups) {
      if (g.id == id) return g;
    }
    return null;
  }

  /// Printers that get a KOT for [groupId]. A group with nothing picked falls
  /// back to the counter (bill) printer, or to every "Print KOTs" printer when
  /// there is none, so a ticket is never silently dropped.
  List<PosPrinter> kotPrintersFor(String? groupId) {
    final picked = kotRoutes[groupId ?? noGroupKey] ?? const {};
    final routed = printers.where((p) => picked.contains(p.id)).toList();
    return routed.isNotEmpty ? routed : kotFallbackPrinters;
  }

  /// Where KOTs for a group with no printer picked go: the counter printer
  /// (first "Print bills" printer, same one bills use), else every KOT printer.
  List<PosPrinter> get kotFallbackPrinters {
    final counter = billPrinters.take(1).toList();
    return counter.isNotEmpty ? counter : kotPrinters;
  }

  bool isRouted(String? groupId) => printers.any((p) => (kotRoutes[groupId ?? noGroupKey] ?? const {}).contains(p.id));

  /// Each group prints on one printer: picking a printer replaces the group's
  /// current one, and un-picking it leaves the group unassigned.
  void setKotRoute(String? groupId, String printerId, bool on) {
    final s = kotRoutes.putIfAbsent(groupId ?? noGroupKey, () => {});
    if (on) {
      s
        ..clear()
        ..add(printerId);
    } else {
      s.remove(printerId);
    }
    notifyListeners();
    _saveKotConfig();
  }

  int itemsInGroup(String? groupId) => menu.where((m) {
        if (m.variants.any((v) => v.kotGroup != null)) {
          return m.variants.any((v) => (v.kotGroup ?? m.kotGroup) == groupId);
        }
        return m.kotGroup == groupId;
      }).length;

  Future<void> _saveKotConfig({bool upload = true}) async {
    if (upload) _markOutletConfigDirty();
    await _setSetting('kotGroups', jsonEncode(kotGroups.map((g) => g.toJson()).toList()));
    await _setSetting('kotRoutes', jsonEncode({for (final e in kotRoutes.entries) e.key: e.value.toList()}));
  }

  Future<void> _loadKotConfig() async {
    try {
      final g = await _getSetting('kotGroups');
      if (g != null) kotGroups = (jsonDecode(g) as List).map((e) => KotGroup.fromJson(e as Map<String, dynamic>)).toList();
      final r = await _getSetting('kotRoutes');
      if (r != null) {
        kotRoutes
          ..clear()
          // Routes saved when a group could take several printers keep only the first.
          ..addAll((jsonDecode(r) as Map<String, dynamic>).map((k, v) => MapEntry(k, {...(v as List).cast<String>().take(1)})));
      }
    } catch (_) {
      // Corrupt value: start unrouted (everything falls back to the counter printer).
    }
  }

  // ---------- printers ----------
  List<PosPrinter> get billPrinters => printers.where((p) => p.forBill).toList();
  List<PosPrinter> get kotPrinters => printers.where((p) => p.forKot).toList();

  /// A printer id not used by any saved printer. The counter isn't persisted, so
  /// it's bumped past the loaded ids — reusing one would make [_savePrinters]
  /// fail on the duplicate key and silently drop the new printer.
  String nextPrinterId() {
    // Time-based so two tills adding a printer at the same time can't both create "pr1" and
    // clash once the outlet's LAN printers are shared between them.
    var n = DateTime.now().microsecondsSinceEpoch;
    while (printers.any((p) => p.id == 'pr$n')) {
      n++;
    }
    return 'pr$n';
  }

  void addPrinter(PosPrinter p) {
    printers.add(p);
    notifyListeners();
    _savePrinters();
    checkPrinters(only: p);
  }

  void updatePrinter(PosPrinter p) {
    final i = printers.indexWhere((x) => x.id == p.id);
    if (i != -1) printers[i] = p;
    notifyListeners();
    _savePrinters();
    checkPrinters(only: p);
  }

  void removePrinter(String id) {
    _printerStatus.remove(id);
    printers.removeWhere((p) => p.id == id);
    for (final s in kotRoutes.values) {
      s.remove(id);
    }
    _saveKotConfig();
    notifyListeners();
    _savePrinters();
  }

  /// Candidate devices for [p], in the order to try them. A saved Bluetooth address
  /// doesn't record whether it came from a Classic or BLE scan, so both are tried.
  List<esc.PrinterDevice> _devicesFor(PosPrinter p) {
    switch (p.conn) {
      case PrinterConn.lan:
        final ip = p.ip?.trim() ?? '';
        if (ip.isEmpty) throw 'No IP address set';
        return [esc.NetworkPrinterDevice(name: p.name, host: ip, port: p.port)];
      case PrinterConn.bluetooth:
        final addr = p.btAddress?.trim() ?? '';
        if (addr.isEmpty) throw 'No Bluetooth device selected';
        return [
          esc.BluetoothPrinterDevice(name: p.name, address: addr),
          esc.BlePrinterDevice(name: p.name, deviceId: addr),
        ];
      case PrinterConn.usb:
        final id = p.usbIdentifier?.trim() ?? '';
        if (id.isEmpty) throw 'No USB device selected';
        return [
          esc.UsbPrinterDevice(
            name: p.name,
            identifier: id,
            usbPlatform: defaultTargetPlatform == TargetPlatform.android ? esc.UsbPlatform.android : esc.UsbPlatform.desktop,
          ),
        ];
    }
  }

  /// Sends raw ESC/POS [bytes] to [p] over its configured transport.
  /// Returns null on success, otherwise a human-readable error. The outcome
  /// also updates [statusOf], so a real print keeps the status indicator honest.
  Future<String?> sendToPrinter(PosPrinter p, List<int> bytes) async {
    final err = await _withPrinter(p, bytes, timeout: const Duration(seconds: 8));
    if (err != null) debugPrint('Print to ${p.name} failed: $err');
    _setStatus(p, err);
    return err;
  }

  /// Connects to [p], sends [bytes] if given (a check just connects), and
  /// disconnects. Tries each candidate device in turn; null means it worked.
  Future<String?> _withPrinter(PosPrinter p, List<int>? bytes, {required Duration timeout}) async {
    Object? lastErr;
    try {
      for (final d in _devicesFor(p)) {
        final m = esc.PrinterManager();
        try {
          await m.connect(d, timeout: timeout);
          if (bytes != null) await m.printBytes(bytes);
          await m.disconnect();
          return null;
        } catch (e) {
          lastErr = e;
          try {
            await m.disconnect();
          } catch (_) {}
        } finally {
          await m.dispose();
        }
      }
    } catch (e) {
      lastErr = e;
    }
    if (lastErr != null) debugPrint('Printer ${p.name} error: $lastErr');
    return _plainPrintError(p, lastErr);
  }

  /// Turns low-level connection exceptions into one short line staff can act on.
  String _plainPrintError(PosPrinter p, Object? e) {
    if (e is String) return e; // already written for people ("No IP address set")
    // Windows USB readiness check: its message already says what's wrong (paused, out of paper, unplugged…).
    if (e is esc.PrinterNotFoundException && p.conn == PrinterConn.usb) return e.message;
    final raw = '${e ?? ''}'.toLowerCase();
    if (e is TimeoutException || raw.contains('timeout') || raw.contains('timed out')) {
      return 'Printer not responding. Check it is switched on.';
    }
    switch (p.conn) {
      case PrinterConn.lan:
        return "Can't reach the printer. Check it is on and on the same Wi-Fi.";
      case PrinterConn.bluetooth:
        return "Can't connect over Bluetooth. Check the printer is on and paired.";
      case PrinterConn.usb:
        return "Can't connect over USB. Check the cable and plug it in again.";
    }
  }

  // ---------- printer status ----------
  // Checked at startup, when the network comes back, and after a printer is
  // added or edited; every real print updates it too. Not persisted: a status
  // from before a restart says nothing about now.

  final Map<String, PrinterStatus> _printerStatus = {};
  bool checkingPrinters = false;

  PrinterStatus statusOf(PosPrinter p) => _printerStatus[p.id] ?? const PrinterStatus(PrinterHealth.unknown);
  List<PosPrinter> get offlinePrinters => printers.where((p) => statusOf(p).health == PrinterHealth.offline).toList();

  void _setStatus(PosPrinter p, String? err) {
    _printerStatus[p.id] =
        PrinterStatus(err == null ? PrinterHealth.online : PrinterHealth.offline, error: err, at: DateTime.now());
    notifyListeners();
  }

  /// Connects to each printer (or just [only]) without printing anything.
  Future<void> checkPrinters({PosPrinter? only}) async {
    final targets = only != null ? [only] : [...printers];
    if (targets.isEmpty || (only == null && checkingPrinters)) return;
    if (only == null) checkingPrinters = true;
    for (final p in targets) {
      _printerStatus[p.id] = PrinterStatus(PrinterHealth.checking, error: _printerStatus[p.id]?.error);
    }
    notifyListeners();
    await Future.wait(targets.map((p) async {
      // Scanning doesn't mean reachable, and a check must not stall the POS: keep it short.
      final err = await _withPrinter(p, null, timeout: const Duration(seconds: 5));
      if (printers.any((x) => x.id == p.id)) _setStatus(p, err);
    }));
    if (only == null) checkingPrinters = false;
    notifyListeners();
  }


  /// Sends a short ESC/POS test ticket to [p] over its configured transport.
  /// Returns null on success, otherwise a human-readable error.
  Future<String?> testPrint(PosPrinter p) async {
    String? error;
    try {
      final t = await esc.Ticket.create(esc.PaperSize.mm58);
      t.text('TEST PRINT',
          align: esc.PrintAlign.center,
          style: const esc.PrintTextStyle(bold: true, height: esc.TextSize.size2, width: esc.TextSize.size2));
      t.text(p.name, align: esc.PrintAlign.center);
      t.text('-' * 32);
      t.text('Connection: ${p.conn.label}');
      t.text('Address: ${p.connSummary}');
      t.text('Roles: ${[if (p.forBill) 'Bill', if (p.forKot) 'KOT'].join(', ')}');
      t.text('Time: ${DateTime.now().toString().substring(0, 19)}');
      t.text('-' * 32);
      t.text('Printer OK', align: esc.PrintAlign.center, style: const esc.PrintTextStyle(bold: true));
      t.cut(linesBefore: 3);
      error = await sendToPrinter(p, t.bytes);
    } catch (e) {
      error = '$e';
    }
    p.lastTestAt = DateTime.now();
    p.lastTestOk = error == null;
    notifyListeners();
    _savePrinters();
    return error;
  }

  // ---------- backoffice sync ----------
  String backofficeUrl = 'https://v2database.bollgattea.com';
  String backofficeKey =
      'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpYXQiOjE3ODQ0NTc0ODQsImV4cCI6MTg5MzQ1NjAwMCwicm9sZSI6ImFub24iLCJpc3MiOiJzdXBhYmFzZSJ9.WXyhtM_v3dP2_P1BwNmVdEXHwhfQ2fHanofZ3Prn_BQ';
  String backofficeOutletCode = 'BOLGATTY';
  String outletName = '', outletAddress = '', outletPhone = '';
  DateTime? lastMenuSync;
  bool syncingMenu = false;
  MenuSyncResult? lastSyncResult;
  String? lastSyncError;

  /// True once this till has been given an outlet (picked at sign-in, or set up before the
  /// picker existed). Until then the first multi-outlet sign-in asks which outlet it is.
  bool outletBound = false;

  /// Why this till can't move to another outlet right now, or null when it can. Its local
  /// data belongs to one outlet, so it must have nothing open and nothing waiting to upload.
  String? get outletSwitchBlocker {
    if (orders.isNotEmpty) {
      return '${orders.length} open ${orders.length == 1 ? 'order' : 'orders'} on this till. Settle or cancel them first.';
    }
    final waiting = billSyncStatus.values.where((b) => b.state != BillSyncState.synced).length;
    if (waiting > 0) {
      return '$waiting settled ${waiting == 1 ? 'bill has' : 'bills have'} not uploaded yet. Check Settings → Settled bills.';
    }
    if (outletConfigDirty) return 'Print layout / meal period changes have not uploaded yet. Connect to the internet and try again.';
    return null;
  }

  /// Makes this till [code]'s POS. Moving to a different outlet wipes the old outlet's local
  /// menu, tables, KOT routing, bill history and paired captains (everything settled is
  /// already uploaded, see [outletSwitchBlocker]), then pulls the new outlet's menu.
  /// Printers, print layout and bill/KOT counters stay with the device.
  /// Returns why it couldn't switch, or null.
  Future<String?> switchOutlet(String code) async {
    if (code == backofficeOutletCode) {
      if (!outletBound) {
        outletBound = true;
        await _saveBackofficeConfig();
      }
      return null;
    }
    final blocked = outletSwitchBlocker;
    if (blocked != null) return blocked;

    menu.clear();
    categories = [];
    subCatTree = {};
    kotGroups = [];
    kotRoutes.clear();
    tables.clear();
    kots.clear();
    history.clear();
    itemOff.clear();
    catOff.clear();
    stock.clear();
    webOrders.clear();
    billRequests.clear();
    orderDrafts.clear();
    await _saveDrafts();
    kotRequests.clear();
    await _saveKotRequests();
    reportSources = [];
    dayClosings.clear();
    await _saveClosings();
    mealPeriods = [];
    outletName = outletAddress = outletPhone = '';
    lastMenuSync = null;
    lastSyncResult = null;
    billSyncStatus.clear();
    await _db.delete(_db.pendingBillSyncRows).go();
    for (final d in [...captainDevices]) {
      removeCaptain(d.id);
    }

    backofficeOutletCode = code;
    _cachedOutletId = null;
    outletBound = true;
    await _saveBackofficeConfig();
    await _saveMenu();
    await _saveKotConfig(upload: false);
    await _setSetting('mealPeriods', '[]');
    await _saveOperational();
    notifyListeners();
    try {
      await syncMenu();
    } catch (_) {
      // Stays empty with lastSyncError set; Settings surfaces it for a retry.
    }
    // The new outlet's print layout and meal periods (the layout is kept if it has none).
    await syncOutletConfig();
    return null;
  }

  void setBackofficeConfig({String? url, String? key, String? outletCode}) {
    if (url != null) backofficeUrl = url;
    if (key != null) backofficeKey = key;
    if (outletCode != null) backofficeOutletCode = outletCode;
    notifyListeners();
    _saveBackofficeConfig();
  }

  void setAutoSync(bool on) {
    autoSyncEnabled = on;
    notifyListeners();
  }

  /// Pulls the active menu for [backofficeOutletCode] from the backoffice (a self-hosted
  /// Supabase/PostgREST instance, `bpos` schema) and replaces the local menu with it.
  Future<MenuSyncResult> syncMenu() async {
    syncingMenu = true;
    lastSyncError = null;
    lastSyncAttempt = DateTime.now();
    notifyListeners();
    try {
      final result =
          await BackofficeApi(baseUrl: backofficeUrl, apiKey: backofficeKey).fetchMenu(outletCode: backofficeOutletCode);
      // A fresh menu upload fully replaces the live menu rather than patching it in
      // place, so a reordered/reshuffled upload can't leave stale items or stale
      // positions behind — counts below are just for the sync toast.
      final oldById = {for (final m in menu) m.id: m};
      final newIds = {for (final m in result.items) m.id};
      final added = newIds.difference(oldById.keys.toSet()).length;
      final removed = oldById.keys.toSet().difference(newIds).length;
      final updated = result.items.where((m) => oldById[m.id] != null && oldById[m.id] != m).length;
      menu
        ..clear()
        ..addAll(result.items);
      categories = result.categories;
      kotGroups = result.kotGroups;
      subCatTree = result.subCats;
      addonGroups = result.addonGroups;
      await _setSetting('addonGroups', jsonEncode(addonGroups.map((g) => g.toJson()).toList()));
      if (result.outlet.name.isNotEmpty) outletName = result.outlet.name;
      outletAddress = result.outlet.address;
      outletPhone = result.outlet.phone;

      // Merge tables in place so a table with a live party mid-sync keeps its seated guests. Floor,
      // size and position come from bpos.tables; a position this till moved and has not uploaded
      // yet wins, and one only this till knows (layouts made before tables lived in Supabase) is
      // uploaded instead of being lost.
      final seenTableIds = <String>{};
      for (final t in result.tables) {
        seenTableIds.add(t.id);
        final i = tables.indexWhere((x) => x.id == t.id);
        if (i == -1) {
          tables.add(t);
        } else {
          final local = tables[i];
          final moved = _tablesDirty.contains(t.id);
          final localOnly = t.gx == null && local.gx != null && local.floor == t.floor;
          local
            ..floor = t.floor
            ..seats = t.seats
            ..w = t.w
            ..h = t.h
            ..remoteId = t.remoteId;
          if (!moved && !localOnly) {
            local
              ..gx = t.gx
              ..gy = t.gy;
          } else if (localOnly) {
            _tablesDirty.add(t.id);
          }
        }
      }
      tables.removeWhere((t) => !seenTableIds.contains(t.id) && t.parties.isEmpty);

      final r = MenuSyncResult(added: added, updated: updated, removed: removed, at: DateTime.now());
      lastMenuSync = r.at;
      lastSyncResult = r;
      heartbeat(synced: true);
      await _saveMenu();
      await _saveKotConfig(upload: false);
      await _saveTables();
      _flushTables();
      return r;
    } catch (e) {
      lastSyncError = e is BackofficeException ? e.message : plainError(e);
      rethrow;
    } finally {
      syncingMenu = false;
      notifyListeners();
    }
  }

  // ---------- menu editing (written to Supabase for this outlet) ----------

  bool get canEditMenu => can('menu.manage') && sessionAccessToken != null;

  Future<MenuAdminApi> _menuAdmin() async {
    final token = sessionAccessToken;
    if (token == null || !can('menu.manage')) throw MenuAdminException('You need the menu.manage permission to edit the menu');
    return MenuAdminApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token, outletId: await _resolveOutletId());
  }

  /// Saves [m] to Supabase first and only then updates the local menu, so the
  /// POS never shows an edit the backoffice rejected. A new item has an empty id.
  /// Old orders keep their own copy of name and price, so they don't change.
  Future<MenuItem> saveMenuItem(MenuItem m) async {
    final api = await _menuAdmin();
    final i = menu.indexWhere((x) => x.id == m.id);
    final saved = i == -1 ? await api.createItem(m) : await api.updateItem(m, menu[i]);
    final at = menu.indexWhere((x) => x.id == saved.id);
    at == -1 ? menu.add(saved) : menu[at] = saved;
    if (!categories.contains(saved.cat)) categories = [...categories, saved.cat];
    await _saveMenu();
    notifyListeners();
    return saved;
  }

  /// Item code to prefill for a new item. Asks the backoffice (which knows removed items'
  /// codes too); offline, falls back to the next number after this POS's menu.
  Future<String> suggestItemCode() async {
    final local = localNextItemCode;
    try {
      return await (await _menuAdmin()).nextItemCode();
    } catch (_) {
      return local;
    }
  }

  String get localNextItemCode => MenuAdminApi.nextCode(menu.map((m) => m.code));

  Future<void> removeMenuItem(MenuItem m) async {
    await (await _menuAdmin()).deactivateItem(m.id);
    menu.removeWhere((x) => x.id == m.id);
    itemOff.remove(m.id);
    stock.remove(m.id);
    await _saveMenu();
    notifyListeners();
  }

  // ---------- menu ----------
  MenuItem item(String id) => menu.firstWhere((m) => m.id == id);
  List<MenuItem> itemsIn(String cat) => menu.where((m) => m.cat == cat).toList()..sort(_byName);

  /// Menu items in alphabetical (A–Z) order, for display.
  List<MenuItem> get menuAz => [...menu]..sort(_byName);

  /// Categories in alphabetical (A–Z) order, for display.
  List<String> get categoriesAz => [...categories]..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));

  static int _byName(MenuItem a, MenuItem b) => a.name.toLowerCase().compareTo(b.name.toLowerCase());

  /// Distinct sub-categories inside [cat], in first-appearance (display) order.
  List<String> subCatsIn(String cat) {
    final seen = <String>{};
    return [
      for (final m in itemsIn(cat))
        if (m.subCat.isNotEmpty && seen.add(m.subCat)) m.subCat,
    ];
  }

  /// Sub-categories known for [cat] from the last sync, including empty ones, so a new item can be
  /// filed under one. Falls back to those in use when offline / not yet synced.
  Map<String, List<String>> subCatTree = {};
  List<String> subCatChoices(String cat) {
    final seen = <String>{};
    return [for (final n in [...(subCatTree[cat] ?? const <String>[]), ...subCatsIn(cat)]) if (seen.add(n)) n]
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  /// Units of [m] still sellable once [picked] (the lines already in the cart) are counted.
  /// Null = stock isn't tracked for this item, so there's no limit.
  int? stockLeft(MenuItem m, Iterable<OrderLine> picked) {
    final st = stock[m.id];
    if (st == null) return null;
    final inCart = picked.where((l) => l.item.id == m.id).fold<int>(0, (a, l) => a + l.qty);
    return math.max(0, st - inCart);
  }

  String? offReason(MenuItem m) {
    if (catOff.contains(m.cat)) return 'Category off';
    if (itemOff.contains(m.id)) return 'Turned off';
    if (stock[m.id] == 0) return 'Sold out';
    return null;
  }

  void setItemOn(String id, bool on) {
    on ? itemOff.remove(id) : itemOff.add(id);
    notifyListeners();
  }

  void setCatOn(String c, bool on) {
    on ? catOff.remove(c) : catOff.add(c);
    notifyListeners();
  }

  void allItemsOn(String c) {
    for (final m in itemsIn(c)) {
      itemOff.remove(m.id);
    }
    notifyListeners();
  }

  void setStock(String id, int? v) {
    if (v == null) {
      stock.remove(id);
    } else {
      stock[id] = math.max(0, v);
    }
    notifyListeners();
  }

  // ---------- tables & parties ----------
  TableModel table(String id) => tables.firstWhere((t) => t.id == id);
  List<TableModel> tablesOn(String floor) => tables.where((t) => t.floor == floor).toList();

  // ---------- table setup (Supabase bpos.tables) ----------
  // Tables, their floor, size and floor-plan position are stored in the backend so every till shows
  // the same plan. Adding, editing and removing need a connection; dragging a table also works
  // offline and uploads when the connection returns.

  final Set<String> _tablesDirty = {};
  bool _flushingTables = false;

  /// Why the last table upload failed, or null.
  String? tableSyncError;

  Map<String, dynamic> _tableRow(String outletId, TableModel t, {bool active = true}) => {
        'outlet_id': outletId,
        'table_number': t.id,
        'maximum_occupancy': t.seats,
        'display_order': math.max(0, tables.indexOf(t)),
        'floor': t.floor,
        'grid_x': t.gx,
        'grid_y': t.gy,
        'grid_w': t.w,
        'grid_h': t.h,
        'is_active': active,
      };

  TablesApi? _tablesApi() {
    final token = sessionAccessToken;
    if (mirror || token == null || token.isEmpty) return null;
    return TablesApi(baseUrl: backofficeUrl, anonKey: backofficeKey, accessToken: token);
  }

  /// Uploads tables whose position/size changed here. Quiet when offline: the next try retries.
  Future<void> _flushTables() async {
    final api = _tablesApi();
    if (api == null || !isOnline || _flushingTables || _tablesDirty.isEmpty || !can('settings.manage')) return;
    _flushingTables = true;
    final sent = {..._tablesDirty};
    try {
      final outletId = await _resolveOutletId();
      await api.upsert([for (final t in tables) if (sent.contains(t.id)) _tableRow(outletId, t)]);
      _tablesDirty.removeAll(sent);
      tableSyncError = null;
      await _saveTables();
    } catch (e) {
      tableSyncError = plainError(e);
    } finally {
      _flushingTables = false;
      notifyListeners();
    }
  }

  /// Creates a table (or revives a removed one with the same number) on [floor].
  Future<void> addTable(String number, int seats, String floor, {int w = 1, int h = 1}) async {
    final api = _tablesApi();
    if (api == null || !isOnline) throw Exception('Go online to add a table');
    if (!can('settings.manage')) throw Exception('Your role cannot change tables');
    final id = number.trim();
    if (id.isEmpty) throw Exception('Enter a table number');
    if (tables.any((t) => t.id.toLowerCase() == id.toLowerCase())) throw Exception('Table $id already exists');
    final t = TableModel(id, floor.trim().isEmpty ? 'Tables' : floor.trim(), seats, w: w, h: h);
    tables.add(t);
    try {
      final outletId = await _resolveOutletId();
      await api.upsert([_tableRow(outletId, t)]);
    } catch (e) {
      tables.remove(t);
      rethrow;
    }
    notifyListeners();
    await _saveTables();
    // The row id is only known to the backend; the next sync fills remoteId in. Do it now so a
    // bill for this table doesn't wait for the 15-minute background sync.
    syncMenu().then((_) {}, onError: (_) {});
  }

  /// Changes seats, floor or size of [t]. The number stays (orders and bills refer to it).
  Future<void> updateTable(TableModel t, {required int seats, required String floor, required int w, required int h}) async {
    final api = _tablesApi();
    if (api == null || !isOnline) throw Exception('Go online to change a table');
    if (!can('settings.manage')) throw Exception('Your role cannot change tables');
    if (seats < t.used) throw Exception('${t.used} guests are seated here');
    final old = (t.seats, t.floor, t.w, t.h, t.gx, t.gy);
    t
      ..seats = seats
      ..floor = floor.trim().isEmpty ? 'Tables' : floor.trim()
      ..w = w
      ..h = h;
    // A new floor or size may overlap what is there: drop the position so it is placed again.
    if (old.$2 != t.floor || old.$3 != w || old.$4 != h) t.gx = t.gy = null;
    try {
      await api.upsert([_tableRow(await _resolveOutletId(), t)]);
    } catch (e) {
      t
        ..seats = old.$1
        ..floor = old.$2
        ..w = old.$3
        ..h = old.$4
        ..gx = old.$5
        ..gy = old.$6;
      rethrow;
    }
    notifyListeners();
    await _saveTables();
  }

  /// Removes [t] from the plan. The backend row is only deactivated, so past orders and bills that
  /// refer to it stay valid.
  Future<void> removeTable(TableModel t) async {
    final api = _tablesApi();
    if (api == null || !isOnline) throw Exception('Go online to remove a table');
    if (!can('settings.manage')) throw Exception('Your role cannot change tables');
    if (t.parties.isNotEmpty) throw Exception('Table ${t.id} has guests seated');
    await api.upsert([_tableRow(await _resolveOutletId(), t, active: false)]);
    tables.remove(t);
    _tablesDirty.remove(t.id);
    notifyListeners();
    await _saveTables();
  }

  // ---------- floor layout ----------
  bool _cellFree(TableModel self, int gx, int gy) {
    for (final o in tables) {
      if (identical(o, self) || o.floor != self.floor || o.gx == null || o.gy == null) continue;
      if (gx < o.gx! + o.w && o.gx! < gx + self.w && gy < o.gy! + o.h && o.gy! < gy + self.h) return false;
    }
    return true;
  }

  /// Gives every table on [floor] that has no saved position the first free spot, row by row
  /// across [cols] columns. Pure bookkeeping (no notify): the result is saved with the next save.
  void placeUnplaced(String floor, int cols) {
    for (final t in tables) {
      if (t.floor != floor || (t.gx != null && t.gy != null)) continue;
      final maxX = math.max(0, cols - t.w);
      for (var y = 0;; y++) {
        var done = false;
        for (var x = 0; x <= maxX && !done; x++) {
          if (_cellFree(t, x, y)) {
            t.gx = x;
            t.gy = y;
            done = true;
          }
        }
        if (done) break;
      }
    }
  }

  /// Moves [t] to cell ([gx], [gy]), kept inside the plan ([cols] x [rows] cells when given). If that
  /// overlaps another table the nearest free cell is used; if there is none the table stays put.
  void moveTable(TableModel t, int gx, int gy, {int? cols, int? rows}) {
    final maxX = cols == null ? 1 << 20 : math.max(0, cols - t.w), maxY = rows == null ? 1 << 20 : math.max(0, rows - t.h);
    gx = gx.clamp(0, maxX);
    gy = gy.clamp(0, maxY);
    (int, int)? best = _cellFree(t, gx, gy) ? (gx, gy) : null;
    if (best == null) {
      var bestD = 1 << 30;
      for (var r = -10; r <= 10; r++) {
        for (var c = -10; c <= 10; c++) {
          final x = gx + c, y = gy + r;
          if (x < 0 || y < 0 || x > maxX || y > maxY || !_cellFree(t, x, y)) continue;
          final d = c * c + r * r;
          if (d < bestD) {
            bestD = d;
            best = (x, y);
          }
        }
      }
    }
    if (best == null) return;
    t.gx = best.$1;
    t.gy = best.$2;
    notifyListeners();
    _tablesDirty.add(t.id);
    _flushTables();
  }

  /// Forgets saved positions on [floor]; tables flow back into rows automatically.
  void resetLayout(String floor) {
    for (final t in tables) {
      if (t.floor == floor) {
        t.gx = t.gy = null;
        _tablesDirty.add(t.id);
      }
    }
    notifyListeners();
    _flushTables();
  }

  String partyLabel(TableModel t, String key) =>
      (t.parties.length == 1 && t.parties.first.key == key && t.parties.first.pax == t.seats) ? t.id : '${t.id}·$key';

  Party? party(String tableId, String key) {
    for (final p in table(tableId).parties) {
      if (p.key == key) return p;
    }
    return null;
  }

  Order? orderById(int id) {
    for (final o in orders) {
      if (o.id == id) return o;
    }
    return null;
  }

  /// State color of a party at a table: seated (no items) / ordered (items added) / billed.
  Color partyStateColor(TableModel t, Party p) {
    final o = orderOfParty(t, p);
    if (o?.billed == true) return billedColor;
    return o != null && o.lines.isNotEmpty ? orderedColor : seatedColor;
  }

  Order? orderOfParty(TableModel t, Party p) => p.orderId == null ? null : orderById(p.orderId!);

  /// Puts a Fast-billed counter order on a table: it becomes a dine-in order of [party] (a freshly seated
  /// party, or a seated one with nothing ordered yet). The bill, payment and parcel charge stay as they
  /// were. Returns an error message, or null on success.
  String? assignToTable(Order o, TableModel t, Party party) {
    if (!o.fastBilled || o.type != OrderType.takeaway || !orders.contains(o)) return 'Only an open Fast-billed order can be assigned to a table';
    final ex = orderOfParty(t, party);
    if (ex != null && ex.lines.isNotEmpty) return 'Table ${partyLabel(t, party.key)} already has an order';
    if (ex != null) orders.remove(ex);
    o
      ..type = OrderType.dineIn
      ..tableId = t.id
      ..partyKey = party.key
      ..pax = party.pax;
    party.orderId = o.id;
    notifyListeners();
    return null;
  }

  Party seatParty(TableModel t, int pax) {
    const letters = 'ABCDEFGHIJKL';
    final k = letters.split('').firstWhere((l) => !t.parties.any((p) => p.key == l));
    final p = Party(k, math.max(1, math.min(pax, t.free)));
    t.parties.add(p);
    notifyListeners();
    return p;
  }

  bool freeParty(TableModel t, Party p) {
    final o = orderOfParty(t, p);
    if (o != null && o.liveLines.isNotEmpty) return false;
    if (kotRequests.any((r) => !r.rejected && r.tableId == t.id && r.partyKey == p.key)) return false;
    if (o != null) {
      orders.remove(o);
      kots.removeWhere((k) => k.orderId == o.id);
      // Every item was cancelled: keep the order and its cancellations for audit.
      if (o.lines.isNotEmpty) history.add(o..voided = true);
    }
    t.parties.remove(p);
    notifyListeners();
    return true;
  }

  bool setPax(TableModel t, Party p, int pax) {
    if (pax < 1 || pax - p.pax > t.free) return false;
    p.pax = pax;
    orderOfParty(t, p)?.pax = pax;
    notifyListeners();
    return true;
  }

  /// Moves a party, with its order, KOTs and any unsent items, to another table. It keeps its own bill,
  /// sharing the table with whoever is already there. Returns an error message, or null on success.
  String? moveParty(TableModel from, Party p, TableModel to) {
    if (from.id == to.id || !from.parties.contains(p)) return 'Pick another table';
    const letters = 'ABCDEFGHIJKL';
    bool taken(String k) => to.parties.any((x) => x.key == k);
    final key = !taken(p.key) ? p.key : letters.split('').where((l) => !taken(l)).firstOrNull;
    if (key == null) return 'Table ${to.id} can\'t take another party';
    final o = orderOfParty(from, p);
    from.parties.remove(p);
    to.parties.add(Party(key, p.pax, seatedAt: p.seatedAt, orderId: p.orderId));
    o
      ?..tableId = to.id
      ..partyKey = key;
    _retargetDrafts(from.id, p.key, to.id, key);
    if (o != null) _relabelNotices(o.id, o);
    notifyListeners();
    return null;
  }

  /// Joins party [src] into party [dst] (same or another table): one party, one bill, at [dst]'s table.
  /// Nothing is reprinted; KOTs and cancellations carry over. Returns an error message, or null.
  String? mergeParties(TableModel from, Party src, TableModel to, Party dst) {
    if (identical(src, dst) || !from.parties.contains(src) || !to.parties.contains(dst)) return 'Pick another party';
    final a = orderOfParty(from, src), b = orderOfParty(to, dst);
    if (a?.billed == true || b?.billed == true) return 'A bill is already printed · reopen it first';
    if ((a?.payments.isNotEmpty ?? false) || (b?.payments.isNotEmpty ?? false)) return 'A payment is already taken on one of these';
    from.parties.remove(src);
    dst.pax += src.pax;
    _retargetDrafts(from.id, src.key, to.id, dst.key);
    if (a != null && b == null) {
      dst.orderId = a.id;
      a
        ..tableId = to.id
        ..partyKey = dst.key
        ..pax = dst.pax;
      _relabelNotices(a.id, a);
    } else if (b != null) {
      b.pax = dst.pax;
      if (a != null) {
        // Cancellations point at lines by position, so shift them past the ones already here.
        final shift = b.lines.length;
        b.cancellations.addAll([
          for (final c in a.cancellations)
            ItemCancellation(
                itemName: c.itemName,
                optText: c.optText,
                qty: c.qty,
                unitPrice: c.unitPrice,
                reason: c.reason,
                by: c.by,
                kotNo: c.kotNo,
                at: c.at,
                lineIndex: c.lineIndex < 0 ? -1 : c.lineIndex + shift)
        ]);
        b.lines.addAll(a.lines);
        b.priceChanges.addAll(a.priceChanges);
        if (a.discountAmount > 0) {
          b.discountAmount += a.discountAmount;
          b.discountReason ??= a.discountReason;
        }
        if (b.server.isEmpty) b.server = a.server;
        for (var i = 0; i < kots.length; i++) {
          final k = kots[i];
          if (k.orderId == a.id) {
            kots[i] = Kot(k.no, b.id, k.at, k.lines, voided: k.voided, reason: k.reason, by: k.by, group: k.group, batch: k.batch);
          }
        }
        orders.remove(a);
        final moved = orderDrafts['order:${a.id}'];
        if (moved != null) {
          saveDraft('order:${a.id}', null);
          final into = orderDrafts['order:${b.id}'];
          saveDraft('order:${b.id}', into == null ? moved : into.at(to.id, dst.key, moved.lines));
        }
        _relabelNotices(a.id, b);
      }
    }
    notifyListeners();
    return null;
  }

  void _retargetDrafts(String fromTable, String fromKey, String toTable, String toKey) {
    var held = false;
    for (var i = 0; i < kotRequests.length; i++) {
      if (kotRequests[i].tableId == fromTable && kotRequests[i].partyKey == fromKey) {
        kotRequests[i] = kotRequests[i].copyWith(tableId: toTable, partyKey: toKey);
        held = true;
      }
    }
    if (held) unawaited(_saveKotRequests());
    for (final e in orderDrafts.entries.toList()) {
      if (e.value.tableId == fromTable && e.value.partyKey == fromKey) saveDraft(e.key, e.value.at(toTable, toKey));
    }
  }

  /// Bill requests and "item ready" notices already on screen follow the order to its new table.
  void _relabelNotices(int orderId, Order now) {
    for (var i = 0; i < billRequests.length; i++) {
      final r = billRequests[i];
      if (r.orderId == orderId) {
        billRequests[i] = BillRequest(id: r.id, orderId: now.id, label: titleOf(now), captain: r.captain, at: r.at);
      }
    }
    for (var i = 0; i < servedNotices.length; i++) {
      final n = servedNotices[i];
      if (n.orderId == orderId) {
        servedNotices[i] = ServedNotice(
            id: n.id,
            orderId: now.id,
            kotNo: n.kotNo,
            label: titleOf(now),
            station: n.station,
            items: n.items,
            handedOver: n.handedOver,
            at: n.at);
      }
    }
  }

  Order ensurePartyOrder(TableModel t, Party p, {String server = ''}) {
    final ex = orderOfParty(t, p);
    if (ex != null) return ex;
    final o = Order(
        id: ++_orderSeq, type: OrderType.dineIn, tableId: t.id, partyKey: p.key, pax: p.pax, server: server, at: p.seatedAt);
    p.orderId = o.id;
    orders.add(o);
    notifyListeners();
    return o;
  }

  // ---------- orders ----------
  Order draft(OrderType type, {String server = ''}) => Order(id: 0, type: type, server: server);
  String get nextTaToken => 'Counter ${_taSeq + 1}';
  int get nextKotNo => _kotSeq + 1;
  String previewBillNo(Order o) => o.billNo ?? 'B${_billSeq + 1}';

  String labelOf(Order o) {
    if (o.held && o.heldLabel != null) return o.heldLabel!;
    if (o.type == OrderType.dineIn) return partyLabel(table(o.tableId!), o.partyKey!);
    return o.token.isEmpty ? (o.type == OrderType.takeaway ? nextTaToken : 'New') : o.token;
  }

  String titleOf(Order o) =>
      o.type == OrderType.dineIn ? 'Table ${labelOf(o)}' : (o.customer.isEmpty ? 'Walk-in' : o.customer);

  OrderStage stageOf(Order o) {
    // Takeaway/delivery bills print with the order, so they keep following the kitchen.
    if (o.billed && !o.isPaid && o.type == OrderType.dineIn) return OrderStage.billing;
    if (o.dispatched) return OrderStage.outForDelivery;
    final live = o.liveLines;
    if (live.isEmpty) return OrderStage.placed;
    if (live.every((l) => l.state == LineState.served)) {
      return o.type == OrderType.dineIn ? OrderStage.served : OrderStage.ready;
    }
    if (live.every((l) => l.state.index >= LineState.ready.index)) return OrderStage.ready;
    return OrderStage.preparing;
  }

  List<Order> get activeOrders => orders.where((o) => o.lines.isNotEmpty).toList()..sort((a, b) => a.at.compareTo(b.at));

  /// Numbers a new order the first time items go on it.
  void _openOrder(Order o) {
    if (orders.contains(o)) return;
    o.id = ++_orderSeq;
    if (o.type == OrderType.takeaway) {
      o.token = 'Counter ${++_taSeq}';
    } else if (o.type == OrderType.delivery) {
      o.token = '#${o.id}';
    }
    orders.add(o);
  }

  /// Bill only: puts [lines] on the order as already handed over. No KOT, no kitchen.
  void addWithoutKot(Order o, List<OrderLine> lines) {
    _openOrder(o);
    for (final l in lines) {
      o.lines.add(l.copy()
        ..state = LineState.served
        ..kotNo = null);
      final st = stock[l.item.id];
      if (st != null) stock[l.item.id] = math.max(0, st - l.qty);
    }
    notifyListeners();
  }

  List<Kot> sendKot(Order o, List<OrderLine> lines) {
    _openOrder(o);
    // One order can need several kitchen sections: one KOT (and number) per KOT group.
    final at = DateTime.now();
    final out = <Kot>[];
    for (final g in _byGroup(lines, (l) => l.kotGroup)) {
      final k = Kot(++_kotSeq, o.id, at, [], group: g.$1);
      for (final l in g.$2) {
        final c = l.copy()
          ..state = LineState.queued
          ..kotNo = k.no;
        k.lines.add(c);
        o.lines.add(c);
        final s = stock[l.item.id];
        if (s != null) stock[l.item.id] = math.max(0, s - l.qty);
      }
      kots.add(k);
      out.add(k);
    }
    _linkBatch(out);
    notifyListeners();
    return out;
  }

  /// Tells each KOT sent together about the others ("KOT 1 of 3").
  void _linkBatch(List<Kot> out) {
    final nos = [for (final k in out) k.no];
    for (final k in out) {
      k.batch
        ..clear()
        ..addAll(nos);
    }
  }

  /// Splits [xs] by KOT group, in the backoffice's group order; items with no
  /// group (or a group no longer on the menu) come last.
  List<(String?, List<T>)> _byGroup<T>(Iterable<T> xs, String? Function(T) groupOf) {
    final m = <String?, List<T>>{};
    for (final x in xs) {
      m.putIfAbsent(groupOf(x), () => []).add(x);
    }
    int rank(String? g) {
      final i = kotGroups.indexWhere((x) => x.id == g);
      return i == -1 ? kotGroups.length : i;
    }

    final keys = m.keys.toList()..sort((a, b) => rank(a).compareTo(rank(b)));
    return [for (final k in keys) (k, m[k]!)];
  }

  Kot? lastKot(Order o) {
    Kot? r;
    for (final k in kots) {
      if (k.orderId == o.id) r = k;
    }
    return r;
  }

  String assignBillNo(Order o) => o.billNo ??= 'B${++_billSeq}';

  /// Bills printed and waiting for payment, longest-waiting first.
  List<Order> get awaitingPayment => orders.where((o) => o.billed && !o.isPaid).toList()
    ..sort((a, b) => (a.billedAt ?? a.at).compareTo(b.billedAt ?? b.at));

  String printBill(Order o) {
    o.billed = true;
    billRequests.removeWhere((r) => r.orderId == o.id); // asked for, now done
    o.billedAt = DateTime.now();
    final no = assignBillNo(o);
    notifyListeners();
    return no;
  }

  /// Held bills: printed, table cleared, still waiting to be settled.
  List<Order> get heldOrders => orders.where((o) => o.held).toList()
    ..sort((a, b) => (a.heldAt ?? a.at).compareTo(b.heldAt ?? b.at));

  /// Clears the table but keeps the printed bill open for settlement later. The
  /// order stays in [orders] (so it shows under Payments and can be settled as
  /// usual) with its table label frozen. Returns false if it can't be held.
  bool holdBill(Order o) {
    if (o.type != OrderType.dineIn || !o.billed || o.isPaid || o.held || !orders.contains(o)) return false;
    o.heldLabel = labelOf(o);
    o.held = true;
    o.heldAt = DateTime.now();
    table(o.tableId!).parties.removeWhere((p) => p.orderId == o.id);
    notifyListeners();
    return true;
  }

  String? reopen(Order o) {
    final v = o.billNo;
    o.billed = false;
    o.billNo = null;
    o.billedAt = null;
    notifyListeners();
    return v;
  }

  void markServed(Order o) {
    for (final l in o.lines) {
      l.state = LineState.served;
    }
    notifyListeners();
  }

  void markReady(Order o) {
    for (final l in o.lines) {
      if (l.state.index < LineState.ready.index) l.state = LineState.ready;
    }
    notifyListeners();
  }

  void dispatch(Order o) {
    o.dispatched = true;
    for (final l in o.lines) {
      l.state = LineState.served;
    }
    notifyListeners();
  }

  /// Takes payment before the food is ready (takeaway "Pay now"). The paid
  /// invoice counts as the bill, so the order is locked like a billed one; it
  /// stays open until it's handed over ([settle] with no further payments).
  String prepay(Order o, List<Payment> pays) {
    billRequests.removeWhere((r) => r.orderId == o.id);
    o.payments.addAll(pays);
    o.payNote = 'Paid · ${{for (final p in pays) p.method}.join(' + ')}';
    o.billed = true;
    o.billedAt = DateTime.now();
    final no = assignBillNo(o);
    notifyListeners();
    return no;
  }

  /// Applies a discount to [o] before it's settled — reduces the amount due
  /// (and, since tax is computed after discount, the tax too). [amount] is
  /// already resolved to a flat ₹ figure regardless of how staff entered it
  /// (fixed or % of subtotal); clamped so it can never exceed the subtotal.
  /// Gate the call site on `s.can('discount.apply')`.
  void setDiscount(Order o, {required double amount, required String reason}) {
    o.discountAmount = amount.clamp(0, o.subtotal);
    o.discountReason = reason;
    notifyListeners();
  }

  /// What a price changed at billing applies to: 'ask' (ask each time until the cashier
  /// picks "remember"), 'bill' (this bill only) or 'today' (also the menu price, so every
  /// new order from now on, plus other open orders not yet billed). Kept on this till.
  String priceChangeScope = 'ask';

  void setPriceChangeScope(String v) {
    priceChangeScope = v;
    _setSetting('priceChangeScope', v);
    notifyListeners();
  }

  /// Sets new per-unit prices on lines of [o] before it is billed. With [forToday] the menu
  /// price changes too, so new orders and other open unbilled orders follow. Returns a short
  /// message for the cashier. The bill itself always changes; a menu failure (offline, no
  /// menu.manage) leaves it as "this bill only" and says so. Gate on `can('discount.apply')`.
  Future<String> changeLinePrices(Order o, List<(OrderLine, double)> edits, {required bool forToday, String by = ''}) async {
    final at = DateTime.now();
    final stamp = '${at.day}/${at.month} ${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
    final menuFailed = <String>[];
    var followed = 0;
    for (final (l, newUnit) in edits) {
      final addons = l.priced(0).unitPrice; // add-ons ride on top of the base price
      final was = l.unit;
      l.unitPrice = newUnit;
      o.priceChanges.add('${l.item.name}${l.variant == null ? '' : ' (${l.variant})'}: ${was.toStringAsFixed(2)} → ${newUnit.toStringAsFixed(2)}'
          ' · ${forToday ? 'menu price too' : 'this bill only'}${by.isEmpty ? '' : ' · $by'} · $stamp');
      if (!forToday) continue;
      final base = newUnit - addons;
      final m = menu.where((x) => x.id == l.item.id).firstOrNull;
      if (m == null || m.openPrice || base < 0) continue;
      final vs = [for (final v in m.variants) v.name == l.variant ? Variant(v.name, base, kotGroup: v.kotGroup, id: v.id) : v];
      try {
        await saveMenuItem(m.withPrice(m.variants.isEmpty ? base : vs.first.price, vs));
      } catch (e) {
        menuFailed.add(l.item.name);
        continue;
      }
      for (final x in orders) {
        if (x == o || x.billed || x.isPaid) continue;
        for (final xl in x.lines) {
          if (xl.item.id == l.item.id && xl.variant == l.variant && !m.openPrice) {
            xl.unitPrice = base + xl.priced(0).unitPrice;
            followed++;
          }
        }
      }
    }
    notifyListeners();
    final n = edits.length;
    final head = '$n ${n == 1 ? 'price' : 'prices'} changed';
    if (!forToday) return '$head · this bill only';
    if (menuFailed.isNotEmpty) return '$head on this bill · menu not updated for ${menuFailed.join(', ')}';
    return '$head · menu updated${followed > 0 ? ' · $followed open ${followed == 1 ? 'line' : 'lines'} followed' : ''}';
  }

  void clearDiscount(Order o) {
    o.discountAmount = 0;
    o.discountReason = null;
    notifyListeners();
  }

  void settle(Order o, {List<Payment> payments = const []}) {
    billRequests.removeWhere((r) => r.orderId == o.id);
    servedNotices.removeWhere((n) => n.orderId == o.id); // order closed: nothing left to act on
    assignBillNo(o);
    o.payments.addAll(payments);
    _archive(o);
  }

  /// Settles [o] with nothing charged — explicitly flagged as complimentary,
  /// never just a normal bill with the amount zeroed (CLAUDE.md §18). Gate
  /// the call site on `s.can('discount.apply')`.
  void settleComplimentary(Order o, {required String reason, String by = ''}) {
    billRequests.removeWhere((r) => r.orderId == o.id);
    servedNotices.removeWhere((n) => n.orderId == o.id);
    assignBillNo(o);
    o.complimentary = true;
    o.complimentaryReason = reason;
    o.payNote = 'Complimentary · $reason';
    _archive(o);
  }

  /// Shared tail of [settle]/[settleComplimentary]: close the order out of
  /// the active lists, archive it, and queue the background Supabase push.
  void _archive(Order o) {
    // Billed and paid: the food has been served / handed over, so the archived order must not
    // keep showing Queued/Preparing lines.
    for (final l in o.lines) {
      l.state = LineState.served;
    }
    orders.remove(o);
    kots.removeWhere((k) => k.orderId == o.id);
    if (o.type == OrderType.dineIn) table(o.tableId!).parties.removeWhere((p) => p.orderId == o.id);
    history.add(o);
    notifyListeners();
    // Local-only and instant — settlement never waits on network. The actual
    // push happens in the background (see _syncPendingBills).
    _enqueueBillSync(o).then((_) {
      if (isOnline) _syncPendingBills();
    });
  }

  /// Refunds [amount] from payment [paymentIndex] on an already-settled [o].
  /// The original [Payment] is never edited — this is its own auditable
  /// record (CLAUDE.md §19/§29), re-pushed to Supabase as a new
  /// `payment_refunds` row. Gate the call site on `s.can('payment.refund')`.
  /// Returns false (nothing changed) if [amount] isn't valid for that payment.
  bool refundPayment(Order o, int paymentIndex, double amount, String reason, {String by = ''}) {
    if (paymentIndex < 0 || paymentIndex >= o.payments.length) return false;
    final p = o.payments[paymentIndex];
    final alreadyRefunded =
        o.refunds.where((r) => r.paymentIndex == paymentIndex).fold<double>(0, (a, r) => a + r.amount);
    if (amount <= 0 || amount > p.amount - alreadyRefunded + 0.005) return false;
    o.refunds.add(Refund(paymentIndex: paymentIndex, amount: amount, reason: reason, by: by, at: DateTime.now()));
    notifyListeners();
    // pushSettledOrder is idempotent (deterministic ids, upsert) — re-queuing
    // the already-synced order for another pass re-upserts bills with the
    // corrected total and pushes the new payment_refunds row. No separate
    // sync mechanism needed for a refund.
    _setBillSyncStatus(o.id, 'pending', 0, null).then((_) {
      if (isOnline) _syncPendingBills();
    });
    return true;
  }

  // ---------- cancel / edit sent items ----------
  // Every change to an item the kitchen already has produces a KOT to print:
  // a cancellation KOT for removed units, a modified KOT when an item is swapped
  // for a different size/add-ons/note, or a normal KOT for extra units.

  List<String> cancelReasons = [...defaultCancelReasons];
  List<String> complimentaryReasons = [...defaultComplimentaryReasons];
  List<String> discountReasons = [...defaultDiscountReasons];

  /// Items can't change once the bill is printed; reopen it first.
  bool canAmend(Order o) => !o.billed && orders.contains(o);

  bool canCancel(Order o) => !o.billed;

  /// Cancels [qty] units of sent line [l]. Returns the cancellation KOT to print.
  List<Kot> cancelItem(Order o, OrderLine l, int qty, String reason, {String by = ''}) =>
      _amend(o, [(l, qty)], null, reason, by);

  /// Changes sent line [l] to [updated]. Fewer units of the same item is a
  /// cancellation, more units is a normal KOT for the extra, anything else
  /// (size, add-ons, note) cancels the old line and sends the new one: one
  /// modified KOT when both are in the same KOT group, otherwise a cancellation
  /// KOT to the old group and a normal KOT to the new one. Returns the KOTs to
  /// print (empty if nothing changed).
  List<Kot> editItem(Order o, OrderLine l, OrderLine updated, String reason, {String by = ''}) {
    if (updated.qty <= 0) return cancelItem(o, l, l.activeQty, reason, by: by);
    if (l.sameConfig(updated)) {
      final extra = updated.qty - l.activeQty;
      if (extra == 0) return const [];
      if (extra < 0) return cancelItem(o, l, -extra, reason, by: by);
      final more = updated.copy()
        ..qty = extra
        ..cancelledQty = 0;
      if (!o.noKot) return sendKot(o, [more]);
      addWithoutKot(o, [more]);
      return const [];
    }
    return _amend(o, [(l, l.activeQty)], updated, reason, by);
  }

  /// Cancels everything left on [o], one cancellation KOT per KOT group, or
  /// nothing if nothing was left. The order stays open until [closeVoidedOrder],
  /// so the KOTs can still be rendered with the table label.
  List<Kot> cancelAllItems(Order o, String reason, {String by = ''}) =>
      _amend(o, [for (final l in o.liveLines) (l, l.activeQty)], null, reason, by);

  /// Archives an order whose items are all cancelled (history keeps the audit trail).
  void closeVoidedOrder(Order o) {
    orders.remove(o);
    kots.removeWhere((k) => k.orderId == o.id);
    if (o.type == OrderType.dineIn) table(o.tableId!).parties.removeWhere((p) => p.orderId == o.id);
    if (o.lines.isNotEmpty) history.add(o..voided = true);
    notifyListeners();
  }

  List<Kot> _amend(Order o, List<(OrderLine, int)> cancel, OrderLine? replacement, String reason, String by) {
    final at = DateTime.now();
    final cuts = [
      for (final (l, qty) in cancel)
        if (math.min(qty, l.activeQty) > 0) (l, math.min(qty, l.activeQty))
    ];
    // The kitchen never had these, so the change is recorded without a KOT.
    if (o.noKot) {
      for (final (l, n) in cuts) {
        l.cancelledQty += n;
        o.cancellations.add(ItemCancellation(
            itemName: l.item.name,
            optText: l.optText,
            qty: n,
            unitPrice: l.unit,
            reason: reason,
            by: by,
            kotNo: 0,
            at: at,
            lineIndex: o.lines.indexOf(l)));
        final st = stock[l.item.id];
        if (st != null) stock[l.item.id] = st + n;
      }
      if (replacement != null) {
        addWithoutKot(o, [replacement.copy()..cancelledQty = 0]);
      } else {
        notifyListeners();
      }
      return const [];
    }
    // Each kitchen section hears only about its own items.
    final groups = <String?>{
      ...[for (final (l, _) in cuts) l.kotGroup],
      if (replacement != null) replacement.kotGroup,
    };
    final out = <Kot>[];
    for (final g in _byGroup(groups, (x) => x)) {
      final k = Kot(++_kotSeq, o.id, at, [], reason: reason, by: by, group: g.$1);
      for (final (l, n) in cuts.where((c) => c.$1.kotGroup == g.$1)) {
        l.cancelledQty += n;
        k.voided.add(l.copy()
          ..qty = n
          ..cancelledQty = 0);
        o.cancellations.add(ItemCancellation(
            itemName: l.item.name,
            optText: l.optText,
            qty: n,
            unitPrice: l.unit,
            reason: reason,
            by: by,
            kotNo: k.no,
            at: at,
            lineIndex: o.lines.indexOf(l)));
        // Nothing cooked yet, so tracked portions go back into stock.
        final st = stock[l.item.id];
        if (st != null && l.state == LineState.queued) stock[l.item.id] = st + n;
      }
      if (replacement != null && replacement.kotGroup == g.$1) {
        final c = replacement.copy()
          ..state = LineState.queued
          ..kotNo = k.no
          ..cancelledQty = 0;
        k.lines.add(c);
        o.lines.add(c);
        final st = stock[c.item.id];
        if (st != null) stock[c.item.id] = math.max(0, st - c.qty);
      }
      kots.add(k);
      out.add(k);
    }
    _linkBatch(out);
    notifyListeners();
    return out;
  }

  // ---------- kitchen ----------

  /// A KOT's lines are the same objects as its order's lines while the app
  /// runs, so kitchen progress shows on the order. Saved separately, they load
  /// as copies: point each KOT back at its order's lines (same kotNo, same
  /// order they were added in).
  void _relinkKotLines() {
    for (final k in kots) {
      final o = orderById(k.orderId);
      if (o == null || k.lines.isEmpty) continue;
      final own = o.lines.where((l) => l.kotNo == k.no).toList();
      if (own.length == k.lines.length) k.lines.setAll(0, own);
    }
  }

  Kot? kotByNo(int no) {
    for (final k in kots) {
      if (k.no == no) return k;
    }
    return null;
  }

  List<Kot> get activeKots =>
      kots.where((k) => orderById(k.orderId) != null && k.stage != KotStage.done).toList()..sort((a, b) => a.at.compareTo(b.at));

  void startKot(Kot k) {
    for (final l in k.lines) {
      if (l.state == LineState.queued) l.state = LineState.preparing;
    }
    notifyListeners();
  }

  void toggleLine(OrderLine l) {
    l.state = l.state.index >= LineState.ready.index ? LineState.preparing : LineState.ready;
    notifyListeners();
  }

  void readyKot(Kot k) {
    for (final l in k.lines) {
      if (l.state.index < LineState.ready.index) l.state = LineState.ready;
    }
    notifyListeners();
  }

  void bumpKot(Kot k) {
    for (final l in k.lines) {
      l.state = LineState.served;
    }
    notifyListeners();
  }

  void recallKot(Kot k) {
    for (final l in k.lines) {
      l.state = LineState.preparing;
    }
    notifyListeners();
  }
}
