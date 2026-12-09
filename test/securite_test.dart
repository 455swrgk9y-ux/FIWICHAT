// Tests des protections ajoutées par l'audit de sécurité.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/guest_http.dart';
import 'package:fiwichat/media.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/safety.dart';
import 'package:fiwichat/transport_lan.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Map<String, dynamic> _meta({String f = 'AbC_d-12', String t = 'image/jpeg'}) =>
    {
      'f': f,
      'k': 'photo',
      't': t,
      's': 100,
      'n': 1,
      'key': base64Encode(Uint8List(32)),
      'no': base64Encode(Uint8List(24)),
      'hs': 'AAAAAAAA',
    };

void main() {
  group('fichiers', () {
    test("un identifiant de fichier ne peut pas sortir du dossier", () {
      expect(validFid('AbC_d-12'), isTrue);
      expect(validFid(base64Url.encode(List.filled(12, 255))), isTrue);
      for (final bad in ['../x', '..', 'a/b', r'a\b', 'a.b', '', 'x' * 41]) {
        expect(validFid(bad), isFalse, reason: bad);
      }
      expect(MediaMeta.fromJson(_meta()), isNotNull);
      expect(MediaMeta.fromJson(_meta(f: '../../shared_prefs/x')), isNull);
    });

    test('jamais de page web ni de SVG déguisés en photo', () {
      expect(validMime('photo', 'image/jpeg'), isTrue);
      expect(validMime('audio', 'audio/webm'), isTrue);
      expect(validMime('audio', 'video/3gpp'), isTrue);
      for (final bad in [
        'text/html',
        'image/svg+xml',
        'application/xhtml+xml',
        'video/mp4',
        'IMAGE/JPEG',
        'image/jpeg; x=<script>',
      ]) {
        expect(validMime('photo', bad), isFalse, reason: bad);
      }
      expect(MediaMeta.fromJson(_meta(t: 'text/html')), isNull);
      expect(MediaMeta.fromJson(_meta(t: 'image/svg+xml')), isNull);
    });

    test("une photo privée déjà reçue n'est jamais renvoyée avec la clé d'un autre", () async {
      final tmp = await Directory.systemTemp.createTemp('fiwi-sec');
      final sent = <String>[];
      final done = <String>[];
      final store = MediaStore(tmp, sendFrame: sent.add)
        ..onComplete = (fid, _) => done.add(fid);
      final photo = Uint8List.fromList(List.generate(20000, (i) => i % 256));
      final real = await prepareMedia(photo, 'photo', 'image/jpeg');
      File(store.pathFor(real.meta)).writeAsBytesSync(photo);
      // Le tricheur a vu passer l'identifiant, et fabrique une fausse
      // description avec SA clé.
      final other = await prepareMedia(
        Uint8List.fromList(List.filled(20000, 7)),
        'photo',
        'image/jpeg',
      );
      final fake = MediaMeta.fromJson({
        ...other.meta.toJson(),
        'f': real.meta.fid,
      })!;
      store.expect(fake);
      await Future.delayed(const Duration(milliseconds: 800));
      expect(done, isEmpty);
      await store.onNeed(real.meta.fid, [0, 1, 2]);
      expect(sent, isEmpty);
      // La vraie description, elle, fonctionne.
      store.expect(real.meta);
      await Future.delayed(const Duration(milliseconds: 800));
      expect(done, [real.meta.fid]);
      await tmp.delete(recursive: true);
    });
  });

  group('pseudos', () {
    test('caractères invisibles et texte retourné retirés', () {
      expect(cleanName('Al\u200Bice'), 'Alice');
      expect(cleanName('\u202EecilA'), 'ecilA');
      expect(cleanName('  Bob   Léon '), 'Bob Léon');
      expect(cleanName('\u200B\u200B'), '');
      expect(cleanText('abc\u202Edef'), 'abcdef');
      expect(cleanText('Salut 👋 ça va ?'), 'Salut 👋 ça va ?');
    });

    test('les pseudos sosies sont reconnus', () {
      final alice = nameSkeleton('Alice');
      expect(nameSkeleton('\u0410lice'), alice); // A cyrillique
      expect(nameSkeleton('ALICE'), alice);
      expect(nameSkeleton('Al1ce'), isNot(alice)); // 1 -> l, pas i
      expect(nameSkeleton('A l i c e'), alice);
      expect(
        nameSkeleton('\uFF21\uFF4C\uFF49\uFF43\uFF45'),
        alice,
      ); // pleine largeur
      expect(nameSkeleton('Léa'), nameSkeleton('Lea'));
      expect(nameSkeleton('Bob'), isNot(alice));
    });

    test('un imitateur de contact connu est signalé', () async {
      final me = MeshNode(me: Identity.generate(), myName: 'Moi');
      final alice = Identity.generate(), fake = Identity.generate();
      me.receive(signedAnn(alice, 'Alice', id: 'a1'), 'l1');
      me.send(alice.id, 'coucou');
      // Quelqu'un d'autre prend « \u0410lice » (A cyrillique).
      me.receive(signedAnn(fake, '\u0410lice', id: 'a2'), 'l2');
      expect(me.isImpostor(me.people[fake.id]!), isTrue);
      expect(me.isImpostor(me.people[alice.id]!), isFalse);
      expect(me.impostorWarning(fake.id), contains('Imitation'));
      // Le vrai contact vérifié en face à face n'est jamais signalé.
      me.people[fake.id]!.verified = true;
      expect(me.isImpostor(me.people[fake.id]!), isFalse);
      me.stop();
    });

    test('un pseudo invisible est refusé', () {
      final me = MeshNode(me: Identity.generate(), myName: 'Moi');
      final x = Identity.generate();
      me.receive(signedAnn(x, '\u200B\u200B'), 'l1');
      expect(me.people[x.id], isNull);
      me.stop();
    });
  });

  group('dates', () {
    test('un message venu du futur est refusé', () {
      final now = DateTime.now();
      expect(tooNew(now.millisecondsSinceEpoch), isFalse);
      expect(
        tooNew(now.add(const Duration(hours: 2)).millisecondsSinceEpoch),
        isFalse,
      );
      expect(
        tooNew(now.add(const Duration(days: 3)).millisecondsSinceEpoch),
        isTrue,
      );
      final me = MeshNode(me: Identity.generate(), myName: 'Moi');
      final x = Identity.generate();
      final future = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      me.receive(signedGrp(x, 'X', 'je reviens du futur', ts: future), 'l1');
      expect(me.conversations[kGroupId] ?? const [], isEmpty);
      me.receive(signedGrp(x, 'X', 'normal', id: 'g2'), 'l1');
      expect(me.conversations[kGroupId]!.single.text, 'normal');
      me.stop();
    });
  });

  group('réseau', () {
    test('une ligne sans fin coupe la connexion', () async {
      Future<List<String>> run(List<String> parts, int max) =>
          boundedLines(Stream.fromIterable(parts), max).toList();
      expect(await run(['ab\ncd', 'e\n', 'f'], 10), ['ab', 'cde', 'f']);
      expect(await run(['a\r\n\nb\n'], 10), ['a', 'b']);
      expect(run(['x' * 11], 10), throwsFormatException);
      expect(run(['xxxxxx', 'xxxxxx'], 10), throwsFormatException);
    });

    test('adresse du téléphone : chiffres seulement', () {
      expect(hostIsIp('192.168.49.1:8080'), isTrue);
      expect(hostIsIp('[fe80::1]:8080'), isTrue);
      expect(hostIsIp('localhost:8080'), isTrue);
      expect(hostIsIp('evil.example.com'), isFalse);
      expect(hostIsIp('evil.example.com:8080'), isFalse);
      expect(sameOrigin(null, '192.168.49.1:8080'), isTrue);
      expect(
        sameOrigin('http://192.168.49.1:8080', '192.168.49.1:8080'),
        isTrue,
      );
      expect(sameOrigin('http://evil.com', '192.168.49.1:8080'), isFalse);
      expect(
        sameOrigin('http://192.168.49.1:9999', '192.168.49.1:8080'),
        isFalse,
      );
      expect(sameOrigin('null', '192.168.49.1:8080'), isFalse);
    });

    group('page invité', () {
      late MeshNode host;
      late HttpServer server;
      const page =
          '<html><script src="/nacl.js"></script><script>var a = 1;</script></html>';

      setUp(() async {
        host = MeshNode(me: Identity.generate(), myName: 'Hôte');
        server = await serveGuests(
          host,
          html: page,
          nacl: '/* nacl */',
          apkPath: () => null,
          address: InternetAddress.loopbackIPv4,
          port: 0,
        );
      });
      tearDown(() async {
        await server.close(force: true);
        host.stop();
      });

      test('règles de sécurité du navigateur envoyées', () async {
        final c = HttpClient();
        final r = await (await c.get('127.0.0.1', server.port, '/')).close();
        final csp = r.headers.value('content-security-policy')!;
        expect(csp, contains("default-src 'none'"));
        expect(csp, contains("frame-ancestors 'none'"));
        expect(csp, contains("'sha256-"));
        expect(csp, isNot(contains('unsafe-eval')));
        expect(r.headers.value('x-frame-options'), 'DENY');
        expect(r.headers.value('x-content-type-options'), 'nosniff');
        await r.drain<void>();
        c.close();
      });

      test("un site d'internet ne peut pas se connecter au chat", () async {
        await expectLater(
          WebSocket.connect(
            'ws://127.0.0.1:${server.port}/ws',
            headers: {'Origin': 'http://evil.example.com'},
          ),
          throwsA(isA<WebSocketException>()),
        );
        final ok = await WebSocket.connect(
          'ws://127.0.0.1:${server.port}/ws',
          headers: {'Origin': 'http://127.0.0.1:${server.port}'},
        );
        await Future.delayed(const Duration(milliseconds: 100));
        expect(host.linkCount('invite'), 1);
        await ok.close();
      });

      test('un faux nom de site est refusé', () async {
        final c = HttpClient();
        final req = await c.get('127.0.0.1', server.port, '/');
        req.headers.host = 'evil.example.com';
        final r = await req.close();
        expect(r.statusCode, 403);
        await r.drain<void>();
        c.close();
      });

      test('trop de connexions depuis la même adresse : refusées', () async {
        final socks = <WebSocket>[];
        for (var i = 0; i < kMaxGuestPerIp; i++) {
          socks.add(
            await WebSocket.connect('ws://127.0.0.1:${server.port}/ws'),
          );
        }
        await expectLater(
          WebSocket.connect('ws://127.0.0.1:${server.port}/ws'),
          throwsA(isA<WebSocketException>()),
        );
        for (final s in socks) {
          await s.close();
        }
        await Future.delayed(const Duration(milliseconds: 100));
        final again = await WebSocket.connect(
          'ws://127.0.0.1:${server.port}/ws',
        );
        await again.close();
      });
    });
  });
}
