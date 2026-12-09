// Tests du 2e tour de sécurité : double verrou post-quantique, bourrage,
// salons secrets, zone signée, nouveaux venus, empreinte des mises à jour,
// effacement d'urgence.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/rooms.dart';
import 'package:fiwichat/updates.dart';
import 'package:fiwichat/vault.dart';
import 'package:pinenacl/x25519.dart' as nacl;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers.dart';

/// Liaison en mémoire qui garde une copie de tout ce qui passe.
class TapLink implements Link {
  TapLink(this.key, this.target, this.fromKey, this.wire);
  @override
  final String key;
  final MeshNode target;
  final String fromKey;
  final List<String> wire;
  @override
  String get kind => 'proche';
  @override
  void send(String frame) {
    wire.add(frame);
    scheduleMicrotask(() => target.receive(frame, fromKey));
  }
}

void link(MeshNode a, MeshNode b, List<String> wire) {
  a.addLink(TapLink('to-${b.myName}', b, 'to-${a.myName}', wire));
  b.addLink(TapLink('to-${a.myName}', a, 'to-${b.myName}', wire));
}

Future<void> waitFor(bool Function() ok, {int seconds = 10}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('trop long');
    await Future.delayed(const Duration(milliseconds: 20));
  }
}

const fastRounds = 500; // les vrais salons utilisent 60 000 tours

void main() {
  group('double verrou post-quantique', () {
    test("l'identité garde sa clé post-quantique, même après la rotation", () {
      final id = Identity.generate();
      final again = Identity.fromBase64(id.secretBase64);
      expect(again.pqId, id.pqId);
      expect(id.rotated().pqId, id.pqId);
      expect(validPqKey(id.pqId), isTrue);
      // Ancien format (sans clé post-quantique) : toujours lisible.
      final old = id.secretBase64.split('|pq:').first;
      final upgraded = Identity.fromBase64(old);
      expect(upgraded.id, id.id);
      expect(validPqKey(upgraded.pqId), isTrue);
    });

    test('un message hybride ne s\'ouvre qu\'avec les deux clés', () {
      final alice = Identity.generate(), bob = Identity.generate();
      final sealed = sealPrivate(
        me: alice,
        myName: 'Alice',
        recipientId: bob.id,
        recipientEncId: bob.encId,
        recipientPq: bob.pqId,
        text: 'secret',
        ts: DateTime.now().millisecondsSinceEpoch,
        mid: 'm1',
      );
      final o = openPrivate(bob, sealed['e']!, sealed['c']!)!;
      expect(o.text, 'secret');
      expect(o.hybrid, isTrue);
      // Même clé X25519 mais une autre clé post-quantique : illisible.
      final thief = Identity(bob.signing, bob.encryption);
      expect(openPrivate(thief, sealed['e']!, sealed['c']!), isNull);
      // Quelqu'un d'autre : illisible.
      expect(openPrivate(alice, sealed['e']!, sealed['c']!), isNull);
    });

    test(
      'les clés s\'échangent toutes seules, puis tout est hybride',
      () async {
        final a = MeshNode(me: Identity.generate(), myName: 'A');
        final b = MeshNode(me: Identity.generate(), myName: 'B');
        final wire = <String>[];
        link(a, b, wire);
        a.start();
        b.start();
        await waitFor(
          () => a.people.containsKey(b.myId) && b.people.containsKey(a.myId),
        );
        a.send(b.myId, 'salut');
        await waitFor(() => b.people[a.myId]!.pqKey != null);
        expect(b.people[a.myId]!.pqKey, a.me.pqId);
        b.send(a.myId, 'réponse');
        await waitFor(() => a.people[b.myId]!.pqOk);
        expect(a.people[b.myId]!.pqKey, b.me.pqId);
        wire.clear();
        a.send(b.myId, 'tout est hybride maintenant');
        await waitFor(
          () => (b.conversations[a.myId] ?? []).any(
            (m) => m.text == 'tout est hybride maintenant',
          ),
        );
        // Le paquet ouvert par B était bien hybride.
        final dm = wire
            .map((f) => jsonDecode(f) as Map<String, dynamic>)
            .firstWhere((p) => p['t'] == 'dm');
        expect(openPrivate(b.me, dm['e'], dm['c'])!.hybrid, isTrue);
        // Persistance : la clé post-quantique de B reste connue.
        final a2 = MeshNode(me: a.me, myName: 'A')
          ..importState(a.exportState());
        expect(a2.people[b.myId]!.pqKey, b.me.pqId);
        a.stop();
        b.stop();
        a2.stop();
      },
    );
  });

  group('taille cachée', () {
    test('un « ok » et un long message ont la même taille', () {
      final alice = Identity.generate(), bob = Identity.generate();
      int size(String text) => sealPrivate(
        me: alice,
        myName: 'Alice',
        recipientId: bob.id,
        recipientEncId: bob.encId,
        text: text,
        ts: 1,
        mid: 'm',
      )['c']!.length;
      expect(size('ok'), size('x' * 150));
      expect(size('ok'), lessThan(size('x' * 800)));
      for (final n in [1, 255, 256, 600, 5000, 7000]) {
        final t = padTarget(n);
        expect(t, greaterThanOrEqualTo(n));
        expect(t - n, lessThan(n < 256 ? 256 : n));
      }
    });
  });

  group('salons secrets', () {
    test('PBKDF2-HMAC-SHA512 : résultat officiel', () {
      final out = pbkdf2Sha512(
        Uint8List.fromList(utf8.encode('password')),
        Uint8List.fromList(utf8.encode('salt')),
        2,
      );
      expect(
        out.map((x) => x.toRadixString(16).padLeft(2, '0')).join(),
        'e1d9c16aa681708a45f5c7c4e215ceb66e011a2e9f0040713f18aefdb866d53c'
        'f76cab2868a39b9f7840edce4fef5a82be67335c77a6068e04112754f27ccf4e',
      );
    });

    test('même nom + même mot de passe = même salon', () {
      final r1 = deriveRoomSync(
        'Famille',
        'cheval bleu 42',
        rounds: fastRounds,
      );
      final r2 = deriveRoomSync(
        ' famille ',
        'cheval bleu 42',
        rounds: fastRounds,
      );
      final r3 = deriveRoomSync(
        'Famille',
        'cheval bleu 43',
        rounds: fastRounds,
      );
      expect(r1.id, r2.id);
      expect(r1.key, r2.key);
      expect(r1.id, isNot(r3.id));
    });

    test('seuls les membres lisent ; le relais ne voit rien', () async {
      final a = MeshNode(me: Identity.generate(), myName: 'A');
      final relay = MeshNode(me: Identity.generate(), myName: 'R');
      final c = MeshNode(me: Identity.generate(), myName: 'C');
      final wrong = MeshNode(me: Identity.generate(), myName: 'W');
      final wire = <String>[];
      link(a, relay, wire);
      link(relay, c, wire);
      link(relay, wrong, wire);
      final room = deriveRoomSync(
        'Famille',
        'cheval bleu 42',
        rounds: fastRounds,
      );
      a.joinRoom(room);
      c.joinRoom(room);
      wrong.joinRoom(
        deriveRoomSync('Famille', 'mauvais mot', rounds: fastRounds),
      );
      for (final n in [a, relay, c, wrong]) {
        n.start();
      }
      await Future.delayed(const Duration(milliseconds: 100));
      a.send(room.convo, 'rendez-vous à 18 h');
      await waitFor(() => (c.conversations[room.convo] ?? []).isNotEmpty);
      final got = c.conversations[room.convo]!.single;
      expect(got.text, 'rendez-vous à 18 h');
      expect(got.fromId, a.myId);
      expect(
        wrong.conversations.values.expand((m) => m).where((m) => !m.mine),
        isEmpty,
      );
      expect(
        relay.conversations.values.expand((m) => m).where((m) => !m.mine),
        isEmpty,
      );
      // Sur le réseau : rien de lisible, et la forme d'un message privé.
      final frames = wire.where((f) => f.contains('"t":"dm"')).toList();
      expect(frames, isNotEmpty);
      expect(frames.any((f) => f.contains('rendez-vous')), isFalse);
      expect(frames.any((f) => f.contains(room.id)), isFalse);
      // Persistance du salon.
      final c2 = MeshNode(me: c.me, myName: 'C')..importState(c.exportState());
      expect(c2.rooms[room.id]!.key, room.key);
      // Quitter : clé et messages effacés.
      c.leaveRoom(room.id);
      expect(c.rooms, isEmpty);
      expect(c.conversations[room.convo], isNull);
      for (final n in [a, relay, c, wrong, c2]) {
        n.stop();
      }
    });

    test('un message ne peut pas être recopié dans un autre salon', () {
      final me = Identity.generate();
      final r1 = deriveRoomSync('Un', 'mot de passe 1', rounds: fastRounds);
      final r2 = deriveRoomSync('Deux', 'mot de passe 2', rounds: fastRounds);
      final s = sealRoom(
        room: r1,
        me: me,
        myName: 'Moi',
        mid: 'x',
        text: 'coucou',
        ts: 5,
      );
      expect(openRoom([r1], s['c']!)!.text, 'coucou');
      expect(openRoom([r2], s['c']!), isNull);
      // Recopié tel quel avec la clé de r2 : la signature parle de r1.
      final plain = nacl.SecretBox(r1.key)
          .decrypt(nacl.EncryptedMessage.fromList(base64Decode(s['c']!)));
      final b = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>
        ..['room'] = r2.id;
      final forged = nacl.SecretBox(r2.key)
          .encrypt(utf8.encode(jsonEncode(b)), nonce: Uint8List(24));
      expect(openRoom([r2], base64Encode(forged.asTypedList)), isNull);
    });
  });

  group('tricheurs', () {
    test('une zone signée ne peut plus être changée en route', () {
      final me = MeshNode(me: Identity.generate(), myName: 'Moi');
      final x = Identity.generate();
      Map<String, dynamic> ann(String id, String zone, int ts) {
        final p = <String, dynamic>{
          't': 'ann',
          'id': id,
          'h': 0,
          'z': zone,
          'src': x.id,
          'x': x.encId,
          'name': 'X',
          'ts': ts,
        };
        p['sig'] = x.sign(MeshNode.annFields(p));
        p['sx'] = x.sign(MeshNode.annExtraFields(p));
        return p;
      }

      final t = DateTime.now().millisecondsSinceEpoch;
      me.receive(jsonEncode(ann('a1', '10:10', t)), 'l1');
      expect(me.people[x.id]!.zone, '10:10');
      // Un relais change la zone : refusé.
      me.receive(jsonEncode(ann('a2', '10:10', t + 1)..['z'] = '99:99'), 'l1');
      expect(me.people[x.id]!.zone, '10:10');
      // Un relais retire la 2e signature : refusé aussi.
      me.receive(
        jsonEncode(
          ann('a3', '10:10', t + 2)
            ..['z'] = '99:99'
            ..remove('sx'),
        ),
        'l1',
      );
      expect(me.people[x.id]!.zone, '10:10');
      // La vraie personne change de zone : accepté.
      me.receive(jsonEncode(ann('a4', '11:10', t + 3)), 'l1');
      expect(me.people[x.id]!.zone, '11:10');
      me.stop();
    });

    test('un nouveau venu a un crédit anti-spam réduit', () {
      final me = MeshNode(me: Identity.generate(), myName: 'Moi');
      final fresh = Identity.generate(), old = Identity.generate();
      me.receive(signedAnn(old, 'Ancien', id: 'a1'), 'l1');
      me.receive(signedAnn(fresh, 'Nouveau', id: 'a2'), 'l2');
      me.people[old.id]!.firstSeen = DateTime(2020);
      for (var i = 0; i < 30; i++) {
        me.receive(signedGrp(old, 'Ancien', 'o$i', id: 'o$i'), 'l1');
        me.receive(signedGrp(fresh, 'Nouveau', 'n$i', id: 'n$i'), 'l2');
      }
      final msgs = me.conversations[kGroupId]!;
      expect(msgs.where((m) => m.fromId == old.id).length, 20);
      expect(msgs.where((m) => m.fromId == fresh.id).length, 10);
      me.stop();
    });
  });

  group('mises à jour', () {
    test(
      'un fichier qui ne correspond pas à l\'empreinte est refusé',
      () async {
        final apk = List<int>.generate(100000, (i) => i % 251);
        final good = hash.sha256.convert(apk).toString();
        var sha = good;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) {
          if (req.uri.path == '/dl/version.json') {
            req.response.write('{"build": 15, "sha256": "$sha"}');
          } else {
            req.response.add(apk);
          }
          req.response.close();
        });
        final tmp = await Directory.systemTemp.createTemp('fiwi-up2');
        final u = Updater(releaseBase: 'http://127.0.0.1:${server.port}/dl')
          ..myBuild = 10;
        await u.checkInternet();
        expect(u.offer.value!.sha256, good);
        expect(await u.download(u.offer.value!, tmp), isNotNull);
        sha = '0' * 64;
        u.offer.value = null;
        await u.checkInternet();
        expect(await u.download(u.offer.value!, tmp), isNull);
        expect(File('${tmp.path}/update.apk').existsSync(), isFalse);
        expect(Updater.parseSha('{"sha256":"pas-hex"}'), isNull);
        await tmp.delete(recursive: true);
        await server.close(force: true);
      },
    );
  });

  test("effacement d'urgence : plus rien sur le téléphone", () async {
    // (Dernier test : la liaison Flutter bloque ensuite les vraies connexions.)
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final v = Vault(prefs);
    await v.open();
    await v.writeSecret(Identity.generate().secretBase64);
    await v.writeState('{"historique":1}');
    await v.setPin('1234');
    await v.wipe();
    expect(prefs.getKeys(), isEmpty);
    expect(v.encrypted, isFalse);
    final v2 = Vault(prefs);
    await v2.open();
    expect(await v2.readSecret(), isNull);
    expect(await v2.readState(), isNull);
    expect(await v2.hasPin(), isFalse);
  });
}
