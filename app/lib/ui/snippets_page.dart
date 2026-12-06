import 'package:material_ui/material_ui.dart';

import '../backend/model.dart';
import '../theme.dart';
import 'app_state.dart';
import 'widgets.dart';

/// Saved commands: each sent with a tap from a terminal's Saved commands
/// button, on every host or on one. Kept on this device only, in the app's
/// preferences: keep secrets (passwords, tokens) out of them.
class SnippetsPage extends StatelessWidget {
  const SnippetsPage({super.key, required this.st, this.host});
  final AppState st;

  /// The host a new command is for at first (the terminal's), if any.
  final Host? host;

  String _where(Snippet x) {
    if (x.host.isEmpty) return 'Every host';
    for (final h in st.hosts) {
      if (h.token == x.host) return h.name;
    }
    return x.host;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: st,
        builder: (context, _) => Scaffold(
          appBar: AppBar(title: const Text('Saved commands')),
          floatingActionButton: FloatingActionButton.extended(
            key: const Key('snippet-add'),
            backgroundColor: P.teal,
            foregroundColor: P.ink,
            onPressed: () => _edit(context, null),
            label: const Text('Add command', style: TextStyle(fontWeight: FontWeight.w600)),
          ),
          body: ListView(padding: const EdgeInsets.fromLTRB(12, 12, 12, 96), children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(8, 0, 8, 12),
              child: Text('Sent as if typed, from the bolt button over the terminal. Stored on this device unencrypted: keep passwords and tokens out of them.', style: TextStyle(color: P.muted, fontSize: 13, height: 1.5)),
            ),
            if (st.snippets.isEmpty) const Padding(padding: EdgeInsets.all(8), child: Text('No saved commands yet.', style: TextStyle(color: P.muted))),
            for (final (i, x) in st.snippets.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Card2(
                  key: Key('snippet-row-$i'),
                  onTap: () => _edit(context, i),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(x.name.isEmpty ? x.text : x.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 4),
                        Text(x.text, maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontFamily: mono, fontSize: 12, color: P.muted)),
                        const SizedBox(height: 4),
                        Text('${_where(x)}${x.run ? ' · runs it (Enter)' : ' · typed, not run'}', style: const TextStyle(fontSize: 12, color: P.muted)),
                      ]),
                    ),
                    IconButton(
                      key: Key('snippet-delete-$i'),
                      tooltip: 'Delete',
                      icon: const Icon(Icons.delete_outline, color: P.muted),
                      onPressed: () => st.setSnippets([...st.snippets]..removeAt(i)),
                    ),
                  ]),
                ),
              ),
          ]),
        ),
      );

  Future<void> _edit(BuildContext context, int? i) async {
    final old = i == null ? null : st.snippets[i];
    final name = TextEditingController(text: old?.name ?? '');
    final text = TextEditingController(text: old?.text ?? '');
    var where = old?.host ?? host?.token ?? '';
    var run = old?.run ?? true;
    final hosts = [for (final h in st.hosts) h.token];
    if (where.isNotEmpty && !hosts.contains(where)) where = '';
    final saved = await showDialog<Snippet>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          backgroundColor: P.surface,
          title: Text(old == null ? 'Add a command' : 'Edit the command'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(key: const Key('snippet-name'), controller: name, decoration: const InputDecoration(labelText: 'Name (optional)')),
              const SizedBox(height: 8),
              TextField(
                key: const Key('snippet-text'),
                controller: text,
                minLines: 2,
                maxLines: 6,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(fontFamily: mono, fontSize: 13),
                decoration: const InputDecoration(labelText: 'Command', hintText: 'tmux attach || tmux'),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                initialValue: where,
                decoration: const InputDecoration(labelText: 'Offered on'),
                items: [
                  const DropdownMenuItem(value: '', child: Text('Every host')),
                  for (final h in st.hosts) DropdownMenuItem(value: h.token, child: Text(h.name)),
                ],
                onChanged: (v) => set(() => where = v ?? ''),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Run it (end with Enter)'),
                value: run,
                onChanged: (v) => set(() => run = v),
              ),
              const Text(
                'Saved commands are stored unencrypted on this device: no passwords or tokens.',
                key: Key('snippet-unencrypted'),
                style: TextStyle(color: P.muted, fontSize: 12, height: 1.4),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
            FilledButton(
              key: const Key('snippet-save'),
              onPressed: () {
                if (text.text.isEmpty) return;
                Navigator.pop(c, Snippet(name: name.text.trim(), text: text.text, host: where, run: run));
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (saved == null) return;
    final list = [...st.snippets];
    if (i == null) {
      list.add(saved);
    } else {
      list[i] = saved;
    }
    st.setSnippets(list);
  }
}
