import 'dart:async';
import 'dart:typed_data';

import '../term/screen.dart';
import 'access.dart';
import 'files.dart';

enum Mode { ssh, pylon }

class Host {
  Host({required this.name, required this.user, required this.address, this.port = 22, this.mode = Mode.ssh, this.jump = '', this.tag = ''}) : local = false;

  /// The local shell (SPEC 13): a shell on this device, in a sandbox of
  /// its own, never a server. Not stored with the hosts.
  Host.local()
      : name = 'local',
        user = '',
        address = '',
        jump = '',
        tag = '',
        port = 0,
        mode = Mode.ssh,
        local = true;

  String name, user, address, jump, tag;
  int port;
  Mode mode;
  final bool local;

  String get target => '$user@$address';

  Map<String, Object> toJson() => {'name': name, 'user': user, 'address': address, 'port': port, 'mode': mode.name, 'jump': jump, 'tag': tag};

  static Host fromJson(Map<String, dynamic> j) => Host(
        name: j['name'] as String? ?? '',
        user: j['user'] as String? ?? '',
        address: j['address'] as String? ?? '',
        port: j['port'] as int? ?? 22,
        mode: (j['mode'] as String?) == 'pylon' ? Mode.pylon : Mode.ssh,
        jump: j['jump'] as String? ?? '',
        tag: j['tag'] as String? ?? '',
      );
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
  /// connection go, its shell kept). [linkNote] says what is happening
  /// in words ("" when there is nothing to say).
  int linkState = linkConnected;
  String linkNote = '';

  /// The id the host's pylond keeps this terminal under, once known: a
  /// session whose link is gone is picked up again by it.
  int? keptSession;

  /// Whether reconnecting picks up the same shell (the link was lost, the
  /// shell was not).
  bool get resumable => linkState == linkGone && keptSession != null;

  final List<Uint8List> clipboardRequests = [];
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
}
