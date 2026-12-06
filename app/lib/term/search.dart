import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'screen.dart';

/// A match of a scrollback search: [line] counts through all a terminal
/// holds, its scrollback's lines first (0 the oldest) and then the
/// screen's rows, so a line keeps its number as it scrolls off the screen
/// into the scrollback; [start] and [end] are its first and last column.
class SearchHit {
  const SearchHit(this.line, this.start, this.end);
  final int line, start, end;

  @override
  bool operator ==(Object other) => other is SearchHit && other.line == line && other.start == start && other.end == end;
  @override
  int get hashCode => Object.hash(line, start, end);
  @override
  String toString() => 'SearchHit($line, $start, $end)';
}

// A character as compared: case folded (ASCII directly, the rest through
// String's lower case, its first character).
int _fold(int c) {
  if (c >= 0x41 && c <= 0x5a) return c + 32;
  if (c < 0x80) return c;
  final l = String.fromCharCode(c).toLowerCase();
  return l.runes.first;
}

/// [query] as it is looked for: its characters, case folded. Empty when
/// there is nothing to look for.
List<int> searchKey(String query) => [for (final r in query.runes) _fold(r)];

/// The matches of [key] in one line: [width] cells of [cp] and [attr] from
/// [from]. Each match's first and last column, left to right, none
/// overlapping. Case is ignored; a hidden cell (SGR 8) is a space, as a
/// copy takes it, so a hidden password is never found; the second cell of
/// a wide character (code point 0) is part of the character before it.
/// Matches do not run from one line onto the next.
List<(int, int)> findInRow(Uint32List cp, Uint32List attr, int from, int width, List<int> key) {
  if (key.isEmpty) return const [];
  final chars = <int>[], cols = <int>[];
  for (var x = 0; x < width; x++) {
    final c = cp[from + x];
    if (c == 0) continue;
    chars.add(A.hidden(attr[from + x]) ? 32 : _fold(c));
    cols.add(x);
  }
  final out = <(int, int)>[];
  final k = key.length;
  for (var i = 0; i + k <= chars.length;) {
    var j = 0;
    while (j < k && chars[i + j] == key[j]) {
      j++;
    }
    if (j < k) {
      i++;
      continue;
    }
    var e = cols[i + k - 1];
    while (e + 1 < width && cp[from + e + 1] == 0) {
      e++;
    }
    out.add((cols[i], e));
    i += k;
  }
  return out;
}

/// Every match of [key] on [s]: row, first column, last column.
List<(int, int, int)> findOnScreen(Screen s, List<int> key) => [
      for (var y = 0; y < s.rows; y++)
        for (final (a, b) in findInRow(s.cp, s.attr, y * s.cols, s.cols, key)) (y, a, b),
    ];

/// A search of a terminal: the scrollback, which it fetches whole from the
/// confined emulator (a request at a time, as scrolling does: the app
/// never sees the host's output, only the emulator's lines), then the
/// screen. [hits] run oldest to newest; the newest is current at first,
/// and [older] and [newer] move through them, round at either end.
///
/// A full-screen program's alternate screen has no scrollback of its own:
/// then only the screen is searched.
class TermSearch {
  TermSearch({required this.screen, required this.scrollback, this.wait = const Duration(seconds: 2)});

  final Screen Function() screen;
  final Scrollback? Function() scrollback;

  /// How long an answer from the emulator is waited for before the search
  /// goes on with what it has.
  final Duration wait;

  String query = '';
  List<SearchHit> hits = const [];
  int current = -1;

  /// Whether a search is under way (fetching the scrollback).
  bool busy = false;

  /// The scrollback's length when [hits] were found (the screen's first
  /// row was line [total]).
  int total = 0;

  int _run = 0;

  SearchHit? get hit => current >= 0 && current < hits.length ? hits[current] : null;

  /// Looks for [q] (case ignored). A later search, or [clear], makes an
  /// earlier one that is still fetching give up.
  Future<void> search(String q) async {
    final run = ++_run;
    query = q;
    final key = searchKey(q);
    if (key.isEmpty) {
      hits = const [];
      current = -1;
      total = 0;
      busy = false;
      return;
    }
    busy = true;
    final sb = screen().altScreen ? null : scrollback();
    final lines = <int, HistoryRow>{};
    var t = 0;
    if (sb != null && sb.request != null) {
      t = await _sweep(sb, lines, run);
      if (run != _run) return;
    }
    final s = screen();
    final found = <SearchHit>[
      for (var i = 0; i < t; i++)
        if (lines[i] case final r?)
          for (final (a, b) in findInRow(r.cp, r.attr, 0, r.cp.length, key)) SearchHit(i, a, b),
      for (final (y, a, b) in findOnScreen(s, key)) SearchHit(t + y, a, b),
    ];
    hits = found;
    total = t;
    current = found.isEmpty ? -1 : found.length - 1;
    busy = false;
  }

  // Fetches every scrollback line into [lines]; the scrollback's length.
  // Should it grow meanwhile, the sweep starts again (twice at most), so
  // the lines are of one moment.
  Future<int> _sweep(Scrollback sb, Map<int, HistoryRow> lines, int run) async {
    Completer<void>? next;
    void keep() {
      for (var i = 0; i < sb.rows.length; i++) {
        lines[sb.start + i] = sb.rows[i];
      }
    }

    void taken() {
      keep();
      final n = next;
      next = null;
      if (n != null && !n.isCompleted) n.complete();
    }

    Future<bool> ask(int from, int count) async {
      final n = next = Completer<void>();
      sb.request!(from, count);
      try {
        await n.future.timeout(wait);
        return true;
      } on TimeoutException {
        return false;
      }
    }

    sb.addListener(taken);
    try {
      if (sb.total < 0 && !await ask(0, 0)) return 0;
      if (run != _run) return 0;
      var t = sb.total;
      if (sb.total >= 0) keep();
      var again = 0;
      for (var from = 0; from < t; from += 500) {
        final n = math.min(500, t - from);
        var have = true;
        for (var i = from; i < from + n && have; i++) {
          have = lines.containsKey(i);
        }
        if (have) continue;
        if (!await ask(from, n)) break;
        if (run != _run) return 0;
        if (sb.total != t && again < 2) {
          again++;
          t = sb.total;
          lines.clear();
          keep();
          from = -500;
        }
      }
      return t < 0 ? 0 : t;
    } finally {
      sb.removeListener(taken);
    }
  }

  /// The match before the current one: further back.
  void older() {
    if (hits.isEmpty) return;
    current = (current - 1 + hits.length) % hits.length;
  }

  /// The match after the current one: more recent.
  void newer() {
    if (hits.isEmpty) return;
    current = (current + 1) % hits.length;
  }

  void clear() {
    _run++;
    query = '';
    hits = const [];
    current = -1;
    total = 0;
    busy = false;
  }

  /// How far back a view [rows] tall scrolls to show [h], with the
  /// scrollback [now] lines long: 0 when it is on the live screen, else
  /// so that it shows a third of the way down.
  static int offsetFor(SearchHit h, int now, int rows) {
    if (h.line >= now) return 0;
    return (now - h.line + rows ~/ 3).clamp(1, now);
  }
}
