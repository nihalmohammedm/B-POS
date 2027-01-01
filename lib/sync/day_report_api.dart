import 'dart:convert';
import 'package:http/http.dart' as http;
import '../plain_error.dart';

/// BOPS (the Bollgattea operations app) starts a new business day at 03:00 IST
/// (its businessDay.js), whatever the till's own time zone. The POS uses the
/// same boundary for day closing and for turning items back on.
String businessDayKey(DateTime t) =>
    t.toUtc().add(const Duration(hours: 2, minutes: 30)).toIso8601String().substring(0, 10);

/// One named UPI ID or other income source set up for the outlet in BOPS;
/// its amount goes in the daily report's [column] (upi_1…upi_6, other_1…other_4).
class ReportSource {
  final String column, name;
  const ReportSource(this.column, this.name);
  bool get isUpi => column.startsWith('upi_');
  Map<String, dynamic> toJson() => {'column': column, 'name': name};
  factory ReportSource.fromJson(Map<String, dynamic> j) => ReportSource(j['column'] as String, j['name'] as String);
}

/// The amounts staff entered when closing a day, kept on the till until BOPS has them.
class DayClosing {
  final String date, outletCode;
  final double cash;
  /// Report column → amount, for the UPI and other sources.
  final Map<String, double> amounts;
  /// Note value → how many, when the cash was counted note by note.
  final Map<String, int> notes;
  final String closedBy;
  final DateTime closedAt;
  /// Staff saw that BOPS already had a report for [date] and chose to replace it.
  final bool replace;
  /// 'pending', 'synced', or 'conflict' (BOPS already has one; needs that choice).
  final String status;
  final String? error;

  const DayClosing({
    required this.date,
    required this.outletCode,
    required this.cash,
    required this.amounts,
    this.notes = const {},
    this.closedBy = '',
    required this.closedAt,
    this.replace = false,
    this.status = 'pending',
    this.error,
  });

  DayClosing withStatus(String status, [String? error]) => DayClosing(
      date: date,
      outletCode: outletCode,
      cash: cash,
      amounts: amounts,
      notes: notes,
      closedBy: closedBy,
      closedAt: closedAt,
      replace: replace,
      status: status,
      error: error);

  Map<String, dynamic> toJson() => {
        'date': date,
        'outletCode': outletCode,
        'cash': cash,
        'amounts': amounts,
        'notes': notes,
        'closedBy': closedBy,
        'closedAt': closedAt.toIso8601String(),
        'replace': replace,
        'status': status,
        'error': error,
      };

  factory DayClosing.fromJson(Map<String, dynamic> j) => DayClosing(
        date: j['date'] as String,
        outletCode: j['outletCode'] as String,
        cash: (j['cash'] as num).toDouble(),
        amounts: {for (final e in (j['amounts'] as Map).entries) e.key as String: (e.value as num).toDouble()},
        notes: {for (final e in (j['notes'] as Map? ?? {}).entries) e.key as String: e.value as int},
        closedBy: j['closedBy'] as String? ?? '',
        closedAt: DateTime.parse(j['closedAt'] as String),
        replace: j['replace'] as bool? ?? false,
        status: j['status'] as String? ?? 'pending',
        error: j['error'] as String?,
      );
}

class DayReportException implements Exception {
  final String message;
  DayReportException(this.message);
  @override
  String toString() => message;
}

/// BOPS's tables live in the `public` schema of the same database as `bpos`,
/// so the till writes the daily report there as the signed-in user; BOPS's own
/// row-level security decides who may (managers, admins and owners).
class DayReportApi {
  final String baseUrl, anonKey, accessToken;
  DayReportApi({required this.baseUrl, required this.anonKey, required this.accessToken});

  Uri _u(String table, Map<String, String> qp) =>
      Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/rest/v1/$table').replace(queryParameters: qp);

  Map<String, String> get _headers => {
        'apikey': anonKey,
        'Authorization': 'Bearer $accessToken',
        'Accept-Profile': 'public',
        'Content-Profile': 'public',
        'Content-Type': 'application/json',
      };

  Future<List<dynamic>> _get(String table, Map<String, String> qp) async {
    final res = await http.get(_u(table, qp), headers: _headers).timeout(const Duration(seconds: 15));
    if (res.statusCode >= 300) throw DayReportException(plainHttpError(res.statusCode));
    return jsonDecode(res.body) as List<dynamic>;
  }

  Future<void> _upsert(String table, String onConflict, Map<String, dynamic> row) async {
    final res = await http
        .post(_u(table, {'on_conflict': onConflict}),
            headers: {..._headers, 'Prefer': 'resolution=merge-duplicates,return=minimal'}, body: jsonEncode(row))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw DayReportException('BOPS did not allow this user to save the report. It needs a manager or owner login with access to this outlet.');
    }
    if (res.statusCode >= 300) throw DayReportException(plainHttpError(res.statusCode));
  }

  /// The BOPS outlet linked to this POS outlet (`outlets.bpos_outlet_id`).
  Future<({String id, String storeKey})> outlet(String bposOutletId) async {
    final rows = await _get('outlets', {'select': 'id,store_key', 'bpos_outlet_id': 'eq.$bposOutletId', 'limit': '1'});
    if (rows.isEmpty) throw DayReportException('This outlet is not linked to an outlet in BOPS');
    return (id: rows.first['id'] as String, storeKey: rows.first['store_key'] as String? ?? '');
  }

  Future<List<ReportSource>> sources(String outletId) async {
    final out = <ReportSource>[];
    for (final (table, prefix, fallback) in [('outlet_upi_sources', 'upi', 'UPI'), ('outlet_other_sources', 'other', 'Other')]) {
      final rows = await _get(table, {'select': 'slot,name,is_active', 'outlet_id': 'eq.$outletId', 'order': 'slot'});
      for (final r in rows.where((r) => r['is_active'] == true)) {
        final name = (r['name'] as String? ?? '').trim();
        out.add(ReportSource('${prefix}_${r['slot']}', name.isEmpty ? '$fallback ${r['slot']}' : name));
      }
    }
    return out;
  }

  Future<Map<String, dynamic>?> report(String outletId, String date) async {
    final rows = await _get('daily_reports', {'select': '*', 'outlet_id': 'eq.$outletId', 'report_date': 'eq.$date', 'limit': '1'});
    return rows.isEmpty ? null : rows.first as Map<String, dynamic>;
  }

  /// Cash taken from the till for expenses that day, as recorded in BOPS.
  Future<double> shopExpense(String outletId, String date) async {
    final rows = await _get('expenses', {'select': 'amount,source', 'outlet_id': 'eq.$outletId', 'date': 'eq.$date'});
    return rows
        .where((r) => (r['source'] as String? ?? '').trim().toLowerCase() == 'shop')
        .fold<double>(0, (a, r) => a + (num.tryParse('${r['amount']}') ?? 0));
  }

  /// Writes the day's report the way BOPS's own "Add Sales Report" screen does.
  /// Columns the till doesn't know (holiday, cigarette sales, sources it wasn't
  /// given) are left as they are on an existing report.
  Future<void> save(DayClosing c, {required String bposOutletId, String? userId}) async {
    final o = await outlet(bposOutletId);
    final existing = await report(o.id, c.date);
    // A report already holding these very amounts is our own earlier send whose cash count didn't get through.
    bool same(String column, double v) => ((num.tryParse('${existing?[column]}') ?? 0) - v).abs() < .005;
    final ours = same('cash', c.cash) && c.amounts.entries.every((e) => same(e.key, e.value));
    if (existing != null && !c.replace && !ours) throw const DayReportConflict();
    final expense = await shopExpense(o.id, c.date);
    double column(String name) => c.amounts[name] ?? (num.tryParse('${existing?[name] ?? 0}') ?? 0).toDouble();
    var total = c.cash + expense;
    for (var i = 1; i <= 6; i++) {
      total += column('upi_$i');
    }
    for (var i = 1; i <= 4; i++) {
      total += column('other_$i');
    }
    // BOPS takes cigarette sales out of Joozgatti's revenue.
    if (o.storeKey == 'joozgatti') total -= column('cigarette_sales');
    await _upsert('daily_reports', 'outlet_id,report_date', {
      'outlet_id': o.id,
      'report_date': c.date,
      'cash': c.cash,
      'expense_from_shop': expense,
      ...c.amounts,
      'total_revenue': (total * 100).round() / 100,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
      if (userId != null) 'updated_by': userId,
    });
    if (c.notes.isNotEmpty) {
      await _upsert('outlet_cash_counts', 'outlet_id,date', {
        'outlet_id': o.id,
        'date': c.date,
        'counts': c.notes,
        'total': c.notes.entries.fold<int>(0, (a, e) => a + int.parse(e.key) * e.value),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        if (userId != null) 'updated_by': userId,
      });
    }
  }
}

class DayReportConflict implements Exception {
  const DayReportConflict();
  @override
  String toString() => 'BOPS already has a report for this day';
}
