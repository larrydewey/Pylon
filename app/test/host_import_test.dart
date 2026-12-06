// Hosts in and out: OpenSSH client configuration (four keywords, no
// patterns), Pylon's JSON export and its import, which never pins.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pylon/backend/host_import.dart';
import 'package:pylon/backend/model.dart';
import 'package:pylon/theme.dart';
import 'package:pylon/ui/app_state.dart';
import 'package:pylon/ui/hosts_page.dart';

import 'fakes.dart';

const config = '''
# Defaults
Host *
    User nobody
    ForwardAgent yes

Host build-01 build-02
    HostName %h.example.org
    User alice
    Port 2222
    User mallory
    ProxyCommand nc evil 22

Host db
  hostname=10.0.4.12
  user = ops
  IdentityFile ~/.ssh/id_db

Host *.internal !secret web
    User www
Host nouser
    HostName 10.9.9.9
Match host foo
    User matched
Host badport
    User x
    Port 99999
Host quoted
    HostName "10.1.1.1"
    User "q"
''';

void main() {
  test('OpenSSH configuration: Host, HostName, User and Port only; patterns skipped', () {
    final r = parseSshConfig(config);
    expect([for (final h in r.hosts) '${h.name} ${h.user}@${h.address}:${h.port}'], [
      'build-01 alice@build-01.example.org:2222',
      'build-02 alice@build-02.example.org:2222',
      'db ops@10.0.4.12:22',
      'web www@web:22',
      'quoted q@10.1.1.1:22',
    ]);
    expect(r.hosts.every((h) => h.mode == Mode.ssh && h.jump.isEmpty && h.startup.isEmpty && h.forwards.isEmpty), true);
    expect(r.skipped, contains('Host *: a pattern, not a host'));
    expect(r.skipped, contains('Host *.internal: a pattern, not a host'));
    expect(r.skipped, contains('Host !secret: a pattern, not a host'));
    expect(r.skipped, contains('nouser: no User'));
    expect(r.skipped.any((s) => s.startsWith('badport: Port 99999')), true);
    expect(r.json, false);
    expect(parseHostImport(config).hosts.length, 5);
  });

  test('a configuration line with control characters is not a host', () {
    final r = parseSshConfig('Host ok\n  User u\n  HostName a\u202eb\n');
    expect(r.hosts, isEmpty);
    expect(r.skipped.single, 'ok: no usable address');
  });

  test('the export round-trips the hosts; pins go out but never come back in', () {
    final hosts = [
      Host(name: 'roam', user: 'u', address: '10.0.0.9', port: 2200, mode: Mode.pylon, tag: 'production', forwards: ['L 8080:localhost:80'], startup: 'tmux new -A -s main'),
      Host(name: 'b', user: 'v', address: 'b.example.org'),
    ];
    final pins = [Pin('10.0.0.9:2200', 'ssh-ed25519', 'SHA256:abc', '2026-01-01', 'scan')];
    final out = exportHosts(hosts, pins);
    final j = jsonDecode(out) as Map<String, dynamic>;
    expect(j['pylon'], 'hosts');
    expect((j['hosts'] as List).first['pins'], [{'alg': 'ssh-ed25519', 'fingerprint': 'SHA256:abc'}]);
    expect(out.contains('2026-01-01'), false, reason: 'the fingerprint, not where it came from');

    final r = parseHostImport(out);
    expect(r.json, true);
    expect(r.pinsIgnored, 1);
    expect([for (final h in r.hosts) jsonEncode(h.toJson())], [for (final h in hosts) jsonEncode(h.toJson())]);
  });

  test('a JSON import keeps to what the editor allows', () {
    final r = parseHostsJson(jsonEncode([
      {'name': 'ok', 'user': 'u', 'address': 'a', 'forwards': ['L 8080:localhost:80', 'L 0.0.0.0:80:x:80']},
      {'name': 'bad port', 'user': 'u', 'address': 'a', 'port': 0},
      {'name': 'two lines', 'user': 'u', 'address': 'a', 'startup': 'ls\nrm -rf ~'},
      {'name': 'jump', 'user': 'u', 'address': 'name', 'mode': 'pylon', 'jump': 'j@h'},
      {'name': 'typed', 'user': 'u', 'address': 'a', 'port': '22'},
      'nonsense',
    ]));
    expect(r.hosts.single.name, 'ok');
    expect(r.hosts.single.forwards, ['L 8080:localhost:80'], reason: 'only the shapes pylon takes');
    expect(r.skipped.length, 5);
    expect(parseHostImport('{"not": "hosts"}').skipped, ['Not a Pylon host export']);
    expect(parseHostImport('[oops').skipped.single, startsWith('Not JSON'));
  });

  testWidgets('the hosts page imports pasted configuration, leaves known hosts alone and pins nothing', (tester) async {
    final be = FakeBackend();
    final st = AppState(be);
    await st.load();
    final pinsBefore = st.pinList.length;
    await tester.pumpWidget(MaterialApp(theme: pylonTheme(), home: Scaffold(body: HostsPage(st: st))));
    await tester.tap(find.byKey(const Key('hosts-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('hosts-import')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('import-text')), 'Host build-01\n  HostName 10.0.8.21\n  User alice\nHost new-one\n  HostName 10.0.9.1\n  User bob\n');
    await tester.pump();
    expect(find.textContaining('new-one  bob@10.0.9.1'), findsOneWidget);
    expect(find.text('1 already in your list, left as they are.'), findsOneWidget);
    expect(find.byKey(const Key('import-unpinned')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('import-add')));
    await tester.tap(find.byKey(const Key('import-add')));
    await tester.pumpAndSettle();

    expect(st.hosts.map((h) => h.name), ['build-01', 'prod-db', 'new-one']);
    expect(st.pinFor(st.hosts.last), isNull);
    expect(st.pinList.length, pinsBefore);
    expect(find.text('Not pinned'), findsOneWidget);

    await tester.tap(find.byKey(const Key('hosts-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('hosts-export')));
    await tester.pumpAndSettle();
    final shown = tester.widget<SelectableText>(find.byKey(const Key('export-text'))).data!;
    expect((jsonDecode(shown)['hosts'] as List).length, 3);
    expect(shown.contains('SHA256:x'), true, reason: "build-01's pin, a public fingerprint");
  });
}
