import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../term/screen.dart';
import 'access.dart';
import 'files.dart';

enum Mode { ssh, pylon }

class Host {
  Host({required this.name, required this.user, required this.address, this.port = 22, this.mode = Mode.ssh, this.jump = '', this.tag = '', List<String>? forwards, this.startup = ''})
      : local = false,
        forwards = forwards ?? [];

  /// The local shell (SPEC 13): a shell on this device, in a sandbox of
  /// its own, never a server. Not stored with the hosts.
  Host.local()
      : name = 'local',
        user = '',
        address = '',
        jump = '',
        tag = '',
        startup = '',
        port = 0,
        mode = Mode.ssh,
        forwards = [],
        local = true;

  String name, user, address, jump, tag;

  /// "Run on connect": a command typed into a new shell on the host once
  /// it opens, then Enter (tmux new -A -s main, say); '' for none. One
  /// line, no control characters ([startupProblem]).
  String startup;
  int port;
  Mode mode;
  final bool local;

  /// Saved port forwards, as `pylon` takes them: "L SPEC", "D SPEC" or
  /// "R SPEC" (see [Forwarding]).
  List<String> forwards;

  String get target => '$user@$address';

  /// The host as the core addresses it: user, address and port. What is
  /// remembered of a host (sessions pylond keeps) is filed under this.
  String get token => '$user@${address.toLowerCase()}:$port';

  Map<String, Object> toJson() => {'name': name, 'user': user, 'address': address, 'port': port, 'mode': mode.name, 'jump': jump, 'tag': tag, if (forwards.isNotEmpty) 'forwards': forwards, if (startup.isNotEmpty) 'startup': startup};

  static Host fromJson(Map<String, dynamic> j) => Host(
        name: j['name'] as String? ?? '',
        user: j['user'] as String? ?? '',
        address: j['address'] as String? ?? '',
        port: j['port'] as int? ?? 22,
        mode: (j['mode'] as String?) == 'pylon' ? Mode.pylon : Mode.ssh,
        jump: j['jump'] as String? ?? '',
        tag: j['tag'] as String? ?? '',
        forwards: [for (final f in (j['forwards'] as List?) ?? const []) if (f is String) f],
        startup: j['startup'] is String ? j['startup'] as String : '',
      );

  /// What [startup] types into a new shell: the command and a carriage
  /// return, as if typed, never bracketed as a paste (the shell is to run
  /// it). Null when there is none, or when it is not one plain line: a
  /// line break or a control character (an escape sequence among them)
  /// could make it more than the one command shown in the host's editor.
  List<int>? get startupBytes {
    final c = startup.trim();
    if (c.isEmpty || startupProblem(c) != null) return null;
    return [...utf8.encode(c), 13];
  }
}

/// Why [command] cannot be a host's "Run on connect" command, or null when
/// it can: one line of at most 1000 characters, nothing that is not
/// printable (line breaks, tabs, escape and the other C0 and C1 controls,
/// DEL), and none of the characters that reorder text around them, so
/// what runs is what the editor showed.
String? startupProblem(String command) {
  if (command.length > 1000) return 'At most 1000 characters.';
  for (final c in command.runes) {
    if (c == 10 || c == 13) return 'One line only: it is typed, then Enter.';
    if (c < 0x20 || (c >= 0x7f && c <= 0x9f)) return 'No control characters (tabs, escapes).';
    if (c == 0x061c || c == 0x200e || c == 0x200f || (c >= 0x2028 && c <= 0x202e) || (c >= 0x2066 && c <= 0x2069)) return 'No direction marks or line separators.';
  }
  return null;
}

/// A pinned key as `pylon pins` reports it.
class Pin {
  Pin(this.token, this.alg, this.fingerprint, this.when, this.by);
  final String token, alg, fingerprint, when, by;
}

/// The outcome of a command the core ran (pin, trust a CA, ...).
class Outcome {
  Outcome(this.ok, this.message);
  final bool ok;
  final String message;
}

/// What the app's agent said about its keys (see [Session.agentKeys]).
enum AgentKeys { unknown, some, none, unreachable }

/// A live terminal: the latest screen from the confined emulator, its
/// title, and how it ended. [changes] fires on every update.
const linkConnected = 0, linkReconnecting = 1, linkGone = 2;

abstract class Session {
  Session(this.host);
  final Host host;
  bool get local => host.local;
  Screen screen = Screen.blank(24, 80);

  /// The emulator's scrollback as far as fetched; its `request` is set by
  /// a session that has an emulator to ask.
  final Scrollback scrollback = Scrollback();
  String title = '';
  int? exitCode;
  String status = '';

  /// The core's report that the host accepted none of the keys (frame
  /// 11), or ''. Only this, never [status], which also carries text from
  /// the host, is read as a refusal.
  String refusal = '';

  /// What the app's agent (Symbolon, on Android) answered when the core
  /// asked for its keys: [AgentKeys.none] for an empty list,
  /// [AgentKeys.unreachable] when Pylon could not reach it.
  AgentKeys agentKeys = AgentKeys.unknown;

  /// The Pylon protocol's link (SPEC 9.8), as the core reports it:
  /// [linkConnected], [linkReconnecting] (no answer from the host; the
  /// core keeps trying) or [linkGone] (silent too long: the host let the
  /// connection go, its shell kept). A plain SSH session reports only
  /// [linkGone]: its keepalives went unanswered and the connection is
  /// dead, its shell with it. [linkNote] says what is happening in words
  /// ("" when there is nothing to say).
  int linkState = linkConnected;
  String linkNote = '';

  /// The id the host's pylond keeps this terminal under, once known: a
  /// session whose link is gone is picked up again by it.
  int? keptSession;

  /// Whether reconnecting picks up the same shell (the link was lost, the
  /// shell was not).
  bool get resumable => linkState == linkGone && keptSession != null;

  /// Whether the connection was lost (rather than the shell ending), and
  /// with it the shell: what a plain SSH session that stopped answering
  /// its keepalives comes to. Reconnecting is a fresh login and a new
  /// shell.
  bool get lost => linkState == linkGone && host.mode == Mode.ssh;

  final List<Uint8List> clipboardRequests = [];

  /// How many times the program rang the bell (BEL), from the emulator.
  int bells = 0;

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void changed() => _changes.add(null);

  void input(List<int> bytes);
  void resize(int rows, int cols);
  void close();
}

/// A `pylon authorize` run: logs in to the host with the agent's keys and
/// adds public keys (or a CA) to the user's ~/.ssh/authorized_keys there,
/// never removing any. [changes] fires on each report line and at the end.
abstract class Authorize {
  Authorize(this.host, this.keys, {this.ca = false});
  final Host host;

  /// The key lines to add; none: every key the agent offers.
  final List<String> keys;

  /// [keys] are certificate authorities, trusted for certificates issued
  /// to [Host.user].
  final bool ca;

  /// What it did so far (added, present, fixed, warning, done).
  final List<ReportLine> lines = [];

  /// The core's messages: why it failed, when it did.
  String messages = '';

  /// The core's report that the host accepted none of the keys (frame
  /// 11), or ''; [messages] also carries text from the host.
  String refusal = '';

  /// What the agent said, when that is the trouble (no keys, unreachable).
  String agentNote = '';

  /// Null while it runs; then whether it succeeded.
  bool? ok;

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void changed() => _changes.add(null);

  /// Stops it (if still running).
  void close();
}

/// A terminal pylond keeps (`pylon --sessions`, SPEC 10.3): its id, whether
/// a client is attached, its size, how long it has been idle, and the title
/// the host's program set (the host's word, shown escaped).
class KeptItem {
  const KeptItem(this.id, this.attached, this.rows, this.cols, this.idle, this.title);
  final int id;
  final bool attached;
  final int rows, cols;

  /// Seconds since it last saw input or output.
  final int idle;
  final String title;
}

/// What a frame 12 from `pylon --app --sessions` holds: count (4), then for
/// each the id (4), attached (1), rows (2), cols (2), idle seconds (4), the
/// title's length (1) and its bytes. Null when it does not parse whole.
List<KeptItem>? parseKept(List<int> p) {
  int u32(int at) => (p[at] << 24) | (p[at + 1] << 16) | (p[at + 2] << 8) | p[at + 3];
  if (p.length < 4) return null;
  final n = u32(0);
  final out = <KeptItem>[];
  var at = 4;
  for (var i = 0; i < n; i++) {
    if (at + 14 > p.length) return null;
    final tl = p[at + 13];
    if (at + 14 + tl > p.length) return null;
    out.add(KeptItem(u32(at), p[at + 4] != 0, (p[at + 5] << 8) | p[at + 6], (p[at + 7] << 8) | p[at + 8], u32(at + 9), String.fromCharCodes(p.sublist(at + 14, at + 14 + tl))));
    at += 14 + tl;
  }
  return at == p.length ? out : null;
}

/// A listing of the terminals pylond keeps on a host: a fresh login (the
/// agent signs, SPEC 10.4), then the list. [changes] fires as it goes.
abstract class KeptListing {
  KeptListing(this.host);
  final Host host;

  /// The list, once it came; null while it runs or when it failed.
  List<KeptItem>? items;

  /// Null while it runs; then whether it succeeded.
  bool? ok;

  /// What the core said (why it failed, when it did).
  String messages = '';

  /// The core's report that the host accepted none of the keys, or ''.
  String refusal = '';

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void changed() => _changes.add(null);
  void close();
}

/// One saved forward: [kind] 'L' (a port here to a host the server
/// reaches), 'D' (a SOCKS proxy here, connections out from the server) or
/// 'R' (a port on the server's loopback to a host reached from here).
class ForwardSpec {
  ForwardSpec(this.kind, this.spec);
  final String kind, spec;

  /// "L 8080:localhost:80" and the like; null when it is not one.
  static ForwardSpec? parse(String s) {
    final t = s.trim();
    if (t.length < 3 || t[1] != ' ' || !'LDR'.contains(t[0])) return null;
    final f = ForwardSpec(t[0], t.substring(2).trim());
    return f.valid ? f : null;
  }

  @override
  String toString() => '$kind $spec';

  /// The port that listens on this device (L, D), or null (R listens on
  /// the server).
  int? get localPort {
    if (kind == 'R') return null;
    final p = spec.split(':');
    final i = kind == 'D' ? p.length - 1 : p.length - 3;
    return i < 0 ? null : int.tryParse(p[i]);
  }

  /// The shapes pylon takes (SPEC 11): loopback binds only.
  bool get valid {
    final p = spec.split(':');
    bool port(String x) {
      final n = int.tryParse(x);
      return n != null && n > 0 && n < 65536 && '$n' == x;
    }

    bool hostOk(String x) => x.isNotEmpty && RegExp(r'^[A-Za-z0-9.\-_]+$').hasMatch(x);
    switch (kind) {
      case 'D':
        return (p.length == 1 && port(p[0])) || (p.length == 2 && p[0] == '127.0.0.1' && port(p[1]));
      case 'L':
        return (p.length == 3 && port(p[0]) && hostOk(p[1]) && port(p[2])) || (p.length == 4 && p[0] == '127.0.0.1' && port(p[1]) && hostOk(p[2]) && port(p[3]));
      case 'R':
        return (p.length == 3 && port(p[0]) && hostOk(p[1]) && port(p[2])) || (p.length == 4 && p[0] == 'localhost' && port(p[1]) && hostOk(p[2]) && port(p[3]));
    }
    return false;
  }

  /// In words, for the list.
  String get describe {
    final p = spec.split(':');
    switch (kind) {
      case 'D':
        return 'SOCKS proxy on 127.0.0.1:${p.last}, connections leave from the server';
      case 'L':
        final o = p.length - 3;
        return '127.0.0.1:${p[o]} here → ${p[o + 1]}:${p[o + 2]} from the server';
      default:
        final o = p.length - 3;
        return "The server's localhost:${p[o]} → ${p[o + 1]}:${p[o + 2]} from here";
    }
  }
}

/// A running set of forwards to one host (`pylon --app -N -L/-D/-R ...`):
/// [lines] what the core announced (each forward as it opened), [status]
/// its other messages, [exitCode] once it stopped.
abstract class Forwarding {
  Forwarding(this.host, this.specs);
  final Host host;
  final List<ForwardSpec> specs;

  /// "pylon: forwarding 127.0.0.1:8080 -> ..." and the like, once open.
  final List<String> lines = [];
  String status = '';
  String refusal = '';
  int? exitCode;
  bool get open => exitCode == null && lines.isNotEmpty;

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  void changed() => _changes.add(null);
  void close();
}

abstract class Backend {
  Future<List<Host>> loadHosts();
  Future<void> saveHosts(List<Host> hosts);
  Future<List<Pin>> pins();
  Future<Outcome> pin(Host h, String fingerprint);
  Future<Outcome> trustCa(String pattern, String key);
  /// A terminal on [h]; over the Pylon protocol, [attach] picks up the
  /// shell pylond keeps under that id instead of starting one.
  Session open(Host h, int rows, int cols, {int? attach});

  /// A file browser's connection to the host (SPEC 11), over SSH.
  FileSession openFiles(Host h);

  /// Adds [keys] to the host's authorized_keys (none: the agent's own
  /// keys), as `pylon authorize --app` (with [ca], as CA keys).
  Authorize authorize(Host h, List<String> keys, {bool ca = false});
  bool get demo;

  /// Whether this device can run the local shell (SPEC 13).
  bool get hasLocalShell;

  /// A new local shell. [shareNet] (Linux only) leaves it the device's
  /// network instead of none.
  Session openLocal(int rows, int cols, {bool shareNet = false});

  /// The terminals pylond keeps for the principal on [h] (Pylon hosts).
  KeptListing listKept(Host h);

  /// Starts [specs] to [h], over SSH or (a Pylon host) the Pylon protocol.
  Forwarding forward(Host h, List<ForwardSpec> specs);

  /// The app's own preferences and what it remembers between runs (the
  /// keys row, the font size, saved commands, sessions pylond keeps); {}
  /// when there are none yet. Nothing secret is meant to be kept in them,
  /// but saved commands are the principal's text and may hold one: they
  /// are stored unencrypted, readable by this user only.
  Future<Map<String, dynamic>> loadPrefs();
  Future<void> savePrefs(Map<String, dynamic> prefs);
}
