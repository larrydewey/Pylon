import 'package:material_ui/material_ui.dart';

import '../backend/select.dart';
import '../term/links.dart';
import '../theme.dart';
import 'widgets.dart';

/// Hands an address to the browser; tests replace it.
Future<bool> Function(String url) openLink = openInBrowser;

/// A link tapped in the terminal (SPEC 12): nothing opens until the
/// principal has seen where it goes. The sheet is Pylon's own, drawn over
/// the terminal and not in it, and shows the site on its own line, the
/// whole address exactly as it opens (ASCII only, see [LinkTarget.url]),
/// and what about it may mislead: a user name before the site, letters
/// beyond ASCII in its name, a numeric address, no encryption. Open hands
/// that address to the browser; Copy puts it on the clipboard.
Future<void> showLinkSheet(BuildContext context, String raw) async {
  final t = parseLink(raw);
  if (t == null) return;
  final site = '${t.host}${t.port == null ? '' : ':${t.port}'}';
  final notes = <(Key, String)>[
    if (t.userInfo != null) (const Key('link-userinfo'), 'It begins "${visible(_short(t.userInfo!), oneLine: true)}@": that part is only a user name. The site is $site.'),
    if (t.written != null) (const Key('link-idn'), 'Its name is written ${visible(t.written!, oneLine: true)}, in letters beyond plain ASCII, which can imitate another site\'s name. It opens $site.'),
    if (t.address) (const Key('link-address'), 'The site is a numeric address, not a name.'),
    if (!t.encrypted) (const Key('link-plain'), 'Not encrypted (http): anyone on the network in between can read or change the page.'),
  ];
  final go = await showModalBottomSheet<String>(
    context: context,
    backgroundColor: P.surface,
    isScrollControlled: true,
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.85),
    builder: (c) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Open this link?', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            const Text('A link in the terminal says whatever printed it wants it to. This is where it goes:', style: TextStyle(color: Color(0xFFC9D1DB))),
            const SizedBox(height: 12),
            Text(
              site,
              key: const Key('link-site'),
              style: const TextStyle(fontFamily: mono, fontSize: 18, fontWeight: FontWeight.w700, color: P.tealText),
            ),
            for (final (k, note) in notes)
              Padding(
                key: k,
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(Icons.warning_amber_rounded, size: 18, color: P.amber),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(note, style: const TextStyle(color: P.amber, height: 1.35)),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 12),
            const Text('The whole address', style: TextStyle(fontSize: 12, color: P.muted)),
            const SizedBox(height: 6),
            Flexible(
              child: Container(
                width: double.infinity,
                decoration: BoxDecoration(
                  color: P.ink2,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: P.line),
                ),
                child: Scrollbar(
                  thumbVisibility: true,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(10),
                    child: Text(
                      t.url,
                      key: const Key('link-url'),
                      style: const TextStyle(fontFamily: mono, fontSize: 12),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(key: const Key('link-open'), onPressed: () => Navigator.pop(c, 'open'), icon: const Icon(Icons.open_in_new, size: 18), label: const Text('Open in browser')),
            TextButton(key: const Key('link-copy'), onPressed: () => Navigator.pop(c, 'copy'), child: const Text('Copy link')),
            TextButton(key: const Key('link-cancel'), onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          ],
        ),
      ),
    ),
  );
  if (go == 'copy') await copySensitive(t.url);
  if (go != 'open') return;
  final ok = await openLink(t.url);
  if (!ok && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('No browser on this device would open it.')));
  }
}

String _short(String s) => s.runes.length <= 60 ? s : '${String.fromCharCodes(s.runes.take(60))}…';
