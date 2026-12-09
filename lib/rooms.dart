// FIWICHAT - salons secrets.
//
// Un salon secret = un nom + un mot de passe. Seuls ceux qui connaissent les
// deux peuvent lire. Les messages ressemblent à des messages privés : les
// relais ne voient même pas qu'il s'agit d'un salon, ni lequel.
//
// Clé du salon : PBKDF2-HMAC-SHA512 (60 000 tours) du mot de passe, avec le
// nom du salon comme sel. Les tours rendent très lent l'essai de millions de
// mots de passe par un espion qui aurait enregistré les messages.
// Chaque message est signé (Ed25519) : un membre ne peut pas écrire à la
// place d'un autre. La même chose est faite par la page invité (JavaScript).
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pinenacl/digests.dart';
import 'package:pinenacl/x25519.dart';

import 'crypto.dart';
import 'safety.dart';

const String kRoomPrefix = 'salon:';
const int kRoomRounds = 60000;
const int kRoomMinPassword = 8;

class SecretRoom {
  SecretRoom(this.id, this.name, this.key);
  final String id; // 16 caractères hex, jamais envoyé sur le réseau
  final String name;
  final Uint8List key; // 32 octets
  String get convo => '$kRoomPrefix$id';

  Map<String, dynamic> toJson() => {'n': name, 'k': base64Encode(key)};
  static SecretRoom? fromJson(String id, Object? j) {
    if (j is! Map || j['n'] is! String || j['k'] is! String) return null;
    final k = base64Decode(j['k'] as String);
    if (k.length != 32) return null;
    return SecretRoom(id, j['n'] as String, k);
  }
}

/// Nom de salon tel qu'il entre dans le calcul : sans majuscules ni espaces
/// en trop (« Famille » = « famille »).
String roomSalt(String name) =>
    'FIWICHAT-salon|${cleanName(name).toLowerCase()}';

Uint8List _hmac512(Uint8List key, Uint8List msg) {
  var k = key;
  if (k.length > 128) k = Hash.sha512(k);
  final ipad = Uint8List(128 + msg.length), opad = Uint8List(128 + 64);
  for (var i = 0; i < 128; i++) {
    final b = i < k.length ? k[i] : 0;
    ipad[i] = b ^ 0x36;
    opad[i] = b ^ 0x5c;
  }
  ipad.setAll(128, msg);
  opad.setAll(128, Hash.sha512(ipad));
  return Hash.sha512(opad);
}

/// PBKDF2-HMAC-SHA512 (RFC 8018), 64 octets.
Uint8List pbkdf2Sha512(Uint8List password, Uint8List salt, int rounds) {
  final first = Uint8List(salt.length + 4)
    ..setAll(0, salt)
    ..[salt.length + 3] = 1;
  var u = _hmac512(password, first);
  final out = Uint8List.fromList(u);
  for (var i = 1; i < rounds; i++) {
    u = _hmac512(password, u);
    for (var j = 0; j < 64; j++) {
      out[j] ^= u[j];
    }
  }
  return out;
}

SecretRoom _derive((String, String, int) a) {
  final (name, password, rounds) = a;
  final out = pbkdf2Sha512(
    Uint8List.fromList(utf8.encode(password)),
    Uint8List.fromList(utf8.encode(roomSalt(name))),
    rounds,
  );
  final id = out
      .sublist(32, 40)
      .map((x) => x.toRadixString(16).padLeft(2, '0'))
      .join();
  return SecretRoom(
    id,
    cleanName(name),
    Uint8List.fromList(out.sublist(0, 32)),
  );
}

/// Calcule la clé d'un salon (dans un autre fil : ~1 seconde).
Future<SecretRoom> deriveRoom(
  String name,
  String password, {
  int rounds = kRoomRounds,
}) => Isolate.run(() => _derive((name, password, rounds)));

/// Même chose, tout de suite (tests).
SecretRoom deriveRoomSync(
  String name,
  String password, {
  int rounds = kRoomRounds,
}) => _derive((name, password, rounds));

/// Champs signés d'un message de salon secret : le salon en fait partie,
/// donc un message ne peut pas être recopié dans un autre salon.
List<Object?> roomFields(
  String room,
  String? mid,
  String src,
  String name,
  String text,
  int ts,
) => ['room', room, mid, src, name, text, ts];

/// Fabrique les champs "e" et "c" d'un message de salon (même forme qu'un
/// message privé : les relais ne voient pas la différence).
Map<String, String> sealRoom({
  required SecretRoom room,
  required Identity me,
  required String myName,
  required String mid,
  required String text,
  required int ts,
}) {
  final body = {
    'room': room.id,
    'src': me.id,
    'name': myName,
    'mid': mid,
    'text': text,
    'ts': ts,
    'sig': me.sign(roomFields(room.id, mid, me.id, myName, text, ts)),
  };
  final nonce = PineNaClUtils.randombytes(24);
  final box = SecretBox(room.key).encrypt(padJson(body), nonce: nonce);
  return {
    // Une fausse « clé jetable » : le paquet a exactement l'air d'un privé.
    'e': base64Encode(PrivateKey.generate().publicKey.asTypedList),
    'c': base64Encode(box.asTypedList),
  };
}

class OpenedRoom {
  OpenedRoom(
    this.room,
    this.fromId,
    this.fromName,
    this.text,
    this.ts,
    this.mid,
  );
  final SecretRoom room;
  final String fromId, fromName, text, mid;
  final int ts;
}

/// Essaie d'ouvrir [c] avec chacun de mes salons. null si ce n'est pas pour
/// moi, modifié, ou mal signé.
OpenedRoom? openRoom(Iterable<SecretRoom> rooms, String c) {
  Uint8List data;
  try {
    data = base64Decode(c);
  } catch (_) {
    return null;
  }
  if (data.length < 24 + 16) return null;
  for (final r in rooms) {
    try {
      final plain = SecretBox(r.key).decrypt(EncryptedMessage.fromList(data));
      final b = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
      final src = b['src'], name = b['name'], text = b['text'];
      final ts = b['ts'], mid = b['mid'];
      if (b['room'] != r.id || src is! String || name is! String) return null;
      if (text is! String || ts is! int || mid is! String) return null;
      if (!verifySig(
        src,
        roomFields(r.id, mid, src, name, text, ts),
        b['sig'],
      )) {
        return null;
      }
      return OpenedRoom(r, src, name, text, ts, mid);
    } catch (_) {}
  }
  return null;
}
