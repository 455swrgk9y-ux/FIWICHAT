// Pont internet par Tor : deux groupes éloignés reliés par deux téléphones
// « ponts ». Ici, Tor est remplacé par une connexion locale (même chemin
// pour tout le reste : poignée de main, secret, liaison du maillage).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/pont_screen.dart';
import 'package:fiwichat/tor_bridge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Liaison en mémoire (Bluetooth simulé) dans un groupe.
class MemLink implements Link {
  MemLink(this.key, this.target, this.fromKey);
  @override
  final String key;
  final MeshNode target;
  final String fromKey;
  @override
  String get kind => 'proche';
  @override
  void send(String frame) =>
      scheduleMicrotask(() => target.receive(frame, fromKey));
}

void pair(MeshNode a, MeshNode b, String na, String nb) {
  a.addLink(MemLink('to-$nb', b, 'to-$na'));
  b.addLink(MemLink('to-$na', a, 'to-$nb'));
}

/// Faux Tor : prêt tout de suite, avec une adresse .onion inventée.
class FakeTor implements TorEngine {
  FakeTor(this.onion);
  final String onion;
  bool started = false;
  int? localPort;
  @override
  Future<void> start({required int localPort, required int onionPort}) async {
    started = true;
    this.localPort = localPort;
  }

  @override
  Future<void> stop() async => started = false;

  @override
  Future<TorStatus> status() async => TorStatus(
    running: started,
    progress: started ? 100 : 0,
    socksPort: started ? 9050 : null,
    onion: started ? onion : null,
  );
}

String onionOf(String c) => List.filled(56, c).join();

/// « Tor » qui amène directement sur le port local du bon pont.
PontDialer localDialer(Map<String, int> ports) => (onion, port, tor) async {
  final p = ports[onion];
  if (p == null) throw const SocketException('inconnu');
  final s = await Socket.connect(InternetAddress.loopbackIPv4, p);
  return PontConn(s, s);
};

Future<void> waitFor(bool Function() ok, {int ms = 5000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('trop long');
    await Future.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('code de pont', () {
    test('écrit puis relu, même collé dans un SMS', () {
      final c = PontCode(onionOf('a'), PontCode.newSecret());
      expect(c.text, startsWith('fiwichat-pont:'));
      expect(PontCode.parse(c.text), c);
      final sms = 'Salut ! Voici le code :\n${c.text.toUpperCase()} \nà+';
      expect(PontCode.parse(sms), c);
      // Coupé en deux lignes par la messagerie : toujours trouvé.
      final cut = '${c.text.substring(0, 30)}\n${c.text.substring(30)}';
      expect(PontCode.parse(cut), c);
    });

    test('codes faux refusés', () {
      expect(PontCode.parse('bonjour'), isNull);
      expect(PontCode.parse('fiwichat-pont:abc.def'), isNull);
      expect(PontCode.parse('fiwichat-pont:${onionOf('a')}.court'), isNull);
      expect(PontCode.parse('fiwichat-pont:${onionOf('1')}.${'a' * 20}'), isNull);
    });

    test('secrets différents à chaque fois, comparaison exacte', () {
      final a = PontCode.newSecret(), b = PontCode.newSecret();
      expect(a, hasLength(20));
      expect(a, isNot(b));
      expect(sameSecret(a, a), isTrue);
      expect(sameSecret(a, b), isFalse);
      expect(sameSecret(a, a.substring(1)), isFalse);
    });
  });

  test('SOCKS5 : connexion à une adresse .onion à travers Tor', () async {
    // Faux Tor : un vrai petit serveur SOCKS5 qui note l'adresse demandée.
    final asked = <String>[];
    final socks = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(socks.close);
    socks.listen((c) async {
      final r = ByteReader(c);
      final h = await r.read(2);
      await r.read(h[1]);
      c.add([5, 0]);
      final head = await r.read(5);
      final name = utf8.decode(await r.read(head[4]));
      final p = await r.read(2);
      asked.add('$name:${p[0] << 8 | p[1]}');
      c.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 80]);
      // Ensuite : écho.
      r.rest().listen(c.add, onDone: c.close);
    });
    final conn = await socks5Connect(
      socks.port,
      '${onionOf('b')}.onion',
      kPontOnionPort,
    );
    conn.sock.write('coucou\n');
    final back = await utf8.decoder.bind(conn.input).first;
    conn.sock.destroy();
    expect(asked, ['${onionOf('b')}.onion:$kPontOnionPort']);
    expect(back, 'coucou\n');
  });

  test('éteint au départ : Tor ne démarre pas tout seul', () async {
    final m = MeshNode(me: Identity.generate(), myName: 'Solo');
    final tor = FakeTor(onionOf('a'));
    final b = TorBridge(m, engine: tor, localPort: 47470);
    await b.start();
    expect(b.enabled, isFalse);
    expect(tor.started, isFalse);
    expect(m.links, isEmpty);
    b.dispose();
  });

  group('deux groupes reliés par Tor', () {
    late MeshNode a, p1, p2, z;
    late TorBridge b1, b2;
    final notices = <IncomingNotice>[];

    setUp(() async {
      notices.clear();
      // Ville 1 : Alice — Pont1.   Ville 2 : Pont2 — Zoé.
      a = MeshNode(me: Identity.generate(), myName: 'Alice');
      p1 = MeshNode(me: Identity.generate(), myName: 'Pont1');
      p2 = MeshNode(me: Identity.generate(), myName: 'Pont2');
      z = MeshNode(me: Identity.generate(), myName: 'Zoe');
      z.notices.listen(notices.add);
      pair(a, p1, 'a', 'p1');
      pair(p2, z, 'p2', 'z');
      for (final n in [a, p1, p2, z]) {
        n.start();
      }
      final ports = {onionOf('a'): 47471, onionOf('b'): 47472};
      b1 = TorBridge(
        p1,
        engine: FakeTor(onionOf('a')),
        dialer: localDialer(ports),
        localPort: 47471,
        poll: const Duration(milliseconds: 50),
      );
      b2 = TorBridge(
        p2,
        engine: FakeTor(onionOf('b')),
        dialer: localDialer(ports),
        localPort: 47472,
        poll: const Duration(milliseconds: 50),
      );
      await b1.setEnabled(true);
      await b2.setEnabled(true);
      await waitFor(() => b1.myCode != null && b2.myCode != null);
    });

    tearDown(() async {
      await b1.setEnabled(false);
      await b2.setEnabled(false);
      for (final n in [a, p1, p2, z]) {
        n.stop();
      }
    });

    test('salon général et message privé traversent le pont', () async {
      // Le groupe 2 reçoit le code du pont 1 (par SMS) et le colle.
      expect(await b2.addPeer('voici : ${b1.myCode!.text}'), isNull);
      await waitFor(() => b1.links.length == 1 && b2.links.length == 1);
      expect(p1.linkCount('tor'), 1);
      expect(p2.linkCount('tor'), 1);
      expect(b2.peerState[onionOf('a')], PontPeerState.connected);

      // Les présentations passent : Alice voit Zoé et inversement.
      await waitFor(
        () => a.people.containsKey(z.myId) && z.people.containsKey(a.myId),
      );

      a.send(kGroupId, 'Bonjour la ville 2 !');
      await waitFor(
        () => z.conversations[kGroupId]!.any(
          (m) => m.text == 'Bonjour la ville 2 !',
        ),
      );

      z.send(kGroupId, 'Salut la ville 1');
      await waitFor(
        () => a.conversations[kGroupId]!.any((m) => m.text == 'Salut la ville 1'),
      );

      a.send(z.myId, 'secret pour Zoé');
      await waitFor(
        () => (z.conversations[a.myId] ?? const []).any(
          (m) => m.text == 'secret pour Zoé',
        ),
      );
      expect(notices.any((n) => n.convo == a.myId), isTrue);
      // Les ponts relaient le privé sans pouvoir le lire.
      expect(p1.conversations[a.myId], anyOf(isNull, isEmpty));
      expect(p2.conversations[a.myId], anyOf(isNull, isEmpty));
      expect(
        p2.conversations.values.expand((l) => l).map((m) => m.text),
        isNot(contains('secret pour Zoé')),
      );
    });

    test('mauvais secret : connexion refusée', () async {
      final faux = PontCode(onionOf('a'), PontCode.newSecret());
      expect(await b2.addPeer(faux.text), isNull);
      await Future.delayed(const Duration(milliseconds: 2600));
      expect(b1.links, isEmpty);
      expect(b2.links, isEmpty);
      expect(p1.linkCount('tor'), 0);
      expect(b2.peerState[onionOf('a')], isNot(PontPeerState.connected));
    });

    test('nouveau secret : l\'ancien code est coupé', () async {
      await b2.addPeer(b1.myCode!.text);
      await waitFor(() => b1.links.length == 1);
      await b1.newSecret();
      await waitFor(() => b1.links.isEmpty && p1.linkCount('tor') == 0);
    });

    test('pont éteint : la liaison disparaît, le reste continue', () async {
      await b2.addPeer(b1.myCode!.text);
      await waitFor(() => p2.linkCount('tor') == 1);
      await b1.setEnabled(false);
      await waitFor(() => p1.linkCount('tor') == 0 && p2.linkCount('tor') == 0);
      // Le groupe 1 marche toujours sans internet.
      expect(p1.links.keys, contains('to-a'));
      a.send(kGroupId, 'toujours là');
      await waitFor(
        () => p1.conversations[kGroupId]!.any((m) => m.text == 'toujours là'),
      );
    });

    test('son propre code refusé', () async {
      expect(await b1.addPeer(b1.myCode!.text), isNotNull);
      expect(await b1.addPeer('pas un code'), isNotNull);
      expect(b1.peers, isEmpty);
    });
  });

  testWidgets('écran : éteint au départ, allumer montre le code', (t) async {
    final m = MeshNode(me: Identity.generate(), myName: 'Ecran');
    final tor = FakeTor(onionOf('c'));
    final b = TorBridge(m, engine: tor, localPort: 47480);
    await t.runAsync(b.start);
    await t.pumpWidget(MaterialApp(home: PontScreen(bridge: b)));
    expect(find.text('Ce téléphone sert de pont'), findsOneWidget);
    expect(find.byKey(const Key('pont-code')), findsNothing);
    await t.runAsync(() async {
      await b.setEnabled(true);
      await b.tick();
    });
    await t.pump();
    expect(tor.started, isTrue);
    expect(find.byKey(const Key('pont-code')), findsOneWidget);
    expect(find.textContaining('fiwichat-pont:'), findsWidgets);
    expect(pontStatusText(b).$1, contains('Prêt'));
    await t.runAsync(() => b.setEnabled(false));
    await t.pump();
    expect(tor.started, isFalse);
    expect(find.byKey(const Key('pont-code')), findsNothing);
  });
}
