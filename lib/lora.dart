// FIWICHAT - relais LoRa (en option).
//
// Un petit boîtier radio LoRa (environ 30 €, compatible « Meshtastic ») relié
// au téléphone par Bluetooth porte les messages à plusieurs kilomètres :
// d'un quartier à l'autre, de l'autre côté du fleuve. Quand le boîtier est là,
// il devient une liaison de plus du maillage ; quand il n'est pas là (éteint,
// trop loin, pas de boîtier), rien ne change : les messages passent par le
// routeur, le Wi-Fi ou le Bluetooth comme avant.
//
// La radio LoRa est TRÈS lente (quelques centaines d'octets par seconde, et
// la loi limite le temps d'émission). Donc :
//  * seuls les messages privés (et leurs accusés), le salon et les annonces
//    de présence y passent ; jamais les photos, vidéos ou vocaux ;
//  * les paquets sont compactés (le base64 redevient binaire), puis coupés
//    en morceaux de 200 octets ; un morceau perdu est redemandé ;
//  * les privés passent avant le salon, le salon avant les annonces ;
//  * avant d'émettre, on écoute un instant : si un autre boîtier vient
//    d'envoyer le même paquet, on se tait (pas de doublon dans les airs).
//
// Le chiffrement ne change pas : le boîtier ne voit que des paquets déjà
// chiffrés et signés par FIWICHAT, il ne peut ni les lire ni les modifier.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:math';
import 'dart:typed_data';

import 'mesh.dart';

// ============================================================
// 1) Le langage du boîtier Meshtastic (protobuf, juste le nécessaire)
// ============================================================

/// Adresse « tout le monde » des boîtiers Meshtastic.
const int kLoraBroadcast = 0xFFFFFFFF;

/// Canal privé des applis (PRIVATE_APP) : les boîtiers le relaient sans
/// chercher à le comprendre.
const int kLoraPort = 256;

/// Taille max d'un paquet Meshtastic (DATA_PAYLOAD_LEN).
const int kLoraMaxPayload = 233;

class _PbWriter {
  final BytesBuilder _b = BytesBuilder();

  void _varint(int v) {
    var x = v;
    while (true) {
      final byte = x & 0x7f;
      x = x >>> 7;
      if (x == 0) {
        _b.addByte(byte);
        return;
      }
      _b.addByte(byte | 0x80);
    }
  }

  void varint(int field, int v) {
    _varint(field << 3);
    _varint(v);
  }

  void fixed32(int field, int v) {
    _varint(field << 3 | 5);
    _b.add([v & 0xff, v >> 8 & 0xff, v >> 16 & 0xff, v >> 24 & 0xff]);
  }

  void bytes(int field, List<int> v) {
    _varint(field << 3 | 2);
    _varint(v.length);
    _b.add(v);
  }

  Uint8List done() => _b.toBytes();
}

/// Lit un message protobuf : (numéro de champ, valeur) où la valeur est un
/// int (varint, fixed32, fixed64) ou des octets (Uint8List).
Iterable<(int, Object)> _pbFields(Uint8List b) sync* {
  var i = 0;
  int varint() {
    var shift = 0;
    var out = 0;
    while (true) {
      if (i >= b.length || shift > 63) throw const FormatException('varint');
      final x = b[i++];
      out |= (x & 0x7f) << shift;
      if (x & 0x80 == 0) return out;
      shift += 7;
    }
  }

  while (i < b.length) {
    final key = varint();
    final field = key >>> 3;
    switch (key & 7) {
      case 0:
        yield (field, varint());
      case 1:
        if (i + 8 > b.length) throw const FormatException('fixed64');
        final v = ByteData.sublistView(b, i, i + 8).getUint64(0, Endian.little);
        i += 8;
        yield (field, v);
      case 2:
        final n = varint();
        if (n < 0 || i + n > b.length) throw const FormatException('len');
        yield (field, Uint8List.sublistView(b, i, i + n));
        i += n;
      case 5:
        if (i + 4 > b.length) throw const FormatException('fixed32');
        final v = ByteData.sublistView(b, i, i + 4).getUint32(0, Endian.little);
        i += 4;
        yield (field, v);
      default:
        throw const FormatException('wire');
    }
  }
}

/// ToRadio { want_config_id } : « donne-moi ta configuration ». À envoyer
/// juste après la connexion Bluetooth.
Uint8List loraWantConfig(int id) => (_PbWriter()..varint(3, id)).done();

/// ToRadio { packet: MeshPacket { à tous, Data { PRIVATE_APP, payload } } }.
Uint8List loraToRadio(
  List<int> payload, {
  required int packetId,
  int hopLimit = 3,
  int channel = 0,
}) {
  final data =
      (_PbWriter()
            ..varint(1, kLoraPort)
            ..bytes(2, payload))
          .done();
  final pkt = _PbWriter()..fixed32(2, kLoraBroadcast);
  if (channel != 0) pkt.varint(3, channel);
  pkt
    ..bytes(4, data)
    ..fixed32(6, packetId)
    ..varint(9, hopLimit);
  return (_PbWriter()..bytes(1, pkt.done())).done();
}

/// Ce que le boîtier nous dit (FromRadio), réduit à ce qui sert.
class LoraFromRadio {
  /// Numéro du boîtier lui-même (MyNodeInfo.my_node_num).
  int? myNode;

  /// Fin de l'envoi de la configuration (config_complete_id).
  int? configComplete;

  /// Un paquet reçu par la radio.
  int? from;
  int? port;
  Uint8List? payload;

  /// Place libre dans la file d'émission du boîtier (QueueStatus.free).
  int? queueFree;

  /// Région radio réglée (0 = pas encore réglée : le boîtier n'émet pas).
  int? region;

  /// Émission autorisée (LoRaConfig.tx_enabled).
  bool? txEnabled;

  bool rebooted = false;
}

/// Lit un FromRadio. Null si ce n'est pas lisible.
LoraFromRadio? parseLoraFromRadio(Uint8List b) {
  try {
    final out = LoraFromRadio();
    for (final (f, v) in _pbFields(b)) {
      switch (f) {
        case 2 when v is Uint8List: // MeshPacket
          for (final (pf, pv) in _pbFields(v)) {
            if (pf == 1 && pv is int) out.from = pv;
            if (pf == 4 && pv is Uint8List) {
              for (final (df, dv) in _pbFields(pv)) {
                if (df == 1 && dv is int) out.port = dv;
                if (df == 2 && dv is Uint8List) {
                  out.payload = Uint8List.fromList(dv);
                }
              }
            }
          }
        case 3 when v is Uint8List: // MyNodeInfo
          for (final (mf, mv) in _pbFields(v)) {
            if (mf == 1 && mv is int) out.myNode = mv;
          }
        case 5 when v is Uint8List: // Config
          for (final (cf, cv) in _pbFields(v)) {
            if (cf == 6 && cv is Uint8List) {
              // LoRaConfig
              out.region = 0;
              out.txEnabled = false;
              for (final (lf, lv) in _pbFields(cv)) {
                if (lf == 7 && lv is int) out.region = lv;
                if (lf == 9 && lv is int) out.txEnabled = lv != 0;
              }
            }
          }
        case 7 when v is int:
          out.configComplete = v;
        case 8 when v is int:
          out.rebooted = v != 0;
        case 11 when v is Uint8List: // QueueStatus
          for (final (qf, qv) in _pbFields(v)) {
            if (qf == 2 && qv is int) out.queueFree = qv;
          }
      }
    }
    return out;
  } catch (_) {
    return null;
  }
}

/// Fabrique un FromRadio (pour les tests et le boîtier simulé).
Uint8List loraFromRadioPacket(
  int from,
  List<int> payload, {
  int port = kLoraPort,
}) {
  final data =
      (_PbWriter()
            ..varint(1, port)
            ..bytes(2, payload))
          .done();
  final pkt =
      (_PbWriter()
            ..fixed32(1, from)
            ..fixed32(2, kLoraBroadcast)
            ..bytes(4, data))
          .done();
  return (_PbWriter()..bytes(2, pkt)).done();
}

/// FromRadio de configuration (pour les tests).
Uint8List loraFromRadioInfo({
  int? myNode,
  int? configComplete,
  int? region,
  int? queueFree,
}) {
  final w = _PbWriter();
  if (myNode != null) w.bytes(3, (_PbWriter()..varint(1, myNode)).done());
  if (region != null) {
    final lora =
        (_PbWriter()
              ..varint(7, region)
              ..varint(9, 1))
            .done();
    w.bytes(5, (_PbWriter()..bytes(6, lora)).done());
  }
  if (configComplete != null) w.varint(7, configComplete);
  if (queueFree != null) {
    w.bytes(11, (_PbWriter()..varint(2, queueFree)).done());
  }
  return w.done();
}

// ============================================================
// 2) Compacter un paquet FIWICHAT (sans rien perdre)
// ============================================================
//
// Les paquets FIWICHAT sont du JSON plein de base64 (clés, signatures,
// messages chiffrés). Ici, le base64 redevient binaire (-25 %), les noms de
// champs connus tiennent sur un octet, et le tout est éventuellement
// compressé. Au déballage, on retrouve EXACTEMENT le même texte (vérifié
// avant chaque envoi), donc les signatures restent bonnes.

// Mots fréquents : un seul octet. NE JAMAIS changer l'ordre, seulement
// ajouter à la fin (sinon les anciennes versions se tromperaient).
const List<String> _dict = [
  't', 'id', 'h', 'src', 'x', 'name', 'ts', 'sig', 'sx', 'e', 'c', 'text', //
  'r', 'gz', 'gd', 'gl', 'hm', 'bf', 'z', 'm', 'to', 'mid', 'ack', 'p', //
  'n', 'ann', 'grp', 'dm', 'q', 'qo', 'zs', 'build', 'v', 'k', 'f', 'sz', //
];
final Map<String, int> _dictIdx = {
  for (var i = 0; i < _dict.length; i++) _dict[i]: i,
};

final _hexRe = RegExp(r'^[0-9a-f]+$');
final _b64Re = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');

class _Packer {
  final BytesBuilder b = BytesBuilder();

  void varint(int v) {
    var x = v;
    while (true) {
      final byte = x & 0x7f;
      x = x >>> 7;
      if (x == 0) {
        b.addByte(byte);
        return;
      }
      b.addByte(byte | 0x80);
    }
  }

  void str(String s) {
    final u = utf8.encode(s);
    varint(u.length);
    b.add(u);
  }

  void key(String k) {
    final i = _dictIdx[k];
    if (i != null) {
      b.addByte(0x80 | i);
      return;
    }
    final u = utf8.encode(k);
    if (u.length > 127) throw const FormatException('clé');
    b.addByte(u.length);
    b.add(u);
  }

  void value(Object? v) {
    if (v == null) {
      b.addByte(0);
    } else if (v == false) {
      b.addByte(1);
    } else if (v == true) {
      b.addByte(2);
    } else if (v is int) {
      if (v >= 0) {
        b.addByte(3);
        varint(v);
      } else {
        b.addByte(4);
        varint(-(v + 1));
      }
    } else if (v is double) {
      b.addByte(5);
      final d = ByteData(8)..setFloat64(0, v, Endian.little);
      b.add(d.buffer.asUint8List());
    } else if (v is String) {
      final di = _dictIdx[v];
      if (di != null) {
        b.addByte(11);
        b.addByte(di);
        return;
      }
      if (v.length >= 8 && v.length.isEven && _hexRe.hasMatch(v)) {
        b.addByte(8);
        varint(v.length ~/ 2);
        for (var i = 0; i < v.length; i += 2) {
          b.addByte(int.parse(v.substring(i, i + 2), radix: 16));
        }
        return;
      }
      if (v.length >= 8 && v.length % 4 == 0 && _b64Re.hasMatch(v)) {
        try {
          final raw = base64Decode(v);
          if (base64Encode(raw) == v) {
            b.addByte(7);
            varint(raw.length);
            b.add(raw);
            return;
          }
        } catch (_) {}
      }
      b.addByte(6);
      str(v);
    } else if (v is List) {
      b.addByte(9);
      varint(v.length);
      for (final x in v) {
        value(x);
      }
    } else if (v is Map) {
      b.addByte(10);
      varint(v.length);
      for (final e in v.entries) {
        key(e.key as String);
        value(e.value);
      }
    } else {
      throw const FormatException('type');
    }
  }
}

class _Unpacker {
  _Unpacker(this.b);
  final Uint8List b;
  int i = 0;

  int byte() {
    if (i >= b.length) throw const FormatException('fin');
    return b[i++];
  }

  int varint() {
    var shift = 0;
    var out = 0;
    while (true) {
      if (shift > 63) throw const FormatException('varint');
      final x = byte();
      out |= (x & 0x7f) << shift;
      if (x & 0x80 == 0) return out;
      shift += 7;
    }
  }

  Uint8List take(int n) {
    if (n < 0 || i + n > b.length) throw const FormatException('fin');
    final out = Uint8List.sublistView(b, i, i + n);
    i += n;
    return out;
  }

  String key() {
    final k = byte();
    if (k & 0x80 != 0) {
      final idx = k & 0x7f;
      if (idx >= _dict.length) throw const FormatException('dico');
      return _dict[idx];
    }
    return utf8.decode(take(k));
  }

  Object? value([int depth = 0]) {
    if (depth > 20) throw const FormatException('profond');
    final tag = byte();
    switch (tag) {
      case 0:
        return null;
      case 1:
        return false;
      case 2:
        return true;
      case 3:
        return varint();
      case 4:
        return -varint() - 1;
      case 5:
        return ByteData.sublistView(take(8)).getFloat64(0, Endian.little);
      case 6:
        return utf8.decode(take(varint()));
      case 7:
        return base64Encode(take(varint()));
      case 8:
        final raw = take(varint());
        final sb = StringBuffer();
        for (final x in raw) {
          sb.write(x.toRadixString(16).padLeft(2, '0'));
        }
        return sb.toString();
      case 9:
        final n = varint();
        if (n > b.length) throw const FormatException('liste');
        return [for (var k = 0; k < n; k++) value(depth + 1)];
      case 10:
        final n = varint();
        if (n > b.length) throw const FormatException('objet');
        final m = <String, dynamic>{};
        for (var k = 0; k < n; k++) {
          final kk = key();
          m[kk] = value(depth + 1);
        }
        return m;
      case 11:
        final idx = byte();
        if (idx >= _dict.length) throw const FormatException('dico');
        return _dict[idx];
      default:
        throw const FormatException('tag');
    }
  }
}

final _deflate = ZLibCodec(level: 9, raw: true);

/// Compacte un paquet FIWICHAT. Le premier octet dit comment :
/// 0 texte brut, 1 compact, 2 compact + compressé, 3 texte compressé.
Uint8List packFrame(String frame) {
  final raw = Uint8List.fromList(utf8.encode(frame));
  var best = Uint8List.fromList([0, ...raw]);
  void offer(int kind, List<int> body) {
    if (body.length + 1 < best.length) {
      best = Uint8List.fromList([kind, ...body]);
    }
  }

  offer(3, _deflate.encode(raw));
  try {
    final p = _Packer()..value(jsonDecode(frame));
    final compact = p.b.toBytes();
    // Vérifié : le déballage redonne exactement le même texte.
    if (_unpackBody(1, compact) == frame) {
      offer(1, compact);
      offer(2, _deflate.encode(compact));
    }
  } catch (_) {}
  return best;
}

String? _unpackBody(int kind, List<int> body) {
  switch (kind) {
    case 0:
      return utf8.decode(body);
    case 1:
      final u = _Unpacker(Uint8List.fromList(body));
      final v = u.value();
      if (u.i != u.b.length) return null;
      return jsonEncode(v);
    case 2:
      return _unpackBody(1, _deflate.decode(body));
    case 3:
      return utf8.decode(_deflate.decode(body));
  }
  return null;
}

/// Déballe un paquet compacté par [packFrame]. Null si illisible.
String? unpackFrame(Uint8List packed) {
  if (packed.isEmpty) return null;
  try {
    return _unpackBody(packed[0], Uint8List.sublistView(packed, 1));
  } catch (_) {
    return null;
  }
}

// ============================================================
// 3) Morceaux radio et liaison LoRa
// ============================================================

// En-tête de chaque paquet radio : 'F' 'W', sorte, numéro du message (4 o).
const int _m1 = 0x46, _m2 = 0x57;
const int _kindPart = 1, _kindNeed = 2;
const int _head = 7;

/// Données par morceau (le reste du paquet de 233 octets est l'en-tête,
/// avec une marge).
const int kLoraChunk = 200;

/// Au-delà de 24 morceaux (≈ 4,8 Ko compactés), un paquet ne passe pas par
/// la radio (trop long à émettre : ce serait une photo). Un privé normal
/// fait 11 morceaux, le tout premier privé à quelqu'un (avec sa clé) 22, un
/// message du salon 1 ou 2.
const int kLoraMaxParts = 24;

/// Un message en cours de réception (morceaux reçus jusqu'ici).
class _Partial {
  _Partial(this.total) : parts = List.filled(total, null);
  final int total;
  final List<Uint8List?> parts;
  int asked = 0;
  Timer? timer;
  bool get complete => parts.every((p) => p != null);
  int get missingMask {
    var m = 0;
    for (var i = 0; i < total; i++) {
      if (parts[i] == null) m |= 1 << i;
    }
    return m;
  }
}

/// Un paquet qui attend son tour d'émission.
class _Out {
  _Out(this.prio, this.payload, this.msg);
  final int prio; // 0 privé, 1 salon, 2 annonce
  final Uint8List payload;
  final int msg;
}

/// La liaison LoRa : une seule liaison pour tous les boîtiers à portée (la
/// radio parle à tout le monde à la fois). Le maillage la voit comme un
/// voisin de plus.
class LoraLink implements Link {
  LoraLink({
    required this.transmit,
    required this.deliver,
    this.key = 'lora:boitier',
    Random? rnd,
    this.pace = const Duration(milliseconds: 1500),
    this.listenMax = const Duration(milliseconds: 2500),
    this.annEvery = const Duration(minutes: 20),
    this.hourBudget = 600,
    this.maxQueued = 120,
    Duration? partWait,
  }) : _rnd = rnd ?? Random.secure(),
       partWait = partWait ?? pace * 3 {
    _pump = Timer.periodic(pace, (_) => _sendOne());
  }

  /// Envoie un paquet radio (≤ 233 octets) au boîtier.
  final void Function(Uint8List payload) transmit;

  /// Un paquet FIWICHAT complet est arrivé par la radio.
  final void Function(String frame) deliver;

  @override
  final String key;
  @override
  String get kind => 'lora';

  /// Un morceau toutes les [pace] (le boîtier ne peut pas aller plus vite).
  final Duration pace;

  /// On écoute jusqu'à ce temps avant de relayer (au hasard) : si un autre
  /// boîtier envoie le même paquet entre-temps, on ne le renvoie pas.
  final Duration listenMax;

  /// Une annonce de présence par personne au plus toutes les [annEvery].
  final Duration annEvery;

  /// Morceaux par heure au plus (temps d'émission limité par la loi ; le
  /// boîtier applique aussi sa propre limite).
  final int hourBudget;

  /// Morceaux en attente au plus.
  final int maxQueued;

  /// Attente d'un morceau manquant avant de le redemander (en plus du temps
  /// normal d'arrivée des morceaux).
  final Duration partWait;

  final Random _rnd;
  late final Timer _pump;
  bool _closed = false;

  /// Le boîtier dit que sa file est pleine : on attend.
  int? radioFree;

  final List<Queue<_Out>> _q = [Queue(), Queue(), Queue()];
  final Map<String, Timer> _waiting = {};
  final _Recent _heard = _Recent(const Duration(minutes: 10));
  final _Recent _sentIds = _Recent(const Duration(minutes: 10));
  final Map<String, DateTime> _annSent = {};
  final Map<int, (List<Uint8List>, int, DateTime)> _mine = {};
  final Map<int, _Partial> _rx = {};
  final _Recent _done = _Recent(const Duration(minutes: 5));
  double _tokens = 60;
  DateTime _tokensAt = DateTime.now();

  // Chiffres pour l'écran « Connexions » et les tests.
  int sentFrames = 0, sentParts = 0, receivedFrames = 0, repaired = 0;
  int skippedBig = 0, skippedEcho = 0, droppedFull = 0;

  int get queued => _q.fold(0, (n, q) => n + q.length);

  static final _idRe = RegExp(r'"id":"([^"]{1,40})"');
  static String? _idOf(String frame) => _idRe
      .firstMatch(frame.length > 90 ? frame.substring(0, 90) : frame)
      ?.group(1);

  /// Le maillage veut envoyer [frame] à « ce voisin » : on le passe à la
  /// radio si ça en vaut la peine.
  @override
  void send(String frame) {
    if (_closed || frame.length > 8000) return;
    final int prio;
    if (frame.startsWith('{"t":"dm"')) {
      prio = 0;
    } else if (frame.startsWith('{"t":"grp"')) {
      prio = 1;
    } else if (frame.startsWith('{"t":"ann"')) {
      prio = 2;
    } else {
      return; // rattrapages, listes de voisins, photos… : pas par la radio
    }
    Map<String, dynamic> p;
    try {
      p = jsonDecode(frame) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final id = p['id'];
    if (id is! String) return;
    if (prio == 1 && p['m'] != null) return; // photo/vidéo/vocal du salon
    if (_heard.has(id) || _sentIds.has(id) || _waiting.containsKey(id)) {
      skippedEcho++;
      return;
    }
    if (prio == 2) {
      final src = p['src'];
      if (src is! String) return;
      final last = _annSent[src];
      final now = DateTime.now();
      if (last != null && now.difference(last) < annEvery) return;
      _annSent[src] = now;
      if (_annSent.length > 2000) _annSent.remove(_annSent.keys.first);
    }
    // On écoute un peu avant d'émettre (au hasard, pour ne pas parler en
    // même temps qu'un autre boîtier qui relaie le même paquet).
    final wait = Duration(
      milliseconds: listenMax.inMilliseconds <= 0
          ? 0
          : _rnd.nextInt(listenMax.inMilliseconds + 1),
    );
    _waiting[id] = Timer(wait, () {
      _waiting.remove(id);
      if (_closed || _heard.has(id)) {
        skippedEcho++;
        return;
      }
      _enqueue(id, frame, prio);
    });
  }

  void _enqueue(String id, String frame, int prio) {
    final packed = packFrame(frame);
    final n = (packed.length + kLoraChunk - 1) ~/ kLoraChunk;
    if (n > kLoraMaxParts) {
      skippedBig++;
      return;
    }
    _sentIds.add(id);
    sentFrames++;
    final msg = _rnd.nextInt(0x7fffffff) + 1;
    final parts = <Uint8List>[];
    for (var i = 0; i < n; i++) {
      final end = min(packed.length, (i + 1) * kLoraChunk);
      parts.add(
        Uint8List.fromList([
          _m1,
          _m2,
          _kindPart,
          ..._u32(msg),
          i,
          n,
          ...packed.sublist(i * kLoraChunk, end),
        ]),
      );
    }
    _mine[msg] = (parts, prio, DateTime.now());
    _forgetOld();
    for (final part in parts) {
      _q[prio].add(_Out(prio, part, msg));
    }
    _trim();
  }

  /// File trop longue : on jette d'abord les annonces, puis le salon, et un
  /// privé seulement s'il n'y a que ça.
  void _trim() {
    while (queued > maxQueued) {
      final q = _q[2].isNotEmpty
          ? _q[2]
          : _q[1].isNotEmpty
          ? _q[1]
          : _q[0];
      // Tout le message le plus ancien de cette file part d'un coup (un
      // message à moitié émis ne sert à rien).
      final msg = q.first.msg;
      while (q.isNotEmpty && q.first.msg == msg) {
        q.removeFirst();
        droppedFull++;
      }
    }
  }

  void _forgetOld() {
    final now = DateTime.now();
    _mine.removeWhere(
      (_, v) => now.difference(v.$3) > const Duration(minutes: 3),
    );
  }

  bool _spend() {
    final now = DateTime.now();
    final perSec = hourBudget / 3600.0;
    _tokens = min(
      60.0,
      _tokens + now.difference(_tokensAt).inMilliseconds / 1000.0 * perSec,
    );
    _tokensAt = now;
    if (_tokens < 1) return false;
    _tokens -= 1;
    return true;
  }

  void _sendOne() {
    if (_closed) return;
    if (radioFree != null && radioFree! <= 1) return;
    final q = _q.firstWhere((q) => q.isNotEmpty, orElse: () => Queue());
    if (q.isEmpty) return;
    if (!_spend()) return;
    final out = q.removeFirst();
    sentParts++;
    try {
      transmit(out.payload);
    } catch (_) {}
  }

  /// Envoie tout de suite ce qui attend (tests).
  void flushNow() {
    while (queued > 0) {
      final before = queued;
      _sendOne();
      if (queued == before) break;
    }
  }

  /// Un paquet radio reçu du boîtier (venant d'un autre boîtier).
  void onAir(Uint8List payload) {
    if (_closed || payload.length < _head + 1) return;
    if (payload[0] != _m1 || payload[1] != _m2) return;
    final kind = payload[2];
    final msg = _readU32(payload, 3);
    if (kind == _kindNeed) {
      if (payload.length < _head + 3) return;
      _onNeed(
        msg,
        payload[_head] | payload[_head + 1] << 8 | payload[_head + 2] << 16,
      );
      return;
    }
    if (kind != _kindPart || payload.length < _head + 3) return;
    final idx = payload[_head], total = payload[_head + 1];
    if (total == 0 || total > kLoraMaxParts || idx >= total) return;
    if (_done.has('$msg') || _mine.containsKey(msg)) return;
    final part = Uint8List.fromList(payload.sublist(_head + 2));
    final rx = _rx.putIfAbsent(msg, () => _Partial(total));
    if (rx.total != total) return;
    if (_rx.length > 64) {
      final old = _rx.keys.first;
      _rx.remove(old)?.timer?.cancel();
    }
    rx.parts[idx] = part;
    if (rx.complete) {
      rx.timer?.cancel();
      _rx.remove(msg);
      _done.add('$msg');
      if (rx.asked > 0) repaired++;
      final b = BytesBuilder();
      for (final p in rx.parts) {
        b.add(p!);
      }
      final frame = unpackFrame(b.toBytes());
      if (frame == null) return;
      final id = _idOf(frame);
      if (id != null) {
        _heard.add(id);
        final w = _waiting.remove(id);
        if (w != null) {
          w.cancel();
          skippedEcho++;
        }
      }
      receivedFrames++;
      deliver(frame);
      return;
    }
    _armAsk(msg, rx);
  }

  /// Si des morceaux manquent encore après le temps normal, on les redemande
  /// (deux fois au plus).
  void _armAsk(int msg, _Partial rx) {
    rx.timer?.cancel();
    final missing = rx.missingMask;
    var left = 0;
    for (var i = 0; i < rx.total; i++) {
      if (missing & 1 << i != 0) left++;
    }
    rx.timer = Timer(pace * left + partWait, () {
      if (_closed || _rx[msg] != rx || rx.complete) return;
      if (rx.asked >= 2) {
        _rx.remove(msg);
        return;
      }
      rx.asked++;
      final m = rx.missingMask;
      final need = Uint8List.fromList([
        _m1,
        _m2,
        _kindNeed,
        ..._u32(msg),
        m & 0xff,
        m >> 8 & 0xff,
        m >> 16 & 0xff,
      ]);
      // Tout devant : une demande est minuscule.
      _q[0].addFirst(_Out(0, need, 0));
      _armAsk(msg, rx);
    });
  }

  void _onNeed(int msg, int mask) {
    final mine = _mine[msg];
    if (mine == null) return;
    final (parts, _, _) = mine;
    final already = {for (final o in _q[0]) o.payload};
    // Les morceaux redemandés repassent en premier (dans l'ordre).
    for (var i = parts.length - 1; i >= 0; i--) {
      if (mask & 1 << i == 0) continue;
      if (already.contains(parts[i])) continue;
      _q[0].addFirst(_Out(0, parts[i], msg));
    }
  }

  void close() {
    _closed = true;
    _pump.cancel();
    for (final t in _waiting.values) {
      t.cancel();
    }
    _waiting.clear();
    for (final r in _rx.values) {
      r.timer?.cancel();
    }
    _rx.clear();
    for (final q in _q) {
      q.clear();
    }
  }

  static List<int> _u32(int v) => [
    v >> 24 & 0xff,
    v >> 16 & 0xff,
    v >> 8 & 0xff,
    v & 0xff,
  ];
  static int _readU32(Uint8List b, int i) =>
      b[i] << 24 | b[i + 1] << 16 | b[i + 2] << 8 | b[i + 3];
}

/// Petit ensemble qui oublie tout seul au bout de [keep].
class _Recent {
  _Recent(this.keep);
  final Duration keep;
  final LinkedHashMap<String, DateTime> _m = LinkedHashMap();

  void add(String k) {
    _m.remove(k);
    _m[k] = DateTime.now();
    _gc();
  }

  bool has(String k) {
    final t = _m[k];
    return t != null && DateTime.now().difference(t) < keep;
  }

  void _gc() {
    final now = DateTime.now();
    while (_m.isNotEmpty &&
        (now.difference(_m.values.first) >= keep || _m.length > 5000)) {
      _m.remove(_m.keys.first);
    }
  }
}
