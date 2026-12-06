import 'package:material_ui/material_ui.dart';

import '../backend/select.dart';
import '../theme.dart';

/// "Lock Pylon with the screen lock" (Settings; off unless turned on, and
/// only where the platform has the device's own lock to ask for: Android).
/// On, Pylon opens locked, and locks again once it has been in the
/// background for [after] (at once, a minute, five). Locked, nothing of
/// the sessions is shown or reachable ([LockGate]) until the system's
/// prompt (a strong biometric or the screen lock's PIN, pattern or
/// password) says the principal passed. Sessions keep running meanwhile:
/// the lock hides them, it ends nothing.
///
/// The system's prompt itself takes Pylon out of the front on some
/// devices: what happens while it is up is not "the background", or the
/// prompt would lock again the moment it closed.
class AppLock extends ChangeNotifier {
  AppLock({bool? supported, Future<bool> Function()? authenticate, Future<bool> Function()? available, DateTime Function()? clock})
      : supported = supported ?? appLockSupported,
        _authenticate = authenticate ?? deviceUnlock,
        _available = available ?? screenLockSet,
        _clock = clock ?? DateTime.now;

  /// Whether this platform offers the lock at all (Settings hides it when not).
  final bool supported;
  final Future<bool> Function() _authenticate, _available;
  final DateTime Function() _clock;

  /// How long in the background before Pylon locks: the choices offered.
  static const choices = [Duration.zero, Duration(minutes: 1), Duration(minutes: 5)];

  static String describe(Duration d) => d == Duration.zero ? 'Immediately' : (d.inMinutes == 1 ? 'After 1 minute' : 'After ${d.inMinutes} minutes');

  bool get enabled => _enabled;
  bool _enabled = false;
  Duration get after => _after;
  Duration _after = const Duration(minutes: 1);

  bool get locked => _locked;
  bool _locked = false;

  /// Whether the system's prompt is up.
  bool get asking => _asking;
  bool _asking = false;

  // When Pylon went to the background (null: it is in front).
  DateTime? _away;

  /// The saved settings, at start: on, Pylon starts locked.
  void restore({required bool on, required int afterSeconds}) {
    _enabled = on && supported;
    _after = choices.firstWhere((d) => d.inSeconds == afterSeconds, orElse: () => const Duration(minutes: 1));
    _locked = _enabled;
    notifyListeners();
  }

  /// Turns the lock on or off. On only once the device has a screen lock
  /// and the principal has passed its prompt (it is theirs, and it works);
  /// false when it stayed off.
  Future<bool> setEnabled(bool on) async {
    if (!on) {
      _enabled = false;
      _locked = false;
      _away = null;
      notifyListeners();
      return true;
    }
    if (!supported || !await _available()) return false;
    if (!await _ask()) return false;
    _enabled = true;
    _locked = false;
    notifyListeners();
    return true;
  }

  void setAfter(Duration d) {
    if (!choices.contains(d)) return;
    _after = d;
    notifyListeners();
  }

  /// Pylon went to the background (paused or hidden).
  void background() {
    if (!_enabled || _asking) return;
    _away ??= _clock();
    if (_after == Duration.zero && !_locked) {
      _locked = true;
      notifyListeners();
    }
  }

  /// Pylon is in front again: locked when it was away long enough, and
  /// then the prompt.
  void foreground() {
    final away = _away;
    _away = null;
    if (!_enabled || _asking) return;
    if (!_locked && away != null && _clock().difference(away) >= _after) {
      _locked = true;
      notifyListeners();
    }
    if (_locked) unlock();
  }

  /// The system's prompt; unlocked when the principal passes it.
  Future<bool> unlock() async {
    if (!_locked) return true;
    if (!await _ask()) return false;
    _locked = false;
    _away = null;
    notifyListeners();
    return true;
  }

  Future<bool> _ask() async {
    if (_asking) return false;
    _asking = true;
    notifyListeners();
    bool ok;
    try {
      ok = await _authenticate();
    } catch (_) {
      ok = false;
    }
    _asking = false;
    notifyListeners();
    return ok;
  }
}

/// The app under [lock]: while it is locked an opaque cover in its place,
/// and the app itself neither painted, nor reachable by touch, keyboard or
/// screen reader, though it keeps running.
class LockGate extends StatelessWidget {
  const LockGate({super.key, required this.lock, required this.child});
  final AppLock lock;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: lock,
        builder: (context, _) {
          final locked = lock.locked;
          return Stack(fit: StackFit.expand, children: [
            ExcludeFocus(excluding: locked, child: Offstage(offstage: locked, child: child)),
            if (locked) _Cover(lock: lock),
          ]);
        },
      );
}

class _Cover extends StatelessWidget {
  const _Cover({required this.lock});
  final AppLock lock;

  @override
  Widget build(BuildContext context) => Material(
        key: const Key('lock-cover'),
        color: P.ink,
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const PylonMark(size: 48),
                const SizedBox(height: 20),
                const Text('Pylon is locked', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                const Text('Your sessions keep running. Unlock with your screen lock to see them.', textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: P.muted, height: 1.5)),
                const SizedBox(height: 24),
                FilledButton.icon(
                  key: const Key('unlock'),
                  icon: const Icon(Icons.lock_open, size: 18),
                  label: const Text('Unlock'),
                  onPressed: lock.asking ? null : lock.unlock,
                ),
              ]),
            ),
          ),
        ),
      );
}
