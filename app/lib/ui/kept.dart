import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../backend/model.dart';
import '../theme.dart';
import 'app_state.dart';
import 'terminal_page.dart';
import 'widgets.dart';

/// Opens a session that picks up the terminal pylond keeps as [id] on [h]:
/// a tab on the desktop, a terminal page on a phone. Picking up signs in
/// afresh (SPEC 10.4), so Symbolon asks first.
void pickUpKept(BuildContext context, AppState st, Host h, int id) {
  final inTab = st.openInTab;
  if (inTab != null) {
    inTab(h, attach: id);
    Navigator.popUntil(context, (r) => r.isFirst);
    return;
  }
  Navigator.push(context, MaterialPageRoute(builder: (_) => TerminalPage(st: st, host: h, session: st.pickUp(h, id))));
}

/// The Sessions page's "Kept on servers": terminals pylond keeps that this
/// app knows of, to pick up, and for each Pylon host a way to ask pylond
/// itself.
class KeptSection extends StatelessWidget {
  const KeptSection({super.key, required this.st});
  final AppState st;

  @override
  Widget build(BuildContext context) {
    final idle = st.keptIdle;
    final pylonHosts = [for (final h in st.hosts) if (h.mode == Mode.pylon && (st.pinFor(h) != null || st.backend.demo)) h];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final r in idle)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Card2(
            key: Key('kept-${st.hostOf(r)!.name}-${r.id}'),
            onTap: () => pickUpKept(context, st, st.hostOf(r)!, r.id),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${st.hostOf(r)!.name} · session ${r.id}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  if (r.title.isNotEmpty) RemoteTitle(r.title),
                ]),
              ),
              const Chip2('Kept', fg: Color(0xFFC9D1DB), bg: Color(0xFF222934)),
              IconButton(
                key: Key('forget-${r.id}'),
                tooltip: 'Forget (pylond keeps it)',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, color: P.muted, size: 20),
                onPressed: () => st.forgetKept(r),
              ),
            ]),
          ),
        ),
      if (idle.isEmpty)
        const Padding(
          padding: EdgeInsets.fromLTRB(8, 0, 8, 8),
          child: Text('Sessions you leave running on a Pylon host appear here. Picking one up takes a fresh login, so a stolen phone can\'t do it alone.', style: TextStyle(color: P.muted, fontSize: 13, height: 1.5)),
        ),
      for (final h in pylonHosts)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: Key('list-kept-${h.name}'),
            icon: const Icon(Icons.manage_search, size: 18),
            label: Text('Ask ${h.name} what it keeps'),
            onPressed: () => showKeptListing(context, st, h),
          ),
        ),
    ]);
  }
}

/// Asks pylond on [h] for the terminals it keeps, and shows them to pick
/// one up.
Future<void> showKeptListing(BuildContext context, AppState st, Host h) async {
  final l = st.backend.listKept(h);
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: P.ink,
    isScrollControlled: true,
    builder: (c) => _KeptSheet(st: st, listing: l, page: context),
  );
  l.close();
}

class _KeptSheet extends StatefulWidget {
  const _KeptSheet({required this.st, required this.listing, required this.page});
  final AppState st;
  final KeptListing listing;

  /// The page the sheet came up over: what a pick-up opens from.
  final BuildContext page;

  @override
  State<_KeptSheet> createState() => _KeptSheetState();
}

class _KeptSheetState extends State<_KeptSheet> {
  StreamSubscription<void>? _sub;
  bool _taken = false;

  @override
  void initState() {
    super.initState();
    _sub = widget.listing.changes.listen((_) {
      final l = widget.listing;
      if (l.ok == true && l.items != null && !_taken) {
        _taken = true;
        widget.st.keptListed(l.host, l.items!);
      }
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  String _idle(int s) => s < 60
      ? '${s}s'
      : s < 3600
          ? '${s ~/ 60} min'
          : s < 86400
              ? '${s ~/ 3600} h'
              : '${s ~/ 86400} d';

  @override
  Widget build(BuildContext context) {
    final l = widget.listing;
    final h = l.host;
    final items = l.items;
    final live = {for (final s in widget.st.liveFor(h)) ?s.keptSession};
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Kept on ${h.name}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
          const SizedBox(height: 10),
          if (l.ok == null) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 10),
            const Text('Signing in to ask pylond; Symbolon asks you first.', style: TextStyle(color: P.muted, fontSize: 13)),
          ] else if (l.ok == false)
            Text(visible(l.refusal.isNotEmpty ? l.refusal : l.messages.trim()), key: const Key('kept-error'), style: const TextStyle(color: P.amber, fontSize: 13))
          else if (items!.isEmpty)
            const Text('pylond keeps no sessions for you there.', key: Key('kept-none'), style: TextStyle(color: P.muted))
          else
            Flexible(
              child: ListView(shrinkWrap: true, children: [
                for (final it in items)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Card2(
                      key: Key('kept-item-${it.id}'),
                      border: live.contains(it.id) ? P.tealLine : P.line,
                      onTap: live.contains(it.id)
                          ? null
                          : () {
                              Navigator.pop(context);
                              if (widget.page.mounted) pickUpKept(widget.page, widget.st, h, it.id);
                            },
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('Session ${it.id}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                        if (it.title.isNotEmpty) RemoteTitle(it.title),
                        const SizedBox(height: 4),
                        Text(
                          '${live.contains(it.id) ? 'Open here' : it.attached ? 'Attached elsewhere (picking it up takes it over)' : 'Detached'} · ${it.cols}×${it.rows} · idle ${_idle(it.idle)}',
                          style: const TextStyle(fontSize: 12, color: P.muted),
                        ),
                      ]),
                    ),
                  ),
              ]),
            ),
        ]),
      ),
    );
  }
}
