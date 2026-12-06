import 'package:material_ui/material_ui.dart';

import '../backend/select.dart';
import '../theme.dart';
import 'app_lock.dart';
import 'app_state.dart';
import 'keys_row_page.dart';
import 'snippets_page.dart';
import 'warning_page.dart';
import 'widgets.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.st});
  final AppState st;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  @override
  Widget build(BuildContext context) {
    final st = widget.st;
    return SafeArea(
      child: ListView(padding: const EdgeInsets.fromLTRB(12, 16, 12, 24), children: [
        const Padding(padding: EdgeInsets.only(left: 8), child: Text('Settings', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w600))),
        const Section('Keys and trust'),
        Card2(
          padding: EdgeInsets.zero,
          child: Column(children: [
            ListTile(
              title: const Text('Key custodian'),
              trailing: const Text('Symbolon', style: TextStyle(color: P.tealText)),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const WarningPage())),
            ),
            const Divider(height: 1),
            ListTile(title: const Text('Trusted host CAs'), trailing: const Icon(Icons.chevron_right, color: P.muted), onTap: () => _addCa(context)),
            const Divider(height: 1),
            ListTile(title: const Text('Pinned hosts'), trailing: Text('${st.pinList.length}', style: const TextStyle(color: P.muted))),
          ]),
        ),
        const Section('Terminal'),
        Card2(
          padding: EdgeInsets.zero,
          child: Column(children: [
            SwitchListTile(
              title: const Text('Hide keystroke timing'),
              subtitle: const Text('Recommended; adds up to 20 ms', style: TextStyle(color: P.muted)),
              value: st.obfuscateKeys,
              onChanged: (v) => setState(() => st.obfuscateKeys = v),
            ),
            const Divider(height: 1),
            SwitchListTile(
              title: const Text('Block screenshots'),
              subtitle: const Text('Also hides the terminal in recent apps', style: TextStyle(color: P.muted)),
              value: st.blockScreenshots,
              onChanged: (v) {
                setState(() => st.blockScreenshots = v);
                setSecure(v);
              },
            ),
            if (!desktopLayout) ...[
              const Divider(height: 1),
              ListTile(
                key: const Key('settings-keys'),
                title: const Text('Keys row'),
                subtitle: Text('${st.keysRow.length} keys under the terminal', style: const TextStyle(color: P.muted)),
                trailing: const Icon(Icons.chevron_right, color: P.muted),
                onTap: () async {
                  await Navigator.push(context, MaterialPageRoute(builder: (_) => KeysRowPage(st: st)));
                  setState(() {});
                },
              ),
              const Divider(height: 1),
              ListTile(
                title: const Text('Font size'),
                subtitle: Slider(
                  key: const Key('settings-font'),
                  min: AppState.minFont,
                  max: AppState.maxFont,
                  divisions: ((AppState.maxFont - AppState.minFont) * 2).round(),
                  value: st.fontSize,
                  label: st.fontSize.toStringAsFixed(1),
                  onChanged: (v) => setState(() => st.setFontSize(v)),
                ),
                trailing: Text(st.fontSize.toStringAsFixed(st.fontSize == st.fontSize.roundToDouble() ? 0 : 1), style: const TextStyle(color: P.muted)),
              ),
            ],
            const Divider(height: 1),
            ListTile(
              key: const Key('settings-snippets'),
              title: const Text('Saved commands'),
              subtitle: Text(st.snippets.isEmpty ? 'None' : '${st.snippets.length} saved', style: const TextStyle(color: P.muted)),
              trailing: const Icon(Icons.chevron_right, color: P.muted),
              onTap: () async {
                await Navigator.push(context, MaterialPageRoute(builder: (_) => SnippetsPage(st: st)));
                setState(() {});
              },
            ),
          ]),
        ),
        if (st.lock.supported) ...[
          const Section('App lock'),
          Card2(
            padding: EdgeInsets.zero,
            child: Column(children: [
              SwitchListTile(
                key: const Key('settings-lock'),
                title: const Text('Lock Pylon with the screen lock'),
                subtitle: const Text('Asks for your fingerprint, face or screen lock when Pylon opens, and when it comes back from the background. Until then nothing of your sessions shows; they keep running.',
                    style: TextStyle(color: P.muted)),
                value: st.lock.enabled,
                onChanged: st.lock.asking
                    ? null
                    : (v) async {
                        final ok = await st.setLock(v);
                        if (!mounted) return;
                        setState(() {});
                        if (!ok && v) {
                          ScaffoldMessenger.maybeOf(this.context)?.showSnackBar(const SnackBar(
                              content: Text('The lock stays off: set a screen lock in Android\'s settings first, then pass its prompt here.')));
                        }
                      },
              ),
              if (st.lock.enabled) ...[
                const Divider(height: 1),
                ListTile(
                  title: const Text('Lock when Pylon has been away'),
                  trailing: DropdownButton<Duration>(
                    key: const Key('settings-lock-after'),
                    value: st.lock.after,
                    dropdownColor: P.surface,
                    underline: const SizedBox.shrink(),
                    items: [for (final d in AppLock.choices) DropdownMenuItem(value: d, child: Text(AppLock.describe(d)))],
                    onChanged: (d) {
                      if (d != null) setState(() => st.setLockAfter(d));
                    },
                  ),
                ),
              ],
            ]),
          ),
        ],
        const Section('Notifications'),
        Card2(
          padding: EdgeInsets.zero,
          child: SwitchListTile(
            key: const Key('settings-notify'),
            title: const Text('When a session ends or rings'),
            subtitle: const Text("While Pylon is in the background. Names the host, never what it sent; on the lock screen only that a session needs attention.", style: TextStyle(color: P.muted)),
            value: st.notify,
            onChanged: (v) => setState(() => st.setNotify(v)),
          ),
        ),
        if (desktopLayout && st.backend.hasLocalShell) ...[
          const Section('Local shell'),
          Card2(
            padding: EdgeInsets.zero,
            child: SwitchListTile(
              title: const Text('Give the local shell the network'),
              subtitle: const Text("Off: it has none. On: it shares this computer's network, so it can also reach Pylon's local forwards and abstract sockets (X11, D-Bus). Applies to new local shells.", style: TextStyle(color: P.muted)),
              value: st.localShareNet,
              onChanged: (v) => setState(() => st.localShareNet = v),
            ),
          ),
        ],
      ]),
    );
  }

  Future<void> _addCa(BuildContext context) async {
    final pat = TextEditingController(), key = TextEditingController();
    String msg = '';
    await showDialog<void>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          backgroundColor: P.surface,
          title: const Text('Trust a host CA'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Hosts whose certificate this CA signed, for names under the pattern, need no pin. Get the CA key out of band.', style: TextStyle(fontSize: 13, color: P.muted)),
            const SizedBox(height: 12),
            TextField(controller: pat, decoration: const InputDecoration(labelText: 'Pattern', hintText: '*.example.org')),
            const SizedBox(height: 8),
            TextField(controller: key, decoration: const InputDecoration(labelText: 'CA public key', hintText: 'ssh-ed25519 AAAA…'), style: const TextStyle(fontFamily: mono, fontSize: 12)),
            if (msg.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(visible(msg), style: const TextStyle(fontSize: 12))),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close')),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(100, 44)),
              onPressed: () async {
                final r = await widget.st.backend.trustCa(pat.text.trim(), key.text.trim());
                set(() => msg = r.message);
              },
              child: const Text('Trust'),
            ),
          ],
        ),
      ),
    );
  }
}
