// The host list and the preferences (saved commands among them) are
// written readable by this user only, whatever was there before.
@TestOn('linux')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pylon/backend/model.dart';
import 'package:pylon/backend/process_backend.dart';

int mode(String path) => File(path).statSync().mode & 0x1ff;

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pylon-private-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a new file is 0600; an earlier looser one is replaced, not rewritten', () async {
    final p = '${dir.path}/f.json';
    File(p).writeAsStringSync('old');
    await Process.run('chmod', ['644', p]);
    expect(mode(p), 0x1a4);
    await writePrivate(p, '{"a":1}');
    expect(File(p).readAsStringSync(), '{"a":1}');
    expect(mode(p), 0x180);
    expect(File('$p.tmp').existsSync(), false);
  });

  test('a temporary file left behind (permissions unknown) is not written into', () async {
    final p = '${dir.path}/g.json';
    File('$p.tmp').writeAsStringSync('stale');
    await Process.run('chmod', ['666', '$p.tmp']);
    await writePrivate(p, 'new');
    expect(File(p).readAsStringSync(), 'new');
    expect(mode(p), 0x180);
  });

  test('the backend saves hosts and preferences owner-only', () async {
    final b = ProcessBackend('${dir.path}/bin', '${dir.path}/home');
    await b.saveHosts([Host(name: 'a', user: 'u', address: 'h', startup: 'tmux new -A -s main')]);
    await b.savePrefs({'snippets': [{'text': 'echo hi'}]});
    expect(mode('${dir.path}/home/app_hosts.json'), 0x180);
    expect(mode('${dir.path}/home/app_prefs.json'), 0x180);
    expect((await b.loadHosts()).single.startup, 'tmux new -A -s main');
    expect((await b.loadPrefs())['snippets'], isNotEmpty);
  });
}
