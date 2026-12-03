// Several things that make Pylon nicer to live in: sessions pylond keeps,
// remembered across runs and listed from the host; the keys row; pinch to
// zoom; saved commands; switching sessions; notifications while in the
// background; port forwards.
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pylon/backend/model.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/app_state.dart';
import 'package:pylon/ui/forwards_page.dart';
import 'package:pylon/ui/sessions_page.dart';
import 'package:pylon/ui/terminal_page.dart';

import 'fakes.dart';

Host roam() => Host(name: 'roam', user: 'u', address: '10.0.8.21', mode: Mode.pylon);

Future<(FakeBackend, AppState, Host)> withRoam() async {
  final be = FakeBackend();
  final h = roam();
  be.hosts.add(h);
  final st = AppState(be);
  await st.load();
  return (be, st, h);
}

Widget page(Widget w) => MaterialApp(theme: pylonTheme(), home: w);

void main() {
  test('a listing frame parses whole, or not at all', () {
    final title = utf8.encode('vim');
    final one = [0, 0, 0, 7, 1, 0, 30, 0, 100, 0, 0, 0, 90, title.length, ...title];
    final got = parseKept([0, 0, 0, 1, ...one])!;
    expect(got.single.id, 7);
    expect(got.single.attached, true);
    expect((got.single.rows, got.single.cols, got.single.idle, got.single.title), (30, 100, 90, 'vim'));
    expect(parseKept([0, 0, 0, 0]), isEmpty);
    expect(parseKept([0, 0, 0, 2, ...one]), isNull, reason: 'one item short');
    expect(parseKept([0, 0, 0, 1, ...one, 9]), isNull, reason: 'bytes left over');
  });

  test('forward specs: the shapes pylon takes, loopback only', () {
    expect(ForwardSpec.parse('L 8080:localhost:80')!.localPort, 8080);
    expect(ForwardSpec.parse('L 127.0.0.1:8080:db.internal:5432')!.localPort, 8080);
    expect(ForwardSpec.parse('D 1080')!.localPort, 1080);
    expect(ForwardSpec.parse('R 9000:localhost:3000')!.localPort, isNull);
    expect(ForwardSpec.parse('L 0.0.0.0:8080:localhost:80'), isNull, reason: 'loopback binds only');
    expect(ForwardSpec.parse('D 0.0.0.0:1080'), isNull);
    expect(ForwardSpec.parse('L 70000:localhost:80'), isNull);
    expect(ForwardSpec.parse('X 1:a:2'), isNull);
    expect(ForwardSpec.parse('L 80:a b:80'), isNull);
  });

  testWidgets('a Pylon session pylond keeps is remembered, across runs, and picked up', (tester) async {
    final (be, st, h) = await withRoam();
    final s = st.openNew(h, 24, 80);
    s.keptSession = 7;
    s.title = 'vim notes';
    s.changed();
    await tester.pump();
    expect(st.kept.map((r) => r.id), [7]);
    expect(st.keptIdle, isEmpty, reason: 'it is open here');

    // Disconnecting leaves the shell with pylond: still remembered.
    st.end(s);
    expect(st.keptIdle.single.id, 7);
    expect(st.keptIdle.single.title, 'vim notes');

    // A new run of the app remembers it, and picking it up attaches.
    final st2 = AppState(be);
    await st2.load();
    await tester.pumpWidget(page(Scaffold(body: SessionsPage(st: st2))));
    expect(find.text('roam · session 7'), findsOneWidget);
    await tester.tap(find.text('roam · session 7'));
    await tester.pumpAndSettle();
    expect(be.attached.last, 7);
    expect(find.byType(TerminalPage), findsOneWidget);

    // Its shell exits: nothing is kept any more.
    final t = be.opened.last;
    t.keptSession = 7;
    t.exitCode = 0;
    t.changed();
    await tester.pump();
    expect(st2.kept, isEmpty);
  });

  testWidgets('a remembered terminal that is gone is forgotten when the host starts a new one', (tester) async {
    final (_, st, h) = await withRoam();
    st.keptListed(h, const [KeptItem(5, false, 24, 80, 0, '')]);
    final s = st.pickUp(h, 5);
    s.keptSession = 6;
    s.changed();
    await tester.pump();
    expect(st.kept.map((r) => r.id), [6]);
  });

  testWidgets("a lost link's shell is still remembered; forgetting it is the principal's", (tester) async {
    final (_, st, h) = await withRoam();
    final s = st.openNew(h, 24, 80);
    s.keptSession = 3;
    s.linkState = linkGone;
    s.exitCode = 255;
    s.changed();
    await tester.pump();
    st.end(s);
    expect(st.keptIdle.single.id, 3);
    await tester.pumpWidget(page(Scaffold(body: SessionsPage(st: st))));
    await tester.tap(find.byKey(const Key('forget-3')));
    await tester.pump();
    expect(st.kept, isEmpty);
    expect(find.text('roam · session 3'), findsNothing);
  });

  testWidgets('asking the host what it keeps lists it, replaces what was remembered, and picks one up', (tester) async {
    final (be, st, h) = await withRoam();
    st.keptListed(h, const [KeptItem(1, false, 24, 80, 5, '')]);
    await tester.pumpWidget(page(Scaffold(body: SessionsPage(st: st))));
    await tester.tap(find.byKey(const Key('list-kept-roam')));
    await tester.pump();
    expect(find.textContaining('Symbolon asks you first'), findsOneWidget);
    be.listings.single.finish(const [KeptItem(4, false, 40, 120, 7200, 'htop'), KeptItem(9, true, 24, 80, 3, '')]);
    await tester.pumpAndSettle();
    expect(find.text('Session 4'), findsOneWidget);
    expect(find.textContaining('Attached elsewhere'), findsOneWidget);
    expect(find.textContaining('idle 2 h'), findsOneWidget);
    expect(st.kept.map((r) => r.id), [4, 9], reason: "pylond's word replaces the remembered 1");

    await tester.tap(find.byKey(const Key('kept-item-4')));
    await tester.pumpAndSettle();
    expect(be.attached.last, 4);
    expect(be.listings.single.closed, true);
  });

  testWidgets('a failed listing says why', (tester) async {
    final (be, st, h) = await withRoam();
    await tester.pumpWidget(page(Scaffold(body: SessionsPage(st: st))));
    await tester.tap(find.byKey(const Key('list-kept-roam')));
    await tester.pump();
    be.listings.single.finish(null, messages: 'pylon: cannot connect to 10.0.8.21:22\n');
    await tester.pump();
    expect(find.text('pylon: cannot connect to 10.0.8.21:22'), findsOneWidget);
  });

  testWidgets('the keys row is the one set up, and keys honour latched Ctrl', (tester) async {
    final (be, st, h) = await withRoam();
    st.setKeysRow(['esc', 'ctrl', 'up', 'pgup', 'f5', 'ch:|']);
    await tester.pumpWidget(page(TerminalPage(st: st, host: h)));
    await tester.pump();
    final s = be.opened.single;
    await tester.tap(find.text('PgUp'));
    await tester.tap(find.text('F5'));
    await tester.tap(find.text('|'));
    await tester.tap(find.text('Ctrl'));
    await tester.pump();
    await tester.tap(find.text('↑'));
    await tester.pump();
    expect(s.inputs.map(utf8.decode).toList(), ['\x1b[5~', '\x1b[15~', '|', '\x1b[1;5A']);
    expect(find.text('Tab'), findsNothing);
    expect(be.prefs['keys'], ['esc', 'ctrl', 'up', 'pgup', 'f5', 'ch:|'], reason: 'saved');
  });

  testWidgets('a long keys row scrolls instead of squeezing', (tester) async {
    final (_, st, h) = await withRoam();
    st.setKeysRow(['esc', 'tab', 'ctrl', 'alt', 'left', 'up', 'down', 'right', 'home', 'end', 'pgup', 'pgdn']);
    await tester.pumpWidget(page(TerminalPage(st: st, host: h)));
    await tester.pump();
    expect(find.descendant(of: find.byKey(const Key('keys-row')), matching: find.text('PgDn')), findsOneWidget);
    expect(tester.widget(find.byKey(const Key('keys-row'))), isA<SingleChildScrollView>());
    expect(tester.takeException(), isNull);
  });

  testWidgets('a pinch changes the font size, and it is kept', (tester) async {
    final (be, st, h) = await withRoam();
    await tester.pumpWidget(page(TerminalPage(st: st, host: h)));
    await tester.pump();
    final c = tester.getCenter(find.byKey(const Key('keys-row'))) - const Offset(0, 200);
    final a = await tester.startGesture(c - const Offset(40, 0), kind: PointerDeviceKind.touch);
    final b = await tester.startGesture(c + const Offset(40, 0), kind: PointerDeviceKind.touch, pointer: 7);
    for (var i = 0; i < 8; i++) {
      await a.moveBy(const Offset(-10, 0));
      await b.moveBy(const Offset(10, 0));
      await tester.pump();
    }
    await a.up();
    await b.up();
    await tester.pump(const Duration(seconds: 1));
    expect(st.fontSize, greaterThan(20));
    expect(be.prefs['fontSize'], st.fontSize);
  });

  testWidgets('a saved command goes to the session with a tap', (tester) async {
    final (be, st, h) = await withRoam();
    st.setSnippets([
      Snippet(name: 'tmux', text: 'tmux attach || tmux'),
      Snippet(name: 'elsewhere', text: 'nope', host: 'x@y:22'),
      Snippet(name: 'typed', text: 'git commit -m ""', host: h.token, run: false),
    ]);
    await tester.pumpWidget(page(TerminalPage(st: st, host: h)));
    await tester.pump();
    await tester.tap(find.byKey(const Key('snippets')));
    await tester.pumpAndSettle();
    expect(find.text('elsewhere'), findsNothing, reason: "another host's");
    await tester.tap(find.text('tmux'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('snippets')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('typed'));
    await tester.pumpAndSettle();
    expect(be.opened.single.inputs.map(utf8.decode).toList(), ['tmux attach || tmux\r', 'git commit -m ""']);
  });

  testWidgets('the terminal switches to another session, or a new one', (tester) async {
    final (be, st, h) = await withRoam();
    final other = st.openNew(be.hosts[0], 24, 80);
    await tester.pumpWidget(page(TerminalPage(st: st, host: h)));
    await tester.pump();
    await tester.tap(find.byKey(const Key('switch-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('build-01'));
    await tester.pumpAndSettle();
    expect(tester.widget<TerminalPage>(find.byType(TerminalPage)).session, same(other));

    await tester.tap(find.byKey(const Key('switch-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('switch-new')));
    await tester.pumpAndSettle();
    expect(st.liveFor(be.hosts[0]).length, 2);
    expect(tester.widget<Text>(find.byKey(const Key('header-host'))).data, 'build-01 · 2');
  });

  test('in the background, an end or a bell is notified, by the host\'s name only', () async {
    final (be, st, h) = await withRoam();
    final said = <(int, String, String)>[];
    st.notifier = (id, title, text) async => said.add((id, title, text));
    final s = st.openNew(h, 24, 80);
    s.title = 'evil \u202e title';
    s.bells++;
    s.changed();
    await Future<void>.delayed(Duration.zero);
    expect(said, isEmpty, reason: 'in front: nothing');

    st.foreground = false;
    s.bells++;
    s.changed();
    await Future<void>.delayed(Duration.zero);
    s.bells++;
    s.changed();
    await Future<void>.delayed(Duration.zero);
    expect(said.map((x) => (x.$2, x.$3)), [('roam', 'The bell rang.')], reason: 'once');
    s.exitCode = 1;
    s.changed();
    await Future<void>.delayed(Duration.zero);
    expect(said.last.$3, 'The session ended (1).');
    expect(said.every((x) => !x.$2.contains('evil') && !x.$3.contains('evil')), true);

    st.setNotify(false);
    final t = st.openNew(h, 24, 80);
    t.exitCode = 0;
    t.changed();
    await Future<void>.delayed(Duration.zero);
    expect(said.length, 2, reason: 'turned off');
  });

  testWidgets('forwards are saved with the host, started and stopped', (tester) async {
    final (be, st, h) = await withRoam();
    await tester.pumpWidget(page(ForwardsPage(st: st, host: h)));
    await tester.enterText(find.byKey(const Key('forward-a')), '8080');
    await tester.enterText(find.byKey(const Key('forward-b')), 'localhost');
    await tester.enterText(find.byKey(const Key('forward-c')), '80');
    await tester.tap(find.byKey(const Key('forward-add')));
    await tester.pump();
    expect(h.forwards, ['L 8080:localhost:80']);
    expect(Host.fromJson(jsonDecode(jsonEncode(h.toJson())) as Map<String, dynamic>).forwards, ['L 8080:localhost:80']);

    await tester.enterText(find.byKey(const Key('forward-a')), '0.0.0.0:1');
    await tester.tap(find.byKey(const Key('forward-add')));
    await tester.pump();
    expect(h.forwards.length, 1, reason: 'refused');

    await tester.tap(find.byKey(const Key('forwards-start')));
    await tester.pump();
    final f = be.forwardings.single;
    expect(f.specs.map((x) => '$x'), ['L 8080:localhost:80']);
    f.opened();
    await tester.pump();
    expect(find.textContaining('127.0.0.1:8080 here'), findsWidgets);
    await tester.tap(find.byKey(const Key('forwards-stop')));
    await tester.pump();
    expect(f.closed, true);
    expect(st.forwarding, isEmpty);
  });
}
