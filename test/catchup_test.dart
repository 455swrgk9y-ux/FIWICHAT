// Rattrapage : ce qu'on a manqué hors de portée revient tout seul quand on
// retrouve quelqu'un (routeur, Bluetooth, page invité), sans doublon, sans
// que les relais puissent lire les messages privés.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sim.dart';

void main() {
  late SimNet net;
  setUp(() => net = SimNet());
  tearDown(() => net.stop());

  test('le salon manqué revient, dans l\'ordre, sans doublon', () async {
    for (final n in ['A', 'B', 'C']) {
      net.add(n);
    }
    net.link('A', 'B');
    net.link('B', 'C');
    await net.settle();
    net.cut('B', 'C'); // C sort de portée
    for (var i = 1; i <= 6; i++) {
      net.nodes['A']!.send(kGroupId, 'msg $i');
      await Future.delayed(const Duration(milliseconds: 20));
    }
    net.nodes['C']!.send(kGroupId, 'C seul');
    await net.settle();
    expect(net.texts('C'), ['C seul']);
    net.link('B', 'C', kind: 'proche'); // revient, par le Bluetooth cette fois
    await net.settle();
    expect(net.texts('C'), [
      'msg 1',
      'msg 2',
      'msg 3',
      'msg 4',
      'msg 5',
      'msg 6',
      'C seul',
    ]);
    // Et A récupère le message que C avait écrit seul (renvoi automatique).
    expect(net.texts('A'), contains('C seul'));
    // Plusieurs coupures / retours de suite : jamais de doublon.
    for (var k = 0; k < 4; k++) {
      net.cut('B', 'C', kind: 'proche');
      net.link('B', 'C', kind: 'proche');
      await net.settle();
    }
    expect(net.texts('C').length, 7);
    expect(net.texts('A').length, 7);
    expect(net.texts('B').length, 7);
    // Une seule notification groupée pour C pendant le rattrapage, pas 6.
    expect(net.notices['C']!.length, lessThan(3));
  });

  test('message privé apporté par un relais quand l\'expéditeur est parti, '
      'accusé de réception rapporté plus tard', () async {
    for (final n in ['A', 'B', 'C']) {
      net.add(n);
    }
    net.link('A', 'B');
    net.link('B', 'C');
    await net.settle();
    net.cut('B', 'C');
    net.nodes['A']!.send(net.id('C'), 'secret pour C');
    await net.settle();
    net.isolate('A'); // A part avant que C revienne
    net.link('B', 'C', kind: 'proche');
    await net.settle();
    expect(net.texts('C', net.id('A')), ['secret pour C']);
    expect(net.notices['C']!.single.body, 'secret pour C');
    // Le relais B n'a rien vu, rien reçu, aucune notification.
    expect(net.nodes['B']!.conversations.keys, [kGroupId]);
    expect(net.notices['B'], isEmpty);
    expect(
      net.wire.where((w) => w.$4.contains('secret')),
      isEmpty,
      reason: 'le texte ne passe jamais en clair',
    );
    // A revient : il apprend que C a bien reçu (l'accusé était porté par B).
    final mine = net.nodes['A']!.conversations[net.id('C')]!.single;
    expect(mine.delivered, isFalse);
    net.link('A', 'B', kind: 'proche');
    await net.settle();
    expect(mine.delivered, isTrue);
    expect(net.texts('C', net.id('A')).length, 1);
  });

  test('changement de routeur : nouvelle adresse, rien de perdu', () async {
    for (final n in ['A', 'B']) {
      net.add(n);
    }
    net.link('A', 'B', tag: '-routeur1');
    await net.settle();
    net.nodes['A']!.send(kGroupId, 'avant');
    await net.settle();
    // B passe sur l'autre routeur : l'ancienne liaison meurt, des messages
    // partent pendant le trou, puis la nouvelle adresse apparaît.
    net.cut('A', 'B', tag: '-routeur1');
    net.nodes['A']!.send(kGroupId, 'pendant le trou');
    net.nodes['A']!.send(net.id('B'), 'privé pendant le trou');
    await net.settle();
    net.link('A', 'B', tag: '-routeur2');
    await net.settle();
    expect(net.texts('B'), ['avant', 'pendant le trou']);
    expect(net.texts('B', net.id('A')), ['privé pendant le trou']);
    expect(
      net.nodes['A']!.conversations[net.id('B')]!.single.delivered,
      isTrue,
    );
  });

  test('un message effacé ne revient pas avec le rattrapage', () async {
    net.add('A');
    net.add('B');
    net.link('A', 'B');
    await net.settle();
    net.nodes['A']!.send(kGroupId, 'à effacer');
    net.nodes['A']!.send(kGroupId, 'à garder');
    await net.settle();
    final b = net.nodes['B']!;
    b.deleteMessage(kGroupId, b.conversations[kGroupId]!.first);
    // Même après un redémarrage de B (effacement gardé en mémoire).
    final saved = b.exportState();
    final b2 = MeshNode(me: b.me, myName: 'B')..importState(saved);
    expect(b2.conversations[kGroupId]!.map((m) => m.text), ['à garder']);
    net.cut('A', 'B');
    net.link('A', 'B');
    await net.settle();
    expect(net.texts('B'), ['à garder']);
  });

  test('un message modifié pendant le rattrapage est refusé', () async {
    net.add('B');
    final a = Identity.generate();
    final p = <String, dynamic>{
      't': 'grp',
      'id': 'x1',
      'h': 0,
      'src': a.id,
      'name': 'A',
      'text': 'vrai',
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    p['sig'] = a.sign(MeshNode.grpFields(p));
    final b = net.nodes['B']!;
    b.receive(jsonEncode({...p, 'text': 'faux', 'bf': 1}), 'x');
    b.receive(jsonEncode({...p, 'id': 'x2', 'bf': 1}), 'x'); // autre id
    expect(b.conversations[kGroupId], isEmpty);
    b.receive(jsonEncode({...p, 'bf': 1}), 'x');
    expect(net.texts('B'), ['vrai']);
  });

  test('demande de rattrapage : jamais relayée, bornée, '
      'ignorée si elle vient de nulle part', () async {
    for (final n in ['A', 'B', 'C']) {
      net.add(n);
    }
    net.link('A', 'B');
    net.link('B', 'C');
    await net.settle();
    net.nodes['A']!.send(kGroupId, 'x');
    await net.settle();
    final syns = net.frames('syn').toList();
    expect(syns, isNotEmpty);
    // Une demande de A n'arrive qu'à B (son voisin), jamais à C.
    for (final s in syns) {
      expect(SimNet.decode(s.$4)['h'], 0);
    }
    final b = net.nodes['B']!;
    final before = b.caughtUpSent;
    // Demande d'un inconnu (pas une liaison) ou trop grosse : ignorée.
    b.receive(
      jsonEncode({'t': 'syn', 'id': 's1', 'h': 0, 'since': 0, 'have': []}),
      'nulle-part',
    );
    b.receive(
      jsonEncode({
        't': 'syn',
        'id': 's2',
        'h': 0,
        'since': 0,
        'have': List.filled(1300, 'aa'),
      }),
      'wifi:A',
    );
    await Future.delayed(const Duration(milliseconds: 500));
    expect(b.caughtUpSent, before);
  });

  test('page invité : elle reçoit les derniers messages en arrivant', () async {
    net.add('Hote');
    net.add('A');
    net.link('Hote', 'A');
    await net.settle();
    net.nodes['A']!.send(kGroupId, 'bonjour avant l\'invité');
    await net.settle();
    net.add('Invite', guest: true);
    net.link('Hote', 'Invite', kind: 'invite');
    await net.settle();
    expect(net.texts('Invite'), ['bonjour avant l\'invité']);
    // Les paquets apportés à l'invité sont signés à l'identique (la page
    // vérifie elle-même la signature d'origine).
    final toGuest = net.wire
        .where((w) => w.$2 == 'Invite' && w.$4.startsWith('{"t":"grp"'))
        .map((w) => SimNet.decode(w.$4))
        .toList();
    expect(toGuest.single['bf'], 1);
    expect(
      verifySig(
        toGuest.single['src'] as String,
        MeshNode.grpFields(toGuest.single),
        toGuest.single['sig'],
      ),
      isTrue,
    );
  });

  test('photo : par le Wi-Fi seulement quand le voisin y est aussi, '
      'et par le Bluetooth quand le Wi-Fi tombe', () async {
    final tmp = await Directory.systemTemp.createTemp('fw');
    addTearDown(() => tmp.delete(recursive: true));
    for (final n in ['A', 'B']) {
      net.add(n).attachMedia(Directory('${tmp.path}/$n'));
    }
    net.link('A', 'B', kind: 'wifi');
    net.link('A', 'B', kind: 'proche');
    await net.settle();
    expect(net.nodes['A']!.fastChunks, isTrue);
    final bytes = Uint8List.fromList(
      List.generate(60000, (i) => Random(i).nextInt(256)),
    );
    await net.nodes['A']!.sendMedia(
      kGroupId,
      bytes,
      kind: 'photo',
      mime: 'image/jpeg',
    );
    await net.settle();
    final fc = net.frames('fc').toList();
    expect(fc, isNotEmpty);
    expect(fc.where((w) => w.$3 == 'proche'), isEmpty);
    final got = net.nodes['B']!.conversations[kGroupId]!.single;
    expect(await File(got.path!).readAsBytes(), bytes);

    // Le Wi-Fi tombe : la photo suivante passe par le Bluetooth.
    net.cut('A', 'B', kind: 'wifi');
    expect(net.nodes['A']!.fastChunks, isFalse);
    net.wire.clear();
    await net.nodes['A']!.sendMedia(
      kGroupId,
      Uint8List.fromList(bytes.reversed.toList()),
      kind: 'photo',
      mime: 'image/jpeg',
    );
    await net.settle();
    expect(net.frames('fc').where((w) => w.$3 == 'proche'), isNotEmpty);
    final got2 = net.nodes['B']!.conversations[kGroupId]!.last;
    expect(got2.path, isNotNull);
  });

  test('photo manquée hors de portée : elle arrive au retour', () async {
    final tmp = await Directory.systemTemp.createTemp('fw');
    addTearDown(() => tmp.delete(recursive: true));
    for (final n in ['A', 'B', 'C']) {
      net.add(n).attachMedia(Directory('${tmp.path}/$n'));
    }
    net.link('A', 'B');
    net.link('B', 'C');
    await net.settle();
    net.cut('B', 'C');
    final bytes = Uint8List.fromList(
      List.generate(40000, (i) => (i * 7) & 255),
    );
    await net.nodes['A']!.sendMedia(
      kGroupId,
      bytes,
      kind: 'photo',
      mime: 'image/jpeg',
      caption: 'photo du jour',
    );
    await net.settle();
    net.isolate('A');
    net.link('B', 'C', kind: 'proche');
    await net.settle();
    final m = net.nodes["C"]!.conversations[kGroupId]!.single;
    expect(m.text, 'photo du jour');
    // Les morceaux arrivent grâce à B (A n'est plus là).
    for (var i = 0; i < 40 && m.path == null; i++) {
      await Future.delayed(const Duration(milliseconds: 250));
    }
    expect(await File(m.path!).readAsBytes(), bytes);
  });

  test('simulation au hasard : 6 téléphones qui bougent pendant 25 tours, '
      'puis tout le monde reçoit tout, une seule fois', () async {
    final rnd = Random(
      int.tryParse(Platform.environment['FW_SEED'] ?? '') ?? 7,
    );
    final names = ['A', 'B', 'C', 'D', 'E', 'F'];
    // FW_LOSS=0.1 : la même chose avec 10 % de paquets perdus.
    final loss = double.tryParse(Platform.environment['FW_LOSS'] ?? '') ?? 0;
    for (final n in names) {
      net.add(n);
    }
    // Au départ tout le monde se connaît (pour avoir les clés de chacun).
    for (var i = 0; i < names.length - 1; i++) {
      net.link(names[i], names[i + 1]);
    }
    await net.settle();
    net.loss = loss;
    final sentGroup = <String>[];
    final sentDm = <(String, String, String)>[];
    final kinds = ['wifi', 'proche'];
    final rounds = int.tryParse(Platform.environment['FW_ROUNDS'] ?? '') ?? 25;
    for (var round = 0; round < rounds; round++) {
      // Quelques liaisons changent (gens qui bougent, routeur qui change).
      for (var k = 0; k < 3; k++) {
        final a = names[rnd.nextInt(6)], b = names[rnd.nextInt(6)];
        if (a == b) continue;
        final kind = kinds[rnd.nextInt(2)];
        if (rnd.nextBool()) {
          net.link(a, b, kind: kind);
        } else {
          net.cut(a, b, kind: kind);
        }
      }
      final who = names[rnd.nextInt(6)];
      if (rnd.nextInt(3) == 0) {
        var to = names[rnd.nextInt(6)];
        if (to == who) to = names[(names.indexOf(who) + 1) % 6];
        final t = 'dm $round $who>$to';
        net.nodes[who]!.send(net.id(to), t);
        sentDm.add((who, to, t));
      } else {
        final t = 'grp $round $who';
        net.nodes[who]!.send(kGroupId, t);
        sentGroup.add(t);
      }
      await Future.delayed(const Duration(milliseconds: 60));
    }
    // Fin : tout le monde se retrouve (une chaîne suffit).
    for (var i = 0; i < names.length - 1; i++) {
      net.link(names[i], names[i + 1], kind: 'wifi');
    }
    await net.settle(max: const Duration(seconds: 90));
    for (var k = 0; loss > 0 && k < 6; k++) {
      for (final n in net.nodes.values) {
        n.syncNow();
      }
      await net.settle();
    }
    for (final n in names) {
      final got = net.texts(n);
      expect(got.toSet(), sentGroup.toSet(), reason: 'salon de $n');
      expect(got.length, sentGroup.length, reason: 'doublon chez $n');
    }
    for (final (from, to, t) in sentDm) {
      final convo = net.texts(to, net.id(from));
      expect(convo.where((x) => x == t).length, 1, reason: t);
      // Le message n'apparaît chez personne d'autre.
      for (final n in names) {
        if (n == to || n == from) continue;
        for (final c in net.nodes[n]!.conversations.values) {
          expect(c.map((m) => m.text), isNot(contains(t)));
        }
      }
      final mine = net.nodes[from]!.conversations[net.id(to)]!.firstWhere(
        (m) => m.text == t,
      );
      if (!mine.delivered) {
        // DIAG temporaire
        final f = net.nodes[to]!, b = net.nodes[from]!;
        // ignore: avoid_print
        print('DIAG $t: to knows from enc=${f.people[b.myId]?.encId != null} '
            'from knows to enc=${b.people[f.myId]?.encId != null} '
            'dmFrames=${net.frames('dm').length} '
            'links=${{for (final n in names) n: net.nodes[n]!.links.keys.toList()}} '
            'pruned=${{for (final n in names) n: net.nodes[n]!.pruned}} '
            'dropped=${{for (final n in names) n: net.nodes[n]!.dropped}}');
        final convo = f.conversations[b.myId]!;
        // ignore: avoid_print
        print('DIAG convo at to: ${convo.map((m) => '${m.text}/${m.mine}').toList()}');
        // ignore: avoid_print
        print('DIAG from convo: ${b.conversations[f.myId]!.map((m) => '${m.text}/${m.delivered}').toList()}');
      }
      expect(mine.delivered, isTrue, reason: 'accusé pour $t');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('mauvais signal : 15 % des paquets perdus, tout finit par arriver '
      'grâce aux petits rattrapages réguliers', () async {
    net = SimNet(loss: 0.15, seed: 3);
    final names = ['A', 'B', 'C', 'D'];
    for (final n in names) {
      net.add(n);
    }
    net.link('A', 'B');
    net.link('B', 'C', kind: 'proche');
    net.link('C', 'D');
    await net.settle();
    // Tout le monde doit connaître les clés de chiffrement avant (annonces).
    for (var i = 0; i < 6; i++) {
      for (final n in net.nodes.values) {
        n.rename(n.myName);
      }
      await Future.delayed(const Duration(milliseconds: 50));
    }
    final sent = <String>[];
    for (var i = 0; i < 30; i++) {
      final who = names[i % 4];
      net.nodes[who]!.send(kGroupId, 'm$i');
      sent.add('m$i');
      await Future.delayed(const Duration(milliseconds: 30));
    }
    net.nodes['A']!.send(net.id('D'), 'privé A>D');
    await net.settle();
    // Quelques rattrapages réguliers (toutes les 2 min dans l'appli).
    net.loss = 0.15;
    for (var k = 0; k < 6; k++) {
      for (final n in net.nodes.values) {
        n.syncNow();
      }
      await net.settle();
    }
    for (final n in names) {
      expect(net.texts(n).toSet(), sent.toSet(), reason: 'salon de $n');
      expect(net.texts(n).length, sent.length, reason: 'doublon chez $n');
    }
    expect(net.texts('D', net.id('A')), ['privé A>D']);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('un tricheur ne peut pas inonder en se faisant passer pour un '
      'rattrapage', () async {
    net.add('B');
    final b = net.nodes['B']!;
    final bad = Identity.generate();
    // 600 messages « rattrapés » d'un coup, depuis 20 voisins différents.
    for (var i = 0; i < 600; i++) {
      final p = <String, dynamic>{
        't': 'grp',
        'id': 'spam$i',
        'h': 0,
        'src': bad.id,
        'name': 'Spam',
        'text': 'pub $i',
        'ts': DateTime.now().millisecondsSinceEpoch,
      };
      p['sig'] = bad.sign(MeshNode.grpFields(p));
      p['bf'] = 1;
      b.receive(jsonEncode(p), 'voisin${i % 20}');
    }
    final shown = b.conversations[kGroupId]!.length;
    expect(shown, lessThan(340)); // 300 d'avance + 5 par seconde
    expect(shown, greaterThan(250)); // un vrai rattrapage passe bien
  });
}
