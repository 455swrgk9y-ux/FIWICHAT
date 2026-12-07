import 'dart:convert';
import 'dart:io';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/main.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/router.dart';
import 'package:fiwichat/router_screen.dart';
import 'package:fiwichat/settings.dart';
import 'package:fiwichat/transport_lan.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> phone(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2160);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
  }

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('QR code Wi-Fi : format compris par les appareils photo', () {
    expect(
      wifiQrData('Maison', 'secret123'),
      'WIFI:T:WPA;S:Maison;P:secret123;;',
    );
    expect(wifiQrData('Café', ''), 'WIFI:T:nopass;S:Café;;');
    // Les caractères spéciaux sont protégés.
    expect(
      wifiQrData(r'a;b,c:d"e\f', 'p;w'),
      r'WIFI:T:WPA;S:a\;b\,c\:d\"e\\f;P:p\;w;;',
    );
  });

  test('adresses de routeur : Wi-Fi local oui, mobile et invité non', () {
    expect(isRouterAddress('wlan0', '192.168.1.23'), isTrue);
    expect(isRouterAddress('wlan0', '10.0.0.5'), isTrue);
    expect(isRouterAddress('wlan0', '172.20.10.2'), isTrue);
    expect(
      isRouterAddress('wlan0', '192.168.49.12'),
      isFalse,
    ); // Wi-Fi FIWICHAT
    expect(isRouterAddress('p2p-wlan0-0', '192.168.49.1'), isFalse);
    expect(
      isRouterAddress('rmnet_data0', '10.120.3.4'),
      isFalse,
    ); // réseau mobile
    expect(isRouterAddress('wlan0', '8.8.8.8'), isFalse);
  });

  test('alerte « routeur qui bloque » seulement après 45 s et avec du monde à côté', () {
    final t0 = DateTime(2026, 1, 1, 12);
    bool at(int s, {int nearby = 1, DateTime? since}) => isolationSuspected(
      aloneOnWifiSince: since ?? t0,
      nearbyPhones: nearby,
      now: t0.add(Duration(seconds: s)),
    );
    expect(at(10), isFalse);
    expect(at(50), isTrue);
    expect(at(50, nearby: 0), isFalse); // personne autour : rien à dire
    expect(
      isolationSuspected(aloneOnWifiSince: null, nearbyPhones: 3),
      isFalse,
    );
  });

  test('appel adresse par adresse : tout le réseau sauf moi', () {
    final lan = LanTransport(MeshNode(me: Identity.generate(), myName: 'A'));
    lan.routerAddresses = ['192.168.1.20'];
    final t = lan.sweepTargets().map((a) => a.address).toList();
    expect(t.length, 253);
    expect(t, contains('192.168.1.1'));
    expect(t, contains('192.168.1.254'));
    expect(t, isNot(contains('192.168.1.20')));
    expect(t, isNot(contains('192.168.1.255')));
  });

  testWidgets('écran routeur : état, QR code du Wi-Fi, page pour invités', (
    tester,
  ) async {
    await phone(tester);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fiwichat/wifi'), (
          call,
        ) async {
          if (call.method == 'wifiInfo') {
            return {
              'connected': true,
              'ssid': 'Routeur-Maison',
              'internet': false,
              'stayOnWifi': true,
              'gateway': '192.168.1.1',
            };
          }
          return null;
        });
    final services = AppServices(
      MeshNode(me: Identity.generate(), myName: 'Moi'),
    );
    services.lan.routerAddresses = ['192.168.1.20'];
    await tester.pumpWidget(FiwiApp(home: RouterScreen(services: services)));
    await tester.pumpAndSettle();
    expect(find.text('Connecté au Wi-Fi « Routeur-Maison »'), findsOneWidget);
    expect(find.textContaining('n\'a pas internet'), findsOneWidget);
    expect(find.textContaining('données mobiles'), findsWidgets);

    // Créer le QR code du Wi-Fi : le nom est déjà rempli.
    await tester.scrollUntilVisible(
      find.byKey(const Key('router-qr-create')),
      200,
    );
    await tester.ensureVisible(find.byKey(const Key('router-qr-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('router-qr-create')));
    await tester.pumpAndSettle();
    expect(find.text('Routeur-Maison'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('router-pass')), 'motdepasse');
    await tester.tap(find.byKey(const Key('router-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('router-qr-code')), findsOneWidget);
    final saved = await SavedRouter.load();
    expect(saved!.ssid, 'Routeur-Maison');
    expect(saved.password, 'motdepasse');

    // Ceux qui n'ont pas l'appli : l'adresse de la page navigateur.
    await tester.scrollUntilVisible(find.byKey(const Key('router-guest')), 200);
    expect(find.textContaining('http://192.168.1.20:8080'), findsOneWidget);

    // Le guide de dépannage parle de l'isolation des clients et du routeur.
    await tester.scrollUntilVisible(find.byKey(const Key('router-help')), 200);
    await tester.ensureVisible(find.byKey(const Key('router-help')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('router-help')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Isolation des clients'), findsOneWidget);
    expect(find.text('Ouvrir la page du routeur'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('accueil : alerte quand le routeur semble bloquer, et réglages', (
    tester,
  ) async {
    await phone(tester);
    final services = AppServices(
      MeshNode(me: Identity.generate(), myName: 'Moi'),
    );
    await tester.pumpWidget(FiwiApp(home: HomeScreen(services: services)));
    await tester.pump();
    expect(find.byKey(const Key('router-alert')), findsNothing);
    services.routerAlert.value = true;
    await tester.pump();
    expect(find.byKey(const Key('router-alert')), findsOneWidget);
    await tester.tap(find.byKey(const Key('router-alert-fix')));
    await tester.pumpAndSettle();
    expect(find.text('Utiliser un routeur Wi-Fi'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    // L'entrée existe aussi dans les Réglages.
    var opened = false;
    await tester.pumpWidget(
      FiwiApp(home: SettingsScreen(onRouter: () => opened = true)),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-router')),
      200,
    );
    await tester.ensureVisible(find.byKey(const Key('settings-router')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-router')));
    expect(opened, isTrue);
  });

  test('qualité du signal en mots simples', () {
    expect(signalQuality(-45), 'Excellent');
    expect(signalQuality(-60), 'Bon');
    expect(signalQuality(-72), 'Moyen');
    expect(signalQuality(-85), 'Faible');
    expect(signalQuality(null), isNull);
    expect(WifiInfo.fromMap({'rssi': -60}).signalLabel, 'Bon');
  });

  test('une seule connexion gardée ouverte pour plusieurs messages', () async {
    final a = MeshNode(me: Identity.generate(), myName: 'A');
    // Ports à part : d'autres tests utilisent les ports normaux en même temps.
    final lan = LanTransport(a, discoveryPort: 45484, chatPort: 45485);
    await lan.start();
    addTearDown(lan.stop);
    final b = Identity.generate();
    final link = LanLink(InternetAddress.loopbackIPv4, port: 45485);
    addTearDown(link.close);
    link.send(signedAnn(b, 'Bob', id: 'p1'));
    link.send(signedGrp(b, 'Bob', 'un', id: 'p2'));
    await Future.delayed(const Duration(milliseconds: 300));
    link.send(signedGrp(b, 'Bob', 'deux', id: 'p3'));
    link.send(signedGrp(b, 'Bob', 'trois', id: 'p4'));
    await Future.delayed(const Duration(milliseconds: 300));
    expect(a.conversations[kGroupId]!.map((m) => m.text), [
      'un',
      'deux',
      'trois',
    ]);
    expect(link.connects, 1);
    expect(link.connected, isTrue);
    // Connexion coupée : elle se rouvre toute seule au message suivant.
    link.close();
    link.send(signedGrp(b, 'Bob', 'quatre', id: 'p5'));
    await Future.delayed(const Duration(milliseconds: 300));
    expect(a.conversations[kGroupId]!.last.text, 'quatre');
    expect(link.connects, 2);
  });

  test(
    'les voisins présentent leurs voisins (plusieurs routeurs reliés)',
    () async {
      final a = MeshNode(me: Identity.generate(), myName: 'A');
      final lan = LanTransport(a, discoveryPort: 45494, chatPort: 45495);
      await lan.start();
      addTearDown(lan.stop);
      final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      addTearDown(udp.close);
      udp.send(
        utf8.encode(
          jsonEncode({
            'app': kAppTag,
            'node': 'voisin-1',
            'port': kChatPort,
            'peers': ['192.168.7.33', '10.1.2.3', '8.8.8.8', 42],
          }),
        ),
        InternetAddress.loopbackIPv4,
        45494,
      );
      await Future.delayed(const Duration(milliseconds: 300));
      expect(lan.hints.keys, containsAll(['192.168.7.33', '10.1.2.3']));
      expect(
        lan.hints.keys,
        isNot(contains('8.8.8.8')),
      ); // adresse publique ignorée
    },
  );
}
