// The app lock: when it locks (at start, after time away), the system's
// prompt it waits on, the prompt's own trip out of the front, and the
// cover that shows nothing of the app while locked.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/app_lock.dart';
import 'package:pylon/ui/app_state.dart';
import 'package:pylon/ui/settings_page.dart';

import 'fakes.dart';

// A lock whose prompt the test answers ([pass]) and whose clock it sets.
class Rig {
  Rig({bool supported = true, this.screenLock = true}) {
    lock = AppLock(supported: supported, authenticate: _ask, available: () async => screenLock, clock: () => now);
  }
  late final AppLock lock;
  bool screenLock;
  bool pass = true;
  int asked = 0;
  DateTime now = DateTime(2026, 12, 6, 12);

  // While the prompt is up, the system has Pylon out of the front.
  Future<bool> _ask() async {
    asked++;
    lock.background();
    lock.foreground();
    return pass;
  }

  void wait(Duration d) => now = now.add(d);
}

void main() {
  test('off by default; restored on, Pylon starts locked until the prompt is passed', () async {
    final r = Rig();
    expect(r.lock.enabled, false);
    expect(r.lock.locked, false);
    r.lock.restore(on: true, afterSeconds: 60);
    expect(r.lock.locked, true);
    r.pass = false;
    expect(await r.lock.unlock(), false);
    expect(r.lock.locked, true, reason: 'cancelled: still locked');
    r.pass = true;
    expect(await r.lock.unlock(), true);
    expect(r.lock.locked, false);
    expect(r.asked, 2);
  });

  test('back within the time: unlocked; back after it: locked, and the prompt at once', () async {
    final r = Rig()..lock.restore(on: true, afterSeconds: 60);
    await r.lock.unlock();
    r.lock.background();
    r.wait(const Duration(seconds: 59));
    r.lock.foreground();
    expect(r.lock.locked, false);
    expect(r.asked, 1);

    r.lock.background();
    r.wait(const Duration(minutes: 1));
    r.pass = false;
    r.lock.foreground();
    expect(r.lock.locked, true);
    await Future<void>.delayed(Duration.zero);
    expect(r.asked, 2, reason: 'asked on the way back');
    expect(r.lock.locked, true, reason: 'not passed');

    // Away again while locked: still locked, asked again on return.
    r.lock.background();
    r.pass = true;
    r.lock.foreground();
    await Future<void>.delayed(Duration.zero);
    expect(r.lock.locked, false);
  });

  test("immediately: locked as Pylon leaves the front, and the prompt's own trip out does not lock again", () async {
    final r = Rig()..lock.restore(on: true, afterSeconds: 0);
    expect(r.lock.after, Duration.zero);
    await r.lock.unlock();
    expect(r.lock.locked, false, reason: 'the background while the prompt was up is not counted');
    r.lock.background();
    expect(r.lock.locked, true, reason: 'before anything of the app is seen again');
    r.lock.foreground();
    await Future<void>.delayed(Duration.zero);
    expect(r.lock.locked, false);
    r.lock.foreground();
    expect(r.lock.locked, false, reason: 'no time away recorded');
  });

  test('turning it on needs a screen lock and a passed prompt; off needs neither', () async {
    final r = Rig(screenLock: false);
    expect(await r.lock.setEnabled(true), false);
    expect(r.asked, 0);
    r.screenLock = true;
    r.pass = false;
    expect(await r.lock.setEnabled(true), false);
    expect(r.lock.enabled, false);
    r.pass = true;
    expect(await r.lock.setEnabled(true), true);
    expect(r.lock.enabled, true);
    expect(r.lock.locked, false);
    expect(await r.lock.setEnabled(false), true);
    r.lock.background();
    r.wait(const Duration(hours: 1));
    r.lock.foreground();
    expect(r.lock.locked, false, reason: 'off: never locks');
  });

  test('where there is no device lock to ask (Linux), a saved "on" is ignored', () {
    final r = Rig(supported: false)..lock.restore(on: true, afterSeconds: 0);
    expect(r.lock.enabled, false);
    expect(r.lock.locked, false);
  });

  test('the settings are saved and restored with the preferences', () async {
    final be = FakeBackend();
    final r = Rig();
    final st = AppState(be, lock: r.lock);
    await st.load();
    expect(await st.setLock(true), true);
    st.setLockAfter(const Duration(minutes: 5));
    expect(be.prefs['lock'], true);
    expect(be.prefs['lockAfter'], 300);

    final r2 = Rig();
    final st2 = AppState(be, lock: r2.lock);
    await st2.load();
    expect(r2.lock.enabled, true);
    expect(r2.lock.after, const Duration(minutes: 5));
    expect(r2.lock.locked, true, reason: 'opened locked');
  });

  testWidgets('locked, the cover is all there is: nothing of the app is shown or focusable', (tester) async {
    final r = Rig()..lock.restore(on: true, afterSeconds: 60);
    r.pass = false;
    final field = FocusNode();
    addTearDown(field.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: pylonTheme(),
      builder: (context, child) => LockGate(lock: r.lock, child: child!),
      home: Scaffold(body: Column(children: [const Text('secret session'), TextField(focusNode: field)])),
    ));
    expect(find.text('secret session'), findsNothing);
    expect(find.byKey(const Key('lock-cover')), findsOneWidget);
    field.requestFocus();
    await tester.pump();
    expect(field.hasFocus, false);

    await tester.tap(find.byKey(const Key('unlock')));
    await tester.pump();
    expect(find.byKey(const Key('lock-cover')), findsOneWidget, reason: 'not passed');
    r.pass = true;
    await tester.tap(find.byKey(const Key('unlock')));
    await tester.pump();
    expect(find.byKey(const Key('lock-cover')), findsNothing);
    expect(find.text('secret session'), findsOneWidget);
  });

  testWidgets('Settings offers it where it is supported, and turns it on through the prompt', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final r = Rig();
    final st = AppState(FakeBackend(), lock: r.lock);
    await st.load();
    await tester.pumpWidget(MaterialApp(theme: pylonTheme(), home: Scaffold(body: SettingsPage(st: st))));
    expect(find.text('Lock Pylon with the screen lock'), findsOneWidget);
    expect(find.byKey(const Key('settings-lock-after')), findsNothing);
    await tester.tap(find.byKey(const Key('settings-lock')));
    await tester.pumpAndSettle();
    expect(r.asked, 1);
    expect(r.lock.enabled, true);
    expect(find.byKey(const Key('settings-lock-after')), findsOneWidget);
    expect(find.text('After 1 minute'), findsOneWidget);

    final none = AppState(FakeBackend(), lock: Rig(supported: false).lock);
    await tester.pumpWidget(MaterialApp(theme: pylonTheme(), home: Scaffold(body: SettingsPage(st: none))));
    expect(find.text('Lock Pylon with the screen lock'), findsNothing);
  });
}
