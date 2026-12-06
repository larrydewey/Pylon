// A plain SSH session whose connection the core found dead (keepalives
// unanswered: frame 6, state 2, then exit 255): the note, and a reconnect
// that says it is a fresh login and a new shell.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pylon/backend/model.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/app_state.dart';
import 'package:pylon/ui/terminal_page.dart';

import 'fakes.dart';

const note = 'No answer to 3 keepalives in 45 s: the connection is gone.';

Future<(FakeBackend, AppState, Host)> page(WidgetTester tester) async {
  final be = FakeBackend();
  final st = AppState(be);
  await st.load();
  final h = be.hosts[0];
  await tester.pumpWidget(MaterialApp(theme: pylonTheme(), home: TerminalPage(st: st, host: h)));
  await tester.pump();
  return (be, st, h);
}

void main() {
  testWidgets("the core's note while it exits, then the note and Reconnect (new shell)", (tester) async {
    final (be, _, h) = await page(tester);
    h.startup = 'tmux new -A -s main';
    final s = be.opened.single;
    expect(s.host.mode, Mode.ssh);

    s.linkState = linkGone;
    s.linkNote = note;
    s.changed();
    await tester.pump();
    await tester.pump();
    expect(find.text(note), findsOneWidget, reason: 'said at once, before the core has exited');
    expect(find.byKey(const Key('reconnect')), findsNothing);

    s.exitCode = 255;
    s.changed();
    await tester.pump();
    await tester.pump();
    expect(find.textContaining(note), findsOneWidget);
    expect(find.textContaining('was lost, and its shell with it'), findsOneWidget);
    expect(find.text('Reconnect (new shell)'), findsOneWidget);
    expect(find.byTooltip('A fresh login and a new shell'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('header-state'))).data, 'Connection lost');

    await tester.tap(find.byKey(const Key('reconnect')));
    await tester.pump();
    await tester.pump();
    expect(be.attached, [null, null], reason: 'nothing to pick up: a new shell');
    expect(be.opened.length, 2);
    expect(s.closed, true);
    expect(be.opened.last.inputs.length, 1, reason: "the host's Run on connect, in the new shell");
  });

  testWidgets('the note is not said twice when the status says it already', (tester) async {
    final (be, _, _) = await page(tester);
    final s = be.opened.single;
    s.status = 'pylon: $note';
    s.linkState = linkGone;
    s.linkNote = note;
    s.exitCode = 255;
    s.changed();
    await tester.pump();
    await tester.pump();
    expect(find.textContaining(note), findsOneWidget);
    expect(find.text('Reconnect (new shell)'), findsOneWidget);
  });

  testWidgets('an SSH session that simply ended still connects again', (tester) async {
    final (be, _, _) = await page(tester);
    final s = be.opened.single;
    s.exitCode = 0;
    s.changed();
    await tester.pump();
    await tester.pump();
    expect(find.text('Connect again'), findsOneWidget);
    expect(find.textContaining('was lost'), findsNothing);
  });

  test('in the background, a lost SSH connection is not said to keep its shell', () async {
    final be = FakeBackend();
    final st = AppState(be);
    await st.load();
    final said = <String>[];
    st.notifier = (id, title, text) async => said.add(text);
    st.foreground = false;
    final s = st.openNew(be.hosts[0], 24, 80);
    s.linkState = linkGone;
    s.exitCode = 255;
    s.changed();
    await Future<void>.delayed(Duration.zero);
    expect(said, ['The connection was lost.']);
  });
}
