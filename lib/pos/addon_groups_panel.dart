import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models.dart';
import '../store.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// Settings → Add-on groups: reusable sets of add-ons (e.g. "Alfaham extras": Chest piece +₹20)
/// that any number of items can use. Items pick them in the menu item editor; changing a group
/// here changes every item that uses it.
class AddonGroupsPanel extends StatelessWidget {
  const AddonGroupsPanel({super.key});

  Future<void> _edit(BuildContext context, Store s, AddonGroup? g) async {
    final items = {for (final m in s.menu) if (g != null && m.addonGroupIds.contains(g.id)) m.id};
    final res = await showPanelDialog<(AddonGroup, Set<String>)>(context,
        maxWidth: 520, builder: (ctx) => _GroupEditor(group: g, items: items));
    if (res == null || !context.mounted) return;
    final (group, chosen) = res;
    try {
      final saved = await s.saveAddonGroup(group);
      await s.setGroupItems(saved.id, chosen);
      if (context.mounted) toast(context, '${group.name} saved');
    } catch (e) {
      if (context.mounted) toast(context, 'Not saved · $e', error: true);
    }
  }

  Future<void> _remove(BuildContext context, Store s, AddonGroup g) async {
    final n = s.itemsUsingGroup(g.id);
    final ok = await confirmDialog(context,
        title: 'Remove ${g.name}?',
        body: n == 0
            ? 'It stops showing as an add-on choice. Past orders keep their prices.'
            : 'It stops showing on $n item${n == 1 ? '' : 's'}. Past orders keep their prices.',
        ok: 'Remove',
        okColor: C.red);
    if (ok != true || !context.mounted) return;
    try {
      await s.removeAddonGroup(g.id);
    } catch (e) {
      if (context.mounted) toast(context, 'Not removed · $e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final canEdit = s.canEditMenu;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text('Add-on groups', style: ts(17, w: w5))),
          if (canEdit) Btn('New group', icon: Icons.add, height: 40, onTap: () => _edit(context, s, null)),
        ]),
        const SizedBox(height: 4),
        Text(
            'Set up extras once, like Chest piece +₹20, and pick every item that offers it. Change a price here and it changes on all of them.',
            style: ts(13, c: C.muted, h: 1.4)),
        if (!canEdit) ...[
          const SizedBox(height: 8),
          const Pill('View only', bg: C.amberTint, fg: C.amberInk),
        ],
        const SizedBox(height: 14),
        if (s.addonGroups.isEmpty) Text('No groups yet.', style: ts(13, c: C.muted)),
        for (final g in s.addonGroups)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), border: Border.all(color: C.line)),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(g.name, style: ts(15, w: w5)),
                  const SizedBox(height: 2),
                  Text(
                      g.addons.isEmpty ? 'No add-ons' : g.addons.map((a) => '${a.name} +₹${a.price.toStringAsFixed(a.price == a.price.roundToDouble() ? 0 : 2)}').join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: ts(13, c: C.ink2)),
                  Text('Used on ${s.itemsUsingGroup(g.id)} items', style: ts(12, c: C.muted)),
                ]),
              ),
              if (canEdit) ...[
                RoundIcon(Icons.edit_outlined, size: 40, tooltip: 'Edit', onTap: () => _edit(context, s, g)),
                const SizedBox(width: 6),
                RoundIcon(Icons.delete_outline, size: 40, fg: C.red, tooltip: 'Remove', onTap: () => _remove(context, s, g)),
              ],
            ]),
          ),
      ]),
    );
  }
}

class _Row {
  final String? id;
  final TextEditingController name, price;
  _Row(Addon a)
      : id = a.id,
        name = TextEditingController(text: a.name),
        price = TextEditingController(text: a.price == a.price.roundToDouble() ? a.price.toStringAsFixed(0) : '${a.price}');
  _Row.blank()
      : id = null,
        name = TextEditingController(),
        price = TextEditingController();
  void dispose() {
    name.dispose();
    price.dispose();
  }
}

class _GroupEditor extends StatefulWidget {
  final AddonGroup? group;
  /// Ids of the items using the group now.
  final Set<String> items;
  const _GroupEditor({this.group, required this.items});
  @override
  State<_GroupEditor> createState() => _GroupEditorState();
}

class _GroupEditorState extends State<_GroupEditor> {
  late final nameC = TextEditingController(text: widget.group?.name ?? '');
  late Set<String> items = {...widget.items};
  late final rows = [for (final a in widget.group?.addons ?? const <Addon>[]) _Row(a)];

  @override
  void initState() {
    super.initState();
    if (rows.isEmpty) rows.add(_Row.blank());
  }

  @override
  void dispose() {
    nameC.dispose();
    for (final r in rows) {
      r.dispose();
    }
    super.dispose();
  }

  Future<void> _pickItems() async {
    final r = await showPanelDialog<Set<String>>(context, maxWidth: 520, builder: (ctx) => _ItemPicker(items));
    if (r != null && mounted) setState(() => items = r);
  }

  void _save() {
    final name = nameC.text.trim();
    if (name.isEmpty) {
      toast(context, 'Give the group a name', error: true);
      return;
    }
    final addons = <Addon>[];
    for (final r in rows) {
      final n = r.name.text.trim(), p = double.tryParse(r.price.text.trim());
      if (n.isEmpty && r.price.text.trim().isEmpty) continue; // untouched blank row
      if (n.isEmpty || p == null || p < 0) {
        toast(context, 'Every add-on needs a name and a price', error: true);
        return;
      }
      addons.add(Addon(n, p, id: r.id));
    }
    if (addons.isEmpty) {
      toast(context, 'Add at least one add-on', error: true);
      return;
    }
    Navigator.pop(context, (AddonGroup(widget.group?.id ?? '', name, addons), items));
  }

  @override
  Widget build(BuildContext context) {
    const money = TextInputType.numberWithOptions(decimal: true);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(22),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(widget.group == null ? 'New add-on group' : 'Edit add-on group', style: ts(20, w: w5)),
        const SizedBox(height: 14),
        TextField(controller: nameC, decoration: const InputDecoration(hintText: 'Group name (e.g. Alfaham extras)')),
        const SizedBox(height: 14),
        Row(children: [
          const Expanded(child: Label('Add-ons')),
          Btn.outline('Add', icon: Icons.add, height: 34, fontSize: 13, onTap: () => setState(() => rows.add(_Row.blank()))),
        ]),
        for (final (i, r) in rows.indexed)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(children: [
              Expanded(flex: 3, child: TextField(controller: r.name, style: ts(14), decoration: const InputDecoration(hintText: 'Chest piece'))),
              const SizedBox(width: 10),
              Expanded(
                  flex: 2,
                  child: TextField(
                      controller: r.price,
                      style: ts(14),
                      keyboardType: money,
                      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                      decoration: const InputDecoration(prefixText: '+ ₹ ', hintText: '0'))),
              IconButton(
                  tooltip: 'Remove add-on',
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() => rows.removeAt(i).dispose())),
            ]),
          ),
        const SizedBox(height: 18),
        Row(children: [
          Expanded(child: Label('Items offering this · ${items.length}')),
          Btn.outline('Select items', icon: Icons.checklist, height: 34, fontSize: 13, onTap: _pickItems),
        ]),
        if (items.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text([for (final m in StoreScope.of(context).menuAz) if (items.contains(m.id)) m.name].join(', '),
                maxLines: 3, overflow: TextOverflow.ellipsis, style: ts(13, c: C.ink2)),
          ),
        const SizedBox(height: 20),
        Row(children: [
          Expanded(child: Btn.outline('Cancel', expand: true, onTap: () => Navigator.pop(context))),
          const SizedBox(width: 10),
          Expanded(child: Btn('Save', expand: true, onTap: _save)),
        ]),
      ]),
    );
  }
}

/// Tick many items at once: one by one, a whole category, or everything a search finds.
class _ItemPicker extends StatefulWidget {
  final Set<String> selected;
  const _ItemPicker(this.selected);
  @override
  State<_ItemPicker> createState() => _ItemPickerState();
}

class _ItemPickerState extends State<_ItemPicker> {
  late final selected = {...widget.selected};
  String query = '';

  void _set(Iterable<MenuItem> items, bool on) => setState(() {
        for (final m in items) {
          on ? selected.add(m.id) : selected.remove(m.id);
        }
      });

  Widget _tick(String label, bool? value, VoidCallback onTap, {bool head = false}) => CheckboxListTile(
        dense: true,
        tristate: true,
        controlAffinity: ListTileControlAffinity.leading,
        contentPadding: EdgeInsets.only(left: head ? 0 : 24),
        title: Text(label, style: ts(head ? 15 : 14, w: head ? w6 : w5)),
        value: value,
        onChanged: (_) => onTap(),
      );

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final q = query.trim().toLowerCase();
    final shown = [
      for (final m in s.menuAz)
        if (q.isEmpty || m.name.toLowerCase().contains(q) || m.cat.toLowerCase().contains(q) || m.code.startsWith(q)) m
    ];
    final rows = <Widget>[
      for (final cat in s.categoriesAz)
        if (shown.any((m) => m.cat == cat)) ...[
          () {
            final inCat = shown.where((m) => m.cat == cat).toList();
            final n = inCat.where((m) => selected.contains(m.id)).length;
            return _tick(cat, n == 0 ? false : (n == inCat.length ? true : null), () => _set(inCat, n != inCat.length), head: true);
          }(),
          for (final m in shown.where((m) => m.cat == cat))
            _tick(m.name, selected.contains(m.id), () => _set([m], !selected.contains(m.id))),
        ],
    ];
    return Padding(
      padding: const EdgeInsets.all(22),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Select items', style: ts(20, w: w5)),
        const SizedBox(height: 12),
        TextField(
            onChanged: (v) => setState(() => query = v),
            decoration: const InputDecoration(hintText: 'Search items or category', prefixIcon: Icon(Icons.search, size: 20))),
        const SizedBox(height: 8),
        Flexible(
          child: rows.isEmpty
              ? Padding(padding: const EdgeInsets.all(12), child: Text('No items match', style: ts(14, c: C.muted)))
              : ListView(shrinkWrap: true, children: rows),
        ),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(child: Btn.outline('Cancel', expand: true, onTap: () => Navigator.pop(context))),
          const SizedBox(width: 10),
          Expanded(child: Btn('Done · ${selected.length}', expand: true, onTap: () => Navigator.pop(context, selected))),
        ]),
      ]),
    );
  }
}
