// What the app takes from the core's output and error output: only the
// agent requests the core makes reach Symbolon, and the error text kept
// for a session stays bounded however much a host writes.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pylon/backend/process_backend.dart';

List<int> req(int t, [List<int> body = const []]) => [0, 0, 0, body.length + 1, t, ...body];
List<int> str(String s) => [0, 0, 0, s.length, ...utf8.encode(s)];

void main() {
  test("only the core's own agent requests reach the agent", () {
    expect(agentRequestAllowed(req(11)), true, reason: 'the key list');
    expect(agentRequestAllowed(req(13, [0, 0, 0, 0])), true, reason: 'a signature');
    expect(agentRequestAllowed(req(27, str('session-bind@openssh.com'))), true);
    expect(agentRequestAllowed(req(27, str('restrict-destination-v00@openssh.com'))), false);
    expect(agentRequestAllowed(req(17)), false, reason: 'add identity');
    expect(agentRequestAllowed(req(19)), false, reason: 'remove all identities');
    expect(agentRequestAllowed(req(22)), false, reason: 'lock');
    expect(agentRequestAllowed([0, 0]), false);
    expect(agentRequestAllowed([0, 0, 0, 1, 11, 0, 0, 0, 1, 19]), false, reason: 'a second message behind an allowed one');
  });

  test('error text kept for a session is bounded, from a line start', () {
    final big = List.generate(100000, (i) => 'line $i\n').join();
    final kept = keepTail(big);
    expect(kept.length <= 16384 + 2, true);
    expect(kept.endsWith('line 99999\n'), true);
    expect(kept.split('\n')[1].startsWith('line '), true);
    expect(keepTail('short'), 'short');
  });
}
