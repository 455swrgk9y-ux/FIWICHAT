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
}
