// Beaucoup de monde en même temps : on vérifie que tout le monde reçoit tout,
// et on compte combien de paquets circulent pour un seul message.
@Timeout(Duration(minutes: 6))
library;

import 'dart:io';
import 'dart:math';

import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim.dart';

/// Envoie un message de [from] et renvoie le nombre de paquets 'grp' passés.
Future<int> sendAndCount(SimNet net, String from, String text) async {
  final before = net.frames('grp').length;
  net.nodes[from]!.send(kGroupId, text);
  await net.settle(max: const Duration(seconds: 30));
  return net.frames('grp').length - before;
}

Future<void> waitNb(SimNet net) async {
  // Les voisins se présentent leur liste de voisins (petit délai voulu).
  await Future.delayed(const Duration(seconds: 3));
  await net.settle();
}

void main() {
  test('60 personnes sur le même routeur (100 avec SCALE_N=100) : un message = 1 envoi par personne', () async {
    final net = SimNet();
    final n = int.tryParse(Platform.environment['SCALE_N'] ?? '') ?? 60;
    final names = [for (var i = 0; i < n; i++) 'p$i'];
    // Les gens arrivent un par un (comme en vrai) : chaque nouveau se relie
    // à tous ceux déjà là. (Tous les téléphones tournent ici sur un seul
    // processeur : une arrivée de 100 personnes à la même milliseconde le
    // noierait, ce qui n'arrive pas avec de vrais téléphones.)
    for (var i = 0; i < n; i++) {
      net.add(names[i]);
      for (var j = 0; j < i; j++) {
        net.link(names[j], names[i]);
      }
      await Future.delayed(const Duration(milliseconds: 150));
    }
    await net.settle();
    await waitNb(net);
    print(
      'routeur : ${net.wire.length} paquets pour que tout le monde se connaisse',
    );
    final byType = <String, int>{};
    for (final w in net.wire) {
      final t = RegExp(r'"t":"(\w+)"').firstMatch(w.$4)?[1] ?? '?';
      byType[t] = (byType[t] ?? 0) + 1;
    }
    print('par sorte : $byType');
    final sent = await sendAndCount(net, 'p0', 'bonjour à tous');
    for (final a in names.skip(1)) {
      expect(net.texts(a), contains('bonjour à tous'), reason: a);
    }
    // Sans tri : 99 + 99×98 ≈ 9 800 paquets.
    print('routeur $n personnes : $sent paquets pour 1 message');
    expect(sent, lessThan(3 * n));
    net.stop();
  });

  test('80 téléphones en Bluetooth éparpillés (5-6 voisins chacun) : tout arrive', () async {
    final net = SimNet();
    const n = 80;
    final rnd = Random(7);
    final names = [for (var i = 0; i < n; i++) 'b$i'];
    final pos = {
      for (final a in names) a: Point(rnd.nextDouble(), rnd.nextDouble()),
    };
    for (final a in names) {
      net.add(a);
    }
    final deg = {for (final a in names) a: 0};
    // Chaque téléphone se relie à ses plus proches voisins (6 liaisons max).
    for (final a in names) {
      final near = names.where((b) => b != a).toList()
        ..sort(
          (x, y) => pos[a]!
              .distanceTo(pos[x]!)
              .compareTo(pos[a]!.distanceTo(pos[y]!)),
        );
      for (final b in near.take(4)) {
        if (deg[a]! >= 6 || deg[b]! >= 6) continue;
        if (net.nodes[a]!.links.containsKey('proche:$b')) continue;
        net.link(a, b, kind: 'proche');
        deg[a] = deg[a]! + 1;
        deg[b] = deg[b]! + 1;
      }
    }
    await net.settle();
    await waitNb(net);
    final sent = await sendAndCount(net, 'b0', 'salut le réseau');
    final got = names
        .where((a) => net.texts(a).contains('salut le réseau'))
        .length;
    final links = deg.values.fold(0, (s, d) => s + d);
    print(
      'bluetooth $n téléphones, $links bouts de liaison : $sent paquets, reçu par $got/$n',
    );
    // Le graphe peut avoir des îlots coupés du reste : on compare au plus
    // grand groupe joignable.
    final reach = _reachable(net, 'b0');
    final dist = _dist(net, 'b0');
    print(
      'manquent : ${[for (final a in names)
        if (!net.texts(a).contains('salut le réseau')) '$a@${dist[a]}']} ; distance max ${dist.values.reduce(max)}',
    );
    expect(got, reach.length);
    expect(sent, lessThan(links));
    net.stop();
  });
}

Set<String> _reachable(SimNet net, String from) {
  final seen = {from};
  final todo = [from];
  while (todo.isNotEmpty) {
    final a = todo.removeLast();
    for (final k in net.nodes[a]!.links.keys) {
      final b = k.substring(k.indexOf(':') + 1);
      if (seen.add(b)) todo.add(b);
    }
  }
  return seen;
}

Map<String, int> _dist(SimNet net, String from) {
  final d = {from: 0};
  final todo = [from];
  for (var i = 0; i < todo.length; i++) {
    final a = todo[i];
    for (final k in net.nodes[a]!.links.keys) {
      final b = k.substring(k.indexOf(':') + 1);
      if (!d.containsKey(b)) {
        d[b] = d[a]! + 1;
        todo.add(b);
      }
    }
  }
  return d;
}
