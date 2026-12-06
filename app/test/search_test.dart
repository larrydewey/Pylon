// Scrollback search: matches in a line (case, hidden cells, wide
// characters), the whole scrollback fetched from the emulator a chunk at a
// time, moving through the matches, and the search bar over the terminal.
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pylon/term/screen.dart';
import 'package:pylon/term/search.dart';
import 'package:pylon/term/term_view.dart';
import 'package:pylon/theme.dart';

// A type-6 payload: [total], [from], and one line per string.
Uint8List answer(int total, int from, List<String> lines) {
  final b = BytesBuilder();
  void u32(int v) => b.add([(v >> 24) & 255, (v >> 16) & 255, (v >> 8) & 255, v & 255]);
  u32(total);
  u32(from);
  b.add([(lines.length >> 8) & 255, lines.length & 255]);
  for (final l in lines) {
    b.add([(l.length >> 8) & 255, l.length & 255]);
    for (final c in l.codeUnits) {
      u32(c);
      u32(Screen.attrDefault);
    }
  }
  return b.toBytes();
}

Screen text(int rows, int cols, List<String> lines, {int modes = 3}) {
  final s = Screen.blank(rows, cols);
  for (var y = 0; y < lines.length; y++) {
    for (var x = 0; x < lines[y].length; x++) {
      s.cp[y * cols + x] = lines[y].codeUnitAt(x);
    }
  }
  return Screen(rows, cols, 0, rows - 1, modes, s.cp, s.attr);
}

// An emulator's scrollback of [lines] that answers each request at once,
// and the requests it saw.
(Scrollback, List<(int, int)>) emulator(List<String> lines) {
  final sb = Scrollback();
  final asked = <(int, int)>[];
  sb.request = (from, count) {
    asked.add((from, count));
    final end = (from + count).clamp(0, lines.length);
    sb.take(answer(lines.length, from, lines.sublist(from, end)));
  };
  return (sb, asked);
}

Uint32List cps(String s) => Uint32List.fromList(s.codeUnits);

void main() {
  test('a line: case ignored, matches apart, each with its columns', () {
    final row = cps('Error: error ERRORerror');
    final attr = Uint32List(row.length)..fillRange(0, row.length, Screen.attrDefault);
    expect(findInRow(row, attr, 0, row.length, searchKey('error')), [(0, 4), (7, 11), (13, 17), (18, 22)]);
    expect(findInRow(row, attr, 0, row.length, searchKey('rr')), [(1, 2), (8, 9), (14, 15), (19, 20)]);
    expect(findInRow(row, attr, 0, row.length, searchKey('')), isEmpty);
    expect(findInRow(cps('aaaa'), Uint32List(4)..fillRange(0, 4, Screen.attrDefault), 0, 4, searchKey('aa')), [(0, 1), (2, 3)], reason: 'not overlapping');
  });

  test('a hidden cell is never found; a wide character keeps its second cell', () {
    final row = cps('pw: secret');
    final attr = Uint32List(row.length)..fillRange(0, row.length, Screen.attrDefault);
    for (var x = 4; x < row.length; x++) {
      attr[x] |= 1 << 24;
    }
    expect(findInRow(row, attr, 0, row.length, searchKey('secret')), isEmpty);
    expect(findInRow(row, attr, 0, row.length, searchKey('pw')), [(0, 1)]);
    // 日 takes two cells: its code point, then 0.
    final wide = Uint32List.fromList([0x65e5, 0, 0x61]);
    final wa = Uint32List(3)..fillRange(0, 3, Screen.attrDefault);
    expect(findInRow(wide, wa, 0, 3, searchKey('日')), [(0, 1)]);
    expect(findInRow(wide, wa, 0, 3, searchKey('日a')), [(0, 2)]);
  });

  test('the whole scrollback is fetched in chunks, then the screen; the newest match is current', () async {
    final lines = [for (var i = 0; i < 1200; i++) i == 3 || i == 1100 ? 'line $i needle' : 'line $i'];
    final (sb, asked) = emulator(lines);
    final scr = text(4, 40, ['prompt', 'NEEDLE here']);
    final s = TermSearch(screen: () => scr, scrollback: () => sb);
    await s.search('needle');
    expect(asked, [(0, 0), (0, 500), (500, 500), (1000, 200)]);
    expect(s.total, 1200);
    expect(s.hits, const [SearchHit(3, 7, 12), SearchHit(1100, 10, 15), SearchHit(1201, 0, 5)]);
    expect(s.hit, const SearchHit(1201, 0, 5));
    s.older();
    expect(s.hit!.line, 1100);
    s.older();
    s.older();
    expect(s.hit!.line, 1201, reason: 'round from the oldest to the newest');
    s.newer();
    expect(s.hit!.line, 3);

    await s.search('nothing like it');
    expect(s.hits, isEmpty);
    expect(s.hit, isNull);
  });

  test('a full-screen program: only its screen, no scrollback asked for', () async {
    final (sb, asked) = emulator(['old needle']);
    final scr = text(4, 40, ['needle'], modes: 3 | 128);
    final s = TermSearch(screen: () => scr, scrollback: () => sb);
    await s.search('needle');
    expect(asked, isEmpty);
    expect(s.hits, const [SearchHit(0, 0, 5)]);
  });

  test('an emulator that does not answer: the search goes on with the screen', () async {
    final sb = Scrollback()..request = (_, _) {};
    final scr = text(4, 40, ['needle']);
    final s = TermSearch(screen: () => scr, scrollback: () => sb, wait: const Duration(milliseconds: 10));
    await s.search('needle');
    expect(s.hits, const [SearchHit(0, 0, 5)]);
    expect(s.busy, false);
  });

  test('how far back a match is scrolled', () {
    expect(TermSearch.offsetFor(const SearchHit(1201, 0, 1), 1200, 24), 0, reason: 'on the live screen');
    expect(TermSearch.offsetFor(const SearchHit(1100, 0, 1), 1200, 24), 108);
    expect(TermSearch.offsetFor(const SearchHit(0, 0, 1), 1200, 24), 1200, reason: 'no further back than there is');
  });

  testWidgets('Ctrl+Shift+F opens the bar; typing finds, Enter goes further back, Esc closes', (tester) async {
    final lines = [for (var i = 0; i < 300; i++) i == 10 || i == 200 ? 'match $i' : 'line $i'];
    final (sb, _) = emulator(lines);
    final sent = <List<int>>[];
    final view = GlobalKey<TermViewState>();
    await tester.pumpWidget(MaterialApp(
      theme: pylonTheme(),
      home: Scaffold(body: SizedBox(width: 400, height: 400, child: TermView(key: view, screen: text(24, 80, ['live']), scrollback: sb, onInput: sent.add, onResize: (_, _) {}))),
    ));
    await tester.tap(find.byType(TermView));
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byKey(const Key('search-field')), findsOneWidget);
    expect(sent, isEmpty, reason: "the shortcut is Pylon's, not the host's");

    await tester.enterText(find.byKey(const Key('search-field')), 'MATCH');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    final st = view.currentState!;
    expect(st.search.hits.map((h) => h.line), [10, 200]);
    expect(find.text('2 of 2'), findsOneWidget);
    expect(st.offset, greaterThan(0), reason: 'scrolled back to the newest match');
    final at200 = st.offset;
    expect(sb.total - at200 <= 200 && 200 < sb.total - at200 + 24, true);

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text('1 of 2'), findsOneWidget);
    expect(st.offset, greaterThan(at200), reason: 'further back');

    await tester.tap(find.byKey(const Key('search-newer')));
    await tester.pump();
    expect(find.text('2 of 2'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const Key('search-field')), findsNothing);
    expect(st.searching, false);
    expect(sent, isEmpty);
  });

  testWidgets('matches on the screen are marked; the bar takes no touches from the terminal', (tester) async {
    final sent = <List<int>>[];
    final view = GlobalKey<TermViewState>();
    await tester.pumpWidget(MaterialApp(
      theme: pylonTheme(),
      home: Scaffold(body: SizedBox(width: 400, height: 400, child: TermView(key: view, screen: text(24, 80, ['abc needle', 'needle']), onInput: sent.add, onResize: (_, _) {}))),
    ));
    view.currentState!.openSearch();
    await tester.pump();
    await tester.enterText(find.byKey(const Key('search-field')), 'needle');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(view.currentState!.search.hits, const [SearchHit(0, 4, 9), SearchHit(1, 0, 5)]);
    expect(view.currentState!.offset, 0, reason: 'no scrollback: nothing to scroll');
    await tester.tap(find.byKey(const Key('search-older')));
    await tester.pump();
    expect(find.text('1 of 2'), findsOneWidget);
    expect(sent, isEmpty);
    await tester.tap(find.byKey(const Key('search-close')));
    await tester.pump();
    expect(view.currentState!.searching, false);
  });
}
