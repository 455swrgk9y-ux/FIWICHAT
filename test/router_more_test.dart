// Routeur : grands réseaux, canal de découverte qui se ferme, chemins des photos.
import 'dart:convert';
import 'dart:io';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/router.dart';
import 'package:fiwichat/transport_lan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('taille du réseau : début, fin, et limite à 1022 adresses', () {
    expect(subnetRange('192.168.1.37', 24), (
      ipToInt('192.168.1.0'),
      ipToInt('192.168.1.255'),
    ));
    expect(subnetRange('10.20.3.200', 22), (
      ipToInt('10.20.0.0'),
      ipToInt('10.20.3.255'),
    ));
    // /16 : on se limite au bloc de 1024 adresses autour de la mienne.
    expect(subnetRange('10.0.77.5', 16), (
      ipToInt('10.0.76.0'),
      ipToInt('10.0.79.255'),
    ));
    expect(subnetRange('pas une adresse', 24), isNull);
    expect(intToIp(ipToInt('172.16.4.9')!), '172.16.4.9');
    expect(ipToInt('1.2.3.256'), isNull);
  });

  test('appel adresse par adresse : tout le grand réseau (/22)', () {
    final lan = LanTransport(MeshNode(me: Identity.generate(), myName: 'A'))
      ..routerAddresses = ['10.20.0.10'];
    expect(lan.sweepTargets().length, 253); // /24 par défaut
    lan.notePrefix('10.20.0.10', 22);
    final t = lan.sweepTargets().map((a) => a.address).toList();
    expect(t.length, 1021); // 1022 adresses moins la mienne
    expect(t, contains('10.20.3.200'));
    expect(t, isNot(contains('10.20.0.10')));
    expect(t, isNot(contains('10.20.3.255')));
    // Valeurs absurdes ignorées.
    lan.notePrefix('10.20.0.10', 99);
    lan.notePrefix(null, 22);
    expect(lan.prefixes['10.20.0.10'], 22);
  });

  test('Android donne l\'adresse et la taille du réseau', () {
    final w = WifiInfo.fromMap({'ip': '10.20.0.10', 'prefix': 22});
    expect(w.ip, '10.20.0.10');
    expect(w.prefix, 22);
    expect(WifiInfo.fromMap({'prefix': 'x'}).prefix, isNull);
  });

  test('réseau d\'une liaison Wi-Fi', () {
    expect(lanNet('lan:192.168.1.23'), '192.168.1');
    expect(lanNet('nb:abc'), isNull);
    expect(lanNet('web:3'), isNull);
  });

  test(
    'canal de découverte fermé par une erreur : rouvert tout seul',
    () async {
      final a = MeshNode(me: Identity.generate(), myName: 'A');
      // Ports à part : les autres tests utilisent les ports normaux en même temps.
      final lan = LanTransport(a, discoveryPort: 45474, chatPort: 45475);
      await lan.start();
      addTearDown(lan.stop);
      lan.breakUdpForTest();
      await Future.delayed(const Duration(milliseconds: 700));
      expect(lan.udpRebinds, 1);
      // Il marche à nouveau : un voisin qui fait signe est trouvé.
      final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      addTearDown(udp.close);
      udp.send(
        utf8.encode(
          jsonEncode({
            'app': kAppTag,
            'node': 'apres-panne',
            'port': kChatPort,
          }),
        ),
        InternetAddress.loopbackIPv4,
        45474,
      );
      await Future.delayed(const Duration(milliseconds: 300));
      expect(a.links.keys, contains('lan:127.0.0.1'));
    },
  );
}
