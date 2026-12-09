// Mesure : taille des paquets et temps de calcul (signature, vérification,
// essai d'ouverture d'un message privé). Lancé à la main : flutter test test/ville
library;

import 'dart:convert';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('banc de mesure', () async {
    final a = Identity.generate(), b = Identity.generate();
    // vieilles clés : comme un téléphone qui tourne depuis 3 jours
    var c = Identity.generate();
    for (var d = 1; d <= 3; d++) {
      c = c.rotated(DateTime.now().add(Duration(days: d)));
    }
    final fields = ['ann', 'x' * 20, a.id, a.encId, 'Marie', 1234567890123];
    final sig = a.sign(fields);
    final sealed = sealPrivate(
      me: a, myName: 'Marie', recipientId: b.id, recipientEncId: b.encId,
      text: 'On se retrouve à la mairie à 18 h, tu peux venir ?', ts: 1, mid: 'm' * 24,
    );
    Duration time(int n, void Function() f) {
      for (var i = 0; i < 20; i++) { f(); }
      final sw = Stopwatch()..start();
      for (var i = 0; i < n; i++) { f(); }
      return sw.elapsed ~/ n;
    }
    final tSign = time(200, () => a.sign(fields));
    final tVerify = time(200, () => verifySig(a.id, fields, sig));
    final tOpenOk = time(200, () => openPrivate(b, sealed['e']!, sealed['c']!));
    final tOpenNo1 = time(200, () => openPrivate(Identity.generate(), sealed['e']!, sealed['c']!));
    final tOpenNo4 = time(100, () => openPrivate(c, sealed['e']!, sealed['c']!));
    // vraies tailles de paquets
    final net = <String>[];
    final n = MeshNode(me: a, myName: 'Marie');
    n.addLink(_L(net.add));
    n.start();
    await Future.delayed(const Duration(milliseconds: 50));
    n.people[b.id] = Person(b.id, 'Paul')..encId = b.encId;
    n.send(kGroupId, 'Distribution d\'eau devant l\'école à 15 h !');
    n.send(b.id, 'On se retrouve à la mairie à 18 h, tu peux venir ?');
    n.stop();
    final sizes = <String, int>{};
    for (final f in net) {
      final t = RegExp(r'"t":"(\w+)"').firstMatch(f)?[1] ?? '?';
      sizes[t] = utf8.encode(f).length;
    }
    print(jsonEncode({
      'sign_us': tSign.inMicroseconds, 'verify_us': tVerify.inMicroseconds,
      'open_ok_us': tOpenOk.inMicroseconds, 'open_not_mine_1key_us': tOpenNo1.inMicroseconds,
      'open_not_mine_4keys_us': tOpenNo4.inMicroseconds, 'sizes': sizes,
    }));
  });
}

class _L implements Link {
  _L(this.f);
  final void Function(String) f;
  @override String get key => 'wifi:x';
  @override String get kind => 'wifi';
  @override void send(String frame) => f(frame);
}
