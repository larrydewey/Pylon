import 'package:flutter/services.dart';

import '../term/keys.dart';

/// A key the extra-keys row under the terminal can hold: [label] as shown,
/// and what it sends. A named key ([key]) is sent as the keyboard's would
/// be, with Ctrl and Alt if latched and the cursor keys in the mode the
/// program asked for; a character ([text]) as typed, Ctrl and Alt too.
/// Ctrl and Alt themselves latch ([latch]).
class ExtraKey {
  const ExtraKey(this.id, this.label, {this.key, this.text, this.latch = false, this.name});
  final String id, label;
  final LogicalKeyboardKey? key;
  final String? text;
  final bool latch;

  /// What a screen reader and the settings list call it, if not [label].
  final String? name;

  String get spoken => name ?? label;

  /// The bytes it sends.
  List<int> bytes({required bool ctrl, required bool alt, required bool appCursor}) {
    final k = key;
    if (k != null) return KeyEncoder.encode(k, ctrl: ctrl, alt: alt, shift: false, appCursor: appCursor) ?? const [];
    return KeyEncoder.text(text!, ctrl: ctrl, alt: alt);
  }
}

const _k = LogicalKeyboardKey.escape;

/// Every key the row can hold, in the order the settings list them.
final List<ExtraKey> extraKeys = [
  const ExtraKey('esc', 'Esc', key: _k, name: 'Escape'),
  const ExtraKey('tab', 'Tab', key: LogicalKeyboardKey.tab),
  const ExtraKey('ctrl', 'Ctrl', latch: true, name: 'Control'),
  const ExtraKey('alt', 'Alt', latch: true),
  const ExtraKey('left', '←', key: LogicalKeyboardKey.arrowLeft, name: 'Left'),
  const ExtraKey('up', '↑', key: LogicalKeyboardKey.arrowUp, name: 'Up'),
  const ExtraKey('down', '↓', key: LogicalKeyboardKey.arrowDown, name: 'Down'),
  const ExtraKey('right', '→', key: LogicalKeyboardKey.arrowRight, name: 'Right'),
  const ExtraKey('home', 'Home', key: LogicalKeyboardKey.home),
  const ExtraKey('end', 'End', key: LogicalKeyboardKey.end),
  const ExtraKey('pgup', 'PgUp', key: LogicalKeyboardKey.pageUp, name: 'Page up'),
  const ExtraKey('pgdn', 'PgDn', key: LogicalKeyboardKey.pageDown, name: 'Page down'),
  const ExtraKey('ins', 'Ins', key: LogicalKeyboardKey.insert, name: 'Insert'),
  const ExtraKey('del', 'Del', key: LogicalKeyboardKey.delete, name: 'Delete'),
  for (var i = 1; i <= 12; i++) ExtraKey('f$i', 'F$i', key: _fkeys[i - 1]),
  for (final c in const ['|', '~', '/', '\\', '-', '_', '`', '\'', '"', ':', ';', '\$', '&', '*', '<', '>', '{', '}', '[', ']'])
    ExtraKey('ch:$c', c, text: c),
];

const _fkeys = [
  LogicalKeyboardKey.f1, LogicalKeyboardKey.f2, LogicalKeyboardKey.f3, LogicalKeyboardKey.f4, //
  LogicalKeyboardKey.f5, LogicalKeyboardKey.f6, LogicalKeyboardKey.f7, LogicalKeyboardKey.f8,
  LogicalKeyboardKey.f9, LogicalKeyboardKey.f10, LogicalKeyboardKey.f11, LogicalKeyboardKey.f12,
];

final Set<String> extraKeyIds = {for (final k in extraKeys) k.id};

ExtraKey? extraKey(String id) {
  for (final k in extraKeys) {
    if (k.id == id) return k;
  }
  return null;
}

/// The row as it always was: Esc, Tab, Ctrl, Alt and the arrows.
const List<String> defaultKeysRow = ['esc', 'tab', 'ctrl', 'alt', 'left', 'up', 'down', 'right'];
