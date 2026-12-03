import 'dart:async';

import 'package:flutter/foundation.dart';

import '../backend/files.dart';
import '../backend/model.dart';
import '../backend/select.dart';

/// Hosts, pins and live sessions, shared by every page.
class AppState extends ChangeNotifier {
  AppState(this.backend);
  final Backend backend;
  List<Host> hosts = [];
  List<Pin> pinList = [];

  /// Every session this app started, live or ended, in order.
  final List<Session> sessions = [];
  bool obfuscateKeys = true;
  bool blockScreenshots = true;

  /// Linux: the local shell gets the device's network (off: none).
  bool localShareNet = false;

  /// Paths cut or copied on the Files page, for a paste on the same host.
  FileClip? clip;

  void setClip(FileClip? c) {
    clip = c;
    notifyListeners();
  }

  // Open file browsers, counted with live connections (Android's
  // foreground service: the document picker puts Pylon in the background).
  int _filesOpen = 0;

  FileSession openFiles(Host h) {
    final f = backend.openFiles(h);
    _filesOpen++;
    _report();
    return f;
  }

  void closeFiles(FileSession f) {
    f.close();
    _filesOpen--;
    _report();
  }

  // `pylon authorize` runs, counted with the connections as well: one
  // waits on Symbolon's consent sheet, with Pylon in the background.
  int _authorizing = 0;

  Authorize authorize(Host h, List<String> keys, {bool ca = false}) {
    final a = backend.authorize(h, keys, ca: ca);
    _authorizing++;
    _report();
    var counted = true;
    late final StreamSubscription<void> sub;
    sub = a.changes.listen((_) {
      if (a.ok == null || !counted) return;
      counted = false;
      _authorizing--;
      _report();
      sub.cancel();
    });
    return a;
  }

  /// Every pinned key of [h] (a host may have several, one per type).
  List<Pin> pinsFor(Host h) {
    final t = '${h.address.toLowerCase()}:${h.port}';
    return [for (final p in pinList) if (p.token == t) p];
  }

  /// The desktop layout's way to open a host: in a tab, not a page.
  void Function(Host h)? openInTab;

  Future<void> load() async {
    hosts = await backend.loadHosts();
    pinList = await backend.pins();
    notifyListeners();
  }

  Future<void> refreshPins() async {
    pinList = await backend.pins();
    notifyListeners();
  }

  Future<void> save() async {
    await backend.saveHosts(hosts);
    notifyListeners();
  }

  Pin? pinFor(Host h) {
    final t = '${h.address.toLowerCase()}:${h.port}';
    for (final p in pinList) {
      if (p.token == t) return p;
    }
    return null;
  }

  List<Session> get live => [for (final s in sessions) if (s.exitCode == null) s];

  /// Sessions that ended (the host hung up, or they failed) and are kept
  /// to show how, until removed.
  List<Session> get ended => [for (final s in sessions) if (s.exitCode != null) s];

  /// Forgets every ended session.
  void clearEnded() {
    for (final s in ended) {
      s.close();
      sessions.remove(s);
      _numbers.remove(s);
    }
    _report();
    notifyListeners();
  }

  /// The live session for a host (the first, when several are open); for
  /// the local shell, the live local shell.
  Session? sessionFor(Host h) {
    final l = liveFor(h);
    return l.isEmpty ? null : l.first;
  }

  /// Every live session to [h], oldest first.
  List<Session> liveFor(Host h) => [for (final s in live) if (_of(s, h)) s];

  static bool _of(Session s, Host h) => identical(s.host, h) || (h.local && s.local);

  /// The host's live session, or a new one when it has none.
  Session open(Host h, int rows, int cols) => sessionFor(h) ?? openNew(h, rows, cols);

  /// A new session in place of the ended [s], at [rows] by [cols]: to
  /// the same shell, when only the link was lost and pylond kept it.
  Session again(Session s, int rows, int cols) {
    final k = s.resumable ? s.keptSession : null;
    final n = _numbers[s];
    end(s);
    final t = openNew(s.host, rows, cols, attach: k);
    // The same place in its host's list: "build-01 · 2" stays 2.
    if (n != null) _numbers[t] = n;
    return t;
  }

  // Each session's number among its host's, from 1, kept while it lives.
  final Map<Session, int> _numbers = {};

  /// [s]'s number among its host's sessions (1 for the first opened).
  int number(Session s) => _numbers[s] ?? 1;

  /// Whether [s]'s host has other sessions (live or ended), so that its
  /// number tells them apart.
  bool several(Session s) => sessions.any((t) => !identical(t, s) && _of(t, s.host));

  /// How [s] is named in lists and headers: the host's name, and its
  /// number when the host has several.
  String label(Session s) {
    final name = s.local ? 'Local shell' : s.host.name;
    return several(s) ? '$name · ${number(s)}' : name;
  }

  /// Always a new session (several to one host: the desktop's panes, or
  /// another shell on the phone); [attach] picks up a shell pylond kept.
  Session openNew(Host h, int rows, int cols, {int? attach}) {
    final s = h.local ? backend.openLocal(rows, cols, shareNet: localShareNet) : backend.open(h, rows, cols, attach: attach);
    final taken = {for (final t in sessions) if (_of(t, h)) number(t)};
    var n = 1;
    while (taken.contains(n)) {
      n++;
    }
    _numbers[s] = n;
    sessions.add(s);
    // Pages that list sessions show their title, status and how they
    // ended; a new screen alone (every keystroke's echo, every line of
    // output) is the terminal's own business and rebuilds nothing else.
    var seen = _seen(s);
    s.changes.listen((_) {
      final now = _seen(s);
      if (now == seen) return;
      seen = now;
      _report();
      notifyListeners();
    });
    _report();
    return s;
  }

  static (int?, String, String, AgentKeys, int, String) _seen(Session s) => (s.exitCode, s.title, s.status, s.agentKeys, s.linkState, s.linkNote);

  /// Ends a session and forgets it.
  void end(Session s) {
    s.close();
    sessions.remove(s);
    _numbers.remove(s);
    _report();
    notifyListeners();
  }

  // Android ends the network of an app that is not in front: the live
  // connections, counted, keep Pylon's foreground service up meanwhile.
  int _reported = 0;
  void _report() {
    final n = [for (final s in live) if (!s.local) s].length + _filesOpen + _authorizing;
    if (n == _reported) return;
    _reported = n;
    keepConnections(n);
  }
}

/// What the Files page's cut or copy marked: canonical paths on one host.
class FileClip {
  FileClip(this.host, this.cut, this.paths);
  final Host host;
  final bool cut;
  final List<Uint8List> paths;
}
