// Clé de secours permanente : on peut écrire à quelqu'un avec son seul code
// d'identité, même sans sa clé du jour (pas vu depuis plus de 3 jours).
import 'dart:convert';

import 'package:fiwichat/crypto.dart';
import 'package:pinenacl/x25519.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('la clé publique calculée depuis le code correspond à la clé secrète', () {
    for (var i = 0; i < 20; i++) {
      final a = Identity.generate();
      expect(
        longTermEncId(a.id),
        base64Encode(a.longTerm.publicKey.asTypedList),
      );
    }
  });

  test('message scellé avec la clé de secours : ouvert après 5 jours de rotation', () {
    var b = Identity.generate();
    final a = Identity.generate();
    final sealed = sealPrivate(
      me: a, myName: 'A', recipientId: b.id,
      recipientEncId: longTermEncId(b.id)!, text: 'tu es là ?', ts: 1, mid: 'm1',
    );
    for (var d = 1; d <= 5; d++) {
      b = b.rotated(DateTime.now().add(Duration(days: d)));
    }
    final o = openPrivate(b, sealed['e']!, sealed['c']!);
    expect(o?.text, 'tu es là ?');
    expect(openPrivate(Identity.generate(), sealed['e']!, sealed['c']!), isNull);
  });
}
