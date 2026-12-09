// Boussole des quartiers : un message privé pour quelqu'un à l'autre bout
// de la ville (bien plus loin que 16 relais) suit les zones de 250 m,
// contourne les impasses, et l'accusé de réception revient par le même
// moyen. Trouvé avec la simulation d'une ville entière (tool/ville).
@Timeout(Duration(minutes: 5))
library;

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim.dart';

void main() {
  test('privé à 30 relais : il arrive par la boussole, sans passer par l\'impasse', () async {
    final net = SimNet();
    // Une longue rue de 2 x 30 téléphones (zones de 5 colonnes), et une
    // impasse de 5 téléphones qui part vers le nord depuis la colonne 10.
    String n(int x, int y) => 'r${x}_$y';
    for (var x = 0; x < 30; x++) {
      for (var y = 0; y < 2; y++) {
        net.add(n(x, y)).setZone('${x ~/ 5}:0');
        if (y == 1) net.link(n(x, 0), n(x, 1), kind: 'proche');
        if (x > 0) net.link(n(x - 1, y), n(x, y), kind: 'proche');
      }
      await Future.delayed(const Duration(milliseconds: 60));
    }
    for (var k = 0; k < 5; k++) {
      net.add('cul$k').setZone('2:${k + 1}');
      net.link(k == 0 ? n(10, 1) : 'cul${k - 1}', 'cul$k', kind: 'proche');
    }
    // Les distances vers chaque zone se propagent de proche en proche.
    final a = net.nodes[n(0, 0)]!, b = net.nodes[n(29, 1)]!;
    for (var i = 0; i < 120 && a.zoneDist('5:0') == null; i++) {
      await Future.delayed(const Duration(milliseconds: 500));
    }
    expect(a.zoneDist('5:0'), inInclusiveRange(25, 29));
    expect(b.zoneDist('0:0'), inInclusiveRange(25, 29));

    // a connaît b d'avant (rencontré en face à face) : sa clé et sa zone.
    a.people[b.myId] = Person(b.myId, 'Bob')
      ..encId = b.me.encId
      ..zone = '5:0';
    expect(b.people.containsKey(a.myId), isFalse); // b ne connaît pas a
    // Tout le monde note ses zones depuis 5 jours : les relais ne perdent
    // plus de temps à essayer d'ouvrir un message pour une autre zone.
    for (final node in net.nodes.values) {
      node.debugZonesSince(DateTime.now().subtract(const Duration(days: 5)));
    }
    final before = net.wire.length;
    a.send(b.myId, 'coucou de l\'autre bout de la ville');
    for (var i = 0; i < 40; i++) {
      await Future.delayed(const Duration(milliseconds: 250));
      if (a.conversations[b.myId]!.last.delivered) break;
    }
    expect(net.texts(n(29, 1), a.myId), contains('coucou de l\'autre bout de la ville'));
    // L'accusé est revenu (b a appris la clé et la zone de a dans le message).
    expect(a.conversations[b.myId]!.last.delivered, isTrue);
    // L'impasse n'a pas fait suivre (seul son premier téléphone l'a reçu).
    final dms = net.wire.skip(before).where((w) => w.$4.startsWith('{"t":"dm"'));
    expect(dms.where((w) => w.$1.startsWith('cul')), isEmpty);
    expect(dms.where((w) => w.$2 == 'cul1'), isEmpty);
    // Les relais du milieu n'ont pas essayé de l'ouvrir.
    final skipped = net.nodes.values.fold<int>(0, (t, n) => t + n.skippedOpens);
    expect(skipped, greaterThan(30));
    expect(b.skippedOpens, 0);
    net.stop();
  });

  test('mes zones sont gardées après un redémarrage', () {
    final id = Identity.generate();
    final n1 = MeshNode(me: id, myName: 'moi')..setZone('7:7');
    n1.announceNow();
    n1.debugZonesSince(DateTime.now().subtract(const Duration(days: 5)));
    n1.setZone('8:8');
    n1.announceNow();
    expect(n1.mayBeMine('7:7'), isTrue);
    expect(n1.mayBeMine('9:9'), isFalse);
    final n2 = MeshNode(me: id, myName: 'moi')..importState(n1.exportState());
    expect(n2.mayBeMine('7:7'), isTrue);
    expect(n2.mayBeMine('8:8'), isTrue);
    expect(n2.mayBeMine('9:9'), isFalse);
    // Appli toute neuve : on ouvre tout pendant 4 jours.
    expect(MeshNode(me: id, myName: 'moi').mayBeMine('9:9'), isTrue);
    n1.stop();
  });

  test('pas de chemin : le message attend chez un relais et part quand le pont revient', () async {
    final net = SimNet();
    // Deux rives : g0..g5 (zone 0:0 à 2:0) et d0..d5 (zone 3:0 à 5:0), reliées
    // par le « pont » g5 - d0, coupé au début.
    final g = [for (var i = 0; i < 6; i++) 'g$i'], d = [for (var i = 0; i < 6; i++) 'd$i'];
    for (var i = 0; i < 6; i++) {
      net.add(g[i]).setZone('${i ~/ 2}:0');
      net.add(d[i]).setZone('${3 + i ~/ 2}:0');
      if (i > 0) {
        net.link(g[i - 1], g[i], kind: 'proche');
        net.link(d[i - 1], d[i], kind: 'proche');
      }
    }
    net.link('g5', 'd0', kind: 'proche');
    final a = net.nodes['g0']!, b = net.nodes['d5']!;
    for (var i = 0; i < 120 && a.zoneDist('5:0') == null; i++) {
      await Future.delayed(const Duration(milliseconds: 500));
    }
    expect(a.zoneDist('5:0'), isNotNull);
    net.cut('g5', 'd0', kind: 'proche'); // le pont tombe
    // g5 garde un moment son ancienne idée de la rive d'en face (150 s) :
    // a connaît b d'avant (sa zone), mais pas sa clé du jour : clé de secours.
    a.people[b.myId] = Person(b.myId, 'Bob')..zone = '5:0';
    a.send(b.myId, 'tu me reçois de l\'autre rive ?');
    await Future.delayed(const Duration(seconds: 2));
    expect(net.texts('d5', a.myId), isEmpty);
    expect(net.nodes['g5']!.geoPocketSize, greaterThan(0));
    // Le pont revient : g5 passe le message à d0, qui est plus près.
    net.link('g5', 'd0', kind: 'proche', tag: '2');
    for (var i = 0; i < 40; i++) {
      await Future.delayed(const Duration(milliseconds: 250));
      if (net.texts('d5', a.myId).isNotEmpty) break;
    }
    expect(net.texts('d5', a.myId), contains('tu me reçois de l\'autre rive ?'));
    net.stop();
  });

  test('salon : il s\'arrête quand il a touché ~500 personnes', () {
    final node = MeshNode(me: Identity.generate(), myName: 'moi');
    expect(node.salonHops(), kMaxHops); // peu de monde : tout le quartier
    var i = 0;
    for (var h = 0; h < 16; h++) {
      for (var k = 0; k < 60; k++) {
        node.people['p${i++}'] = Person('p$i', 'x')..hops = h;
      }
    }
    // 60 personnes par relais : 500 atteintes à 9 relais d'annonce.
    expect(node.salonHops(), 9);
  });

  test('zone : la même dans un rayon de 250 m, différente au-delà', () {
    final z = zoneOf(48.8566, 2.3522);
    expect(zoneOf(48.8566, 2.3522), z);
    expect(zoneOf(48.8566 + 0.01, 2.3522), isNot(z)); // ~1,1 km au nord
  });

  test('petit groupe coupé : repéré après 10 min, pas dans une foule', () async {
    final net = SimNet();
    for (final n in ['a', 'b', 'c']) {
      net.add(n);
    }
    net.link('a', 'b');
    net.link('b', 'c');
    await net.settle();
    final a = net.nodes['a']!;
    expect(a.groupSize, 3);
    expect(a.smallGroup, isFalse); // trop tôt pour juger
    a.startedAt = DateTime.now().subtract(const Duration(minutes: 11));
    expect(a.smallGroup, isTrue);
    // Une foule autour : plus un petit groupe.
    for (var i = 0; i < 160; i++) {
      a.people['p$i'] = Person('p$i', 'x')
        ..hops = 3
        ..lastSeen = DateTime.now();
    }
    expect(a.smallGroup, isFalse);
    net.stop();
  });
}
