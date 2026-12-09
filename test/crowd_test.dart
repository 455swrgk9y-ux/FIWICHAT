@Timeout(Duration(minutes: 4))
library;

// Foule : relais malin (sans se faire piéger), priorité aux messages sur les
// photos, et beaucoup de monde avec un mauvais signal.
import 'dart:async';
import 'dart:convert';

import 'package:fiwichat/link_queue.dart';
import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim.dart';

void main() {
  test(
    'un tricheur qui se dit relié à tout le monde ne coupe personne',
    () async {
      final net = SimNet();
      for (final n in ['A', 'L', 'C', 'D']) {
        net.add(n);
      }
      net.link('A', 'L');
      net.link('L', 'C');
      net.link('C', 'D');
      await Future.delayed(const Duration(seconds: 3));
      await net.settle();
      // L prétend être relié à D (c'est faux).
      final fake = jsonEncode({
        't': 'nb',
        'id': 'faux-nb-1',
        'h': 0,
        'n': [net.id('D').substring(0, 8), net.id('A').substring(0, 8)],
      });
      net.nodes['C']!.receive(fake, 'wifi:L');
      net.nodes['A']!.send(kGroupId, 'pour tout le monde');
      await net.settle();
      expect(net.texts('D'), contains('pour tout le monde'));
      net.stop();
    },
  );

  test('une liaison qui vient de casser : les autres le savent tout de suite', () async {
    final net = SimNet();
    for (final n in ['S', 'A', 'B', 'Q']) {
      net.add(n);
    }
    net.link('S', 'A');
    net.link('A', 'B');
    net.link('A', 'Q');
    net.link('B', 'Q');
    await Future.delayed(const Duration(seconds: 3));
    await net.settle();
    net.nodes['S']!.send(kGroupId, 'avant');
    await net.settle();
    expect(net.texts('Q'), contains('avant'));
    // A perd Q, et S écrit aussitôt : B doit faire suivre à Q (A ne peut plus).
    net.cut('A', 'Q');
    net.nodes['S']!.send(kGroupId, 'juste après');
    await net.settle();
    expect(net.texts('Q'), contains('juste après'));
    net.stop();
  });

  test(
    'une chaîne de 6 qui s\'allume d\'un coup : chacun connaît la clé de tous',
    () async {
      final net = SimNet();
      final names = ['A', 'B', 'C', 'D', 'E', 'F'];
      for (final n in names) {
        net.add(n);
      }
      for (var i = 0; i < names.length - 1; i++) {
        net.link(names[i], names[i + 1]);
      }
      await net.settle();
      for (final x in names) {
        for (final y in names) {
          if (x == y) continue;
          expect(
            net.nodes[x]!.people[net.id(y)]?.encId,
            isNotNull,
            reason: '$x connaît $y',
          );
        }
      }
      net.stop();
    },
  );

  test('message privé reçu avant la clé de l\'expéditeur : l\'accusé part tout de suite (clé de secours)', () async {
    final net = SimNet();
    for (final n in ['A', 'B']) {
      net.add(n);
    }
    net.link('A', 'B');
    await net.settle();
    final b = net.nodes['B']!;
    // B oublie la clé de A (comme s'il n'avait pas encore reçu son annonce).
    b.people[net.id('A')]!.encId = null;
    net.nodes['A']!.send(net.id('B'), 'coucou');
    await net.settle();
    expect(net.texts('B', net.id('A')), ['coucou']);
    // L'accusé part avec la clé de secours tirée de l'identité de A :
    // pas besoin d'attendre sa prochaine annonce.
    final mine = net.nodes['A']!.conversations[net.id('B')]!.single;
    expect(mine.delivered, isTrue);
    net.stop();
  });

  test(
    'un paquet apporté par un rattrapage est toujours refait suivre',
    () async {
      final net = SimNet();
      for (final n in ['S', 'X', 'P0', 'P', 'Q']) {
        net.add(n);
      }
      net.link('P0', 'P');
      net.link('P0', 'Q');
      net.link('P', 'Q');
      net.link('S', 'X'); // S écrit loin de là ; on récupère son paquet signé.
      await Future.delayed(const Duration(seconds: 3));
      await net.settle();
      net.nodes['S']!.send(kGroupId, 'rattrapé');
      await net.settle();
      final frame = net.frames('grp').first.$4;
      final p = SimNet.decode(frame)..['bf'] = 1;
      // P0 l'apporte à P seul (réponse à sa demande de rattrapage) : Q ne l'a
      // pas, même si P0 et Q sont voisins. P doit le faire suivre à Q.
      net.nodes['P']!.receive(jsonEncode(p), 'wifi:P0');
      await net.settle();
      expect(net.texts('P'), contains('rattrapé'));
      expect(net.texts('Q'), contains('rattrapé'));
      net.stop();
    },
  );

  test(
    'sur un routeur, chacun reçoit une seule copie (pas une par voisin)',
    () async {
      final net = SimNet();
      const n = 12;
      final names = [for (var i = 0; i < n; i++) 'r$i'];
      for (final a in names) {
        net.add(a);
      }
      for (var i = 0; i < n; i++) {
        for (var j = i + 1; j < n; j++) {
          net.link(names[i], names[j]);
        }
      }
      await Future.delayed(const Duration(seconds: 3));
      await net.settle();
      final before = net.frames('grp').length;
      net.nodes['r3']!.send(kGroupId, 'hello');
      await net.settle();
      expect(net.frames('grp').length - before, n - 1);
      for (final a in names) {
        expect(net.texts(a), contains('hello'));
      }
      expect(net.nodes['r5']!.pruned, greaterThan(0));
      net.stop();
    },
  );

  test('Wi-Fi + Bluetooth mélangés, une liaison qui casse : tout arrive quand même', () async {
    final net = SimNet();
    for (final n in ['A', 'B', 'C', 'D', 'E']) {
      net.add(n);
    }
    // A, B, C sur le routeur ; C relié à D en Bluetooth, D à E ; B aussi à D.
    net.link('A', 'B');
    net.link('A', 'C');
    net.link('B', 'C');
    net.link('C', 'D', kind: 'proche');
    net.link('B', 'D', kind: 'proche');
    net.link('D', 'E', kind: 'proche');
    await Future.delayed(const Duration(seconds: 3));
    await net.settle();
    net.nodes['A']!.send(kGroupId, 'un');
    await net.settle();
    for (final n in ['B', 'C', 'D', 'E']) {
      expect(net.texts(n), contains('un'), reason: n);
    }
    // La liaison C-D casse : le message suivant passe par B.
    net.cut('C', 'D', kind: 'proche');
    net.nodes['A']!.send(kGroupId, 'deux');
    await net.settle();
    for (final n in ['B', 'C', 'D', 'E']) {
      expect(net.texts(n), contains('deux'), reason: n);
    }
    net.stop();
  });

  test(
    '30 personnes, 10 % des paquets perdus : le rattrapage complète tout',
    () async {
      final net = SimNet();
      const n = 30;
      final names = [for (var i = 0; i < n; i++) 'x$i'];
      for (final a in names) {
        net.add(a);
      }
      for (var i = 0; i < n; i++) {
        for (var j = i + 1; j < n; j++) {
          net.link(names[i], names[j]);
        }
      }
      await Future.delayed(const Duration(seconds: 3));
      await net.settle();
      net.loss = 0.1;
      for (var k = 0; k < 5; k++) {
        net.nodes[names[k]]!.send(kGroupId, 'msg $k');
      }
      await net.settle();
      net.loss = 0;
      // Chacun demande un rattrapage (comme toutes les 2 minutes en vrai).
      for (final a in names) {
        net.nodes[a]!.syncNow();
      }
      await net.settle();
      for (final a in names) {
        for (var k = 0; k < 5; k++) {
          expect(net.texts(a), contains('msg $k'), reason: '$a msg $k');
        }
      }
      net.stop();
    },
  );

  test('un message passe avant les morceaux de photo en attente', () async {
    final written = <String>[];
    final gate = <Completer<void>>[];
    final q = LinkQueue((frames) {
      written.addAll(frames);
      final c = Completer<void>();
      gate.add(c);
      return c.future;
    });
    for (var i = 0; i < 20; i++) {
      q.push('{"t":"fc","id":"c$i"}');
    }
    unawaited(q.pump());
    await Future.delayed(Duration.zero);
    // Un lot de morceaux part ; pendant ce temps un message arrive.
    q.push('{"t":"grp","id":"texte"}');
    gate.removeAt(0).complete();
    await Future.delayed(Duration.zero);
    expect(written[3], '{"t":"grp","id":"texte"}');
    while (gate.isNotEmpty) {
      gate.removeAt(0).complete();
      await Future.delayed(Duration.zero);
    }
    expect(written.length, 21);
  });

  test('file pleine : on jette les vieux morceaux de photo, jamais les messages d\'abord', () {
    final q = LinkQueue((_) async {}, maxBulk: 5);
    for (var i = 0; i < 10; i++) {
      q.push('{"t":"fc","id":"c$i"}');
    }
    q.push('{"t":"grp","id":"m"}');
    expect(q.length, 6);
    expect(q.dropped, 5);
  });

  test('foule : un privé passe avant les annonces et n\'est jamais jeté pour elles', () async {
    final written = <String>[];
    final q = LinkQueue((frames) async => written.addAll(frames), maxHigh: 10);
    for (var i = 0; i < 30; i++) {
      q.push('{"t":"ann","id":"a$i"}');
    }
    q.push('{"t":"dm","id":"prive"}');
    // La file d'annonces a débordé (20 jetées) mais le privé est resté.
    expect(q.dropped, 20);
    await q.pump();
    expect(written.first, '{"t":"dm","id":"prive"}');
    expect(written.length, 11);
  });

  test('foule : un voisin qui inonde d\'annonces ne fait pas refuser les privés', () async {
    final net = SimNet();
    for (final n in ['A', 'B']) {
      net.add(n);
    }
    net.link('A', 'B');
    await net.settle();
    final b = net.nodes['B']!;
    // A envoie sans arrêt des paquets inutiles (2000 par seconde) : la limite
    // générale de B pour A reste vide.
    var i = 0;
    final spam = Timer.periodic(const Duration(milliseconds: 10), (_) {
      for (var k = 0; k < 20; k++) {
        b.receive('{"t":"grp","id":"spam${i++}","h":0}', 'wifi:A');
      }
    });
    await Future.delayed(const Duration(milliseconds: 300));
    net.nodes['A']!.send(net.id('B'), 'toujours là');
    // Tout de suite, sans attendre un rattrapage (qui vient après 4 s).
    await Future.delayed(const Duration(milliseconds: 600));
    spam.cancel();
    expect(net.texts('B', net.id('A')), ['toujours là']);
    net.stop();
  });

  test('foule : au-delà de 4 liaisons Bluetooth, on lâche celle en double', () async {
    final net = SimNet();
    for (final n in ['A', 'B1', 'B2', 'B3', 'B4', 'B5']) {
      net.add(n);
    }
    for (var i = 1; i <= 4; i++) {
      net.link('A', 'B$i', kind: 'proche');
    }
    // B1 est aussi relié à B2 et B3 : la liaison A-B1 est en double.
    net.link('B1', 'B2', kind: 'proche');
    net.link('B1', 'B3', kind: 'proche');
    await Future.delayed(const Duration(seconds: 2));
    await net.settle();
    final a = net.nodes['A']!;
    expect(a.trimCandidate(), isNull); // 4 liaisons : rien à lâcher
    net.link('A', 'B5', kind: 'proche');
    await Future.delayed(const Duration(seconds: 2));
    await net.settle();
    expect(a.trimCandidate(), 'proche:B1');
    // B4 et B5 n'ont que moi : jamais lâchés.
    net.cut('B1', 'B2', kind: 'proche');
    net.cut('B1', 'B3', kind: 'proche');
    await Future.delayed(const Duration(seconds: 2));
    await net.settle();
    expect(a.trimCandidate(), isNull);
    net.stop();
  });
}
