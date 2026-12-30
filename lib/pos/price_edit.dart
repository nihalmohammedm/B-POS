import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// Changing item prices while billing. The cashier edits the unit price of any live line;
/// whether that applies to this bill only or also becomes the menu price from today is asked
/// once, then remembered (Settings → Billing prices).
///
/// Returns true if any price changed.
Future<bool> editPricesFlow(BuildContext context, Order o) async {
  final s = StoreScope.read(context);
  if (!s.can('discount.apply')) {
    toast(context, 'Your role cannot change prices', error: true);
    return false;
  }
  if (o.billed) {
    toast(context, 'Bill printed · reopen it to change prices', error: true);
    return false;
  }
  final edits = await showPanelDialog<List<(OrderLine, double)>>(context, maxWidth: 520, builder: (_) => _PriceDialog(o));
  if (edits == null || edits.isEmpty || !context.mounted) return false;

  var scope = s.priceChangeScope;
  if (scope == 'ask') {
    final r = await _scopeDialog(context);
    if (r == null || !context.mounted) return false;
    scope = r.$1;
    if (r.$2) s.setPriceChangeScope(scope);
  }
  final msg = await s.changeLinePrices(o, edits, forToday: scope == 'today', by: s.sessionFullName ?? '');
  if (context.mounted) toast(context, msg);
  return true;
}

class _PriceDialog extends StatefulWidget {
  final Order o;
  const _PriceDialog(this.o);
  @override
  State<_PriceDialog> createState() => _PriceDialogState();
}

class _PriceDialogState extends State<_PriceDialog> {
  late final lines = widget.o.liveLines;
  late final boxes = [for (final l in lines) TextEditingController(text: _fmt(l.unit))];

  static String _fmt(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  @override
  void dispose() {
    for (final b in boxes) {
      b.dispose();
    }
    super.dispose();
  }

  List<(OrderLine, double)>? _changes() {
    final out = <(OrderLine, double)>[];
    for (var i = 0; i < lines.length; i++) {
      final v = double.tryParse(boxes[i].text.trim());
      if (v == null || v < 0) {
        toast(context, 'Check the price for ${lines[i].item.name}', error: true);
        return null;
      }
      if ((v - lines[i].unit).abs() >= .005) out.add((lines[i], v));
    }
    return out;
  }

  void _save() {
    final c = _changes();
    if (c == null) return;
    if (c.isEmpty) {
      toast(context, 'No prices changed');
      return;
    }
    Navigator.pop(context, c);
  }

  @override
  Widget build(BuildContext context) {
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(22, 22, 22, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Label('Change prices'),
          const SizedBox(height: 4),
          Text('Price for one unit, add-ons included.', style: ts(13, c: C.muted)),
        ]),
      ),
      Flexible(
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(22, 4, 22, 8), children: [
          for (var i = 0; i < lines.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(children: [
                Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${lines[i].activeQty}× ${lines[i].item.name}', style: ts(15, w: w5)),
                  if (lines[i].optText.isNotEmpty) Text(lines[i].optText, style: ts(12, c: C.muted)),
                ])),
                SizedBox(
                  width: 110,
                  child: TextField(
                    controller: boxes[i],
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                    textAlign: TextAlign.right,
                    onSubmitted: (_) => _save(),
                    decoration: const InputDecoration(prefixText: '₹ ', isDense: true),
                  ),
                ),
              ]),
            ),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(22, 12, 22, 20),
        child: Row(children: [
          Expanded(child: Btn.outline('Cancel', expand: true, onTap: () => Navigator.pop(context))),
          const SizedBox(width: 10),
          Expanded(flex: 2, child: Btn('Apply prices', expand: true, onTap: _save)),
        ]),
      ),
    ]);
  }
}

/// (scope, remember). Asked once; "remember" stores it in Settings.
Future<(String, bool)?> _scopeDialog(BuildContext context) {
  var remember = true;
  return showPanelDialog<(String, bool)>(context,
      maxWidth: 460,
      builder: (ctx) => StatefulBuilder(
            builder: (ctx, set) => Padding(
              padding: const EdgeInsets.all(22),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Label('Apply this price to'),
                const SizedBox(height: 14),
                Btn('This bill only', expand: true, onTap: () => Navigator.pop(ctx, ('bill', remember))),
                const SizedBox(height: 10),
                Btn.outline('Menu price from today', expand: true, onTap: () => Navigator.pop(ctx, ('today', remember))),
                const SizedBox(height: 6),
                Text('Updates the menu, so new orders and other open orders use it too. Orders already settled never change.',
                    style: ts(12, c: C.muted, h: 1.4)),
                const SizedBox(height: 12),
                InkWell(
                  onTap: () => set(() => remember = !remember),
                  child: Row(children: [
                    Expanded(child: Text('Remember my choice', style: ts(14, w: w5))),
                    Toggle(value: remember, scale: .8, onChanged: (v) => set(() => remember = v)),
                  ]),
                ),
                Text('Change it any time in Settings.', style: ts(12, c: C.muted)),
                const SizedBox(height: 8),
                Btn.outline('Cancel', expand: true, onTap: () => Navigator.pop(ctx)),
              ]),
            ),
          ));
}
