import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../term/screen.dart';
import 'access.dart';
import 'files.dart';
import 'frames.dart';
import 'model.dart';

/// Whether this build pushes pylond without its release check (SPEC 8.2):
/// only a developer build, `--dart-define=PYLON_UNVERIFIED_PYLOND=true`.
/// Otherwise pylon refuses a pylond that is not a signed, logged release
/// at least as new as the newest it has accepted.
const unverifiedPylond = bool.fromEnvironment('PYLON_UNVERIFIED_PYLOND');

/// The connection side of one terminal, framed both ways (type (1) |
/// length (4) | payload): `pylon --app` for a host, `pylon-local` for the
/// local shell, or (Android) the local shell in Pylon's isolated service.
/// From it: 1 the host's (or shell's) output, 3 an agent request, 4 ready,
/// 5 the exit status (1 byte); to it: 1 keys, 2 a size, 3 agent replies.
abstract class Conduit {
  Stream<List<int>> get output;

  /// Text from the core for the principal (prompts, refusals).
  Stream<String> get messages;
  void add(List<int> frame);
  Future<int> get exitCode;

  /// Ends it: its input is closed (a confined process that outlived its
  /// parent sees end of input and hangs up) and it is killed.
  void close();
}

/// Whether an agent request from the core (length (4) | type | body) is
/// one the core makes: the key list (11), a signature (13), or the
/// session-bind extension (27). Anything else is answered with a failure
/// without reaching the agent, so nothing on the core's output can ask
/// Symbolon to add, remove or lock keys.
bool agentRequestAllowed(List<int> req) {
  if (req.length < 5) return false;
  // One message, exactly: its length is all of the rest.
  if (((req[0] << 24) | (req[1] << 16) | (req[2] << 8) | req[3]) != req.length - 4) return false;
  final t = req[4];
  if (t == 11 || t == 13) return true;
  if (t != 27 || req.length < 9) return false;
  const name = 'session-bind@openssh.com';
  final n = (req[5] << 24) | (req[6] << 16) | (req[7] << 8) | req[8];
  return n == name.length && req.length >= 9 + n && String.fromCharCodes(req.sublist(9, 9 + n)) == name;
}

/// The last [max] characters of [s] (from a line's start when one is
/// near): what the core and the host wrote on standard error is shown,
/// and a host writing without end must not grow it without end.
String keepTail(String s, {int max = 16384}) {
  if (s.length <= max) return s;
  final t = s.substring(s.length - max);
  final nl = t.indexOf('\n');
  return '…\n${nl >= 0 && nl < 1024 ? t.substring(nl + 1) : t}';
}

/// Writes [text] to [path] whole, readable by this user only (0600): into
/// a temporary file beside it, made owner-only while still empty, then
/// renamed over [path]. The host list and the preferences (saved commands
/// among them, which may hold a secret however much the app warns) are
/// never readable by another user, not even for a moment, and an earlier
/// file with looser permissions is replaced, not rewritten in place.
/// dart:io cannot set permissions, so chmod does; when it fails nothing is
/// written.
Future<void> writePrivate(String path, String text) async {
  final tmp = File('$path.tmp');
  // A temporary file left by a write that never finished: its permissions
  // are not known, so it goes and a new one is made.
  if (await tmp.exists()) await tmp.delete();
  await tmp.create(exclusive: true);
  if (!Platform.isWindows) {
    final r = await Process.run('chmod', ['600', tmp.path]);
    if (r.exitCode != 0) {
      await tmp.delete();
      throw FileSystemException('cannot make it readable by this user only: ${r.stderr}'.trim(), tmp.path);
    }
  }
  await tmp.writeAsString(text, flush: true);
  await tmp.rename(path);
}

class ProcessConduit implements Conduit {
  ProcessConduit(this.p) {
    // An ended process's input takes nothing more.
    p.exitCode.then((_) => _ended = true);
  }
  final Process p;
  bool _closed = false, _ended = false;

  @override
  Stream<List<int>> get output => p.stdout;
  @override
  Stream<String> get messages => p.stderr.transform(utf8.decoder);
  @override
  void add(List<int> frame) {
    if (_closed || _ended) return;
    try {
      p.stdin.add(frame);
    } on StateError {
      _ended = true;
    }
  }

  @override
  Future<int> get exitCode => p.exitCode;
  @override
  void close() {
    if (_closed) return;
    _closed = true;
    p.stdin.close().catchError((_) {});
    p.kill();
  }
}

/// The real backend: the Resid core as processes. Per terminal, `pylon
/// --app` holds the connection (keys from the agent at SSH_AUTH_SOCK,
/// Symbolon's) and `pylon-term` (confined) turns the host's output into
/// screens. This app only relays bytes between them and draws screens.
class ProcessBackend implements Backend {
  /// A desktop layout: `pylon`, `pylon-term`, `pylon-local` and `pylond`
  /// side by side.
  ProcessBackend(String binDir, this.home)
      : pylonPath = '$binDir/pylon',
        termPath = '$binDir/pylon-term',
        pylondPath = '$binDir/pylond',
        localPath = '$binDir/pylon-local',
        localConduit = null,
        termConduit = null,
        resolvConf = null;

  /// Explicit paths (Android: the native library directory for the core,
  /// a directory of pylond builds per machine type, and the local shell
  /// through the isolated service, [localConduit]).
  ProcessBackend.at(this.pylonPath, this.termPath, this.pylondPath, this.home, {this.agent, this.agentClose, this.localPath, this.localConduit, this.termConduit, this.resolvConf});

  /// Where the core's agent requests go when it has no SSH_AUTH_SOCK
  /// (Android: Symbolon's agent service, SPEC 7.3). Gets a session's
  /// connection number and one agent-protocol message, and returns the
  /// reply message, or null when there is no agent.
  Future<Uint8List?> Function(int conn, Uint8List request)? agent;

  /// Ends a session's agent connection.
  void Function(int conn)? agentClose;

  /// Starts a terminal emulator elsewhere than in a child process
  /// (Android: in the isolated TermService, SPEC 12; phones have no
  /// Landlock for pylon-term to confine itself with).
  final Future<Conduit> Function(int rows, int cols)? termConduit;

  /// The network's DNS servers and search domains as resolv.conf text, for
  /// a system without /etc/resolv.conf (Android), asked at each start since
  /// the network changes: the core looks names up itself, through
  /// RESID_RESOLV_CONF. Empty or null: the core reads /etc/resolv.conf.
  final Future<String?> Function()? resolvConf;

  int _conns = 0;

  final String pylonPath, termPath;

  /// A pylond binary, or a directory of pylond-x86_64 / pylond-aarch64,
  /// with the signed release beside them (pylond.release, pylond.proof).
  final String pylondPath;

  /// `pylon-local` (Linux): the confined local shell, SPEC 13.
  final String? localPath;

  /// Starts a local shell elsewhere than in a child process (Android: in
  /// the isolated service, under a UID of its own).
  final Future<Conduit> Function(int rows, int cols)? localConduit;

  /// PYLON_HOME: pins, CAs, pin history, and this app's host list.
  final String home;

  String get _pylon => pylonPath;
  String get _hostsFile => '$home/app_hosts.json';
  String get _prefsFile => '$home/app_prefs.json';
  Future<Map<String, String>> _env() async {
    final conf = await resolvConf?.call();
    return {
      'PYLON_HOME': home,
      if (agent != null) 'PYLON_AGENT': 'app',
      if (conf != null && conf.isNotEmpty) 'RESID_RESOLV_CONF': conf,
    };
  }

  /// pylon-local's environment: nothing of the app's but what it needs
  /// to find the local home and to refuse a layout that would put
  /// Pylon's files or the agent's socket in it. It hands the shell none
  /// of it (env -i).
  Map<String, String> get _localEnv {
    final e = Platform.environment;
    return {
      for (final k in ['HOME', 'SHELL', 'LANG', 'USER', 'SSH_AUTH_SOCK'])
        if (e[k] != null) k: e[k]!,
      'PYLON_HOME': home,
      'PATH': '/usr/bin:/bin',
    };
  }

  @override
  bool get demo => false;

  @override
  bool get hasLocalShell => localConduit != null || (localPath != null && File(localPath!).existsSync());

  @override
  Future<List<Host>> loadHosts() async {
    final f = File(_hostsFile);
    if (!await f.exists()) return [];
    final j = jsonDecode(await f.readAsString());
    return [for (final h in (j as List)) Host.fromJson(h as Map<String, dynamic>)];
  }

  @override
  Future<void> saveHosts(List<Host> hosts) async {
    await Directory(home).create(recursive: true);
    await writePrivate(_hostsFile, jsonEncode([for (final h in hosts) h.toJson()]));
  }

  @override
  Future<List<Pin>> pins() async {
    final r = await Process.run(_pylon, ['pins'], environment: await _env());
    final out = <Pin>[];
    for (final l in (r.stdout as String).split('\n')) {
      final f = l.split(' ');
      if (f.length >= 3) out.add(Pin(f[0], f[1], f[2], f.length > 3 ? f[3] : '', f.length > 4 ? f[4] : ''));
    }
    return out;
  }

  @override
  Future<Outcome> pin(Host h, String fingerprint) async {
    final r = await Process.run(_pylon, ['pin', '-p', '${h.port}', h.address, fingerprint], environment: await _env());
    return Outcome(r.exitCode == 0, '${r.stdout}${r.stderr}'.trim());
  }

  @override
  Future<Outcome> trustCa(String pattern, String key) async {
    final r = await Process.run(_pylon, ['ca', pattern, key], environment: await _env());
    return Outcome(r.exitCode == 0, '${r.stdout}${r.stderr}'.trim());
  }

  @override
  Session open(Host h, int rows, int cols, {int? attach}) => ProcSession(this, h, rows, cols, () async {
        final args = [
          '--app', '-p', '${h.port}', if (h.jump.isNotEmpty) ...['-J', h.jump],
          if (h.mode == Mode.pylon) ...[if (unverifiedPylond) '--pylond-unverified', '--pylond', pylondPath, if (attach != null) ...['--session', '$attach']],
          h.target,
        ];
        return ProcessConduit(await Process.start(pylonPath, args, environment: await _env()));
      });

  @override
  FileSession openFiles(Host h) => ProcFiles(this, h);

  // The arguments every connection to [h] starts with, the Pylon
  // protocol's for a Pylon host.
  List<String> _base(Host h) => [
        '--app', '-p', '${h.port}', if (h.jump.isNotEmpty) ...['-J', h.jump],
        if (h.mode == Mode.pylon) ...[if (unverifiedPylond) '--pylond-unverified', '--pylond', pylondPath],
      ];

  @override
  KeptListing listKept(Host h) => ProcKept(this, h, [..._base(h), '--sessions', h.target]);

  @override
  Forwarding forward(Host h, List<ForwardSpec> specs) => ProcForwarding(this, h, specs, [..._base(h), '-N', for (final f in specs) ...['-${f.kind}', f.spec], h.target]);

  @override
  Future<Map<String, dynamic>> loadPrefs() async {
    try {
      final f = File(_prefsFile);
      if (!await f.exists()) return {};
      final j = jsonDecode(await f.readAsString());
      return j is Map<String, dynamic> ? j : {};
    } catch (_) {
      return {};
    }
  }

  // Saves one at a time, each whole: a later one never interleaves with
  // an earlier one's write.
  Future<void> _saving = Future.value();

  @override
  Future<void> savePrefs(Map<String, dynamic> prefs) {
    final text = jsonEncode(prefs);
    return _saving = _saving.then((_) async {
      try {
        await Directory(home).create(recursive: true);
        await writePrivate(_prefsFile, text);
      } catch (_) {
        // Not saved this time; the next change saves again.
      }
    });
  }

  @override
  Authorize authorize(Host h, List<String> keys, {bool ca = false}) => ProcAuthorize(this, h, keys, ca: ca);

  @override
  Session openLocal(int rows, int cols, {bool shareNet = false}) => ProcSession(this, Host.local(), rows, cols, () async {
        final lc = localConduit;
        if (lc != null) return lc(rows, cols);
        final p = localPath;
        if (p == null) throw StateError('no local shell on this device');
        return ProcessConduit(await Process.start(p, [if (shareNet) '--share-net', '$rows', '$cols'], environment: _localEnv, includeParentEnvironment: false));
      });
}

/// One terminal: a [Conduit] for the connection (or the local shell) and
/// `pylon-term`, the confined emulator, for its screens.
class ProcSession extends Session {
  ProcSession(this.b, Host h, int rows, int cols, this._connect) : super(h) {
    screen = Screen.blank(rows, cols);
    _start(rows, cols);
  }

  final ProcessBackend b;
  final Future<Conduit> Function() _connect;
  Conduit? _conn;
  // The emulator: a child process, or the isolated service on Android.
  Conduit? _term;
  bool _closed = false;

  // Until the core says the terminal is ready (frame 4) it reads nothing
  // but agent replies: keys and sizes wait here.
  bool _ready = false;
  late final int _agentConn = ++b._conns;
  final List<Uint8List> _held = [];

  // The exit status the conduit reported (frame 5), which wins over its
  // process's: a launcher that confined itself loses its own.
  int? _reported;

  void _toConn(Uint8List f) {
    if (_ready) {
      _conn?.add(f);
    } else {
      _held.add(f);
    }
  }

  final _fromConn = FrameReader(), _fromTerm = FrameReader();

  Future<void> _start(int rows, int cols) async {
    status = local ? 'Starting the local shell…' : 'Connecting…';
    changed();
    try {
      final tc = b.termConduit;
      _term = tc != null ? await tc(rows, cols) : ProcessConduit(await Process.start(b.termPath, ['$rows', '$cols']));
      _conn = await _connect();
    } catch (e) {
      status = local ? 'Cannot start the local shell: $e' : 'Cannot start the Pylon core: $e';
      // `this.`: a bare exitCode here is dart:io's (this process's status).
      this.exitCode = 255;
      _term?.close();
      changed();
      return;
    }
    if (_closed) {
      _conn?.close();
      _term?.close();
      return;
    }
    _term!.output.listen(_onTerm);
    scrollback.request = (from, count) => _term?.add(frame(3, [(from >> 24) & 255, (from >> 16) & 255, (from >> 8) & 255, from & 255, (count >> 8) & 255, count & 255]));
    // The emulator ending before the session (it refused to run, or failed)
    // ends the session: there is nothing to draw its output with.
    final termSaid = StringBuffer();
    _term!.messages.listen(termSaid.write);
    _term!.exitCode.then((c) {
      if (this.exitCode != null || _closed) return;
      final why = termSaid.toString().trim();
      status = 'The terminal emulator stopped${why.isEmpty ? ' ($c)' : ': $why'}';
      this.exitCode = 255;
      _conn?.close();
      changed();
    });
    _conn!.output.listen((d) {
      for (final (t, p) in _fromConn.add(d)) {
        if (t == 1) {
          _term?.add(frame(1, p));
        } else if (t == 3 && !local) {
          _agentRequest(Uint8List.fromList(p));
        } else if (t == 4 && !_ready) {
          _ready = true;
          for (final f in _held) {
            _conn?.add(f);
          }
          _held.clear();
        } else if (t == 5 && p.length == 1) {
          _reported = p[0];
        } else if (t == 6 && p.isNotEmpty) {
          _onLink(p[0], utf8.decode(p.sublist(1), allowMalformed: true));
        } else if (t == 10 && p.length == 4) {
          keptSession = (p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3];
        } else if (t == 11) {
          refusal = utf8.decode(p, allowMalformed: true);
          changed();
        }
      }
    });
    // The core's own messages (prompts, refusals) are text for the
    // principal; shown escaped, never interpreted.
    _conn!.messages.listen((s) {
      status = keepTail((_starting ? '' : status) + s);
      changed();
    });
    _conn!.exitCode.then((c) {
      this.exitCode = _reported ?? c;
      _term?.close();
      changed();
    });
    resize(rows, cols);
  }

  bool get _starting => status.startsWith('Connecting') || status.startsWith('Starting');

  // "Reconnected after …" stays a few seconds, then goes.
  Timer? _linkNoteTimer;

  // Frame 6 (SPEC 9.8): the link's state and what the core says of it.
  // The Pylon protocol's link, or (state 2 only) an SSH connection whose
  // keepalives went unanswered. Gone, the note is kept: the core exits
  // next, and the ended session's card says why with it (once: not when
  // the core's message in the status says it already).
  void _onLink(int state, String note) {
    _linkNoteTimer?.cancel();
    linkState = state;
    linkNote = note;
    if (state == linkConnected && note.isNotEmpty) {
      _linkNoteTimer = Timer(const Duration(seconds: 6), () {
        if (linkState != linkConnected) return;
        linkNote = '';
        changed();
      });
    }
    changed();
  }

  Future<void> _agentRequest(Uint8List req) async {
    final a = agentRequestAllowed(req) ? b.agent : null;
    // No agent: an empty failure message (SSH_AGENT_FAILURE).
    final reply = a == null ? null : await a(_agentConn, req);
    // A request for the agent's keys (11): an empty answer (12, count 0)
    // or none at all is something the principal fixes in Symbolon.
    if (a != null && req.length >= 5 && req[4] == 11) {
      agentKeys = keysIn(reply);
      changed();
    }
    _conn?.add(frame(3, reply ?? Uint8List.fromList([0, 0, 0, 1, 5])));
  }

  void _onTerm(List<int> d) {
    // Each screen frame is a whole screen: of several that arrived
    // together only the last is decoded.
    Uint8List? last;
    for (final (t, p) in _fromTerm.add(d)) {
      if (t == 1) {
        last = p;
      } else if (t == 2) {
        _toConn(frame(1, p)); // fixed-format replies go back to the host
      } else if (t == 3) {
        title = String.fromCharCodes(p);
      } else if (t == 4) {
        clipboardRequests.add(Uint8List.fromList(p));
      } else if (t == 5) {
        bells++;
      } else if (t == 6) {
        scrollback.take(Uint8List.fromList(p));
      }
    }
    final s = last == null ? null : Screen.decode(last);
    if (s != null) {
      screen = s;
      if (_starting) status = '';
    }
    changed();
  }

  @override
  void input(List<int> bytes) => _toConn(frame(1, bytes));

  @override
  void resize(int rows, int cols) {
    // An ended session's emulator input is closed; the view still lays out.
    if (this.exitCode != null || _closed) return;
    final p = [(rows >> 8) & 255, rows & 255, (cols >> 8) & 255, cols & 255];
    _toConn(frame(2, p));
    _term?.add(frame(2, p));
  }

  @override
  void close() {
    _closed = true;
    _linkNoteTimer?.cancel();
    if (!local) b.agentClose?.call(_agentConn);
    _conn?.close();
    _term?.close();
  }
}

/// What an agent's reply to a key request says: some keys, none, or (no
/// reply, or the failure message) that the agent could not be reached.
AgentKeys keysIn(Uint8List? reply) {
  if (reply == null || reply.length < 9 || reply[4] != 12) return AgentKeys.unreachable;
  final n = (reply[5] << 24) | (reply[6] << 16) | (reply[7] << 8) | reply[8];
  return n == 0 ? AgentKeys.none : AgentKeys.some;
}

/// A file browser's session: `pylon sftp --app` (cli/sftp_shell.resid),
/// framed both ways. From it: 3 an agent request, 4 ready (the login
/// directory), 8 an answer (0 | result, or 1 | message), 9 a downloaded
/// file's bytes; to it: 3 agent replies, 8 requests, 9 an uploaded file's
/// bytes (an empty frame ends the file).
class ProcFiles extends FileSession {
  ProcFiles(this.b, Host h) : super(h) {
    _start();
  }

  final ProcessBackend b;
  ProcessConduit? _conn;
  late final int _agentConn = ++b._conns;
  final _reader = FrameReader();
  final _ready = Completer<Uint8List>();
  bool _closed = false;

  // Requests wait their turn: the core answers one at a time.
  Future<void> _tail = Future.value();
  Completer<Uint8List>? _answer;
  Future<void> Function(Uint8List)? _sink;
  Future<void> _sinking = Future.value();

  @override
  Future<Uint8List> get ready => _ready.future;

  Future<void> _start() async {
    status = 'Connecting…';
    changed();
    try {
      final args = ['sftp', '--app', '-p', '${host.port}', if (host.jump.isNotEmpty) ...['-J', host.jump], host.target];
      _conn = ProcessConduit(await Process.start(b.pylonPath, args, environment: await b._env()));
    } catch (e) {
      _end('Cannot start the Pylon core: $e');
      return;
    }
    if (_closed) {
      _conn?.close();
      return;
    }
    _conn!.output.listen(_onFrames);
    _conn!.messages.listen((m) {
      status = keepTail((status.startsWith('Connecting') ? '' : status) + m);
      changed();
    });
    _conn!.exitCode.then((c) => _end(status.trim().isEmpty ? 'The connection closed ($c)' : status.trim()));
  }

  void _end(String why) {
    if (ended) return;
    ended = true;
    status = why;
    if (!_ready.isCompleted) _ready.completeError(FileError(why));
    _answer?.completeError(FileError(why));
    _answer = null;
    changed();
  }

  void _onFrames(List<int> d) {
    for (final (t, p) in _reader.add(d)) {
      if (t == 3) {
        _agentRequest(Uint8List.fromList(p));
      } else if (t == 4 && !_ready.isCompleted) {
        status = '';
        _ready.complete(Uint8List.fromList(p));
        changed();
      } else if (t == 9) {
        final sink = _sink;
        final chunk = Uint8List.fromList(p);
        if (sink != null) _sinking = _sinking.then((_) => sink(chunk));
      } else if (t == 8) {
        final a = _answer;
        _answer = null;
        a?.complete(Uint8List.fromList(p));
      } else if (t == 11) {
        refusal = utf8.decode(p, allowMalformed: true);
        changed();
      }
    }
  }

  Future<void> _agentRequest(Uint8List req) async {
    final a = agentRequestAllowed(req) ? b.agent : null;
    final reply = a == null ? null : await a(_agentConn, req);
    if (a != null && req.length >= 5 && req[4] == 11 && keysIn(reply) != AgentKeys.some) {
      status = keysIn(reply) == AgentKeys.none ? 'Symbolon offered no keys.' : 'Pylon cannot reach Symbolon.';
      changed();
    }
    _conn?.add(frame(3, reply ?? Uint8List.fromList([0, 0, 0, 1, 5])));
  }

  // One request: sent when the ones before it are answered; [body] (an
  // upload) runs after the request is sent.
  Future<Uint8List> _call(int op, List<List<int>> args, {Future<void> Function()? body, Future<void> Function(Uint8List)? sink}) {
    final out = Completer<Uint8List>();
    _tail = _tail.then((_) async {
      try {
        if (ended) throw FileError(status);
        await ready;
        final answer = Completer<Uint8List>();
        _answer = answer;
        _sink = sink;
        _sinking = Future.value();
        _conn!.add(frame(8, request(op, args)));
        if (body != null) await body();
        final r = await answer.future;
        await _sinking;
        if (r.isEmpty || r[0] != 0) throw FileError(r.isEmpty ? 'an empty answer' : utf8.decode(r.sublist(1), allowMalformed: true));
        out.complete(Uint8List.sublistView(r, 1));
      } catch (e) {
        out.completeError(e is FileError ? e : FileError('$e'));
      } finally {
        _sink = null;
      }
    });
    return out.future;
  }

  @override
  Future<List<RemoteEntry>> list(Uint8List dir) async => parseList(await _call(1, [dir]));
  @override
  Future<Uint8List> realPath(Uint8List path) => _call(2, [path]);
  @override
  Future<void> makeDir(Uint8List path) => _call(3, [path]);
  @override
  Future<TreeDone> remove(Uint8List path) async => parseDone(await _call(4, [path]));
  @override
  Future<void> move(Uint8List from, Uint8List to) => _call(5, [from, to]);
  @override
  Future<TreeDone> copy(Uint8List from, Uint8List to) async => parseDone(await _call(6, [from, to]));
  @override
  Future<RemoteEntry?> stat(Uint8List path) async => parseStat(path, await _call(9, [path]));
  @override
  Future<Uint8List> freeName(Uint8List dir, Uint8List name) => _call(10, [dir, name]);

  @override
  Future<int> download(Uint8List path, Future<void> Function(Uint8List chunk) sink) async => parseCount(await _call(7, [path], sink: sink));

  @override
  Future<int> upload(Uint8List path, Future<Uint8List?> Function() source, {bool replace = false}) async {
    final r = await _call(8, [path, [replace ? 1 : 0]], body: () async {
      // Every chunk goes, then the empty frame: the core reads the whole
      // file even when it refused it (and then says why).
      while (!ended) {
        Uint8List? c;
        try {
          c = await source();
        } catch (e) {
          // The local file failed mid-way: the session ends rather than
          // finish a partial file as if it were whole.
          close();
          throw FileError('Cannot read the local file: $e');
        }
        if (c == null || c.isEmpty) break;
        for (var i = 0; i < c.length; i += 65536) {
          _conn?.add(frame(9, Uint8List.sublistView(c, i, i + 65536 < c.length ? i + 65536 : c.length)));
        }
        await _conn?.p.stdin.flush().catchError((_) {});
      }
      _conn?.add(frame(9, const []));
    });
    return parseCount(r);
  }

  @override
  void close() {
    _closed = true;
    b.agentClose?.call(_agentConn);
    _conn?.close();
    _end('Closed');
  }
}

/// `pylon authorize --app`, framed both ways: from it, 1 report lines
/// (UTF-8, newline-separated) and 3 agent requests (Symbolon's consent
/// sheet comes up as for a terminal); to it, 3 agent replies. Why it
/// failed comes as text on its error output.
class ProcAuthorize extends Authorize {
  ProcAuthorize(this.b, super.host, super.keys, {super.ca}) {
    _start();
  }

  final ProcessBackend b;
  ProcessConduit? _conn;
  late final int _agentConn = ++b._conns;
  final _reader = FrameReader();
  final _text = BytesBuilder();
  int? _reported;
  bool _closed = false;

  Future<void> _start() async {
    try {
      final args = ['authorize', '--app', '-p', '${host.port}', if (host.jump.isNotEmpty) ...['-J', host.jump], if (ca) '--ca', host.target, ...keys];
      _conn = ProcessConduit(await Process.start(b.pylonPath, args, environment: await b._env()));
    } catch (e) {
      _end(255, 'Cannot start the Pylon core: $e');
      return;
    }
    if (_closed) {
      _conn?.close();
      return;
    }
    _conn!.output.listen(_onFrames);
    _conn!.messages.listen((m) {
      messages = keepTail(messages + m);
      changed();
    });
    _conn!.exitCode.then((c) => _end(_reported ?? c, null));
  }

  void _onFrames(List<int> d) {
    for (final (t, p) in _reader.add(d)) {
      if (t == 1) {
        _text.add(p);
        _report(false);
      } else if (t == 3) {
        _agentRequest(Uint8List.fromList(p));
      } else if (t == 5 && p.length == 1) {
        _reported = p[0];
      } else if (t == 11) {
        refusal = utf8.decode(p, allowMalformed: true);
        changed();
      }
    }
  }

  // The report's whole lines so far; at the end, the rest too.
  void _report(bool all) {
    final got = _text.takeBytes();
    final cut = all ? got.length : got.lastIndexOf(10) + 1;
    for (final l in utf8.decode(got.sublist(0, cut), allowMalformed: true).split('\n')) {
      if (l.trim().isNotEmpty) lines.add(parseReportLine(l));
    }
    _text.add(got.sublist(cut));
    changed();
  }

  Future<void> _agentRequest(Uint8List req) async {
    final a = agentRequestAllowed(req) ? b.agent : null;
    final reply = a == null ? null : await a(_agentConn, req);
    if (a != null && req.length >= 5 && req[4] == 11 && keysIn(reply) != AgentKeys.some) {
      agentNote = keysIn(reply) == AgentKeys.none ? 'Symbolon offered no keys.' : 'Pylon cannot reach Symbolon.';
      changed();
    }
    _conn?.add(frame(3, reply ?? Uint8List.fromList([0, 0, 0, 1, 5])));
  }

  void _end(int code, String? why) {
    if (ok != null) return;
    _report(true);
    if (why != null) messages += why;
    ok = code == 0;
    if (code != 0 && messages.trim().isEmpty) messages = 'pylon authorize stopped ($code)';
    b.agentClose?.call(_agentConn);
    changed();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _conn?.close();
    _end(255, 'Stopped.');
  }
}

/// A run of the core that logs in through the agent and reports in frames
/// (`pylon --app --sessions`, `pylon --app -N ...`): agent requests (3)
/// answered as for a terminal, a refusal of the keys (11), and the rest
/// left to [onFrame]; its error output to [onText].
class _CoreRun {
  _CoreRun(this.b, this.args, {required this.onFrame, required this.onText, required this.onExit, this.onKeys}) {
    _start();
  }

  final ProcessBackend b;
  final List<String> args;
  final void Function(int type, Uint8List payload) onFrame;
  final void Function(String text) onText;
  final void Function(int code) onExit;
  final void Function(AgentKeys keys)? onKeys;
  ProcessConduit? _conn;
  late final int _agentConn = ++b._conns;
  final _reader = FrameReader();
  bool _closed = false;

  Future<void> _start() async {
    try {
      _conn = ProcessConduit(await Process.start(b.pylonPath, args, environment: await b._env()));
    } catch (e) {
      onText('Cannot start the Pylon core: $e');
      onExit(255);
      return;
    }
    if (_closed) {
      _conn?.close();
      return;
    }
    _conn!.output.listen((d) {
      for (final (t, p) in _reader.add(d)) {
        if (t == 3) {
          _agentRequest(Uint8List.fromList(p));
        } else {
          onFrame(t, Uint8List.fromList(p));
        }
      }
    });
    _conn!.messages.listen(onText);
    _conn!.exitCode.then((c) {
      b.agentClose?.call(_agentConn);
      onExit(c);
    });
  }

  Future<void> _agentRequest(Uint8List req) async {
    final a = agentRequestAllowed(req) ? b.agent : null;
    final reply = a == null ? null : await a(_agentConn, req);
    if (a != null && req.length >= 5 && req[4] == 11) onKeys?.call(keysIn(reply));
    _conn?.add(frame(3, reply ?? Uint8List.fromList([0, 0, 0, 1, 5])));
  }

  void close() {
    _closed = true;
    b.agentClose?.call(_agentConn);
    _conn?.close();
  }
}

/// `pylon --app --sessions`: one frame 12 with the list (SPEC 10.3).
class ProcKept extends KeptListing {
  ProcKept(ProcessBackend b, Host h, List<String> args) : super(h) {
    _run = _CoreRun(b, args, onFrame: (t, p) {
      if (t == 12) {
        items = parseKept(p);
        changed();
      } else if (t == 11) {
        refusal = utf8.decode(p, allowMalformed: true);
        changed();
      }
    }, onText: (m) {
      messages = keepTail(messages + m);
      changed();
    }, onExit: (c) {
      if (ok != null) return;
      ok = c == 0 && items != null;
      if (!ok! && messages.trim().isEmpty) messages = items == null && c == 0 ? 'pylond sent no list' : 'pylon stopped ($c)';
      changed();
    }, onKeys: (k) {
      if (k == AgentKeys.some) return;
      messages = keepTail(messages + (k == AgentKeys.none ? 'Symbolon offered no keys.\n' : 'Pylon cannot reach Symbolon.\n'));
      changed();
    });
  }

  late final _CoreRun _run;

  @override
  void close() {
    _run.close();
    if (ok != null) return;
    ok = false;
    messages = keepTail('${messages}Stopped.');
    changed();
  }
}

/// `pylon --app -N -L/-D/-R ...`: what it announced as each forward
/// opened, kept apart from its other messages.
class ProcForwarding extends Forwarding {
  ProcForwarding(ProcessBackend b, Host h, List<ForwardSpec> specs, List<String> args) : super(h, specs) {
    status = 'Connecting…';
    _run = _CoreRun(b, args, onFrame: (t, p) {
      if (t == 11) {
        refusal = utf8.decode(p, allowMalformed: true);
        changed();
      }
    }, onText: (m) {
      _text = keepTail(_text + m);
      final cut = _text.lastIndexOf('\n') + 1;
      for (final l in _text.substring(0, cut).split('\n')) {
        if (l.isEmpty) continue;
        if (announced(l)) {
          lines.add(l);
          status = '';
        } else {
          status = keepTail('${status.startsWith('Connecting') ? '' : status}$l\n');
        }
      }
      _text = _text.substring(cut);
      changed();
    }, onExit: (c) {
      // `this.`: a bare exitCode is dart:io's (this process's status).
      this.exitCode = c;
      if (_text.isNotEmpty) status = keepTail(status + _text);
      if (status.trim().isEmpty || status.startsWith('Connecting')) status = 'Stopped ($c)';
      changed();
    });
  }

  late final _CoreRun _run;
  String _text = '';

  /// Whether a line of the core's is its announcement of an open forward
  /// (cli/pylon.resid, announce).
  static bool announced(String l) => l.startsWith('pylon: forwarding ') || l.startsWith('pylon: SOCKS5 on ') || l.startsWith("pylon: the server's localhost:");

  @override
  void close() {
    _run.close();
    if (this.exitCode != null) return;
    this.exitCode = 0;
    status = 'Stopped.';
    changed();
  }
}
