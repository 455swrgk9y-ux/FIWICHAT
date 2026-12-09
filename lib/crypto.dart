// FIWICHAT - sécurité (NaCl : Ed25519 pour signer, X25519 + XSalsa20-Poly1305 pour chiffrer).
//
// Chaque personne a deux clés :
//  * une clé de SIGNATURE (Ed25519) : c'est son identité. Son code (#4F2A9C) en vient.
//    Tout ce qu'elle envoie (présence, salon, privé) est signé : personne ne peut
//    écrire à sa place, ni changer son pseudo, ni rejouer ses messages.
//  * une clé de CHIFFREMENT (X25519), annoncée et signée par la première.
//
// Un message privé est signé, puis enfermé dans une enveloppe chiffrée avec une clé
// jetable, sans aucun nom dessus. Les relais ne voient ni l'expéditeur, ni le
// destinataire, ni le texte. Format identique à tweetnacl-js (page invité).
import 'dart:convert';

import 'package:pinenacl/digests.dart';
import 'package:pinenacl/ed25519.dart' as ed;
import 'package:pinenacl/x25519.dart';
import 'package:pqcrypto/pqcrypto.dart' show PqcKem;

Uint8List _rand(int n) => PineNaClUtils.randombytes(n);

class Identity {
  Identity(
    this.signing,
    this.encryption, {
    this.previous = const [],
    int? encSince,
    Uint8List? pqSeed,
  }) : encSince = encSince ?? DateTime.now().millisecondsSinceEpoch,
       pqSeed = pqSeed ?? _rand(64);

  factory Identity.generate() =>
      Identity(ed.SigningKey.generate(), PrivateKey.generate());

  /// Format sauvegardé : "graine.clé[.ancienne-clé...]|date-de-la-clé" en base64.
  /// L'ancien format "graine.clé" (sans date) reste lisible.
  /// Troisième partie (depuis 1.0.22) : "pq:graine" de la clé post-quantique.
  /// Une ancienne identité sans elle en reçoit une nouvelle (même code).
  factory Identity.fromBase64(String s) {
    final bar = s.split('|');
    final parts = bar[0].split('.');
    if (parts.length < 2) throw const FormatException('ancienne clé');
    Uint8List? pq;
    for (final extra in bar.skip(2)) {
      if (extra.startsWith('pq:')) {
        final b = base64Decode(extra.substring(3));
        if (b.length == 64) pq = b;
      }
    }
    return Identity(
      ed.SigningKey(seed: base64Decode(parts[0])),
      PrivateKey(base64Decode(parts[1])),
      previous: [for (final k in parts.skip(2)) PrivateKey(base64Decode(k))],
      encSince: bar.length > 1 ? int.tryParse(bar[1]) ?? 0 : 0,
      pqSeed: pq,
    );
  }

  /// Graine (64 octets) de la clé post-quantique ML-KEM-768 (norme FIPS 203).
  final Uint8List pqSeed;

  /// Paire de clés ML-KEM-768 : (publique 1184 o, secrète 2400 o).
  late final (Uint8List, Uint8List) _pq = PqcKem.kyber768.generateKeyPair(
    Uint8List.fromList(pqSeed),
  );

  /// Ma clé publique post-quantique (base64), donnée à mes contacts.
  String get pqId => base64Encode(_pq.$1);

  /// Ouvre une capsule post-quantique (32 octets de secret partagé).
  Uint8List pqOpen(Uint8List capsule) =>
      PqcKem.kyber768.decapsulate(_pq.$2, capsule);

  final ed.SigningKey signing;

  /// Clé de chiffrement actuelle (annoncée aux autres).
  final PrivateKey encryption;

  /// Anciennes clés de chiffrement, gardées quelques jours pour lire les
  /// messages encore en route, puis effacées pour toujours.
  final List<PrivateKey> previous;

  /// Date de création de la clé actuelle (millisecondes).
  final int encSince;

  /// Nombre d'anciennes clés gardées (une par jour : 3 jours > kMaxAge).
  static const int keepOld = 3;

  /// Une nouvelle clé de chiffrement chaque jour : si quelqu'un vole le
  /// téléphone plus tard, il ne peut pas lire les vieux messages enregistrés.
  static const Duration rotateEvery = Duration(days: 1);

  bool needsRotation([DateTime? now]) =>
      (now ?? DateTime.now()).millisecondsSinceEpoch - encSince >=
      rotateEvery.inMilliseconds;

  /// Même identité (même code), nouvelle clé de chiffrement.
  Identity rotated([DateTime? now]) => Identity(
    signing,
    PrivateKey.generate(),
    previous: [encryption, ...previous].take(keepOld).toList(),
    encSince: (now ?? DateTime.now()).millisecondsSinceEpoch,
    pqSeed: pqSeed,
  );

  /// Toutes les clés qui peuvent ouvrir un message (actuelle d'abord, la
  /// clé de secours permanente en dernier).
  List<PrivateKey> get allEncryption => [encryption, ...previous, longTerm];

  /// Clé de secours permanente, tirée de l'identité (comme libsodium
  /// crypto_sign_ed25519_sk_to_curve25519). Quelqu'un qui n'a pas reçu ma
  /// clé du jour (on ne s'est pas vus depuis plus de 3 jours, ou je suis
  /// loin) peut quand même m'écrire avec mon seul code d'identité.
  late final PrivateKey longTerm = PrivateKey(
    Uint8List.fromList(Hash.sha512(signing.seed.asTypedList).sublist(0, 32)),
  );

  String get secretBase64 =>
      '${[signing.seed.asTypedList, encryption.asTypedList, for (final k in previous) k.asTypedList].map(base64Encode).join('.')}|$encSince|pq:${base64Encode(pqSeed)}';

  /// Identifiant public = clé de signature (base64).
  String get id => base64Encode(signing.verifyKey.asTypedList);

  /// Clé publique de chiffrement (base64), annoncée aux autres.
  String get encId => base64Encode(encryption.publicKey.asTypedList);

  /// Signe une liste de valeurs (encodée en JSON, comme la page invité).
  String sign(List<Object?> fields) => base64Encode(
    signing.sign(utf8.encode(jsonEncode(fields))).signature.asTypedList,
  );
}

/// Vérifie qu'une liste de valeurs a bien été signée par [id].
bool verifySig(String id, List<Object?> fields, Object? sig) {
  try {
    if (sig is! String) return false;
    return ed.VerifyKey(base64Decode(id)).verify(
      signature: ed.Signature(base64Decode(sig)),
      message: utf8.encode(jsonEncode(fields)),
    );
  } catch (_) {
    return false;
  }
}

/// Empreinte complète à comparer en face à face, ex. "4F2A 9C1B 77E0 ...".
String fingerprint(String id) {
  try {
    final hex = base64Decode(id)
        .take(12)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
    return [for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4)]
        .join(' ')
        .toUpperCase();
  } catch (_) {
    return '?';
  }
}

/// Petit code tiré de l'identité, ex. "4F2A9C".
/// Deux personnes peuvent avoir le même pseudo, pas le même code.
String shortTag(String id) {
  try {
    return base64Decode(id)
        .take(3)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
  } catch (_) {
    return '??????';
  }
}

/// Contenu signé d'un message privé : le destinataire est dedans, donc un message
/// ne peut pas être ré-envoyé à quelqu'un d'autre.
/// [media] (photo/vidéo) n'est ajouté que s'il existe : les anciens messages restent valides.
List<Object?> dmFields(
  String from,
  String to,
  String? mid,
  String? text,
  String? ack,
  int ts, [
  Object? media,
]) => ['dm', from, to, mid, text, ack, ts, if (media != null) media];

/// Fabrique les champs "e" et "c" d'un paquet privé.
Map<String, String> sealPrivate({
  required Identity me,
  required String myName,
  required String recipientId,
  required String recipientEncId,
  String? text,
  int ts = 0,
  String? mid,
  String? ack,
  Map<String, dynamic>? media,
  String? zone,
  bool withKey = false,
  String? recipientPq,
  bool withPq = false,
}) {
  final sig = me.sign(dmFields(me.id, recipientId, mid, text, ack, ts, media));
  final body = {
    'src': me.id,
    'name': myName,
    'to': recipientId,
    'mid': mid,
    'text': text,
    'ack': ack,
    'ts': ts,
    if (media != null) 'm': media,
    // Ma zone (boussole des quartiers) : pour que la réponse sache où aller.
    // Dans la boîte chiffrée, seul le destinataire la voit.
    if (zone != null) 'z': zone,
    // Ma clé de chiffrement : la personne loin, qui n'a jamais reçu mon
    // annonce, peut quand même me répondre (accusé de réception).
    if (withKey) 'x': me.encId,
    // Ma clé post-quantique : pour que la personne puisse m'écrire avec le
    // double verrou (jointe tant qu'elle ne s'en sert pas encore).
    if (withPq) 'q': me.pqId,
    'sig': sig,
  };
  final ephemeral = PrivateKey.generate();
  var inner = body;
  // Très gros message (photo avec beaucoup de morceaux) : le double verrou
  // le rendrait trop gros pour le réseau, il garde le verrou X25519 seul.
  if (recipientPq != null && utf8.encode(jsonEncode(body)).length <= 6000) {
    // DOUBLE VERROU (hybride, comme Signal PQXDH / iMessage PQ3) : le
    // message est d'abord fermé avec ML-KEM-768 (résiste aux futurs
    // ordinateurs quantiques), puis avec X25519 comme avant. Pour lire, il
    // faut casser les DEUX.
    final (capsule, secret) = PqcKem.kyber768.encapsulate(
      base64Decode(recipientPq),
    );
    final key = pqKey(secret, ephemeral.publicKey.asTypedList);
    final nonce = _rand(24);
    inner = {
      'pq': base64Encode(capsule),
      'n': base64Encode(nonce),
      'c': base64Encode(
        SecretBox(key)
            .encrypt(utf8.encode(jsonEncode(body)), nonce: nonce)
            .cipherText
            .asTypedList,
      ),
    };
  }
  final box = Box(
    myPrivateKey: ephemeral,
    theirPublicKey: PublicKey(base64Decode(recipientEncId)),
  );
  final sealed = box.encrypt(padJson(inner), nonce: _rand(24)).asTypedList;
  return {
    'e': base64Encode(ephemeral.publicKey.asTypedList),
    'c': base64Encode(sealed),
  };
}

/// Clé du verrou post-quantique : tirée du secret ML-KEM et de la clé
/// jetable X25519 du message (les deux verrous sont liés l'un à l'autre).
Uint8List pqKey(Uint8List secret, Uint8List ephemeralPublic) =>
    Uint8List.fromList(
      Hash.sha512(
        Uint8List.fromList([
          ...utf8.encode('FIWICHAT-PQ1'),
          ...secret,
          ...ephemeralPublic,
        ]),
      ).sublist(0, 32),
    );

/// Bourrage : tous les messages privés ont une taille ronde (256, 512, 1024,
/// 2048, 4096, 6144 octets, puis par 512). Un espion ne peut plus deviner
/// « oui » d'un long message, ni un accusé d'un vrai message, à la taille.
Uint8List padJson(Map<String, dynamic> m) {
  final raw = jsonEncode(m);
  final len = utf8.encode(raw).length + 8; // ',"p":""'
  final target = padTarget(len);
  final padded = Map.of(m)..['p'] = ' ' * (target - len);
  return utf8.encode(jsonEncode(padded));
}

int padTarget(int len) {
  for (final b in const [256, 512, 1024, 2048, 4096, 6144]) {
    if (len <= b) return b;
  }
  return (len + 511) ~/ 512 * 512;
}

class OpenedPrivate {
  OpenedPrivate(
    this.fromId,
    this.fromName,
    this.text,
    this.ts,
    this.mid,
    this.ack, [
    this.media,
    this.zone,
    this.encKey,
    this.pqKey,
    this.hybrid = false,
  ]);
  final String fromId, fromName;
  final String? text, mid, ack;
  final int ts;

  /// Description d'une photo/vidéo jointe (non vérifiée ici), ou null.
  final Object? media;

  /// Zone de l'expéditeur (boussole des quartiers), ou null.
  final String? zone;

  /// Clé de chiffrement de l'expéditeur (s'il l'a jointe), ou null.
  final String? encKey;

  /// Clé post-quantique de l'expéditeur (s'il l'a jointe), ou null.
  final String? pqKey;

  /// Vrai si le message est arrivé avec le double verrou post-quantique.
  final bool hybrid;
}

/// Essaie d'ouvrir un message privé. Renvoie null s'il n'est pas pour moi,
/// s'il a été modifié, ou si la signature est fausse.
OpenedPrivate? openPrivate(Identity me, String e, String c) {
  try {
    final data = base64Decode(c);
    if (data.length < 24 + 16) return null;
    final their = PublicKey(base64Decode(e));
    Uint8List? plain;
    for (final k in me.allEncryption) {
      try {
        plain = Box(
          myPrivateKey: k,
          theirPublicKey: their,
        ).decrypt(EncryptedMessage.fromList(data));
        break;
      } catch (_) {}
    }
    if (plain == null) return null;
    var b = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    var hybrid = false;
    if (b['pq'] is String) {
      // Double verrou : on ouvre aussi la capsule post-quantique.
      final secret = me.pqOpen(base64Decode(b['pq'] as String));
      final inner = SecretBox(pqKey(secret, their.asTypedList)).decrypt(
        EncryptedMessage(
          nonce: base64Decode(b['n'] as String),
          cipherText: base64Decode(b['c'] as String),
        ),
      );
      b = jsonDecode(utf8.decode(inner)) as Map<String, dynamic>;
      hybrid = true;
    }
    final src = b['src'] as String;
    final ts = (b['ts'] as num).toInt();
    final mid = b['mid'] as String?,
        text = b['text'] as String?,
        ack = b['ack'] as String?;
    if (b['to'] != me.id) return null;
    final media = b['m'];
    if (!verifySig(
      src,
      dmFields(src, me.id, mid, text, ack, ts, media),
      b['sig'],
    ))
      return null;
    return OpenedPrivate(
      src,
      (b['name'] as String?) ?? '?',
      text,
      ts,
      mid,
      ack,
      media,
      b['z'] is String && (b['z'] as String).length <= 24
          ? b['z'] as String
          : null,
      b['x'] is String && (b['x'] as String).length <= 64
          ? b['x'] as String
          : null,
      validPqKey(b['q']) ? b['q'] as String : null,
      hybrid,
    );
  } catch (_) {
    return null;
  }
}

/// Clé de secours permanente (publique, base64) de l'identité [id] : la
/// clé Ed25519 convertie en X25519 (u = (1 + y) / (1 - y) mod 2^255 - 19).
String? longTermEncId(String id) {
  try {
    final b = base64Decode(id);
    if (b.length != 32) return null;
    final y0 = Uint8List.fromList(b)..[31] &= 0x7f;
    var y = BigInt.zero;
    for (var i = 31; i >= 0; i--) {
      y = (y << 8) | BigInt.from(y0[i]);
    }
    final p = (BigInt.one << 255) - BigInt.from(19);
    final den = (BigInt.one - y) % p;
    if (den == BigInt.zero) return null;
    var u = ((BigInt.one + y) * den.modPow(p - BigInt.two, p)) % p;
    final out = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      out[i] = (u & BigInt.from(0xff)).toInt();
      u = u >> 8;
    }
    return base64Encode(out);
  } catch (_) {
    return null;
  }
}

/// Une clé publique ML-KEM-768 valide (1184 octets en base64).
bool validPqKey(Object? k) {
  if (k is! String || k.length != 1580) return false;
  try {
    return base64Decode(k).length == 1184;
  } catch (_) {
    return false;
  }
}
