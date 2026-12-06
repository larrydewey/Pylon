import 'package:material_ui/material_ui.dart';

import '../backend/host_import.dart';
import '../backend/model.dart';
import '../theme.dart';
import 'access_help.dart';
import 'app_state.dart';
import 'widgets.dart';

/// Hosts from pasted text: OpenSSH client configuration (Host, HostName,
/// User and Port; nothing else) or a Pylon export. What would be added is
/// listed before anything is, and what is left out says why. Imported
/// hosts are never pinned, whatever the text carries: each one's key is
/// still pinned from a source the principal trusts before Pylon connects.
class HostImportPage extends StatefulWidget {
  const HostImportPage({super.key, required this.st});
  final AppState st;

  @override
  State<HostImportPage> createState() => _HostImportPageState();
}

class _HostImportPageState extends State<HostImportPage> {
  final text = TextEditingController();
  HostImport? read;

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final st = widget.st;
    final r = read;
    final fresh = r == null ? const <Host>[] : [for (final h in r.hosts) if (!st.hasHost(h)) h];
    final known = r == null ? 0 : r.hosts.length - fresh.length;
    return Scaffold(
      appBar: AppBar(title: const Text('Import hosts')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('Paste your ~/.ssh/config, or hosts exported from Pylon. From a configuration only Host, HostName, User and Port are read; '
            'wildcard Host patterns and Match blocks are skipped.', style: TextStyle(fontSize: 13, color: P.muted, height: 1.5)),
        const SizedBox(height: 12),
        TextField(
          key: const Key('import-text'),
          controller: text,
          minLines: 6,
          maxLines: 14,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(fontFamily: mono, fontSize: 12),
          decoration: const InputDecoration(hintText: 'Host build-01\n    HostName 10.0.8.21\n    User alice\n    Port 22'),
          onChanged: (v) => setState(() => read = v.trim().isEmpty ? null : parseHostImport(v)),
        ),
        if (r != null) ...[
          const Section('What it holds'),
          if (fresh.isEmpty) const Text('No new hosts in it.', key: Key('import-none'), style: TextStyle(color: P.muted)),
          for (final h in fresh)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text('${h.name}  ${h.target}${h.port == 22 ? '' : ':${h.port}'}${h.mode == Mode.pylon ? '  (Pylon)' : ''}', style: const TextStyle(fontFamily: mono, fontSize: 12)),
            ),
          if (known > 0) Padding(padding: const EdgeInsets.only(top: 6), child: Text('$known already in your list, left as they are.', style: const TextStyle(fontSize: 12, color: P.muted))),
          for (final why in r.skipped) Text('Skipped: $why', style: const TextStyle(fontSize: 12, color: P.muted)),
          const SizedBox(height: 12),
          Card2(
            border: P.amberLine,
            color: P.amberDeep,
            child: Text(
              'Imported hosts are not pinned${r.pinsIgnored > 0 ? ' (the ${r.pinsIgnored} pins in the export are not taken)' : ''}. '
              "Pylon won't connect to one until you pin its key from a source you trust.",
              key: const Key('import-unpinned'),
              style: const TextStyle(fontSize: 13, height: 1.4, color: Color(0xFFD9CBAE)),
            ),
          ),
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('import-add'),
            onPressed: fresh.isEmpty
                ? null
                : () async {
                    final n = await st.importHosts(fresh);
                    if (!context.mounted) return;
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('Added $n ${n == 1 ? 'host' : 'hosts'}. Pin each one before connecting.')));
                    Navigator.pop(context);
                  },
            child: Text(fresh.isEmpty ? 'Nothing to add' : 'Add ${fresh.length} ${fresh.length == 1 ? 'host' : 'hosts'}'),
          ),
        ],
      ]),
    );
  }
}

/// The hosts as a Pylon export (JSON), to copy: their settings and the
/// fingerprints they are pinned to. Nothing in it is secret.
class HostExportPage extends StatelessWidget {
  const HostExportPage({super.key, required this.st});
  final AppState st;

  @override
  Widget build(BuildContext context) {
    final json = exportHosts(st.hosts, st.pinList);
    return Scaffold(
      appBar: AppBar(title: const Text('Export hosts')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text('${st.hosts.length} ${st.hosts.length == 1 ? 'host' : 'hosts'}: names, users, addresses, ports and settings, with the fingerprints each is pinned to. '
            'No keys and nothing secret. Another Pylon imports the hosts but not the pins: it pins each host itself.', style: const TextStyle(fontSize: 13, color: P.muted, height: 1.5)),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('export-copy'),
          icon: const Icon(Icons.copy, size: 18),
          label: const Text('Copy'),
          onPressed: () => copyPlain(context, json, what: 'Hosts copied'),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: P.ink2, borderRadius: BorderRadius.circular(10), border: Border.all(color: P.line)),
          child: SelectableText(json, key: const Key('export-text'), style: const TextStyle(fontFamily: mono, fontSize: 12)),
        ),
      ]),
    );
  }
}
