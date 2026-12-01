import 'dart:convert';

import 'screen.dart';

/// Web addresses written on a screen (SPEC 12): plain text beginning
/// `http://` or `https://`, found by the app in the cells the confined
/// emulator computed. Finding them is a guess (where an address ends, or
/// whether a full row goes on in the next), and it may guess wrong without
/// harm: a link is only ever opened from a sheet showing exactly what
/// opens ([LinkTarget.url]), never by the tap alone.
///
/// OSC 8 hyperlinks are not among them: their text can say one thing and
/// their target another, and the emulator keeps them as plain text.
class Link {
  const Link(this.start, this.end, this.text);

  /// The first and last cell, as `row * cols + column` (a link that fills
  /// its row's last column goes on in the next row).
  final int start, end;

  /// What is written, as found.
  final String text;

  bool covers(int cell) => cell >= start && cell <= end;
}

/// The longest address taken as a link.
const maxLinkLength = 4096;

// Characters an address may hold: RFC 3986's, and letters beyond ASCII
// (written addresses often have them), but no spaces, controls, direction
// or invisible characters. A backslash ends one: browsers read it as a
// slash, so what shows would not be what opens.
bool _urlChar(int c) {
  if (c < 0x80) {
    if (c >= 0x61 && c <= 0x7a || c >= 0x41 && c <= 0x5a || c >= 0x30 && c <= 0x39) return true;
    return "-._~:/?#[]@!\$&'()*+,;=%".codeUnits.contains(c);
  }
  if (c < 0xa1) return false; // C1 controls, no-break space
  if (c == 0x1680 || c == 0x3000 || c == 0xfeff || c == 0x061c) return false;
  if (c >= 0x2000 && c <= 0x200f) return false; // spaces, zero-width, marks
  if (c >= 0x2028 && c <= 0x202f) return false; // separators, embeddings
  if (c >= 0x205f && c <= 0x206f) return false; // isolates, invisible operators
  if (c >= 0xfff9 && c <= 0xfffb) return false; // interlinear annotation
  if (c >= 0xe0000 && c <= 0xe007f) return false; // tags
  return true;
}

bool _alnum(int c) => c >= 0x61 && c <= 0x7a || c >= 0x41 && c <= 0x5a || c >= 0x30 && c <= 0x39;

/// The links on [s], in reading order.
List<Link> findLinks(Screen s) {
  final n = s.rows * s.cols;
  final links = <Link>[];
  // A cell's character for finding links: 0 for the right half of a wide
  // character (skipped), -1 for one drawn hidden (it ends a link).
  int at(int i) => A.hidden(s.attr[i]) ? -1 : s.cp[i];
  bool scheme(int i, String w) {
    for (var k = 0; k < w.length; k++) {
      if (i + k >= n) return false;
      final c = at(i + k);
      if (c < 0 || (c | 0x20) != w.codeUnitAt(k)) return false;
    }
    return true;
  }

  var i = 0;
  while (i < n) {
    final c = at(i);
    final starts = (c == 0x68 || c == 0x48) && (i == 0 || !_alnum(at(i - 1))) && (scheme(i, 'https://') || scheme(i, 'http://'));
    if (!starts) {
      i++;
      continue;
    }
    // Characters while they may be in an address; a row's end does not
    // stop it (its last column was one of them).
    final chars = <int>[], cells = <int>[];
    var j = i;
    while (j < n && chars.length <= maxLinkLength) {
      final d = at(j);
      // The right half of a wide character goes with it; any other empty
      // cell ends the address.
      if (d == 0 && j > i && at(j - 1) >= 0x1100) {
        j++;
        continue;
      }
      if (d < 0 || !_urlChar(d)) break;
      chars.add(d);
      cells.add(j);
      j++;
    }
    final len = _trimmed(chars);
    final text = String.fromCharCodes(chars.sublist(0, len));
    if (chars.length <= maxLinkLength && parseLink(text) != null) {
      var end = cells[len - 1];
      if (end + 1 < n && s.cp[end + 1] == 0) end++; // a wide character's right half
      links.add(Link(i, end, text));
      i = end + 1;
    } else {
      i = j > i ? j : i + 1;
    }
  }
  return links;
}

// How much of [c] is the address: punctuation that ends a sentence, and a
// closing bracket or quote with no opening one in it, are left out.
int _trimmed(List<int> c) {
  var len = c.length;
  int count(int ch) {
    var k = 0;
    for (var x = 0; x < len; x++) {
      if (c[x] == ch) k++;
    }
    return k;
  }

  while (len > 0) {
    final last = c[len - 1];
    if (".,;:!?'*".codeUnits.contains(last)) {
      len--;
    } else if (last == 0x29 && count(0x29) > count(0x28)) {
      len--;
    } else if (last == 0x5d && count(0x5d) > count(0x5b)) {
      len--;
    } else {
      break;
    }
  }
  return len;
}

/// What a link opens, as Pylon shows it and hands it to the browser.
class LinkTarget {
  const LinkTarget({required this.url, required this.host, this.port, this.written, this.userInfo, required this.encrypted, required this.address});

  /// Exactly what opens: in ASCII only, the host's labels beyond ASCII in
  /// their `xn--` form and other such characters percent-encoded, so no
  /// letter can pass for another.
  final String url;

  /// The site: its host in that ASCII form, lowercase.
  final String host;
  final String? port;

  /// The host as written, when it had letters beyond ASCII.
  final String? written;

  /// What stands before an `@` ahead of the host (a user name, which
  /// addresses like `https://bank.example@other.example` use to pass for
  /// the site before it).
  final String? userInfo;

  /// https, not http.
  final bool encrypted;

  /// The host is a numeric address (IPv6, or what a browser reads as IPv4).
  final bool address;
}

/// [raw] as a link Pylon would open: http or https with a host, every
/// character one an address may hold; null otherwise.
LinkTarget? parseLink(String raw) {
  if (raw.length > maxLinkLength) return null;
  final m = RegExp(r'^(https?)://', caseSensitive: false).firstMatch(raw);
  if (m == null) return null;
  final scheme = m.group(1)!.toLowerCase();
  final rest = raw.substring(m.end);
  if (!rest.runes.every(_urlChar)) return null;
  var cut = rest.length;
  for (final ch in const ['/', '?', '#']) {
    final k = rest.indexOf(ch);
    if (k >= 0 && k < cut) cut = k;
  }
  final authority = rest.substring(0, cut), tail = rest.substring(cut);
  // A browser takes the last @ as the end of the user name (and an @
  // within it as %40, as written here).
  final atSign = authority.lastIndexOf('@');
  final userInfo = atSign >= 0 ? authority.substring(0, atSign) : null;
  final hostPort = authority.substring(atSign + 1);
  String host;
  String? port;
  var address = false;
  if (hostPort.startsWith('[')) {
    final close = hostPort.indexOf(']');
    if (close < 0) return null;
    host = hostPort.substring(0, close + 1).toLowerCase();
    if (!RegExp(r'^\[[0-9a-f:.]+\]$').hasMatch(host)) return null;
    final after = hostPort.substring(close + 1);
    if (after.isNotEmpty) {
      if (!after.startsWith(':')) return null;
      port = after.substring(1);
    }
    address = true;
  } else {
    final colon = hostPort.indexOf(':');
    host = colon >= 0 ? hostPort.substring(0, colon) : hostPort;
    if (colon >= 0) port = hostPort.substring(colon + 1);
  }
  if (port != null && (port.isEmpty || !RegExp(r'^[0-9]{1,5}$').hasMatch(port) || int.parse(port) > 65535)) return null;
  if (host.isEmpty) return null;
  String? written;
  if (!address) {
    // Names only: letters, digits, '-', '_' and dots (no percent-escapes,
    // which a browser would decode into something else).
    final lower = host.toLowerCase();
    if (!lower.runes.every((r) => r >= 0x80 || _alnum(r) || r == 0x2d || r == 0x5f || r == 0x2e)) return null;
    final labels = <String>[];
    for (final label in lower.split('.')) {
      if (label.runes.every((r) => r < 0x80)) {
        labels.add(label);
      } else {
        labels.add('xn--${punycode(label)}');
      }
    }
    host = labels.join('.');
    if (host != lower) written = lower;
    if (host.replaceAll('.', '').isEmpty) return null;
    // What a browser reads as an IPv4 address: the last label a number.
    final last = labels.lastWhere((l) => l.isNotEmpty, orElse: () => '');
    address = RegExp(r'^(0x[0-9a-f]*|[0-9]+)$').hasMatch(last);
  }
  final url = '$scheme://${userInfo == null ? '' : '${_ascii(userInfo).replaceAll('@', '%40')}@'}$host${port == null ? '' : ':$port'}${_ascii(tail)}';
  if (Uri.tryParse(url) == null) return null;
  return LinkTarget(url: url, host: host, port: port, written: written, userInfo: userInfo, encrypted: scheme == 'https', address: address);
}

// [s] with each character beyond ASCII percent-encoded (UTF-8).
String _ascii(String s) {
  final b = StringBuffer();
  for (final r in s.runes) {
    if (r < 0x80) {
      b.writeCharCode(r);
    } else {
      for (final byte in utf8.encode(String.fromCharCode(r))) {
        b.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
  }
  return b.toString();
}

/// [label] in Punycode (RFC 3492), without the `xn--` prefix.
String punycode(String label) {
  const base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700;
  int adapt(int delta, int points, bool first) {
    delta = first ? delta ~/ damp : delta ~/ 2;
    delta += delta ~/ points;
    var k = 0;
    while (delta > ((base - tMin) * tMax) ~/ 2) {
      delta ~/= base - tMin;
      k += base;
    }
    return k + ((base - tMin + 1) * delta) ~/ (delta + skew);
  }

  String digit(int d) => String.fromCharCode(d < 26 ? 0x61 + d : 0x30 + d - 26);
  final cps = label.runes.toList();
  final out = StringBuffer();
  for (final c in cps) {
    if (c < 0x80) out.writeCharCode(c);
  }
  final b = out.length;
  var h = b;
  if (b > 0) out.write('-');
  var n = 0x80, delta = 0, bias = 72;
  while (h < cps.length) {
    var m = 0x10ffff + 1;
    for (final c in cps) {
      if (c >= n && c < m) m = c;
    }
    delta += (m - n) * (h + 1);
    n = m;
    for (final c in cps) {
      if (c < n) delta++;
      if (c == n) {
        var q = delta;
        for (var k = base; ; k += base) {
          final t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias);
          if (q < t) break;
          out.write(digit(t + (q - t) % (base - t)));
          q = (q - t) ~/ (base - t);
        }
        out.write(digit(q));
        bias = adapt(delta, h + 1, h == b);
        delta = 0;
        h++;
      }
    }
    delta++;
    n++;
  }
  return out.toString();
}
