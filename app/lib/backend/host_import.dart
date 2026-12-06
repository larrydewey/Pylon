import 'dart:convert';

import 'model.dart';

/// What an import read: the hosts it would add, and why it left others
/// out (one line each, for the principal).
class HostImport {
  HostImport(this.hosts, this.skipped, {this.pinsIgnored = 0, this.json = false});
  final List<Host> hosts;
  final List<String> skipped;

  /// Pins a Pylon export carried, which an import never takes: a host is
  /// pinned only from a source the principal trusts, out of band (SPEC 6),
  /// and a pasted file is not one.
  final int pinsIgnored;

  /// Whether it was a Pylon export (else an OpenSSH client configuration).
  final bool json;
}

/// Reads hosts from pasted text: a Pylon export ([exportHosts]) or the
/// host list file, when it is JSON, else OpenSSH client configuration
/// ([parseSshConfig]).
HostImport parseHostImport(String text) {
  final t = text.trimLeft();
  if (t.startsWith('{') || t.startsWith('[')) return parseHostsJson(t);
  return parseSshConfig(text);
}

// Anything that is not printable (C0 and C1 controls, DEL) and the
// characters that reorder text around them: none belongs in a host's
// name or address, and shown in a list they could make it read as another.
bool _plain(String s) {
  for (final c in s.runes) {
    if (c < 0x20 || (c >= 0x7f && c <= 0x9f) || c == 0x061c || c == 0x200e || c == 0x200f || (c >= 0x2028 && c <= 0x202e) || (c >= 0x2066 && c <= 0x2069)) return false;
  }
  return true;
}

// A user, an address or a jump host: one word, nothing unprintable.
bool _word(String s) => s.isNotEmpty && _plain(s) && !s.contains(RegExp(r'\s'));

bool _ipLiteral(String a) => RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(a) || (a.contains(':') && RegExp(r'^[0-9A-Fa-f:.]+$').hasMatch(a));

/// Why [h], read from an import, is not added, or null when it can be:
/// the same rules as the host editor's.
String? hostProblem(Host h) {
  if (h.name.trim().isEmpty || !_plain(h.name)) return 'no usable name';
  if (!_word(h.user)) return 'no User';
  if (!_word(h.address)) return 'no usable address';
  if (h.port < 1 || h.port > 65535) return 'port ${h.port} is not one from 1 to 65535';
  if (h.jump.isNotEmpty && !_word(h.jump)) return 'its jump host is not one word';
  if (!_plain(h.tag)) return 'its tag has control characters';
  if (h.mode == Mode.pylon && h.jump.isNotEmpty && !_ipLiteral(h.address)) return 'through a jump host the Pylon protocol needs an IP address';
  if (startupProblem(h.startup) != null) return 'its Run on connect command is not one plain line';
  return null;
}

/// Hosts from a Pylon export: `{"pylon": "hosts", "hosts": [...]}`, or a
/// bare list of hosts (the app's own host list file). What each host's
/// entry holds beyond a host's fields (its pins) is not taken.
HostImport parseHostsJson(String text) {
  final Object? j;
  try {
    j = jsonDecode(text);
  } on FormatException catch (e) {
    return HostImport([], ['Not JSON: ${e.message}'], json: true);
  }
  final list = j is List ? j : (j is Map && j['hosts'] is List ? j['hosts'] as List : null);
  if (list == null) return HostImport([], ['Not a Pylon host export'], json: true);
  final hosts = <Host>[], skipped = <String>[];
  var pins = 0;
  for (final (i, e) in list.indexed) {
    if (e is! Map<String, dynamic>) {
      skipped.add('Entry ${i + 1}: not a host');
      continue;
    }
    if (e['pins'] is List) pins += (e['pins'] as List).length;
    final Host h;
    try {
      h = Host.fromJson(e);
    } catch (_) {
      skipped.add('Entry ${i + 1}: not a host');
      continue;
    }
    // Forwards are kept only in the shapes pylon takes.
    h.forwards = [for (final f in h.forwards) if (ForwardSpec.parse(f) != null) f];
    h.startup = h.startup.trim();
    final why = hostProblem(h);
    if (why != null) {
      skipped.add('${_shown(h.name.isEmpty ? 'Entry ${i + 1}' : h.name)}: $why');
      continue;
    }
    hosts.add(h);
  }
  return HostImport(hosts, skipped, pinsIgnored: pins, json: true);
}

// A name as an import's report shows it: unprintable characters as '?'.
String _shown(String s) => String.fromCharCodes(s.runes.map((c) => _plain(String.fromCharCode(c)) ? c : 0x3f));

// The words of a configuration line's arguments, double quotes taken off.
List<String> _args(String s) {
  final out = <String>[];
  final m = RegExp(r'"([^"]*)"|(\S+)').allMatches(s);
  for (final x in m) {
    out.add(x.group(1) ?? x.group(2)!);
  }
  return out;
}

/// Hosts from OpenSSH client configuration (~/.ssh/config): each alias of
/// a Host line with its HostName (the alias itself when there is none, a
/// %h in it the alias), User and Port, the first of each as OpenSSH takes
/// it. Everything else is left alone: the options, Match blocks, Include.
/// A Host line's wildcard and negated patterns (*, ?, !) are not hosts and
/// are skipped, along with what their blocks set; a host with no User of
/// its own is skipped too, since Pylon needs one.
HostImport parseSshConfig(String text) {
  final hosts = <Host>[], skipped = <String>[];
  List<String>? aliases;
  String? hostName, user, port;

  void finish() {
    final a = aliases;
    if (a == null) return;
    for (final alias in a) {
      final hn = hostName;
      if (hn != null && RegExp(r'%[^h%]').hasMatch(hn)) {
        skipped.add('${_shown(alias)}: HostName ${_shown(hn)} has tokens Pylon does not expand');
        continue;
      }
      final address = hn == null ? alias : hn.replaceAll('%h', alias).replaceAll('%%', '%');
      final p = port == null ? 22 : int.tryParse(port);
      if (p == null || p < 1 || p > 65535) {
        skipped.add('${_shown(alias)}: Port ${_shown(port!)} is not one from 1 to 65535');
        continue;
      }
      final h = Host(name: alias, user: user ?? '', address: address, port: p);
      final why = hostProblem(h);
      if (why != null) {
        skipped.add('${_shown(alias)}: $why');
        continue;
      }
      hosts.add(h);
    }
  }

  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final m = RegExp(r'^([A-Za-z]+)\s*(?:=\s*|\s+)(.*)$').firstMatch(line);
    if (m == null) continue;
    final key = m.group(1)!.toLowerCase();
    final args = _args(m.group(2)!);
    switch (key) {
      case 'host':
        finish();
        hostName = user = port = null;
        aliases = [];
        for (final p in args) {
          if (p.contains(RegExp(r'[*?!]'))) {
            skipped.add('Host ${_shown(p)}: a pattern, not a host');
          } else {
            aliases.add(p);
          }
        }
      case 'match':
        // Conditions Pylon does not evaluate: the block is left alone.
        finish();
        aliases = null;
      case 'hostname':
        if (aliases != null && args.isNotEmpty) hostName ??= args.first;
      case 'user':
        if (aliases != null && args.isNotEmpty) user ??= args.first;
      case 'port':
        if (aliases != null && args.isNotEmpty) port ??= args.first;
    }
  }
  finish();
  return HostImport(hosts, skipped);
}

/// The hosts as a Pylon export: JSON, each host's settings (no secrets:
/// there are none in them) and the fingerprints it is pinned to, which are
/// public. An import reads the hosts back but never the pins.
String exportHosts(List<Host> hosts, List<Pin> pins) {
  List<Map<String, String>> pinsOf(Host h) => [
        for (final p in pins)
          if (p.token == '${h.address.toLowerCase()}:${h.port}') {'alg': p.alg, 'fingerprint': p.fingerprint},
      ];
  return const JsonEncoder.withIndent('  ').convert({
    'pylon': 'hosts',
    'version': 1,
    'hosts': [
      for (final h in hosts)
        if (!h.local) {...h.toJson(), if (pinsOf(h).isNotEmpty) 'pins': pinsOf(h)},
    ],
  });
}
