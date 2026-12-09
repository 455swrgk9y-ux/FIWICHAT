// Relais LoRa (boîtier Meshtastic) : format du boîtier, paquets compactés,
// morceaux perdus redemandés, priorités, et surtout : avec le boîtier les
// messages traversent le fleuve, sans lui ils passent par le reste.
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:fiwichat/lora.dart';
import 'package:fiwichat/lora_device.dart';
import 'package:fiwichat/lora_screen.dart';
import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sim.dart';

/// Les ondes : tout ce qu'un boîtier émet, les autres l'entendent.
class Air {
  Air({this.drop});
  final List<LoraLink> links = [];

  /// Perd certains paquets radio (n° d'émission → perdu).
  bool Function(int n, Uint8List payload)? drop;
  int sent = 0;
  final List<Uint8List> log = [];

  void emit(LoraLink from, Uint8List payload) {
    final n = sent++;
    log.add(payload);
    if (drop?.call(n, payload) ?? false) return;
    for (final l in links) {
      if (identical(l, from)) continue;
      Timer.run(() => l.onAir(payload));
    }
  }
}

LoraLink airLink(
  Air air,
  void Function(String) deliver, {
  String key = 'lora:boitier',
  int seed = 1,
  Duration listen = const Duration(milliseconds: 5),
}) {
  late LoraLink l;
  l = LoraLink(
    transmit: (p) => air.emit(l, p),
    deliver: deliver,
    key: key,
    rnd: Random(seed),
    pace: const Duration(milliseconds: 4),
    listenMax: listen,
    partWait: const Duration(milliseconds: 60),
  );
  air.links.add(l);
  return l;
}

Future<void> waitFor(bool Function() ok, {int ms = 8000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok() && DateTime.now().isBefore(end)) {
    await Future.delayed(const Duration(milliseconds: 20));
  }
}

/// Faux boîtier pour tester LoraBox sans Bluetooth.
class FakeBridge implements LoraBridge {
  String st = 'connecting';
  final List<Uint8List> written = [];
  final List<Uint8List> inbox = [];
  @override
  Future<bool> connect(String address) async => true;
  @override
  Future<void> disconnect() async => st = 'off';
  @override
  Future<Map<String, dynamic>> state() async => {'state': st};
  @override
  Future<bool> write(Uint8List toRadio) async {
    written.add(toRadio);
    return true;
  }

  @override
  Future<List<Uint8List>> read() async {
    final out = List<Uint8List>.of(inbox);
    inbox.clear();
    return out;
  }
}

void main() {
  group('langage du boîtier Meshtastic', () {
    test('demande de configuration et paquet à émettre : octets exacts', () {
      expect(loraWantConfig(5), [0x18, 5]);
      final b = loraToRadio([1, 2, 3], packetId: 0x01020304);
      expect(b, [
        0x0a, 22, // ToRadio.packet
        0x15, 0xff, 0xff, 0xff, 0xff, // to = tout le monde
        0x22, 8, 0x08, 0x80, 0x02, 0x12, 3, 1, 2, 3, // Data(256, payload)
        0x35, 0x04, 0x03, 0x02, 0x01, // id
        0x48, 3, // hop_limit
      ]);
    });

    test('paquet reçu, configuration et file du boîtier', () {
      final m = parseLoraFromRadio(loraFromRadioPacket(0xdeadbeef, [9, 8]))!;
      expect(m.from, 0xdeadbeef);
      expect(m.port, kLoraPort);
      expect(m.payload, [9, 8]);
      final i = parseLoraFromRadio(
        loraFromRadioInfo(
          myNode: 42,
          configComplete: 7,
          region: 3,
          queueFree: 5,
        ),
      )!;
      expect(i.myNode, 42);
      expect(i.configComplete, 7);
      expect(i.region, 3);
      expect(i.txEnabled, isTrue);
      expect(i.queueFree, 5);
      // Texte d'une autre appli (TEXT_MESSAGE_APP) : lu, mais pas pour nous.
      final t = parseLoraFromRadio(loraFromRadioPacket(1, [65], port: 1))!;
      expect(t.port, 1);
      expect(parseLoraFromRadio(Uint8List.fromList([0x12, 50, 1])), isNull);
    });
  });

  group('paquets compactés', () {
    test('textes piégés : on retrouve exactement le même paquet', () {
      final frames = [
        jsonEncode({
          't': 'grp',
          'id': 'abcdef0123456789abcdef01',
          'h': 3,
          'text': 'abcd', // ressemble à du base64
          'name': 'deadbeefcafe', // ressemble à de l'hexa
          'n': -42,
          'f': 1.5,
          'z': null,
          'ok': true,
          'list': [
            1,
            'é👍\u202e',
            false,
            {'x': 'Zm9vYmFy'},
          ],
          'long_key_${'k' * 20}': 'AAAA=',
          'sig': base64Encode(List.generate(64, (i) => i)),
        }),
        '{"t":"ann","id":"x"}',
        'pas du json du tout {',
      ];
      for (final f in frames) {
        expect(unpackFrame(packFrame(f)), f);
      }
      expect(unpackFrame(Uint8List.fromList([9, 1, 2])), isNull);
      expect(unpackFrame(Uint8List.fromList([1, 10, 200])), isNull);
    });

    test('vrais paquets FIWICHAT : plus petits et identiques', () async {
      final net = SimNet();
      net.add('a');
      net.add('b');
      net.link('a', 'b');
      await net.settle();
      net.nodes['a']!.send(net.id('b'), 'Rendez-vous au pont à 18h');
      net.nodes['a']!.send(kGroupId, 'Coucou le quartier');
      await net.settle();
      for (final t in ['ann', 'dm', 'grp']) {
        final f = net.frames(t).first.$4;
        final p = packFrame(f);
        expect(unpackFrame(p), f, reason: t);
        expect(p.length, lessThan(f.length * 0.8), reason: t);
      }
      // Un message du salon tient dans un seul paquet radio.
      expect(
        packFrame(net.frames('grp').first.$4).length,
        lessThan(kLoraChunk),
      );
      net.stop();
    });
  });

  group('liaison LoRa', () {
    test(
      'un privé en 11 morceaux arrive ; un morceau perdu est redemandé',
      () async {
        final net = SimNet();
        net.add('a');
        net.add('b');
        net.link('a', 'b');
        await net.settle();
        net.nodes['a']!.send(net.id('b'), 'Salut');
        await net.settle();
        final dm = net.frames('dm').first.$4;
        net.stop();

        final got = <String>[];
        final air = Air(drop: (n, _) => n == 3); // le 4e paquet se perd
        final a = airLink(air, (_) {});
        final b = airLink(air, got.add, seed: 2);
        a.send(dm);
        await waitFor(() => got.isNotEmpty);
        expect(got, [dm]);
        expect(b.repaired, 1);
        expect(a.sentParts, greaterThan(10));
        a.close();
        b.close();
      },
    );

    test(
      'photos, rattrapages, listes de voisins : jamais par la radio',
      () async {
        final air = Air();
        final a = airLink(air, (_) {});
        a.send('{"t":"fc","id":"1","h":0}');
        a.send('{"t":"syn","id":"2","h":0}');
        a.send('{"t":"nb","id":"3","h":0}');
        a.send('{"t":"zv","id":"4","h":0}');
        a.send('{"t":"grp","id":"5","h":0,"m":{"k":"photo"}}');
        await Future.delayed(const Duration(milliseconds: 100));
        expect(air.sent, 0);
        a.close();
      },
    );

    test('annonce : une par personne toutes les 20 minutes', () async {
      final air = Air();
      final a = airLink(air, (_) {});
      a.send('{"t":"ann","id":"a1","h":0,"src":"P"}');
      a.send('{"t":"ann","id":"a2","h":0,"src":"P"}');
      a.send('{"t":"ann","id":"a3","h":0,"src":"Q"}');
      await waitFor(() => air.sent >= 2, ms: 500);
      await Future.delayed(const Duration(milliseconds: 60));
      expect(air.sent, 2);
      a.close();
    });

    test('déjà entendu dans les airs : on ne le répète pas', () async {
      final air = Air();
      final got = <String>[];
      final a = airLink(air, (_) {});
      final b = airLink(
        air,
        got.add,
        seed: 3,
        listen: const Duration(milliseconds: 300),
      );
      const f = '{"t":"grp","id":"same1","h":0,"text":"x"}';
      a.send(f);
      b.send(f); // b veut relayer le même, mais écoute d'abord
      await Future.delayed(const Duration(milliseconds: 500));
      expect(got, [f]);
      expect(air.sent, 1);
      expect(b.skippedEcho, 1);
      // Et plus tard non plus.
      b.send(f);
      await Future.delayed(const Duration(milliseconds: 50));
      expect(air.sent, 1);
      expect(b.skippedEcho, 2);
      a.close();
      b.close();
    });

    test('les privés passent avant les annonces ; trop gros = pas envoyé', () async {
      final noise = Random(4);
      final air = Air();
      late LoraLink a;
      a = LoraLink(
        transmit: (p) => air.emit(a, p),
        deliver: (_) {},
        rnd: Random(1),
        pace: const Duration(hours: 1), // on émet à la main
        listenMax: Duration.zero,
      );
      a.send('{"t":"ann","id":"a1","h":0,"src":"P","pad":"${'x' * 300}"}');
      a.send('{"t":"dm","id":"d1","h":0,"c":"${'y' * 10}"}');
      a.send(
        '{"t":"dm","id":"big","h":0,"c":"${base64Encode(List.generate(5000, (_) => noise.nextInt(256)))}"}',
      );
      await Future.delayed(const Duration(milliseconds: 20));
      a.flushNow();
      expect(a.skippedBig, 1);
      // 1er paquet émis : le privé.
      expect(
        unpackFrame(Uint8List.sublistView(air.log.first, 9)),
        contains('"d1"'),
      );
      a.close();
    });

    test('file pleine : les annonces partent avant les privés', () async {
      late LoraLink a;
      a = LoraLink(
        transmit: (_) {},
        deliver: (_) {},
        rnd: Random(1),
        pace: const Duration(hours: 1),
        listenMax: Duration.zero,
        maxQueued: 3,
      );
      for (var i = 0; i < 5; i++) {
        a.send('{"t":"ann","id":"a$i","h":0,"src":"P$i"}');
      }
      a.send('{"t":"dm","id":"d1","h":0,"c":"z"}');
      await Future.delayed(const Duration(milliseconds: 20));
      expect(a.queued, lessThanOrEqualTo(3));
      expect(a.droppedFull, greaterThan(0));
      a.close();
    });
  });

  group('maillage avec boîtiers', () {
    // Deux quartiers séparés par le fleuve : a1-a2 d'un côté (Wi-Fi), b1-b2
    // de l'autre. a2 et b1 ont chacun un boîtier LoRa.
    Future<(SimNet, Air, LoraLink, LoraLink)> river() async {
      final net = SimNet();
      for (final n in ['a1', 'a2', 'b1', 'b2']) {
        net.add(n);
      }
      net.link('a1', 'a2');
      net.link('b1', 'b2');
      final air = Air();
      final la = airLink(
        air,
        (f) => net.nodes['a2']!.receive(f, 'lora:boitier'),
      );
      final lb = airLink(
        air,
        (f) => net.nodes['b1']!.receive(f, 'lora:boitier'),
        seed: 9,
      );
      net.nodes['a2']!.addLink(la);
      net.nodes['b1']!.addLink(lb);
      return (net, air, la, lb);
    }

    test(
      'avec le boîtier : le privé traverse le fleuve, l\'accusé revient',
      () async {
        final (net, air, la, lb) = await river();
        await waitFor(() => net.nodes['a1']!.people.containsKey(net.id('b2')));
        expect(net.nodes['a1']!.people.containsKey(net.id('b2')), isTrue);
        net.nodes['a1']!.send(net.id('b2'), 'On se retrouve sur le pont ?');
        net.nodes['a1']!.send(kGroupId, 'Bonjour l\'autre rive');
        await waitFor(
          () =>
              net.texts('b2', net.id('a1')).isNotEmpty &&
              net.texts('b2').contains('Bonjour l\'autre rive') &&
              (net.nodes['a1']!.conversations[net.id('b2')]?.first.delivered ??
                  false),
        );
        expect(net.texts('b2', net.id('a1')), ['On se retrouve sur le pont ?']);
        expect(net.texts('b2'), contains('Bonjour l\'autre rive'));
        expect(
          net.nodes['a1']!.conversations[net.id('b2')]!.first.delivered,
          isTrue,
        );
        // Les relais (boîtiers compris) ne lisent rien : seul b2 a le message.
        expect(net.nodes['b1']!.conversations[net.id('a1')], isNull);
        expect(net.nodes['a2']!.linkCount('lora'), 1);
        expect(la.sentFrames + lb.sentFrames, greaterThan(0));
        la.close();
        lb.close();
        net.stop();
      },
    );

    test(
      'sans boîtier : les messages passent par le reste (Bluetooth)',
      () async {
        final (net, air, la, lb) = await river();
        await waitFor(() => net.nodes['a1']!.people.containsKey(net.id('b2')));
        // Le boîtier s'éteint : la liaison LoRa disparaît…
        la.close();
        lb.close();
        net.nodes['a2']!.removeLink(la.key);
        net.nodes['b1']!.removeLink(lb.key);
        expect(net.nodes['a2']!.linkCount('lora'), 0);
        // … et quelqu'un passe le pont avec son téléphone (Bluetooth).
        net.link('a2', 'b1', kind: 'proche');
        final before = air.sent;
        net.nodes['a1']!.send(net.id('b2'), 'Toujours là ?');
        await waitFor(() => net.texts('b2', net.id('a1')).isNotEmpty);
        expect(net.texts('b2', net.id('a1')), ['Toujours là ?']);
        expect(air.sent, before); // rien n'est passé par la radio
        net.stop();
      },
    );
  });

  group('boîtier relié au téléphone', () {
    setUp(
      () => SharedPreferences.setMockInitialValues({
        'lora_addr': 'AA:BB',
        'lora_name': 'Heltec',
      }),
    );

    test('relié = liaison ajoutée ; éteint = liaison retirée', () async {
      final net = SimNet();
      final mesh = net.add('a');
      final fake = FakeBridge();
      final box = LoraBox(mesh, bridge: fake, poll: const Duration(hours: 1));
      await box.start();
      expect(box.hasBox, isTrue);
      await box.tick();
      expect(box.state, LoraState.searching);
      expect(mesh.linkCount('lora'), 0);
      expect(loraStatusText(box).$1, contains('pas à portée'));

      fake.st = 'connected';
      await box.tick();
      expect(fake.written.first.first, 0x18); // want_config_id
      fake.inbox.add(loraFromRadioInfo(myNode: 7, region: 3));
      fake.inbox.add(loraFromRadioInfo(configComplete: 1));
      await box.tick();
      expect(box.state, LoraState.connected);
      expect(mesh.linkCount('lora'), 1);
      expect(loraStatusText(box).$2, isTrue);

      // Un paquet d'un autre boîtier arrive jusqu'au maillage.
      final other = SimNet().add('z');
      final ann = other.encodeAnnForTest();
      final parts = <Uint8List>[];
      late LoraLink src;
      src = LoraLink(
        transmit: parts.add,
        deliver: (_) {},
        pace: const Duration(hours: 1),
        listenMax: Duration.zero,
      );
      src.send(ann);
      await Future.delayed(const Duration(milliseconds: 10));
      src.flushNow();
      src.close();
      other.stop();
      for (final p in parts) {
        fake.inbox.add(loraFromRadioPacket(99, p));
      }
      // Notre propre écho (même numéro de boîtier) est ignoré.
      fake.inbox.add(loraFromRadioPacket(7, parts.first));
      await box.tick();
      await waitFor(() => mesh.people.containsKey(other.myId), ms: 2000);
      expect(mesh.people.containsKey(other.myId), isTrue);

      fake.st = 'connecting';
      await box.tick();
      expect(mesh.linkCount('lora'), 0);
      box.dispose();
      net.stop();
    });

    test('région pas réglée : on le dit', () async {
      final net = SimNet();
      final mesh = net.add('a');
      final fake = FakeBridge()..st = 'connected';
      final box = LoraBox(mesh, bridge: fake, poll: const Duration(hours: 1));
      await box.start();
      fake.inbox.add(
        loraFromRadioInfo(myNode: 7, region: 0, configComplete: 1),
      );
      await box.tick();
      await box.tick();
      expect(box.state, LoraState.noRegion);
      expect(loraStatusText(box).$1, contains('région'));
      await box.forget();
      expect(box.hasBox, isFalse);
      expect(mesh.linkCount('lora'), 0);
      box.dispose();
      net.stop();
    });
  });
}

extension on MeshNode {
  /// Une annonce signée de ce téléphone (comme celles qu'il émet).
  String encodeAnnForTest() {
    final captured = <String>[];
    addLink(_Cap(captured));
    return captured.firstWhere((f) => f.startsWith('{"t":"ann"'));
  }
}

class _Cap implements Link {
  _Cap(this.out);
  final List<String> out;
  @override
  String get key => 'cap';
  @override
  String get kind => 'wifi';
  @override
  void send(String frame) => out.add(frame);
}
