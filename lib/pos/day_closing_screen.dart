import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../store.dart';
import '../sync/day_report_api.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// Closing a business day: the cash counted, what came in by UPI and from the
/// outlet's other sources, sent to BOPS as that day's sales report.
class DayClosingScreen extends StatefulWidget {
  const DayClosingScreen({super.key});
  @override
  State<DayClosingScreen> createState() => _DayClosingState();
}

class _DayClosingState extends State<DayClosingScreen> {
  static const _noteValues = [500, 200, 100, 50, 20, 10, 5];
  late String date = businessDayKey(DateTime.now());
  final cashC = TextEditingController();
  final amountC = <String, TextEditingController>{};
  final noteC = {for (final v in _noteValues) v: TextEditingController()};
  Map<String, dynamic>? existing;
  double? shopExpense;
  /// Why BOPS couldn't be read; the day can still be closed and sent later.
  String? loadError;
  bool loading = true, saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    cashC.dispose();
    for (final c in [...amountC.values, ...noteC.values]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Without BOPS's list (never been online), one UPI box.
  List<ReportSource> _sources(Store s) =>
      s.reportSources.any((r) => r.isUpi) ? s.reportSources : [const ReportSource('upi_1', 'UPI'), ...s.reportSources];

  Future<void> _load() async {
    final s = StoreScope.read(context);
    final day = date;
    setState(() {
      loading = true;
      loadError = null;
      existing = null;
      shopExpense = null;
    });
    final api = s.dayReportApi();
    Map<String, dynamic>? report;
    double? expense;
    String? error;
    if (api == null) {
      error = 'Not signed in to the server. The closing is saved on this till and sent after you sign in.';
    } else {
      try {
        await s.sendDayClosings();
        final o = await api.outlet(await s.resolveOutletId());
        s.rememberReportSources(await api.sources(o.id));
        report = await api.report(o.id, day);
        expense = await api.shopExpense(o.id, day);
      } on DayReportException catch (e) {
        error = e.message;
      } catch (_) {
        error = 'Could not reach BOPS. The closing is saved on this till and sent when the connection is back.';
      }
    }
    if (!mounted || day != date) return;
    setState(() {
      existing = report;
      shopExpense = expense;
      loadError = error;
      loading = false;
      _fill(s);
    });
  }

  /// Starts from what was entered here before, else BOPS's report, else this
  /// till's UPI takings. Cash is left for staff to count.
  void _fill(Store s) {
    final saved = s.dayClosings[date];
    String text(num? v) => v == null || v == 0 ? '' : _plain(v.toDouble());
    num? remote(String column) => existing == null ? null : num.tryParse('${existing![column]}');

    final sources = _sources(s);
    final upi = [for (final r in sources) if (r.isUpi) r];
    // Each of the POS's UPI IDs goes to the BOPS source with a matching name, else the first.
    final takings = <String, double>{};
    for (final e in s.dayTakings(date).upi.entries) {
      final label = e.key.trim().toLowerCase();
      final match = upi.where((r) => label.isNotEmpty && (r.name.toLowerCase().contains(label) || label.contains(r.name.toLowerCase())));
      final column = (match.isEmpty ? upi.first : match.first).column;
      takings[column] = (takings[column] ?? 0) + e.value;
    }

    cashC.text = text(saved?.cash ?? remote('cash'));
    for (final r in sources) {
      (amountC[r.column] ??= TextEditingController()).text =
          text(saved?.amounts[r.column] ?? remote(r.column) ?? takings[r.column]);
    }
    for (final v in _noteValues) {
      final n = saved?.notes['$v'];
      noteC[v]!.text = n == null ? '' : '$n';
    }
  }

  static String _plain(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);
  static double _num(TextEditingController? c) => double.tryParse(c?.text.trim() ?? '') ?? 0;

  Map<String, int> get _notes =>
      {for (final v in _noteValues) if ((int.tryParse(noteC[v]!.text) ?? 0) > 0) '$v': int.parse(noteC[v]!.text)};

  void _countNotes() {
    final total = _notes.entries.fold<int>(0, (a, e) => a + int.parse(e.key) * e.value);
    setState(() => cashC.text = total == 0 ? '' : '$total');
  }

  Future<void> _pickDate() async {
    final today = DateTime.parse(businessDayKey(DateTime.now()));
    final d = await showDatePicker(
        context: context, initialDate: DateTime.parse(date), firstDate: today.subtract(const Duration(days: 60)), lastDate: today);
    if (d == null || !mounted) return;
    date = d.toIso8601String().substring(0, 10);
    await _load();
  }

  Future<void> _close(Store s) async {
    if (cashC.text.trim().isEmpty) {
      toast(context, 'Enter the cash collected (0 if none)', error: true);
      return;
    }
    final sources = _sources(s);
    final total = _num(cashC) + sources.fold<double>(0, (a, r) => a + _num(amountC[r.column])) + (shopExpense ?? 0);
    final open = s.orders.where((o) => !o.voided && o.payments.isEmpty && o.lines.isNotEmpty).length;
    final ok = await confirmDialog(context,
        title: existing == null ? 'Close $date?' : 'Replace the report for $date?',
        body: [
          'Cash ${inr(_num(cashC), decimals: true)} · Total ${inr(total, decimals: true)}',
          if (existing != null) 'BOPS already has a report for this day. Its amounts will be replaced.',
          if (open > 0) '$open ${open == 1 ? 'order is' : 'orders are'} still unpaid.',
        ].join('\n'),
        ok: existing == null ? 'Close day' : 'Replace',
        okColor: existing == null ? C.blue : C.red);
    if (!ok || !mounted) return;
    setState(() => saving = true);
    final result = await s.closeDay(DayClosing(
        date: date,
        outletCode: s.backofficeOutletCode,
        cash: _num(cashC),
        amounts: {for (final r in sources) r.column: _num(amountC[r.column])},
        notes: _notes,
        closedBy: s.sessionFullName ?? '',
        closedAt: DateTime.now(),
        replace: existing != null));
    if (!mounted) return;
    setState(() => saving = false);
    if (result.status == 'synced') {
      toast(context, 'Day closed · report for $date is in BOPS');
      await _load();
    } else if (result.status == 'conflict') {
      toast(context, 'BOPS already has a report for $date. Check it and close again to replace it.', error: true);
      await _load();
    } else {
      toast(context, 'Saved on this till, not yet in BOPS${result.error == null ? '' : ' · ${result.error}'}', error: true);
    }
  }

  Widget _field(String label, TextEditingController c, {ValueChanged<String>? onChanged}) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          controller: c,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          onChanged: onChanged ?? (_) => setState(() {}),
          decoration: InputDecoration(labelText: label, prefixText: '₹ '),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final t = s.dayTakings(date);
    final saved = s.dayClosings[date];
    final sources = _sources(s);
    final upiTotal = t.upi.values.fold<double>(0, (a, v) => a + v);
    final expected = t.cash - (shopExpense ?? 0);
    final diff = _num(cashC) - expected;
    final entered = _num(cashC) + sources.fold<double>(0, (a, r) => a + _num(amountC[r.column])) + (shopExpense ?? 0);
    return Scaffold(
      appBar: AppBar(title: const Text('Close day'), actions: [
        TextButton.icon(onPressed: saving ? null : _pickDate, icon: const Icon(Icons.calendar_today, size: 18), label: Text(date)),
        const SizedBox(width: 12),
      ]),
      body: SafeArea(
        child: loading
            ? const Center(child: CircularProgressIndicator())
            : Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 620),
                  child: ListView(padding: const EdgeInsets.all(20), children: [
                    if (loadError != null)
                      Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(loadError!, style: ts(14, c: C.redInk))),
                    if (saved != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                            saved.status == 'synced'
                                ? 'Closed and sent to BOPS${saved.closedBy.isEmpty ? '' : ' by ${saved.closedBy}'}'
                                : 'Closed on this till, not in BOPS yet${saved.error == null ? '' : ' · ${saved.error}'}',
                            style: ts(14, w: w6, c: saved.status == 'synced' ? C.greenInk : C.redInk)),
                      ),
                    const Label('This till'),
                    SumRow('Bills paid', '${t.bills}'),
                    SumRow('Cash', inr(t.cash, decimals: true)),
                    SumRow('UPI', inr(upiTotal, decimals: true)),
                    if (shopExpense != null) SumRow('Expenses from shop (BOPS)', inr(shopExpense!, decimals: true)),
                    SumRow('Cash expected in drawer', inr(expected, decimals: true), big: true),
                    const SizedBox(height: 18),
                    const Label('Cash collection'),
                    const SizedBox(height: 8),
                    ExpansionTile(
                      title: Text('Count notes', style: ts(15, w: w5)),
                      tilePadding: EdgeInsets.zero,
                      children: [
                        for (final v in _noteValues)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Row(children: [
                              SizedBox(width: 80, child: Text('₹$v ×', style: ts(15))),
                              Expanded(
                                child: TextField(
                                  controller: noteC[v],
                                  keyboardType: TextInputType.number,
                                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                                  onChanged: (_) => _countNotes(),
                                ),
                              ),
                            ]),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    _field('Cash collected', cashC),
                    // Always in the list: adding a row here would rebuild the fields below it mid-typing.
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                          cashC.text.isEmpty || diff.abs() < .5
                              ? ''
                              : '${inr(diff.abs(), decimals: true)} ${diff > 0 ? 'more' : 'less'} than expected',
                          style: ts(14, w: w6, c: C.redInk)),
                    ),
                    const SizedBox(height: 8),
                    const Label('UPI and other amounts'),
                    const SizedBox(height: 8),
                    for (final r in sources) _field(r.name, amountC[r.column] ??= TextEditingController()),
                    const SizedBox(height: 4),
                    SumRow('Total revenue', inr(entered, decimals: true), big: true),
                    const SizedBox(height: 14),
                    Btn(saving ? 'Saving…' : 'Close day & send to BOPS',
                        icon: Icons.check, expand: true, onTap: saving ? null : () => _close(s)),
                  ]),
                ),
              ),
      ),
    );
  }
}
