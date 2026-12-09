// Envoyer sa position : format, distance, direction, et voyage chiffré
// (privé, salon, salon secret, avec une photo), plus l'affichage.
import 'dart:async';
import 'dart:io';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/gps.dart';
import 'package:fiwichat/location.dart';
import 'package:fiwichat/location_ui.dart';
import 'package:fiwichat/main.dart';
import 'package:fiwichat/media.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/rooms.dart';
import 'package:fiwichat/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

const paris = GeoPoint(48.85661, 2.35222, accuracy: 12);
const lyon = GeoPoint(45.76404, 4.83566);

void main() {
  group('format', () {
    test('une position devient une ligne lisible, et revient pareille', () {
      expect(geoLine(paris), '📍 48.85661, 2.35222 · ±12 m');
      final (rest, p) = splitGeo(geoLine(paris));
      expect(rest, '');
      expect(p, paris);
      const old = GeoPoint(-33.8688, 151.2093, accuracy: 40, ageMinutes: 7);
      expect(splitGeo(geoLine(old)).$2, old);
      expect(geoLine(old), endsWith('· il y a 7 min'));
    });

    test('avec une légende sur plusieurs lignes', () {
      final t = withGeo('On est là\nau parc', paris);
      expect(t, 'On est là\nau parc\n📍 48.85661, 2.35222 · ±12 m');
      final (rest, p) = splitGeo(t);
      expect(rest, 'On est là\nau parc');
      expect(p, paris);
    });

    test(
      'un texte normal ou une position impossible ne deviennent pas une carte',
      () {
        for (final t in [
          'salut',
          '📍 chez moi',
          '📍 91.00000, 2.00000',
          '📍 48.0, 200.0',
          '📍 0.00000, 0.00000',
          'avant 📍 48.85661, 2.35222',
          '📍 48.85661, 2.35222 · ±12 m\net après',
        ]) {
          expect(splitGeo(t).$2, isNull, reason: t);
          expect(splitGeo(t).$1, t);
        }
      },
    );

    test('la légende est raccourcie, jamais la position', () {
      final t = withGeo('x' * 3000, paris, maxLength: 2000);
      expect(t.length, lessThanOrEqualTo(2000));
      expect(splitGeo(t).$2, paris);
    });

    test('notifications : "📍 Position" au lieu des chiffres', () {
      expect(MeshNode.noticeBody(geoLine(paris), null), '📍 Position');
      expect(
        MeshNode.noticeBody(withGeo('Je suis là', paris), null),
        'Je suis là · 📍',
      );
      expect(MeshNode.noticeBody('bonjour', null), 'bonjour');
      expect(previewText(geoLine(paris)), '📍 Position');
    });
  });

  group('distance et direction', () {
    test('Paris → Lyon : environ 391 km vers le sud-est', () {
      final d = distanceM(paris, lyon);
      expect(d, closeTo(392000, 3000));
      expect(compassWord(bearingDeg(paris, lyon)), 'sud-est');
      expect(distanceText(paris, lyon), 'à 391 km vers le sud-est');
    });

    test('directions et distances courtes', () {
      const here = GeoPoint(48.0, 2.0);
      expect(compassWord(bearingDeg(here, const GeoPoint(48.01, 2.0))), 'nord');
      expect(compassWord(bearingDeg(here, const GeoPoint(48.0, 2.01))), 'est');
      expect(compassWord(bearingDeg(here, const GeoPoint(47.99, 2.0))), 'sud');
      expect(
        compassWord(bearingDeg(here, const GeoPoint(48.0, 1.99))),
        'ouest',
      );
      expect(compassWord(350), 'nord');
      expect(compassWord(315), 'nord-ouest');
      expect(formatDistance(42), '40 m');
      expect(formatDistance(347), '350 m');
      expect(formatDistance(2440), '2,4 km');
      expect(formatDistance(18300), '18 km');
      expect(distanceText(here, here), 'juste ici, à côté de toi');
    });

    test('lien pour les applis de carte', () {
      expect(
        geoUri(paris, label: 'Ma (position)'),
        'geo:48.856610,2.352220?q=48.856610,2.352220(Ma%20%20position)',
      );
    });

    test('lecture du GPS (Android)', () {
      final f = Fix.fromList([48.85661, 2.35222, 8.4, 3000.0])!;
      expect(f.point.accuracy, 8);
      expect(f.good, isTrue);
      expect(f.toSend.ageMinutes, isNull);
      final old = Fix.fromList([48.85661, 2.35222, 30.0, 600000.0])!;
      expect(old.good, isFalse);
      expect(old.toSend.ageMinutes, 10);
      expect(Fix.fromList([0.0, 0.0, 5.0, 0.0]), isNull);
      expect(Fix.fromList([1.0, 2.0]), isNull);
      expect(Fix.fromList([1.0, 2.0, 9999.0, 0.0])!.point.accuracy, isNull);
    });

    test('hors Android, le GPS ne plante pas : pas de position', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect(
        await GpsReader.quick(wait: const Duration(milliseconds: 300)),
        isNull,
      );
    });
  });

  group('voyage chiffré', () {
    late MeshNode a, relay, c;
    late List<String> wire;

    setUp(() async {
      wire = [];
      a = MeshNode(me: Identity.generate(), myName: 'A');
      relay = MeshNode(me: Identity.generate(), myName: 'R');
      c = MeshNode(me: Identity.generate(), myName: 'C');
      link(a, relay, wire);
      link(relay, c, wire);
      for (final n in [a, relay, c]) {
        n.start();
      }
      await waitFor(
        () => a.people.containsKey(c.myId) && c.people.containsKey(a.myId),
      );
    });

    tearDown(() {
      for (final n in [a, relay, c]) {
        n.stop();
      }
    });

    test(
      'en privé : seul le destinataire la lit, le relais ne voit rien',
      () async {
        a.send(c.myId, withGeo('Rejoins-moi', paris));
        await waitFor(() => (c.conversations[a.myId] ?? []).isNotEmpty);
        final got = c.conversations[a.myId]!.single;
        expect(splitGeo(got.text).$2, paris);
        expect(splitGeo(got.text).$1, 'Rejoins-moi');
        expect(wire.any((f) => f.contains('48.85661')), isFalse);
        expect(wire.any((f) => f.contains('Rejoins')), isFalse);
        expect(
          relay.conversations.values.expand((m) => m).where((m) => !m.mine),
          isEmpty,
        );
      },
    );

    test(
      'dans le salon général : signée, personne ne peut la changer',
      () async {
        a.send(kGroupId, geoLine(paris));
        await waitFor(
          () => (c.conversations[kGroupId] ?? []).any((m) => !m.mine),
        );
        final got = c.conversations[kGroupId]!.firstWhere((m) => !m.mine);
        expect(splitGeo(got.text).$2, paris);
        expect(got.fromId, a.myId);
      },
    );

    test('dans un salon secret : chiffrée avec le mot de passe', () async {
      final room = deriveRoomSync('Famille', 'cheval bleu 42', rounds: 500);
      a.joinRoom(room);
      c.joinRoom(room);
      a.send(room.convo, withGeo('ici', lyon));
      await waitFor(() => (c.conversations[room.convo] ?? []).isNotEmpty);
      expect(splitGeo(c.conversations[room.convo]!.single.text).$2, lyon);
      expect(wire.any((f) => f.contains('45.76404')), isFalse);
    });

    test(
      'avec une photo : la position voyage dans la légende chiffrée',
      () async {
        final tmp = await Directory.systemTemp.createTemp('fiwi-geo');
        addTearDown(() => tmp.delete(recursive: true));
        for (final n in [a, relay, c]) {
          n.attachMedia(Directory('${tmp.path}/${n.myName}'));
        }
        final photo = Uint8List.fromList(List.generate(20000, (i) => i % 251));
        final ok = await a.sendMedia(
          c.myId,
          photo,
          kind: 'photo',
          mime: 'image/jpeg',
          caption: withGeo('Belle vue', paris),
        );
        expect(ok, isTrue);
        await waitFor(
          () => (c.conversations[a.myId] ?? []).any((m) => m.path != null),
          seconds: 20,
        );
        final got = c.conversations[a.myId]!.single;
        expect(got.media!.kind, 'photo');
        expect(splitGeo(got.text).$2, paris);
        expect(wire.any((f) => f.contains('48.85661')), isFalse);
        expect(MeshNode.noticeBody(got.text, got.media), 'Belle vue · 📍');
        expect(MeshNode.noticeBody(geoLine(paris), got.media), '📷 Photo · 📍');
        expect(kMaxMediaBytes, greaterThan(photo.length));
      },
    );
  });

  group('écran', () {
    Future<void> phone(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2160);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
    }

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      AppConfig.locked.value = false;
      AppConfig.pinSet = false;
      AppConfig.textScale.value = 1.0;
      MyPosition.last = null;
    });

    testWidgets('une position reçue s\'affiche en carte, avec la distance', (
      tester,
    ) async {
      await phone(tester);
      final other = Identity.generate();
      final mesh = MeshNode(me: Identity.generate(), myName: 'Moi');
      mesh.conversations[kGroupId] = [
        ChatMessage(
          fromId: other.id,
          fromName: 'Léa',
          text: withGeo('Je suis à la fontaine', lyon),
          time: DateTime.now(),
        ),
      ];
      MyPosition.note(paris);
      await tester.pumpWidget(
        FiwiApp(
          home: ChatScreen(mesh: mesh, convo: kGroupId, title: 'Salon général'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('geo-card')), findsOneWidget);
      expect(find.text('Je suis à la fontaine'), findsOneWidget);
      expect(find.text('Position de Léa'), findsOneWidget);
      expect(find.text('à 391 km vers le sud-est'), findsOneWidget);
      expect(find.textContaining('📍'), findsNothing);

      // "Y aller" : écran avec la flèche.
      await tester.tap(find.byKey(const Key('geo-find')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Rejoindre Léa'), findsOneWidget);
      await tester.pageBack();
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byKey(const Key('geo-card')), findsOneWidget);
    });

    testWidgets('le menu propose "Ma position" et le réglage pour les photos', (
      tester,
    ) async {
      await phone(tester);
      final mesh = MeshNode(me: Identity.generate(), myName: 'Moi');
      await tester.pumpWidget(
        FiwiApp(
          home: ChatScreen(mesh: mesh, convo: kGroupId, title: 'Salon général'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('attach')));
      await tester.pumpAndSettle();
      expect(find.text('Ma position'), findsOneWidget);
      await tester.tap(find.byKey(const Key('geo-attach-switch')));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kGeoAttachPref), isTrue);

      // "Ma position" : la fenêtre cherche le GPS (rien ici, hors téléphone).
      await tester.tap(find.byKey(const Key('attach-geo')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Envoyer ma position'), findsOneWidget);
      final send = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Envoyer'),
          matching: find.byWidgetPredicate((w) => w is FilledButton),
        ),
      );
      expect(send.onPressed, isNull); // pas encore de position
      await tester.tap(find.text('Annuler'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Envoyer ma position'), findsNothing);
      expect(mesh.conversations[kGroupId] ?? [], isEmpty);
    });

    testWidgets('envoyer ma position : le GPS répond, la position part', (
      tester,
    ) async {
      await phone(tester);
      var stopped = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('fiwichat/wifi'),
        (call) async => switch (call.method) {
          'startLocating' => true,
          'locating' => <double>[45.76404, 4.83566, 8.2, 1500],
          'stopLocating' => stopped = true,
          'heading' => 0.0,
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('fiwichat/wifi'),
          null,
        ),
      );
      final mesh = MeshNode(me: Identity.generate(), myName: 'Moi');
      await tester.pumpWidget(
        FiwiApp(
          home: ChatScreen(mesh: mesh, convo: kGroupId, title: 'Salon général'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Je suis au parc');
      await tester.tap(find.byKey(const Key('attach')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('attach-geo')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Position précise : ±8 m'), findsOneWidget);
      await tester.tap(find.byKey(const Key('geo-send')));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final sent = mesh.conversations[kGroupId]!.single;
      expect(sent.text, 'Je suis au parc\n📍 45.76404, 4.83566 · ±8 m');
      expect(stopped, isTrue); // le GPS est coupé après (batterie)
      expect(
        find.text('Ma position'),
        findsOneWidget,
      ); // la carte dans la bulle
    });

    testWidgets('salon secret : le bouton sert à envoyer sa position', (
      tester,
    ) async {
      await phone(tester);
      final mesh = MeshNode(me: Identity.generate(), myName: 'Moi');
      final room = deriveRoomSync('Famille', 'cheval bleu 42', rounds: 500);
      mesh.joinRoom(room);
      await tester.pumpWidget(
        FiwiApp(
          home: ChatScreen(mesh: mesh, convo: room.convo, title: 'Famille'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('attach')));
      await tester.pumpAndSettle();
      expect(find.text('Ma position'), findsOneWidget);
      expect(find.text('Photo de la galerie'), findsNothing);
      expect(find.byKey(const Key('geo-attach-switch')), findsNothing);
    });
  });
}
