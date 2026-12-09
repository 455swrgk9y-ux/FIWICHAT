// Annonces de quartier : quand il y a foule, l'annonce habituelle ne va qu'à
// 4 relais ; toutes les 5 min, une annonce va jusqu'au bout (16 relais).
// Trouvé avec la simulation d'une ville entière (tool/ville).
import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim.dart';

void main() {
  test('annonce de quartier : 4 relais, annonce lointaine : tout le monde', () async {
    final net = SimNet();
    final names = [for (var i = 0; i < 9; i++) 'c$i'];
    for (final a in names) {
      net.add(a);
    }
    for (var i = 0; i + 1 < names.length; i++) {
      net.link(names[i], names[i + 1], kind: 'proche');
    }
    await net.settle();
    int reached(String id) => {
      for (final w in net.wire)
        if (w.$4.contains('"id":"$id"')) w.$2,
    }.length;

    final c0 = net.nodes['c0']!;
    c0.announceNow(far: false);
    await net.settle();
    final near = RegExp(r'"id":"([0-9a-f]+)"').firstMatch(
      net.frames('ann').lastWhere((w) => w.$1 == 'c0' && w.$4.contains('"hm":4')).$4,
    )![1]!;
    // c1..c4 (4 relais), pas plus loin
    expect(reached(near), 4);

    c0.announceNow(far: true);
    await net.settle();
    final far = RegExp(r'"id":"([0-9a-f]+)"').firstMatch(
      net.frames('ann').lastWhere((w) => w.$1 == 'c0' && !w.$4.contains('"hm"')).$4,
    )![1]!;
    expect(reached(far), 8);
    // c8 est loin (8 relais) : il voit c0 comme quelqu'un de loin, qui reste
    // « en ligne » 6 min ; un voisin proche, lui, 75 s.
    final seenFar = net.nodes['c8']!.people[c0.myId]!;
    expect(seenFar.hops, greaterThanOrEqualTo(kNearHops));
    seenFar.lastSeen = DateTime.now().subtract(const Duration(seconds: 200));
    expect(seenFar.online, isTrue);
    final seenNear = net.nodes['c1']!.people[c0.myId]!;
    expect(seenNear.hops, lessThan(kNearHops));
    seenNear.lastSeen = DateTime.now().subtract(const Duration(seconds: 200));
    expect(seenNear.online, isFalse);
    // Un message privé de c8 vers c0 (clé connue grâce à l'annonce lointaine)
    net.nodes['c8']!.send(c0.myId, 'tu es loin mais je te trouve');
    await net.settle();
    expect(net.texts('c0', net.id('c8')), contains('tu es loin mais je te trouve'));
    net.stop();
  });
}
