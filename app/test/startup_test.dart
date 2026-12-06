// A host's "Run on connect": kept with the host, one plain line, typed
// into each new shell once (not into a shell pylond kept, not into the
// local shell), and shown in the host's editor.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pylon/backend/model.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/app_state.dart';
import 'package:pylon/ui/host_edit_page.dart';

import 'fakes.dart';

void main() {
  test('kept with the host, and left out when there is none', () {
    final h = Host(name: 'a', user: 'u', address: 'x', startup: 'tmux new -A -s main');
    expect(Host.fromJson(jsonDecode(jsonEncode(h.toJson())) as Map<String, dynamic>).startup, 'tmux new -A -s main');
    expect(Host(name: 'a', user: 'u', address: 'x').toJson().containsKey('startup'), false);
    expect(Host.fromJson({'name': 'a', 'startup': 7}).startup, '');
  });

  test('one plain line, typed with Enter; anything else is refused', () {
    expect(startupProblem('tmux new -A -s main'), isNull);
    expect(startupProblem(''), isNull);
    expect(startupProblem('ls\nrm -rf ~'), isNotNull);
    expect(startupProblem('ls\r'), isNotNull);
    expect(startupProblem('echo \x1b[201~'), isNotNull);
    expect(startupProblem('a\tb'), isNotNull);
    expect(startupProblem('echo \u202eevil'), isNotNull);
    expect(startupProblem('x' * 1001), isNotNull);
    expect(Host(name: 'a', user: 'u', address: 'x', startup: ' tmux a ').startupBytes, [...utf8.encode('tmux a'), 13]);
    expect(Host(name: 'a', user: 'u', address: 'x').startupBytes, isNull);
    // Hand-edited into the host list: never typed.
    expect(Host(name: 'a', user: 'u', address: 'x', startup: 'ls\rrm -rf ~').startupBytes, isNull);
  });

  test('typed into each new shell once; not into a kept one, nor the local shell', () async {
    final be = FakeBackend();
    final st = AppState(be);
    await st.load();
    final h = be.hosts[0]..startup = 'tmux new -A -s main';
    final s = st.openNew(h, 24, 80);
    expect(be.opened.last.inputs, [utf8.encode('tmux new -A -s main\r')]);
    s.changed();
    expect(be.opened.last.inputs.length, 1, reason: 'once');

    st.openNew(h, 24, 80, attach: 4);
    expect(be.opened.last.inputs, isEmpty, reason: 'the shell pylond kept ran it already');

    st.openNew(Host.local(), 24, 80);
    expect(be.opened.last.inputs, isEmpty);

    // Connecting again after an end is a new shell: typed again.
    s.exitCode = 255;
    s.changed();
    st.again(s, 24, 80);
    expect(be.opened.last.inputs, [utf8.encode('tmux new -A -s main\r')]);
  });

  testWidgets('the editor shows it, saves it, and refuses more than one plain line', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final be = FakeBackend();
    final st = AppState(be);
    await st.load();
    final h = be.hosts[0];
    await tester.pumpWidget(MaterialApp(theme: pylonTheme(), home: Scaffold(body: Builder(builder: (c) => TextButton(onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => HostEditPage(st: st, host: h))), child: const Text('edit'))))));
    await tester.tap(find.text('edit'));
    await tester.pumpAndSettle();
    expect(find.text('RUN ON CONNECT'), findsOneWidget);
    expect(find.textContaining('Typed into each new shell'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('edit-startup')), 'tmux a\x1b');
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(find.textContaining('Run on connect: No control characters'), findsOneWidget);
    expect(h.startup, '');

    await tester.enterText(find.byKey(const Key('edit-startup')), 'tmux new -A -s main');
    await tester.pump();
    expect(find.text('Each new shell on this host starts by running: tmux new -A -s main'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(h.startup, 'tmux new -A -s main');
    expect(find.text('edit'), findsOneWidget, reason: 'saved and closed');
  });
}
