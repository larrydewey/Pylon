import 'package:material_ui/material_ui.dart';

import '../backend/model.dart';
import '../backend/select.dart';
import '../theme.dart';
import 'app_state.dart';
import 'widgets.dart';

/// A host's port forwards (SPEC 11): saved with the host, started and
/// stopped together, over SSH or, for a Pylon host, the Pylon protocol
/// (they survive roaming then). Local ports bind loopback only.
class ForwardsPage extends StatefulWidget {
  const ForwardsPage({super.key, required this.st, required this.host});
  final AppState st;
  final Host host;

  @override
  State<ForwardsPage> createState() => _ForwardsPageState();
}

class _ForwardsPageState extends State<ForwardsPage> {
  String kind = 'L';
  final a = TextEditingController(), b = TextEditingController(), c = TextEditingController();
  String err = '';

  Host get h => widget.host;
  AppState get st => widget.st;

  @override
  void dispose() {
    a.dispose();
    b.dispose();
    c.dispose();
    super.dispose();
  }

  void _add() {
    final spec = kind == 'D' ? a.text.trim() : '${a.text.trim()}:${b.text.trim()}:${c.text.trim()}';
    final f = ForwardSpec.parse('$kind $spec');
    if (f == null) {
      setState(() => err = kind == 'D' ? 'Give a port, 1 to 65535.' : 'Give a port, a host name or address, and its port.');
      return;
    }
    if (h.forwards.contains(f.toString())) {
      setState(() => err = 'Already saved.');
      return;
    }
    h.forwards = [...h.forwards, f.toString()];
    st.save();
    setState(() {
      err = '';
      a.clear();
      b.clear();
      c.clear();
    });
  }

  // On a phone every app shares 127.0.0.1 (SPEC 11, A4): what a local
  // forward opens, any of them can reach while it is open. Said before it
  // opens, every time.
  Future<bool> _confirmShared(List<ForwardSpec> specs) async {
    final ports = [for (final f in specs) ?f.localPort];
    if (ports.isEmpty || deviceName != 'this phone') return true;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: P.surface,
      builder: (c) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Other apps can use these ports', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Text(
            'While they are open, any app on this phone can connect to 127.0.0.1 port ${ports.join(', ')} and reach what they lead to, as you would. Pylon cannot tell which app connects. Stop them when you are done.',
            style: const TextStyle(color: Color(0xFFC9D1DB), height: 1.4),
          ),
          const SizedBox(height: 14),
          FilledButton(key: const Key('forwards-open-anyway'), onPressed: () => Navigator.pop(c, true), child: const Text('Open them')),
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
        ]),
      ),
    );
    return ok == true;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: st, builder: (context, _) => _build(context));

  Widget _build(BuildContext context) {
    final run = st.forwarding[h];
    final running = run != null && run.exitCode == null;
    final specs = [for (final f in h.forwards) ?ForwardSpec.parse(f)];
    return Scaffold(
      appBar: AppBar(title: Text('Forwards · ${h.name}')),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        if (specs.isEmpty) const Padding(padding: EdgeInsets.all(8), child: Text('No forwards saved for this host.', style: TextStyle(color: P.muted))),
        for (final f in specs)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Card2(
              key: Key('forward-${f.kind}-${f.spec}'),
              child: Row(children: [
                Chip2(f.kind == 'L' ? 'Local' : f.kind == 'D' ? 'SOCKS' : 'Remote'),
                const SizedBox(width: 10),
                Expanded(child: Text(f.describe, style: const TextStyle(fontSize: 13))),
                IconButton(
                  tooltip: 'Delete',
                  icon: const Icon(Icons.delete_outline, color: P.muted),
                  onPressed: running
                      ? null
                      : () {
                          h.forwards = [...h.forwards]..remove(f.toString());
                          st.save();
                          setState(() {});
                        },
                ),
              ]),
            ),
          ),
        if (specs.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: running
                ? OutlinedButton.icon(
                    key: const Key('forwards-stop'),
                    style: OutlinedButton.styleFrom(foregroundColor: P.red, side: const BorderSide(color: P.redLine)),
                    icon: const Icon(Icons.stop),
                    label: const Text('Stop'),
                    onPressed: () => st.stopForwards(h),
                  )
                : FilledButton.icon(
                    key: const Key('forwards-start'),
                    icon: const Icon(Icons.play_arrow),
                    label: Text(h.mode == Mode.pylon ? 'Start (Pylon protocol)' : 'Start (SSH)'),
                    onPressed: () async {
                      if (!await _confirmShared(specs)) return;
                      st.startForwards(h);
                    },
                  ),
          ),
        if (run != null) ...[
          for (final l in run.lines) Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2), child: Text(visible(l), style: const TextStyle(fontFamily: mono, fontSize: 12, color: P.tealText))),
          if (run.status.trim().isNotEmpty || run.refusal.isNotEmpty)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(visible(run.refusal.isNotEmpty ? run.refusal : run.status.trim()), key: const Key('forwards-status'), style: TextStyle(fontSize: 12, color: run.exitCode == null ? P.muted : P.amber)),
            ),
        ],
        const Section('Add a forward'),
        Card2(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'L', label: Text('Local')),
                ButtonSegment(value: 'D', label: Text('SOCKS')),
                ButtonSegment(value: 'R', label: Text('Remote')),
              ],
              selected: {kind},
              onSelectionChanged: (v) => setState(() {
                kind = v.first;
                err = '';
              }),
            ),
            const SizedBox(height: 10),
            Text(
              kind == 'L'
                  ? 'A port on this device (127.0.0.1) leads to a host and port the server reaches.'
                  : kind == 'D'
                      ? 'A SOCKS5 proxy on this device (127.0.0.1); connections leave from the server.'
                      : "A port on the server's loopback leads to a host and port reached from here.",
              style: const TextStyle(fontSize: 12, color: P.muted),
            ),
            const SizedBox(height: 8),
            TextField(key: const Key('forward-a'), controller: a, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: kind == 'R' ? "Server's port" : 'Port here')),
            if (kind != 'D') ...[
              TextField(key: const Key('forward-b'), controller: b, autocorrect: false, decoration: InputDecoration(labelText: kind == 'R' ? 'To host (from here)' : 'To host (from the server)', hintText: 'localhost')),
              TextField(key: const Key('forward-c'), controller: c, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Its port')),
            ],
            if (err.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(err, style: const TextStyle(color: P.amber, fontSize: 12))),
            const SizedBox(height: 10),
            OutlinedButton(key: const Key('forward-add'), onPressed: running ? null : _add, child: const Text('Save forward')),
          ]),
        ),
      ]),
    );
  }
}
