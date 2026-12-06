import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../backend/files.dart';
import '../backend/model.dart';
import '../backend/select.dart';
import 'app_lock.dart';
import 'extra_keys.dart';

/// Hosts, pins and live sessions, shared by every page.
class AppState extends ChangeNotifier {
  AppState(this.backend, {AppLock? lock}) : lock = lock ?? AppLock();
  final Backend backend;

  /// "Lock Pylon with the screen lock" (off unless turned on).
  final AppLock lock;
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

  /// The desktop layout's way to open a host: in a tab, not a page
  /// ([attach]: picking up a terminal pylond keeps).
  void Function(Host h, {int? attach})? openInTab;

  Future<void> load() async {
    hosts = await backend.loadHosts();
    _readPrefs(await backend.loadPrefs());
    pinList = await backend.pins();
    notifyListeners();
  }

  // ---- Preferences, and what is remembered between runs ----

  /// The extra-keys row under the terminal (ids from extraKeys).
  List<String> keysRow = List.of(defaultKeysRow);

  /// The terminal's font size on phones and tablets (pinch to change).
  double fontSize = 13;
  static const minFont = 8.0, maxFont = 28.0;

  /// Commands saved to send with a tap.
  List<Snippet> snippets = [];

  /// Notify, while Pylon is in the background, when a session ends or
  /// rings the bell.
  bool notify = true;

  /// Terminals pylond keeps that this app knows of (it saw them, or a
  /// listing named them), oldest first: what the Sessions page offers to
  /// pick up, also after Pylon was closed.
  List<KeptRef> kept = [];

  void _readPrefs(Map<String, dynamic> p) {
    final k = p['keys'];
    if (k is List) keysRow = [for (final x in k) if (x is String && extraKeyIds.contains(x)) x];
    final f = p['fontSize'];
    if (f is num) fontSize = f.toDouble().clamp(minFont, maxFont);
    final sn = p['snippets'];
    if (sn is List) snippets = [for (final x in sn) if (x is Map && x['text'] is String) Snippet.fromJson(x)];
    final n = p['notify'];
    if (n is bool) notify = n;
    final lk = p['lock'], la = p['lockAfter'];
    lock.restore(on: lk == true, afterSeconds: la is int ? la : 60);
    final kp = p['kept'];
    if (kp is List) {
      kept = [
        for (final x in kp)
          if (x is Map && x['host'] is String && x['id'] is int) KeptRef(x['host'] as String, x['id'] as int, title: x['title'] is String ? x['title'] as String : ''),
      ];
    }
  }

  Map<String, dynamic> _prefs() => {
        'keys': keysRow,
        'fontSize': fontSize,
        'snippets': [for (final x in snippets) x.toJson()],
        'notify': notify,
        'lock': lock.enabled,
        'lockAfter': lock.after.inSeconds,
        'kept': [for (final x in kept) x.toJson()],
      };

  Timer? _saveTimer;

  /// Saves the preferences; [soon]: once things settle (a pinch saves
  /// once, at its end, not at every step).
  void savePrefs({bool soon = false}) {
    _saveTimer?.cancel();
    if (!soon) {
      backend.savePrefs(_prefs());
      return;
    }
    _saveTimer = Timer(const Duration(milliseconds: 400), () => backend.savePrefs(_prefs()));
  }

  void setKeysRow(List<String> ids) {
    keysRow = ids;
    savePrefs();
    notifyListeners();
  }

  void setFontSize(double f) {
    final v = (f * 2).roundToDouble() / 2;
    final c = v.clamp(minFont, maxFont);
    if (c == fontSize) return;
    fontSize = c;
    savePrefs(soon: true);
    notifyListeners();
  }

  void setNotify(bool on) {
    notify = on;
    savePrefs();
    notifyListeners();
  }

  /// Turns the app lock on (once the principal passed the device's
  /// prompt) or off; whether it is now as asked.
  Future<bool> setLock(bool on) async {
    final ok = await lock.setEnabled(on);
    if (ok) savePrefs();
    notifyListeners();
    return ok;
  }

  void setLockAfter(Duration d) {
    lock.setAfter(d);
    savePrefs();
    notifyListeners();
  }

  void setSnippets(List<Snippet> list) {
    snippets = list;
    savePrefs();
    notifyListeners();
  }

  /// The saved commands offered on [h]: its own and those for every host.
  List<Snippet> snippetsFor(Host h) => [for (final x in snippets) if (x.host.isEmpty || (!h.local && x.host == h.token)) x];

  /// The host a remembered terminal is on, if it is still in the list.
  Host? hostOf(KeptRef r) {
    for (final h in hosts) {
      if (h.token == r.host) return h;
    }
    return null;
  }

  /// Remembered terminals that no live session here is showing.
  List<KeptRef> get keptIdle => [
        for (final r in kept)
          if (hostOf(r) != null && !live.any((s) => !s.local && s.keptSession == r.id && s.host.token == r.host)) r
      ];

  void _remember(Host h, int id, {String? title}) {
    final i = kept.indexWhere((r) => r.host == h.token && r.id == id);
    final r = KeptRef(h.token, id, title: title ?? (i >= 0 ? kept[i].title : ''));
    if (i >= 0) {
      kept[i] = r;
    } else {
      kept.add(r);
    }
    savePrefs();
  }

  /// Forgets a remembered terminal (it ended, or the principal said so).
  void forgetKept(KeptRef r) {
    kept.removeWhere((x) => x.host == r.host && x.id == r.id);
    savePrefs();
    notifyListeners();
  }

  /// What a listing of [h] found: pylond's word on what it keeps there
  /// replaces what was remembered of it.
  void keptListed(Host h, List<KeptItem> items) {
    kept = [
      for (final r in kept) if (r.host != h.token) r,
      for (final it in items) KeptRef(h.token, it.id, title: it.title),
    ];
    savePrefs();
    notifyListeners();
  }

  /// A new session that picks up the terminal pylond keeps as [id] on [h].
  Session pickUp(Host h, int id) => openNew(h, 24, 80, attach: id);

  // ---- Forwards ----

  /// Forwards running, by host.
  final Map<Host, Forwarding> forwarding = {};

  Forwarding startForwards(Host h) {
    stopForwards(h);
    final specs = [for (final f in h.forwards) ?ForwardSpec.parse(f)];
    final f = backend.forward(h, specs);
    forwarding[h] = f;
    f.changes.listen((_) {
      _report();
      notifyListeners();
    });
    _report();
    notifyListeners();
    return f;
  }

  void stopForwards(Host h) {
    final f = forwarding.remove(h);
    if (f == null) return;
    f.close();
    _report();
    notifyListeners();
  }

  // ---- Background ----

  /// Whether Pylon is in front; set from the app's lifecycle. Coming back
  /// to the front takes down the notifications it posted meanwhile.
  bool get foreground => _foreground;
  bool _foreground = true;
  set foreground(bool v) {
    if (v == _foreground) return;
    _foreground = v;
    if (v) {
      _rang.clear();
      clearSessionNotes();
    }
  }

  /// Posts a notification (the platform's; tests put their own).
  Future<void> Function(int id, String title, String text) notifier = notifySession;

  // Sessions that rang while in the background: one notification each.
  final Set<Session> _rang = {};
  final Map<Session, int> _noteIds = {};
  int _nextNote = 100;

  // A session ended or rang while Pylon is not in front: said in a
  // notification that names the host as the principal named it, never with
  // anything the host sent (its title or output).
  void _background(Session s, {required bool ended, required bool rang}) {
    if (_foreground || !notify) return;
    final id = _noteIds[s] ??= _nextNote++;
    if (ended) {
      notifier(
          id,
          label(s),
          s.resumable
              ? 'The connection was lost; the shell is kept on the host.'
              : s.lost
                  ? 'The connection was lost.'
                  : s.exitCode == 0
                  ? 'The session ended.'
                  : 'The session ended (${s.exitCode}).');
    } else if (rang && _rang.add(s)) {
      notifier(id, label(s), 'The bell rang.');
    }
  }

  Future<void> refreshPins() async {
    pinList = await backend.pins();
    notifyListeners();
  }

  Future<void> save() async {
    await backend.saveHosts(hosts);
    notifyListeners();
  }

  /// Whether a host by [h]'s name, or to its user, address and port, is
  /// in the list already.
  bool hasHost(Host h) => hosts.any((o) => o.name == h.name || o.token == h.token);

  /// Adds hosts from an import ([parseHostImport]), leaving out those the
  /// list has already ([hasHost]); how many it added. None is pinned:
  /// each still needs its key pinned from a source the principal trusts.
  Future<int> importHosts(List<Host> list) async {
    var n = 0;
    for (final h in list) {
      if (hasHost(h)) continue;
      hosts.add(h);
      n++;
    }
    if (n > 0) await save();
    return n;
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
      _noteIds.remove(s);
      _rang.remove(s);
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
    // The host's "Run on connect", typed into a new shell once: the
    // session holds what is typed until the core says the terminal is
    // ready, and the shell reads it at its prompt. Not into a shell pylond
    // kept (it ran there already), nor the local shell.
    if (!h.local && attach == null) {
      final b = h.startupBytes;
      if (b != null) s.input(b);
    }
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
    var bells = s.bells;
    var keptId = s.keptSession;
    s.changes.listen((_) {
      if (s.bells != bells) {
        bells = s.bells;
        if (s.exitCode == null) _background(s, ended: false, rang: true);
      }
      final ours = sessions.contains(s);
      final k0 = s.keptSession;
      if (k0 != keptId) {
        keptId = k0;
        if (k0 != null && !s.local && ours) _remember(s.host, k0);
        // Asked to pick up a terminal that is gone (its shell ended, or
        // pylond restarted): the core started a new one instead.
        if (k0 != null && attach != null && k0 != attach) kept.removeWhere((r) => r.host == s.host.token && r.id == attach);
      }
      final now = _seen(s);
      if (now == seen) return;
      final endedNow = seen.$1 == null && now.$1 != null;
      seen = now;
      if (endedNow && ours) {
        // The shell itself ended (not the link): pylond keeps nothing.
        final k = s.keptSession;
        if (k != null && !s.local && s.linkState != linkGone) {
          kept.removeWhere((r) => r.host == s.host.token && r.id == k);
          savePrefs();
        }
        _background(s, ended: true, rang: false);
      }
      _report();
      notifyListeners();
    });
    _report();
    return s;
  }

  static (int?, String, String, AgentKeys, int, String) _seen(Session s) => (s.exitCode, s.title, s.status, s.agentKeys, s.linkState, s.linkNote);

  /// Ends a session and forgets it. A live Pylon session's shell stays
  /// with pylond, and is remembered to pick up later.
  void end(Session s) {
    final k = s.keptSession;
    if (s.exitCode == null && k != null && !s.local) _remember(s.host, k, title: s.title);
    s.close();
    sessions.remove(s);
    _numbers.remove(s);
    _noteIds.remove(s);
    _rang.remove(s);
    _report();
    notifyListeners();
  }

  // Android ends the network of an app that is not in front: the live
  // connections, counted, keep Pylon's foreground service up meanwhile.
  int _reported = 0;
  void _report() {
    final n = [for (final s in live) if (!s.local) s].length + _filesOpen + _authorizing + [for (final f in forwarding.values) if (f.exitCode == null) f].length;
    if (n == _reported) return;
    _reported = n;
    keepConnections(n);
  }
}

/// A terminal pylond keeps on the host filed under [host] ([Host.token]),
/// as pylond numbers it; [title] is the host's word, shown escaped.
class KeptRef {
  KeptRef(this.host, this.id, {this.title = ''});
  final String host;
  final int id;
  final String title;
  Map<String, Object> toJson() => {'host': host, 'id': id, if (title.isNotEmpty) 'title': title};
}

/// A command saved to send with a tap: on every host ([host] empty) or on
/// one ([Host.token]); [run] ends it with Enter.
class Snippet {
  Snippet({required this.name, required this.text, this.host = '', this.run = true});
  final String name, text, host;
  final bool run;

  static Snippet fromJson(Map j) {
    String str(String k) => j[k] is String ? j[k] as String : '';
    return Snippet(name: str('name'), text: str('text'), host: str('host'), run: j['run'] is bool ? j['run'] as bool : true);
  }
  Map<String, Object> toJson() => {'name': name, 'text': text, if (host.isNotEmpty) 'host': host, 'run': run};

  /// What a tap sends: the text with line breaks as Enter, and Enter at
  /// the end when [run].
  List<int> get bytes => utf8.encode(text.replaceAll('\r\n', '\r').replaceAll('\n', '\r') + (run && !text.endsWith('\n') ? '\r' : ''));
}

/// What the Files page's cut or copy marked: canonical paths on one host.
class FileClip {
  FileClip(this.host, this.cut, this.paths);
  final Host host;
  final bool cut;
  final List<Uint8List> paths;
}
