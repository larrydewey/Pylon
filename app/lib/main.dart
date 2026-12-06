import 'package:material_ui/material_ui.dart';

import 'backend/select.dart';
import 'desktop/desktop_shell.dart';
import 'theme.dart';
import 'ui/app_lock.dart';
import 'ui/app_state.dart';
import 'ui/home.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final st = AppState(await makeBackend());
  // In front or not: sessions that end or ring meanwhile are notified,
  // and the app lock (when on) counts the time away.
  AppLifecycleListener(onStateChange: (s) {
    st.foreground = s == AppLifecycleState.resumed;
    if (s == AppLifecycleState.hidden || s == AppLifecycleState.paused) st.lock.background();
    if (s == AppLifecycleState.resumed) st.lock.foreground();
  });
  runApp(PylonApp(st: st, desktop: desktopLayout));
  await st.load();
  // The app lock is on: Pylon opened locked, and asks at once.
  if (st.lock.locked) st.lock.unlock();
}

class PylonApp extends StatelessWidget {
  const PylonApp({super.key, required this.st, this.desktop = false});
  final AppState st;

  /// Tabs and splits (Linux desktop) instead of one terminal at a time.
  final bool desktop;

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Pylon',
        debugShowCheckedModeBanner: false,
        theme: pylonTheme(),
        // Over every page and dialog: while the app lock is locked, none
        // of them is shown.
        builder: (context, child) => LockGate(lock: st.lock, child: child ?? const SizedBox.shrink()),
        home: desktop ? DesktopShell(st: st) : Home(st: st),
      );
}
