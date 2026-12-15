// Vérification complète (décembre 2026) : les petits trous trouvés en relisant
// toute l'appli.
import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/main.dart';
import 'package:fiwichat/guest_server.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/safety.dart';
import 'package:fiwichat/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sim.dart';

void main() {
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
  });

  test('pseudo : jamais trop long pour les autres, emojis entiers', () {
    expect(pseudoOf('  Ana  '), 'Ana');
    expect(pseudoOf('A' * 80).length, kMaxPseudo);
    // 20 emojis = 40 unités : coupé à 15 emojis (30), sans en casser un.
    final e = pseudoOf('😀' * 20);
    expect(e, '😀' * 15);
    // Seulement des caractères invisibles : pas de pseudo.
    expect(pseudoOf('​​'), isEmpty);
  });

  test('un pseudo coupé est bien accepté par les autres téléphones', () {
    final a = MeshNode(me: Identity.generate(), myName: pseudoOf('😀' * 40));
    final b = MeshNode(me: Identity.generate(), myName: 'Ben');
    final frames = <String>[];
    a.addLink(_Tap(frames));
    a.announceNow();
    expect(frames, isNotEmpty);
    for (final f in frames) {
      b.receive(f, 'x');
    }
    expect(b.people.containsKey(a.myId), isTrue);
  });

  test('nouveau venu qui écrit vite : ses messages en trop arrivent en '
      'quelques secondes, pas 2 minutes plus tard', () async {
    final net = SimNet();
    final a = net.add('Ana'), b = net.add('Ben');
    net.link('Ana', 'Ben');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // Crédit d'un nouveau venu : 10 d'avance, puis 1 par seconde.
    for (var i = 0; i < 13; i++) {
      a.send(kGroupId, 'm$i');
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final early = (b.conversations[kGroupId] ?? []).length;
    expect(early, lessThan(13), reason: 'le frein anti-spam marche toujours');
    await Future<void>.delayed(const Duration(milliseconds: 4500));
    final texts = [for (final m in b.conversations[kGroupId] ?? []) m.text];
    expect(texts.toSet(), {for (var i = 0; i < 13; i++) 'm$i'});
    a.stop();
    b.stop();
  });

  test('saisie limitée comme la comptent les autres (emoji = 2)', () {
    final f = Utf16Limit(5);
    TextEditingValue go(String t) => f.formatEditUpdate(
      TextEditingValue.empty,
      TextEditingValue(text: t),
    );
    expect(go('abc').text, 'abc');
    expect(go('abcdefgh').text, 'abcde');
    expect(go('ab😀😀').text, 'ab😀');
  });

  testWidgets('message trop long : impossible à taper (les autres le refuseraient)', (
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
    await tester.enterText(find.byType(TextField), 'x' * (kMaxText + 500));
    await tester.pump();
    final tf = tester.widget<TextField>(find.byType(TextField));
    expect(tf.controller!.text.length, kMaxText);
    expect(find.text('$kMaxText / $kMaxText'), findsOneWidget);
  });

  testWidgets('changer de pseudo depuis les Réglages', (tester) async {
    await phone(tester);
    final mesh = MeshNode(me: Identity.generate(), myName: 'Ana');
    final services = AppServices(mesh);
    await tester.pumpWidget(
      FiwiApp(
        home: Builder(
          builder: (ctx) => SettingsScreen(
            myName: () => '${mesh.myName} #${mesh.myTag}',
            onRename: (c) => changePseudo(c, services),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Ana #${mesh.myTag}'), findsOneWidget);
    await tester.tap(find.byKey(const Key('settings-rename')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('pseudo-field')), '  Anaïs  ');
    await tester.tap(find.byKey(const Key('pseudo-ok')));
    await tester.pumpAndSettle();
    expect(mesh.myName, 'Anaïs');
    expect(find.text('Anaïs #${mesh.myTag}'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('name'), 'Anaïs');
  });

  testWidgets('Wi-Fi invité resté ouvert : rappel sur l\'accueil, et Fermer', (
    tester,
  ) async {
    await phone(tester);
    final closed = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fiwichat/wifi'), (
          call,
        ) async {
          closed.add(call.method);
          return null;
        });
    final mesh = MeshNode(me: Identity.generate(), myName: 'Moi');
    final services = AppServices(mesh);
    await tester.pumpWidget(FiwiApp(home: HomeScreen(services: services)));
    await tester.pump();
    expect(find.byKey(const Key('guest-open-banner')), findsNothing);
    services.guests.hotspot = GuestHotspot(
      'DIRECT-FC-FIWICHAT-ABCD',
      'motdepasse',
      '192.168.49.1',
    );
    await tester.pump();
    expect(find.byKey(const Key('guest-open-banner')), findsOneWidget);
    expect(find.textContaining('DIRECT-FC-FIWICHAT-ABCD'), findsOneWidget);
    await tester.tap(find.byKey(const Key('guest-close')));
    await tester.pump();
    expect(find.byKey(const Key('guest-open-banner')), findsNothing);
    expect(closed, contains('stopGuestHotspot'));
  });
}

class _Tap implements Link {
  _Tap(this.out);
  final List<String> out;
  @override
  String get key => 'tap';
  @override
  String get kind => 'wifi';
  @override
  void send(String frame) => out.add(frame);
}
