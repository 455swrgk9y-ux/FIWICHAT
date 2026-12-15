// FIWICHAT - pont Internet par Tor (en option, éteint au départ).
//
// Deux groupes FIWICHAT très loin l'un de l'autre (deux villes) ne peuvent
// pas se joindre par le Wi-Fi ou le Bluetooth. Si UN téléphone de chaque
// groupe a internet, il peut servir de « pont » : il fait passer les paquets
// du maillage (salon général, messages privés, photos…) jusqu'au pont de
// l'autre groupe, à travers le réseau Tor.
//
//  * Tor cache qui parle à qui : chaque pont est un « service caché »
//    (.onion). Ni l'opérateur, ni l'autre pont, ni personne sur internet ne
//    voit l'adresse IP de l'autre côté. Aucun serveur FIWICHAT au milieu.
//  * Les paquets restent ceux du maillage : privés chiffrés de bout en bout
//    et signés. Le pont ne peut pas les lire (comme n'importe quel relais).
//  * Pour se relier, un pont donne son « code de pont » (adresse .onion +
//    un secret) à l'autre groupe, par SMS ou autre. Sans le secret, la
//    connexion est refusée.
//  * Tout le reste de FIWICHAT marche exactement pareil sans internet : le
//    pont ne fait qu'ajouter une liaison de plus au maillage.
//
// Tor lui-même tourne dans l'appli (bibliothèque tor-android, Kotlin :
// TorBridge.kt). Ici : le code de pont, la connexion SOCKS5 vers Tor, la
// petite poignée de main et la liaison du maillage.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'link_queue.dart';
import 'mesh.dart';
import 'transport_lan.dart' show boundedLines, kMaxLine;

const _channel = MethodChannel('fiwichat/wifi');

/// Port du service caché (ce que les autres ponts appellent).
const int kPontOnionPort = 45460;

/// Port local (127.0.0.1 seulement) où Tor apporte les connexions entrantes.
const int kPontLocalPort = 45461;

/// Ponts entrants en même temps, au plus.
const int kPontMaxIncoming = 8;

const _b32 = 'abcdefghijklmnopqrstuvwxyz234567';

/// Code de pont : « fiwichat-pont:ADRESSE-ONION.SECRET ».
class PontCode {
  const PontCode(this.onion, this.secret);

  /// Adresse .onion (56 caractères, sans « .onion »).
  final String onion;

  /// Secret (20 caractères, 100 bits) : sans lui, l'autre pont refuse.
  final String secret;

  String get text => 'fiwichat-pont:$onion.$secret';

  /// Nom court pour l'écran (début de l'adresse).
  String get short => onion.substring(0, 8);

  static final _re = RegExp(r'fiwichat-pont:([a-z2-7]{56})\.([a-z2-7]{20})');

  /// Trouve un code dans un texte collé (SMS, message…). Null si aucun.
  static PontCode? parse(String text) {
    final m = _re.firstMatch(text.toLowerCase().replaceAll(RegExp(r'\s'), ''));
    return m == null ? null : PontCode(m[1]!, m[2]!);
  }

  static String newSecret([Random? rnd]) {
    final r = rnd ?? Random.secure();
    return String.fromCharCodes(
      List.generate(20, (_) => _b32.codeUnitAt(r.nextInt(32))),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PontCode && other.onion == onion && other.secret == secret;
  @override
  int get hashCode => Object.hash(onion, secret);
}

/// Comparaison en temps constant (le secret ne fuit pas par la durée).
bool sameSecret(String a, String b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return d == 0;
}

// ---------- Lecture d'octets puis du reste du flux ----------

/// Lit un flux d'octets morceau par morceau (poignée de main SOCKS), puis
/// rend la suite comme un flux normal.
class ByteReader {
  ByteReader(Stream<List<int>> input) : _it = StreamIterator(input);
  final StreamIterator<List<int>> _it;
  final List<int> _buf = [];

  Future<Uint8List> read(int n) async {
    while (_buf.length < n) {
      if (!await _it.moveNext()) throw const SocketException('fermé');
      _buf.addAll(_it.current);
    }
    final out = Uint8List.fromList(_buf.sublist(0, n));
    _buf.removeRange(0, n);
    return out;
  }

  Stream<List<int>> rest() async* {
    if (_buf.isNotEmpty) {
      yield List.of(_buf);
      _buf.clear();
    }
    while (await _it.moveNext()) {
      yield _it.current;
    }
  }

  Future<void> cancel() => _it.cancel();
}

/// Une connexion ouverte : on écrit dans [sock], on lit [input].
class PontConn {
  PontConn(this.sock, this.input);
  final Socket sock;
  final Stream<List<int>> input;
}

/// Ouvre une connexion vers [host]:[port] à travers le proxy SOCKS5 de Tor.
Future<PontConn> socks5Connect(
  int socksPort,
  String host,
  int port, {
  Duration timeout = const Duration(seconds: 90),
}) async {
  final s = await Socket.connect(
    InternetAddress.loopbackIPv4,
    socksPort,
    timeout: const Duration(seconds: 10),
  );
  final r = ByteReader(s);
  try {
    return await () async {
      s.add([5, 1, 0]); // SOCKS5, 1 méthode : sans mot de passe
      final hello = await r.read(2);
      if (hello[0] != 5 || hello[1] != 0) {
        throw const SocketException('SOCKS refusé');
      }
      final h = utf8.encode(host);
      s.add([5, 1, 0, 3, h.length, ...h, port >> 8, port & 0xff]);
      final head = await r.read(4);
      if (head[0] != 5 || head[1] != 0) {
        throw SocketException('Tor : connexion refusée (${head[1]})');
      }
      final skip = switch (head[3]) {
        1 => 4,
        4 => 16,
        3 => (await r.read(1))[0],
        _ => throw const SocketException('SOCKS : réponse inconnue'),
      };
      await r.read(skip + 2);
      return PontConn(s, r.rest());
    }().timeout(timeout);
  } catch (_) {
    s.destroy();
    rethrow;
  }
}

// ---------- La liaison du maillage ----------

/// Liaison vers un autre groupe, à travers Tor. Une ligne JSON par paquet
/// (comme le Wi-Fi local), plus un petit signal de vie toutes les 45 s.
class TorLink implements Link {
  TorLink(
    this.key,
    this._sock,
    Stream<String> lines, {
    required this.deliver,
    this.onClosed,
    this.ping = const Duration(seconds: 45),
    this.idle = const Duration(minutes: 3),
  }) {
    _sub = lines.listen(
      (line) {
        _arm();
        if (line == _pp) return;
        deliver(line, key);
      },
      onDone: close,
      onError: (_) => close(),
      cancelOnError: true,
    );
    _arm();
    _pinger = Timer.periodic(ping, (_) {
      if (DateTime.now().difference(_lastWrite) >= ping) send(_pp);
    });
  }

  static const _pp = '{"t":"pp"}';

  @override
  final String key;
  @override
  String get kind => 'tor';

  final Socket _sock;
  final void Function(String frame, String linkKey) deliver;
  final void Function(TorLink link)? onClosed;
  final Duration ping, idle;

  late final StreamSubscription<String> _sub;
  Timer? _idle;
  late final Timer _pinger;
  DateTime _lastWrite = DateTime.now();
  bool closed = false;

  late final LinkQueue queue = LinkQueue(_write, onError: (_) => close());

  void _arm() {
    _idle?.cancel();
    _idle = Timer(idle, close);
  }

  Future<void> _write(List<String> frames) async {
    _sock.write('${frames.join('\n')}\n');
    _lastWrite = DateTime.now();
    await _sock.flush();
  }

  @override
  void send(String frame) {
    if (closed) return;
    queue.push(frame);
    if (!queue.busy) queue.pump(canSend: () => !closed);
  }

  void close() {
    if (closed) return;
    closed = true;
    _idle?.cancel();
    _pinger.cancel();
    _sub.cancel();
    queue.clear();
    _sock.destroy();
    onClosed?.call(this);
  }
}

// ---------- Tor (côté Kotlin) ----------

/// Où en est Tor.
class TorStatus {
  const TorStatus({
    this.running = false,
    this.progress = 0,
    this.socksPort,
    this.onion,
    this.error,
  });
  final bool running;

  /// Démarrage, de 0 à 100 %.
  final int progress;
  final int? socksPort;

  /// Adresse .onion de ce téléphone (sans « .onion »), quand elle existe.
  final String? onion;
  final String? error;

  bool get ready => running && progress >= 100 && socksPort != null;
}

/// Tor dans le téléphone (Kotlin) : séparé pour tester sans Tor.
abstract class TorEngine {
  Future<void> start({required int localPort, required int onionPort});
  Future<void> stop();
  Future<TorStatus> status();
}

class ChannelTorEngine implements TorEngine {
  @override
  Future<void> start({required int localPort, required int onionPort}) =>
      _channel.invokeMethod('torStart', {
        'localPort': localPort,
        'onionPort': onionPort,
      });

  @override
  Future<void> stop() => _channel.invokeMethod('torStop');

  @override
  Future<TorStatus> status() async {
    final m = await _channel.invokeMethod<Map>('torStatus') ?? const {};
    final onion = m['onion'] as String?;
    return TorStatus(
      running: m['running'] == true,
      progress: (m['progress'] as int?) ?? 0,
      socksPort: m['socksPort'] as int?,
      onion: onion?.replaceAll('.onion', '').trim(),
      error: m['error'] as String?,
    );
  }
}

/// Ouvre une connexion vers le pont [onion] (à travers Tor en vrai).
typedef PontDialer =
    Future<PontConn> Function(String onion, int port, TorStatus tor);

Future<PontConn> torDialer(String onion, int port, TorStatus tor) =>
    socks5Connect(tor.socksPort!, '$onion.onion', port);

// ---------- Le pont ----------

/// État d'un autre groupe relié (pour l'écran).
enum PontPeerState { waiting, connecting, connected }

class TorBridge extends ChangeNotifier {
  TorBridge(
    this.mesh, {
    TorEngine? engine,
    PontDialer? dialer,
    this.localPort = kPontLocalPort,
    this.poll = const Duration(seconds: 2),
    this.retryMin = const Duration(seconds: 10),
    this.retryMax = const Duration(minutes: 5),
    this.handshakeTimeout = const Duration(seconds: 90),
    Random? rnd,
  }) : engine = engine ?? ChannelTorEngine(),
       dialer = dialer ?? torDialer,
       _rnd = rnd ?? Random.secure();

  final MeshNode mesh;
  final TorEngine engine;
  final PontDialer dialer;
  final int localPort;
  final Duration poll, retryMin, retryMax, handshakeTimeout;
  final Random _rnd;

  /// Pont allumé (choix de l'utilisateur, gardé). Éteint au départ.
  bool enabled = false;

  /// Mon secret (le code de pont = mon adresse .onion + ce secret).
  String? secret;

  /// Les codes des autres groupes que j'appelle.
  final List<PontCode> peers = [];

  TorStatus tor = const TorStatus();
  final Map<String, PontPeerState> peerState = {};

  /// Liaisons ouvertes (sortantes et entrantes).
  final Map<String, TorLink> links = {};

  ServerSocket? _server;
  Timer? _timer;
  bool _polling = false;
  int _inCount = 0;
  int _gen = 0; // change à chaque arrêt : les boucles d'appel s'arrêtent

  PontCode? get myCode {
    final o = tor.onion, s = secret;
    return o == null || s == null || o.length != 56 ? null : PontCode(o, s);
  }

  int get incoming => links.keys.where((k) => k.startsWith('tor:in:')).length;

  Future<void> start() async {
    final prefs = await SharedPreferences.getInstance();
    enabled = prefs.getBool('pont_tor') ?? false;
    secret = prefs.getString('pont_secret');
    peers
      ..clear()
      ..addAll(
        (prefs.getStringList('pont_peers') ?? const [])
            .map(PontCode.parse)
            .whereType<PontCode>(),
      );
    if (enabled) await _on();
    notifyListeners();
  }

  /// Allume ou éteint le pont (gardé pour les prochains démarrages).
  Future<void> setEnabled(bool on) async {
    if (on == enabled) return;
    enabled = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('pont_tor', on);
    if (on) {
      await _on();
    } else {
      await _off();
    }
    notifyListeners();
  }

  /// Ajoute le code d'un autre groupe. Réponse : null si c'est bon, sinon
  /// une phrase qui dit ce qui ne va pas.
  Future<String?> addPeer(String text) async {
    final c = PontCode.parse(text);
    if (c == null) {
      return 'Ce n\'est pas un code de pont FIWICHAT. Il commence par '
          '« fiwichat-pont: ».';
    }
    if (c.onion == tor.onion) return 'C\'est le code de ce téléphone.';
    if (peers.any((p) => p.onion == c.onion)) {
      peers.removeWhere((p) => p.onion == c.onion);
    }
    peers.add(c);
    await _savePeers();
    if (enabled && tor.ready) _dial(c, _gen);
    notifyListeners();
    return null;
  }

  Future<void> removePeer(PontCode c) async {
    peers.removeWhere((p) => p.onion == c.onion);
    peerState.remove(c.onion);
    await _savePeers();
    _closeWhere((k) => k == 'tor:out:${c.onion}');
    notifyListeners();
  }

  /// Nouveau secret : l'ancien code ne marche plus (les groupes reliés avec
  /// l'ancien code sont coupés).
  Future<void> newSecret() async {
    secret = PontCode.newSecret(_rnd);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pont_secret', secret!);
    _closeWhere((k) => k.startsWith('tor:in:'));
    notifyListeners();
  }

  Future<void> _savePeers() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('pont_peers', [for (final p in peers) p.text]);
  }

  Future<void> _on() async {
    if (secret == null) {
      secret = PontCode.newSecret(_rnd);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pont_secret', secret!);
    }
    _gen++;
    try {
      if (_server == null) {
        final srv = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          localPort,
        );
        _server = srv;
        srv.listen(_onIncoming, onError: (_) {});
      }
    } catch (e) {
      tor = TorStatus(error: 'port local occupé ($e)');
    }
    try {
      await engine.start(localPort: localPort, onionPort: kPontOnionPort);
    } catch (e) {
      tor = TorStatus(error: '$e');
    }
    _timer ??= Timer.periodic(poll, (_) => tick());
    unawaited(tick());
  }

  Future<void> _off() async {
    _gen++;
    _timer?.cancel();
    _timer = null;
    _closeWhere((_) => true);
    await _server?.close();
    _server = null;
    peerState.clear();
    try {
      await engine.stop();
    } catch (_) {}
    tor = const TorStatus();
  }

  void _closeWhere(bool Function(String key) test) {
    for (final l in links.values.where((l) => test(l.key)).toList()) {
      l.close();
    }
  }

  /// Relit l'état de Tor ; quand il est prêt, appelle les autres ponts.
  @visibleForTesting
  Future<void> tick() async {
    if (_polling || !enabled) return;
    _polling = true;
    try {
      final before = tor;
      tor = await engine.status();
      if (tor.ready) {
        for (final p in peers) {
          if (!peerState.containsKey(p.onion)) _dial(p, _gen);
        }
      }
      if (tor.progress != before.progress ||
          tor.onion != before.onion ||
          tor.error != before.error ||
          tor.ready != before.ready) {
        notifyListeners();
      }
    } catch (_) {
      // Tor pas encore là : on réessaie au prochain tour.
    } finally {
      _polling = false;
    }
  }

  /// Appelle le pont [p] et garde la liaison ; réessaie tant qu'il est dans
  /// la liste et que le pont est allumé.
  Future<void> _dial(PontCode p, int gen) async {
    if (peerState.containsKey(p.onion)) return;
    var wait = retryMin;
    bool alive() =>
        gen == _gen && enabled && peers.any((x) => x.onion == p.onion);
    while (alive()) {
      peerState[p.onion] = PontPeerState.connecting;
      notifyListeners();
      final key = 'tor:out:${p.onion}';
      PontConn? c;
      try {
        c = await dialer(p.onion, kPontOnionPort, tor);
        final lines = StreamIterator(
          boundedLines(utf8.decoder.bind(c.input), kMaxLine),
        );
        c.sock.write('${jsonEncode({'t': 'pont', 'v': 1, 'k': p.secret})}\n');
        await c.sock.flush();
        final ok = await lines.moveNext().timeout(handshakeTimeout);
        if (!ok || !_isOk(lines.current)) {
          throw const SocketException('code refusé');
        }
        if (!alive()) {
          c.sock.destroy();
          break;
        }
        wait = retryMin;
        final done = Completer<void>();
        final link = _open(key, c.sock, _rest(lines), done);
        peerState[p.onion] = PontPeerState.connected;
        notifyListeners();
        await done.future;
        if (links[key] == link) links.remove(key);
        wait = const Duration(seconds: 3);
      } catch (_) {
        c?.sock.destroy();
      }
      if (!alive()) break;
      peerState[p.onion] = PontPeerState.waiting;
      notifyListeners();
      // Petit hasard : deux ponts qui se rappellent ne tombent pas en même temps.
      await Future.delayed(wait + Duration(milliseconds: _rnd.nextInt(2000)));
      final next = wait * 2;
      wait = next > retryMax ? retryMax : next;
    }
    if (gen == _gen) peerState.remove(p.onion);
  }

  static Stream<String> _rest(StreamIterator<String> it) async* {
    while (await it.moveNext()) {
      yield it.current;
    }
  }

  static bool _isOk(String line) {
    try {
      final m = jsonDecode(line);
      return m is Map && m['t'] == 'pont' && m['ok'] == 1;
    } catch (_) {
      return false;
    }
  }

  TorLink _open(
    String key,
    Socket sock,
    Stream<String> lines,
    Completer<void>? done,
  ) {
    links[key]?.close();
    final link = TorLink(
      key,
      sock,
      lines,
      deliver: mesh.receive,
      onClosed: (l) {
        if (links[l.key] == l) {
          links.remove(l.key);
          mesh.removeLink(l.key);
        }
        if (done != null && !done.isCompleted) done.complete();
        notifyListeners();
      },
    );
    links[key] = link;
    mesh.addLink(link);
    notifyListeners();
    return link;
  }

  /// Un autre pont m'appelle (Tor l'amène sur 127.0.0.1:[localPort]).
  void _onIncoming(Socket s) {
    if (incoming + _inCount >= kPontMaxIncoming || !enabled) {
      s.destroy();
      return;
    }
    _inCount++;
    final lines = StreamIterator(
      boundedLines(utf8.decoder.bind(s), kMaxLine),
    );
    () async {
      try {
        final ok = await lines.moveNext().timeout(handshakeTimeout);
        final mine = secret;
        Map? m;
        if (ok) {
          try {
            m = jsonDecode(lines.current) as Map?;
          } catch (_) {}
        }
        final k = m?['k'];
        if (mine == null ||
            m?['t'] != 'pont' ||
            k is! String ||
            !sameSecret(k, mine)) {
          // Mauvais code : on attend un peu avant de couper (pas d'essais
          // en rafale).
          await Future.delayed(const Duration(seconds: 2));
          s.destroy();
          return;
        }
        s.write('${jsonEncode({'t': 'pont', 'ok': 1, 'v': 1})}\n');
        await s.flush();
        final id = List.generate(
          4,
          (_) => _rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        _open('tor:in:$id', s, _rest(lines), null);
      } catch (_) {
        s.destroy();
      } finally {
        _inCount--;
      }
    }();
  }

  @override
  void dispose() {
    _off();
    super.dispose();
  }
}
