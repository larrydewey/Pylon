import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import 'app_state.dart';
import 'extra_keys.dart';
import 'widgets.dart';

/// Which keys the row under the terminal holds, in what order. Past nine
/// the row scrolls sideways.
class KeysRowPage extends StatelessWidget {
  const KeysRowPage({super.key, required this.st});
  final AppState st;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: st,
        builder: (context, _) {
          final row = st.keysRow;
          final rest = [for (final k in extraKeys) if (!row.contains(k.id)) k];
          return Scaffold(
            appBar: AppBar(title: const Text('Keys row'), actions: [
              TextButton(key: const Key('keys-reset'), onPressed: () => st.setKeysRow(List.of(defaultKeysRow)), child: const Text('Reset')),
            ]),
            body: ListView(padding: const EdgeInsets.fromLTRB(12, 8, 12, 24), children: [
              const Section('On the row'),
              if (row.isEmpty) const Padding(padding: EdgeInsets.all(8), child: Text('No keys: the row is empty.', style: TextStyle(color: P.muted))),
              ReorderableListView(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                buildDefaultDragHandles: false,
                onReorderItem: (a, b) {
                  final l = [...row];
                  l.insert(b, l.removeAt(a));
                  st.setKeysRow(l);
                },
                children: [
                  for (final (i, id) in row.indexed)
                    ListTile(
                      key: ValueKey('row-$id'),
                      leading: ReorderableDragStartListener(index: i, child: const Icon(Icons.drag_handle, color: P.muted)),
                      title: Text(extraKey(id)!.label, style: const TextStyle(fontFamily: mono)),
                      subtitle: extraKey(id)!.name == null ? null : Text(extraKey(id)!.name!, style: const TextStyle(color: P.muted, fontSize: 12)),
                      trailing: IconButton(
                        key: Key('keys-remove-$id'),
                        tooltip: 'Take off the row',
                        icon: const Icon(Icons.remove_circle_outline, color: P.muted),
                        onPressed: () => st.setKeysRow([...row]..remove(id)),
                      ),
                    ),
                ],
              ),
              const Section('More keys'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final k in rest)
                    ActionChip(
                      key: Key('keys-add-${k.id}'),
                      label: Text(k.label, style: const TextStyle(fontFamily: mono)),
                      tooltip: k.spoken,
                      onPressed: () => st.setKeysRow([...row, k.id]),
                    ),
                ]),
              ),
            ]),
          );
        },
      );
}
