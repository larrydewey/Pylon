// The phone's terminal page: a live connection's details wait behind a
// header button (warnings, a session starting or ended stay in sight), and
// a tap that brings the keyboard back opens a new input connection, since
// Android may have retired the old one with the keyboard. A selection,
// its Copy and Paste, and scrolling back leave the keyboard and its
// connection alone.
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pylon/backend/model.dart';
import 'package:pylon/term/term_view.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/app_state.dart';
import 'package:pylon/ui/terminal_page.dart';

import 'fakes.dart';
import 'selection_test.dart' show cellAt, fakeClipboard, longPress, text;

const details = 'pylon: pylond 0.3.2 (release 24): signed by 3 release keys, entry 23 of the log\'s 24\n'
    'pylon: Pylon protocol session to 10.0.0.9:51000 (experimental); SSH closed\n';

Future<FakeSession> page(WidgetTester tester) async {
  final be = FakeBackend();
  final h = Host(name: 'roam', user: 'u', address: '10.0.0.9', mode: Mode.pylon);
  be.hosts.add(h);
  final st = AppState(be);
  await st.load();
  await tester.pumpWidget(MaterialApp(theme: pylonTheme(), home: TerminalPage(st: st, host: h)));
  await tester.pump();
  return be.opened.single;
}

Future<void> update(WidgetTester tester, FakeSession s, String status, {int? exit}) async {
  s.status = status;
  s.exitCode = exit;
  s.changed();
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('a live connection\'s details are behind the header\'s button, whole', (tester) async {
    final s = await page(tester);
    await update(tester, s, 'Connecting…');
    expect(find.byKey(const Key('session-note')), findsOneWidget, reason: 'starting: in sight');
    expect(find.byKey(const Key('connection-details-open')), findsNothing);

    await update(tester, s, details);
    expect(find.byKey(const Key('session-note')), findsNothing);
    await tester.tap(find.byKey(const Key('connection-details-open')));
    await tester.pumpAndSettle();
    final shown = tester.widget<Text>(find.byKey(const Key('connection-details'))).data!;
    expect(shown, contains('signed by 3 release keys'));
    expect(shown, contains('SSH closed'));
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await update(tester, s, 'pylon: WARNING: pushing an unverified pylond (--pylond-unverified)\n$details');
    expect(find.byKey(const Key('session-note')), findsOneWidget, reason: 'a warning stays in sight');
    expect(find.byKey(const Key('connection-details-open')), findsNothing);

    await update(tester, s, 'pylon: the connection closed', exit: 1);
    expect(find.byKey(const Key('session-note')), findsOneWidget, reason: 'ended: the reason is the point');
  });

  testWidgets('a tap with the keyboard away opens a new input connection', (tester) async {
    final s = await page(tester);
    final view = tester.state<TermViewState>(find.byType(TermView));
    await tester.tapAt(tester.getCenter(find.byType(TermView)));
    await tester.pump();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.focusNode!.hasFocus, true);
    expect(tester.testTextInput.isVisible, true);
    final clients = tester.testTextInput.log.where((c) => c.method == 'TextInput.setClient').length;

    // The keyboard put away (Back): the field keeps the focus.
    tester.testTextInput.log.clear();
    tester.testTextInput.hide();
    view.focus();
    await tester.pump();
    await tester.pump();
    expect(field.focusNode!.hasFocus, true);
    expect(tester.testTextInput.log.where((c) => c.method == 'TextInput.setClient'), isNotEmpty, reason: 'a new connection, not just "show" on the old one');
    expect(tester.testTextInput.isVisible, true);
    expect(clients, greaterThan(0));

    // Typing reaches the host through it.
    s.inputs.clear();
    tester.testTextInput.enterText('x');
    await tester.pump();
    expect(s.inputs, [
      [0x78]
    ]);
  });

  testWidgets('a selection, Copy, Paste and scrolling back keep the keyboard and its connection', (tester) async {
    final s = await page(tester);
    s.screen = text(24, 80, ['echo hello world']);
    s.changed();
    await tester.pump();
    final clip = fakeClipboard(tester);
    await tester.tapAt(cellAt(tester, 30, 10));
    await tester.pump();
    expect(tester.testTextInput.isVisible, true);
    tester.testTextInput.log.clear();

    Future<void> typed(String c) async {
      s.inputs.clear();
      tester.testTextInput.enterText(c);
      await tester.pump();
      expect(s.inputs, [c.codeUnits], reason: 'typing still reaches the host');
    }

    await (await longPress(tester, 6, 0)).up();
    await tester.pump();
    expect(tester.testTextInput.isVisible, true, reason: 'selecting keeps the keyboard');
    expect(tester.testTextInput.log.map((c) => c.method), isNot(contains('TextInput.clearClient')));
    await typed('a');

    await (await longPress(tester, 6, 0)).up();
    await tester.pump();
    await tester.tap(find.byKey(const Key('sel-copy')));
    await tester.pump();
    expect(clip.text, 'hello');
    expect(tester.testTextInput.isVisible, true);
    await typed('b');

    // Paste from the bar: the clipboard into the shell (one line, no prompt).
    await (await longPress(tester, 6, 0)).up();
    await tester.pump();
    s.inputs.clear();
    await tester.tap(find.byKey(const Key('sel-paste')));
    await tester.pumpAndSettle();
    expect(s.inputs.expand((b) => b), 'hello'.codeUnits);
    expect(tester.testTextInput.isVisible, true);
    await typed('c');

    // Scrolled back, the way to the live screen appears: still connected.
    s.scrollback.take(Uint8List.fromList([0, 0, 0, 50, 0, 0, 0, 0, 0, 0]));
    await tester.drag(find.byType(TermView), const Offset(0, 200));
    await tester.pump();
    expect(find.byKey(const Key('to-live')), findsOneWidget);
    expect(tester.testTextInput.log.map((c) => c.method), isNot(contains('TextInput.clearClient')));
    await typed('d');
    await tester.pump(const Duration(seconds: 61));
  });
}
