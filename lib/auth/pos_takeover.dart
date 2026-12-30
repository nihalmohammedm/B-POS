import 'package:flutter/material.dart';
import '../sync/device_api.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// Wraps the POS. While another device holds the outlet's POS (this device just signed in, or it
/// was moved away from this one), the POS is replaced by a screen asking whether to move it here.
class PosTakeoverGate extends StatefulWidget {
  final Widget child;
  final VoidCallback onSignOut;
  const PosTakeoverGate({super.key, required this.child, required this.onSignOut});
  @override
  State<PosTakeoverGate> createState() => _PosTakeoverGateState();
}

class _PosTakeoverGateState extends State<PosTakeoverGate> {
  bool _asked = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_asked) {
      _asked = true;
      // Signed in: become the outlet's POS now (or find out who holds it).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) StoreScope.read(context).claimPosNow();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = StoreScope.of(context);
    final holder = s.takeoverFrom;
    if (holder == null && !s.deviceRemoved) return widget.child;
    final moved = holder == null; // this device was the POS and lost it
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.swap_horiz, size: 44, color: C.amberInk),
                const SizedBox(height: 14),
                Text(moved ? 'The POS moved to another device' : 'POS is already active on another device',
                    textAlign: TextAlign.center, style: ts(22, w: w5)),
                const SizedBox(height: 8),
                Text(
                    moved
                        ? 'Another device took over this outlet\'s POS. This one is now off. Move it back here to continue.'
                        : 'An outlet runs on one POS. Moving it here switches that device off and brings its open orders, KOTs, captain pairings and counters to this one.',
                    textAlign: TextAlign.center, style: ts(14, c: C.ink2, h: 1.4)),
                if (holder != null) ...[const SizedBox(height: 18), _holderCard(holder)],
                if (s.takeoverError != null) ...[
                  const SizedBox(height: 12),
                  Text(s.takeoverError!, textAlign: TextAlign.center, style: ts(13, c: C.redInk)),
                ],
                const SizedBox(height: 22),
                Btn(s.takeoverBusy ? 'Moving…' : 'Move POS to this device',
                    icon: s.takeoverBusy ? null : Icons.download_done, expand: true, onTap: s.takeoverBusy ? null : s.takePosHere),
                const SizedBox(height: 10),
                Btn.outline('Sign out', expand: true, onTap: s.takeoverBusy ? null : widget.onSignOut),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _holderCard(PosHolder h) {
    String ago(DateTime? t) {
      if (t == null) return 'never';
      final d = DateTime.now().difference(t);
      if (d.inMinutes < 1) return 'just now';
      if (d.inHours < 1) return '${d.inMinutes} min ago';
      if (d.inDays < 1) return '${d.inHours} h ago';
      return '${d.inDays} d ago';
    }

    Widget row(String k, String? v) => v == null || v.isEmpty
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 110, child: Text(k, style: ts(13, c: C.muted))),
              Expanded(child: Text(v, style: ts(14, w: w5))),
            ]),
          );
    final os = [h.platform, h.osVersion].where((e) => e != null && e.isNotEmpty).join(' · ');
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: C.soft, borderRadius: BorderRadius.circular(16)),
      child: Column(children: [
        row('Device', h.name),
        row('System', os),
        row('App version', h.appVersion),
        row('Signed in as', h.user),
        row('Signed in', ago(h.lastLogin)),
        row('Last seen', ago(h.lastSeen)),
      ]),
    );
  }
}
