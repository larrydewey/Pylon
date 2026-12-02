// Links on screen (SPEC 12): plain-text web addresses are found in the
// cells the emulator computed and underlined; a tap shows exactly where
// one goes, and only Open in the sheet hands it to the browser. A program
// that takes the mouse keeps its taps (Ctrl+click is Pylon's).
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pylon/term/links.dart';
import 'package:pylon/term/screen.dart';
import 'package:pylon/term/term_view.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/link_sheet.dart';

import 'selection_test.dart' show cellAt, fakeClipboard, longPress, text;

const click = 256, sgr = 2048;

List<String> links(Screen s) => findLinks(s).map((l) => l.text).toList();

Future<(List<List<int>>, List<String>)> pump(WidgetTester tester, Screen s) async {
  final sent = <List<int>>[];
  final opened = <String>[];
  openLink = (u) async {
    opened.add(u);
    return true;
  };
  await tester.pumpWidget(MaterialApp(
    theme: pylonTheme(),
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: 800, height: 500, child: TermView(screen: s, onInput: sent.add, onResize: (_, _) {})),
      ),
    ),
  ));
  return (sent, opened);
}

void main() {
  test('Punycode (RFC 3492)', () {
    expect(punycode('bücher'), 'bcher-kva');
    expect(punycode('münchen'), 'mnchen-3ya');
    expect(punycode('例え'), 'r8jz45g');
    expect(punycode('аррӏе'), '80ak6aa92e', reason: 'Cyrillic letters that pass for "apple"');
  });

  test('what a link opens: ASCII only, and what may mislead named', () {
    final plain = parseLink('https://example.com/a?b=c#d')!;
    expect(plain.url, 'https://example.com/a?b=c#d');
    expect(plain.host, 'example.com');
    expect((plain.encrypted, plain.address, plain.userInfo, plain.written), (true, false, null, null));

    final user = parseLink('https://bank.example@evil.example/login')!;
    expect(user.host, 'evil.example', reason: 'the last @ ends the user name, as a browser reads it');
    expect(user.userInfo, 'bank.example');
    expect(parseLink('http://a@b@c.example')!.host, 'c.example');
    expect(parseLink('http://a@b@c.example')!.url, 'http://a%40b@c.example');

    final idn = parseLink('https://аррӏе.com/ü')!;
    expect(idn.host, 'xn--80ak6aa92e.com');
    expect(idn.written, 'аррӏе.com');
    expect(idn.url, 'https://xn--80ak6aa92e.com/%C3%BC', reason: 'no letter in what opens can pass for another');

    expect(parseLink('HTTP://Example.COM:8080/X')!.url, 'http://example.com:8080/X');
    expect(parseLink('http://Example.COM')!.encrypted, false);
    expect(parseLink('http://10.0.0.1/')!.address, true);
    expect(parseLink('http://0x7f.1/')!.address, true, reason: 'a browser reads it as 127.0.0.1');
    expect(parseLink('http://2130706433/')!.address, true);
    expect(parseLink('https://[::1]:8443/')!.host, '[::1]');

    for (final bad in [
      'ftp://example.com',
      'javascript:alert(1)',
      'intent://x#Intent;end',
      'file:///etc/passwd',
      'https://',
      'https://evil.example\\@good.example',
      'https://ex%61mple.com',
      'https://example.com:99999',
      'https://exa mple.com',
      'https://exam\u202eple.com',
      'https://exam\u200bple.com',
      'https://[::1',
    ]) {
      expect(parseLink(bad), isNull, reason: bad);
    }
  });

  test('finding links: where they end, and rows they fill', () {
    expect(links(text(4, 60, ['see https://example.com/a.', '(http://x.example/b_(c)) and https://y.example/?q=1, ok'])), [
      'https://example.com/a',
      'http://x.example/b_(c)',
      'https://y.example/?q=1',
    ]);
    expect(links(text(2, 40, ['xhttps://no.example  https://', 'notalink'])), isEmpty);
    // A link that fills its row goes on in the next.
    final wrapped = text(3, 20, ['go https://example.c', 'om/long/path then', 'https://z.example']);
    expect(links(wrapped), ['https://example.com/long/path', 'https://z.example']);
    final l = findLinks(wrapped).first;
    expect((l.start, l.end), (3, 20 + 11));
    // One that stops short of the edge does not.
    expect(links(text(2, 30, ['https://example.com/a', 'b'])), ['https://example.com/a']);
  });

  test('a wide character goes whole into a link; an empty cell ends one', () {
    final s = text(1, 40, ['https://例.example/x']);
    // The emulator leaves the right half of a wide character empty (0).
    final row = s.cp.sublist(0, 40);
    s.cp.setRange(0, 40, [...row.sublist(0, 9), 0, ...row.sublist(9, 39)]);
    expect(links(s), ['https://例.example/x']);
    expect((findLinks(s).first.start, findLinks(s).first.end), (0, 19));
    final e = text(2, 30, ['https://a.example']);
    e.cp[17] = 0;
    e.cp[18] = 0x78;
    expect(links(e), ['https://a.example']);
  });

  test('hidden text ends a link', () {
    final s = text(1, 40, ['https://example.com/secret']);
    for (var x = 20; x < 26; x++) {
      s.attr[x] |= 1 << 24;
    }
    expect(links(s), ['https://example.com/']);
  });

  testWidgets('a tap on a link shows where it goes; only Open opens it', (tester) async {
    final (sent, opened) = await pump(tester, text(24, 80, ['visit https://bank.example@evil.example/x now']));
    await tester.tapAt(cellAt(tester, 2, 0));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing, reason: 'not on the link');

    await tester.tapAt(cellAt(tester, 12, 0));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(opened, isEmpty, reason: 'a tap alone opens nothing');
    expect(tester.widget<Text>(find.byKey(const Key('link-site'))).data, 'evil.example');
    expect(tester.widget<Text>(find.byKey(const Key('link-url'))).data, 'https://bank.example@evil.example/x');
    expect(find.byKey(const Key('link-userinfo')), findsOneWidget);
    expect(find.byKey(const Key('link-plain')), findsNothing);

    await tester.tap(find.byKey(const Key('link-cancel')));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);

    await tester.tapAt(cellAt(tester, 12, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('link-open')));
    await tester.pumpAndSettle();
    expect(opened, ['https://bank.example@evil.example/x']);
    expect(sent, isEmpty, reason: 'nothing reaches the host');
  });

  testWidgets('Copy link copies what would open', (tester) async {
    await pump(tester, text(24, 80, ['http://bücher.example']));
    final clip = fakeClipboard(tester);
    await tester.tapAt(cellAt(tester, 3, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('link-idn')), findsOneWidget);
    expect(find.byKey(const Key('link-plain')), findsOneWidget);
    await tester.tap(find.byKey(const Key('link-copy')));
    await tester.pumpAndSettle();
    expect(clip.text, 'http://xn--bcher-kva.example');
    await tester.pump(const Duration(seconds: 61));
  });

  testWidgets('a program taking the mouse: a tap on a link is Pylon\'s, other taps are its; a mouse needs Ctrl', (tester) async {
    final (sent, opened) = await pump(tester, text(24, 80, ['https://example.com'], modes: 3 | click | sgr));
    await tester.tapAt(cellAt(tester, 30, 0));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(sent.map(String.fromCharCodes), ['\x1b[<0;31;1M', '\x1b[<0;31;1m'], reason: 'off the link, a tap is a click');
    sent.clear();

    await tester.tapAt(cellAt(tester, 3, 0));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget, reason: 'on a phone there is no Ctrl+click');
    expect(sent, isEmpty, reason: 'the tap is not reported');
    await tester.tap(find.byKey(const Key('link-cancel')));
    await tester.pumpAndSettle();

    await tester.tapAt(cellAt(tester, 3, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing, reason: 'a plain click is the program\'s');
    expect(sent.map(String.fromCharCodes), ['\x1b[<0;4;1M', '\x1b[<0;4;1m']);
    sent.clear();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.tapAt(cellAt(tester, 3, 0), kind: PointerDeviceKind.mouse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(sent, isEmpty, reason: 'the Ctrl+click is not reported');
    expect(opened, isEmpty);
  });

  testWidgets('a mouse click on a link, when the program does not take the mouse', (tester) async {
    await pump(tester, text(24, 80, ['https://example.com']));
    await tester.tapAt(cellAt(tester, 3, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
  });

  testWidgets('a selection that is a link can be opened from its bar', (tester) async {
    await pump(tester, text(24, 80, ['echo https://example.com/x done']));
    await (await longPress(tester, 2, 0)).up();
    await tester.pump();
    expect(find.byKey(const Key('sel-open')), findsNothing, reason: '"echo" is no link');
    await tester.tapAt(cellAt(tester, 40, 10));
    await tester.pump();
    await (await longPress(tester, 10, 0)).up();
    await tester.pump();
    await tester.tap(find.byKey(const Key('sel-open')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('link-url'))).data, 'https://example.com/x');
  });
}
