// FIWICHAT - transport "même Wi-Fi" : téléphones sur la même box ou le même point d'accès.
//  * Découverte : un petit signal UDP "je suis là" toutes les 3 s (port 45454).
//  * Paquets : connexion TCP directe vers le voisin (port 45455), une ligne JSON par paquet.
//  * Routeur Wi-Fi : certains routeurs bloquent les signaux « à tout le monde ».
//    Quand personne n'est trouvé, FIWICHAT envoie aussi son signal à chaque
//    adresse du réseau, une par une (254 petits paquets, toutes les 30 s).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'link_queue.dart';
import 'mesh.dart';

const int kDiscoveryPort = 45454;
const int kChatPort = 45455;
const String kAppTag = 'fiwichat-v2';

/// Un voisin Wi-Fi silencieux depuis 20 s est parti (4 signaux manqués).
const Duration kLanTimeout = Duration(seconds: 20);

class LanLink implements Link {
  LanLink(this.address, {this.manual = false, this.port = kChatPort});
  final int port;
  final InternetAddress address;
  final bool manual;
  DateTime lastSeen = DateTime.now();

  @override
  String get key => 'lan:${address.address}';
  @override
  String get kind => 'wifi';

  // Une seule connexion TCP gardée ouverte vers ce voisin : beaucoup plus
  // rapide qu'une nouvelle connexion par message (photos, vocaux…).
  Socket? _sock;
  bool _connecting = false;
  int _failures = 0;
  Timer? _idle;

  /// Paquets en attente (messages avant morceaux de photos).
  late final LinkQueue queue = LinkQueue(
    _writeBatch,
    onError: (_) {
      final s = _sock;
      if (s != null) _drop(s);
    },
  );
  bool _closeAfterPump = false;

  /// Nombre de connexions ouvertes vers ce voisin depuis le début (tests).
  int connects = 0;

  bool get connected => _sock != null;

  @override
  void send(String frame) {
    queue.push(frame);
    if (_sock != null) {
      _pump();
    } else {
      _connect();
    }
  }

  Future<void> _writeBatch(List<String> frames) async {
    final s = _sock;
    if (s == null) throw StateError('fermé');
    s.write('${frames.join('\n')}\n');
    _keepAlive();
    // Attendre que le téléphone ait vraiment envoyé : pendant ce temps, les
    // nouveaux paquets s'accumulent dans la file, triés par priorité.
    await s.flush();
  }

  void _pump() {
    final s = _sock;
    if (s == null || queue.busy) return;
    queue.pump(canSend: () => _sock == s).whenComplete(() {
      if (_closeAfterPump && _sock == s && !queue.busy) {
        _closeAfterPump = false;
        close();
      }
    });
  }

  Future<void> _connect() async {
    if (_connecting || _closed) return;
    _connecting = true;
    try {
      final Socket s;
      try {
        s = await Socket.connect(
          address,
          port,
          timeout: const Duration(seconds: 4),
        );
      } catch (_) {
        // Raté (routeur occupé, voisin qui change de Wi-Fi…) : on réessaie
        // deux fois, un peu plus tard, avant d'abandonner ces paquets (le
        // rattrapage les rapportera quand on se retrouvera).
        if (++_failures <= 2 && !_closed) {
          final wait = Duration(milliseconds: 700 * _failures);
          Timer(wait, () {
            if (!queue.isEmpty && _sock == null) _connect();
          });
        } else {
          _failures = 0;
          queue.clear();
        }
        return;
      }
      if (_closed) {
        s.destroy();
        return;
      }
      _failures = 0;
      connects++;
      try {
        s.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      _sock = s;
      // Le voisin n'envoie rien sur cette connexion : on écoute seulement
      // pour savoir quand elle se ferme.
      s.listen(
        (_) {},
        onDone: () => _drop(s),
        onError: (_) => _drop(s),
        cancelOnError: true,
      );
      s.done.catchError((_) {}).whenComplete(() => _drop(s));
      _keepAlive();
      _pump();
    } finally {
      _connecting = false;
    }
  }

  /// Ferme la connexion après 45 s sans message (elle se rouvre toute seule).
  void _keepAlive() {
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 45), close);
  }

  void _drop(Socket s) {
    if (_sock != s) return;
    _sock = null;
    _idle?.cancel();
    try {
      s.destroy();
    } catch (_) {}
    // Des paquets attendaient encore : on rouvre une connexion.
    if (!queue.isEmpty && !_closed) {
      Timer(const Duration(milliseconds: 300), () {
        if (_sock == null && !queue.isEmpty) _connect();
      });
    }
  }

  bool _closed = false;

  /// Le voisin est parti : plus de nouvel essai de connexion.
  void dispose() {
    _closed = true;
    queue.clear();
    close();
  }

  /// Ferme la connexion (voisin parti ou inactif).
  void close() {
    final s = _sock;
    if (s == null) return;
    // Un envoi en cours : on ferme juste après (pas deux « flush » à la fois).
    if (queue.busy) {
      _closeAfterPump = true;
      return;
    }
    _sock = null;
    _idle?.cancel();
    s.flush().catchError((_) {}).whenComplete(() => s.destroy());
  }
}

class LanTransport {
  LanTransport(
    this.mesh, {
    this.discoveryPort = kDiscoveryPort,
    this.chatPort = kChatPort,
  });

  /// Ports utilisés (autres valeurs seulement pour les tests).
  final int discoveryPort, chatPort;
  final MeshNode mesh;

  RawDatagramSocket? _udp;
  ServerSocket? _server;
  Timer? _timer;
  List<InternetAddress> _targets = [];
  final Set<InternetAddress> _extraTargets = {};
  List<String> myAddresses = [];

  /// Mes adresses sur un vrai réseau Wi-Fi (box, routeur, partage de connexion),
  /// sans le Wi-Fi FIWICHAT invité (192.168.49.x) ni le réseau mobile.
  List<String> routerAddresses = [];

  /// Nombre de téléphones FIWICHAT trouvés par le Wi-Fi.
  int get peerCount => mesh.links.values.whereType<LanLink>().length;

  /// Depuis quand ce téléphone est sur un Wi-Fi sans y trouver personne
  /// (null = il a trouvé quelqu'un, ou il n'est sur aucun Wi-Fi).
  DateTime? aloneSince;

  /// Adresses de téléphones FIWICHAT présentés par nos voisins (avec la date
  /// d'expiration) : on les appelle directement, même sur un autre réseau
  /// relié (plusieurs routeurs branchés ensemble).
  final Map<String, DateTime> hints = {};

  /// Nombre de « tours d'appel » adresse par adresse déjà faits (pour les tests).
  int sweeps = 0;

  /// Mon numéro de version, annoncé aux voisins (pour les mises à jour sans internet).
  int? myBuild;

  /// Appelé quand un voisin annonce son numéro de version.
  void Function(InternetAddress address, int build)? onPeerBuild;
  int _tick = 0;

  String get _tag => mesh.myId.substring(0, 12);

  Future<void> start() async {
    await _refreshAddresses();
    _server = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      chatPort,
      shared: true,
    );
    _server!.listen(_onSocket, onError: (_) {});
    await _bindUdp();
    _startTimer();
    _beat();
  }

  bool _stopped = false;
  bool _binding = false;

  /// Nombre de fois où le petit canal de découverte a dû être rouvert.
  int udpRebinds = 0;

  /// Ouvre le canal de découverte (UDP). Attention : quand un envoi échoue
  /// (Wi-Fi qui se coupe, réseau injoignable, routeur qui refuse…), le
  /// système FERME ce canal. Sans réouverture, le téléphone ne trouvait plus
  /// jamais personne par le Wi-Fi jusqu'au redémarrage de l'appli.
  Future<void> _bindUdp() async {
    if (_binding || _stopped) return;
    _binding = true;
    try {
      final u = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      if (_stopped) {
        u.close();
        return;
      }
      u.broadcastEnabled = true;
      _udp = u;
      u.listen(
        (ev) {
          if (ev == RawSocketEvent.closed) {
            _udpLost(u);
            return;
          }
          if (ev != RawSocketEvent.read) return;
          final dg = u.receive();
          if (dg == null) return;
          _onBeacon(dg);
        },
        onError: (_) => _udpLost(u),
        onDone: () => _udpLost(u),
      );
    } catch (_) {
      // Pas de Wi-Fi du tout pour l'instant : on réessaiera au prochain signal.
    } finally {
      _binding = false;
    }
  }

  /// Pour les tests : ferme le canal comme le ferait une erreur d'envoi.
  void breakUdpForTest() => _udp?.close();

  void _udpLost(RawDatagramSocket u) {
    if (_udp != u) return;
    _udp = null;
    try {
      u.close();
    } catch (_) {}
    if (_stopped) return;
    udpRebinds++;
    Timer(const Duration(milliseconds: 300), _bindUdp);
  }

  void _onBeacon(Datagram dg) {
    try {
      final m = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
      if (m['app'] != kAppTag || m['node'] == _tag) return;
      final isNew = !mesh.links.containsKey('lan:${dg.address.address}');
      _touch(dg.address);
      // Nouveau voisin : on lui répond tout de suite, directement, au cas où
      // le routeur ne laisse pas passer nos signaux « à tout le monde ».
      if (isNew && !myAddresses.contains(dg.address.address)) {
        _sendBeacon([dg.address]);
      }
      final b = m['build'];
      if (b is int) onPeerBuild?.call(dg.address, b);
      _learnPeers(m['peers']);
    } catch (_) {}
  }

  bool _background = false;

  void _startTimer() {
    _timer?.cancel();
    // En arrière-plan : un signal toutes les 5 s au lieu de 3 (batterie).
    _timer = Timer.periodic(
      Duration(seconds: _background ? 5 : 3),
      (_) => _beat(),
    );
  }

  void setBackground(bool bg) {
    if (bg == _background) return;
    _background = bg;
    if (_timer != null) _startTimer();
  }

  Duration get beatEvery => Duration(seconds: _background ? 5 : 3);

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    for (final l in mesh.links.values.whereType<LanLink>()) {
      l.close();
    }
    _udp?.close();
    await _server?.close();
  }

  void _touch(InternetAddress addr, {bool manual = false}) {
    if (myAddresses.contains(addr.address)) return;
    final key = 'lan:${addr.address}';
    final existing = mesh.links[key];
    if (existing is LanLink) {
      existing.lastSeen = DateTime.now();
    } else {
      mesh.addLink(LanLink(addr, manual: manual, port: chatPort));
    }
  }

  /// Connexions entrantes ouvertes, par adresse (protection contre
  /// quelqu'un qui ouvrirait des milliers de connexions pour tout bloquer).
  final Map<String, int> _inbound = {};
  static const int kMaxInboundPerIp = 6;
  static const int kMaxInbound = 300;

  void _onSocket(Socket s) {
    final remote = s.remoteAddress;
    final ip = remote.address;
    final total = _inbound.values.fold<int>(0, (a, b) => a + b);
    if ((_inbound[ip] ?? 0) >= kMaxInboundPerIp || total >= kMaxInbound) {
      s.destroy();
      return;
    }
    _inbound[ip] = (_inbound[ip] ?? 0) + 1;
    var closed = false;
    Timer? idle;
    void close() {
      if (closed) return;
      closed = true;
      idle?.cancel();
      final left = (_inbound[ip] ?? 1) - 1;
      if (left <= 0) {
        _inbound.remove(ip);
      } else {
        _inbound[ip] = left;
      }
      s.destroy();
    }

    // Connexion muette pendant 3 minutes : fermée (le voisin la rouvre).
    void arm() {
      idle?.cancel();
      idle = Timer(const Duration(minutes: 3), close);
    }

    arm();
    // Une ligne trop longue (sans fin) ferait grossir la mémoire sans
    // limite : au-delà de [kMaxLine] caractères, la connexion est coupée.
    boundedLines(utf8.decoder.bind(s), kMaxLine).listen(
      (line) {
        arm();
        _touch(remote);
        mesh.receive(line, 'lan:$ip');
      },
      onDone: close,
      onError: (_) => close(),
      cancelOnError: true,
    );
  }

  List<int> get _beacon => utf8.encode(
    jsonEncode({
      'app': kAppTag,
      'node': _tag,
      'port': chatPort,
      if (myBuild != null) 'build': myBuild,
      // Les voisins que je connais : ceux qui sont sur un autre réseau relié
      // à celui-ci pourront les appeler directement.
      'peers': mesh.links.values
          .whereType<LanLink>()
          .take(16)
          .map((l) => l.address.address)
          .toList(),
    }),
  );

  void _learnPeers(Object? list) {
    if (list is! List) return;
    final until = DateTime.now().add(const Duration(minutes: 5));
    for (final ip in list.take(16)) {
      if (ip is! String) continue;
      final a = InternetAddress.tryParse(ip);
      if (a == null || a.type != InternetAddressType.IPv4) continue;
      if (myAddresses.contains(ip) || !isRouterAddress('wlan', ip)) continue;
      if (mesh.links.containsKey('lan:$ip')) continue;
      if (hints.length >= 64 && !hints.containsKey(ip)) continue;
      hints[ip] = until;
    }
  }

  void _sendBeacon(Iterable<InternetAddress> to) {
    final data = _beacon;
    for (final t in to) {
      final u = _udp;
      if (u == null) return; // canal fermé par une erreur : rouvert bientôt
      try {
        u.send(data, t, discoveryPort);
      } catch (_) {}
    }
  }

  /// Taille de chaque réseau Wi-Fi (adresse -> longueur du préfixe, ex. 24),
  /// donnée par Android. Sans information : 24 (254 adresses, le cas courant).
  final Map<String, int> prefixes = {};

  /// Android a donné la taille du réseau Wi-Fi de [ip].
  void notePrefix(String? ip, int? prefix) {
    if (ip == null || prefix == null || prefix < 8 || prefix > 30) return;
    if (prefixes[ip] == prefix) return;
    prefixes[ip] = prefix;
    // Réseau plus grand que prévu : on appelle tout de suite les adresses
    // qu'on n'avait pas encore essayées.
    if (_udp != null && prefix < 24) sweep();
  }

  /// Toutes les adresses voisines de mes réseaux Wi-Fi. Les grands réseaux
  /// (routeurs maillés, 10.x.x.x) sont couverts jusqu'à 1022 adresses
  /// autour de la mienne.
  List<InternetAddress> sweepTargets() {
    final out = <InternetAddress>[];
    for (final mine in routerAddresses) {
      final r = subnetRange(mine, prefixes[mine] ?? 24);
      if (r == null) continue;
      for (var n = r.$1 + 1; n < r.$2; n++) {
        final ip = intToIp(n);
        if (ip != mine) out.add(InternetAddress(ip));
      }
    }
    return out;
  }

  /// Envoie le signal à chaque adresse du réseau, une par une.
  void sweep() {
    final targets = sweepTargets();
    if (targets.isEmpty) return;
    sweeps++;
    _sendBeacon(targets);
  }

  void _beat() {
    if (_tick++ % 2 == 0) _refreshAddresses();
    if (_udp == null) _bindUdp();
    // Aussi directement à chaque voisin déjà connu : ainsi on reste reliés même
    // si le routeur bloque les signaux « à tout le monde ».
    // Seulement ceux qu'on n'a pas entendus depuis 2 signaux : quand le
    // routeur laisse passer les signaux « à tout le monde », c'est inutile
    // (avec 100 téléphones sur une box : 3 000 paquets par seconde en moins).
    final now0 = DateTime.now();
    final quiet = beatEvery * 2;
    final known = mesh.links.values
        .whereType<LanLink>()
        .where((l) => now0.difference(l.lastSeen) >= quiet)
        .map((l) => l.address);
    hints.removeWhere((ip, until) => until.isBefore(now0));
    _sendBeacon({
      ..._targets,
      ..._extraTargets,
      ...known,
      ...hints.keys.map(InternetAddress.new),
    });
    // Personne trouvé : appel adresse par adresse toutes les ~30 s ;
    // sinon toutes les ~3 min pour trouver ceux que le routeur cache.
    final every = peerCount == 0 ? 10 : 60;
    if (_tick % every == 1) sweep();
    // Oublie les voisins qui ne donnent plus signe de vie.
    final now = DateTime.now();
    for (final l in mesh.links.values.whereType<LanLink>().toList()) {
      if (!l.manual && now.difference(l.lastSeen) > kLanTimeout) {
        l.dispose();
        mesh.removeLink(l.key);
      }
    }
    if (routerAddresses.isEmpty || peerCount > 0) {
      aloneSince = null;
    } else {
      aloneSince ??= now;
    }
  }

  Future<void> _refreshAddresses() async {
    final targets = <String>{'255.255.255.255'};
    final mine = <String>[];
    final router = <String>[];
    try {
      for (final iface in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      )) {
        for (final a in iface.addresses) {
          if (a.isLoopback) continue;
          mine.add(a.address);
          final p = a.address.split('.');
          if (p.length == 4) targets.add('${p[0]}.${p[1]}.${p[2]}.255');
          // Adresse « à tout le monde » du vrai réseau (s'il est plus grand).
          final r = subnetRange(a.address, prefixes[a.address] ?? 24);
          if (r != null) targets.add(intToIp(r.$2));
          if (isRouterAddress(iface.name, a.address)) router.add(a.address);
        }
      }
    } catch (_) {}
    myAddresses = mine;
    final changed =
        router.isNotEmpty &&
        (router.length != routerAddresses.length ||
            router.any((a) => !routerAddresses.contains(a)));
    routerAddresses = router;
    // Nouveau Wi-Fi : on appelle tout le monde tout de suite, sans attendre.
    if (changed && _udp != null) {
      aloneSince = null;
      sweep();
    }
    _targets = targets.map(InternetAddress.new).toList();
  }

  /// Connexion manuelle par adresse (si la détection automatique est bloquée).
  bool connectManually(String ip) {
    final a = InternetAddress.tryParse(ip.trim());
    if (a == null) return false;
    _extraTargets.add(a);
    _touch(a, manual: true);
    _beat();
    return true;
  }
}

/// Vrai pour une adresse sur un vrai réseau Wi-Fi local (box, routeur,
/// partage de connexion), faux pour le réseau mobile, le Wi-Fi FIWICHAT
/// invité (192.168.49.x) ou une adresse publique.
bool isRouterAddress(String iface, String ip) {
  final n = iface.toLowerCase();
  const mobile = ['rmnet', 'ccmni', 'pdp', 'v4-', 'tun', 'ppp', 'dummy', 'p2p'];
  if (mobile.any(n.startsWith)) return false;
  final p = ip.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.contains(null)) return false;
  final a = p[0]!, b = p[1]!;
  if (a == 192 && b == 168) return p[2] != 49;
  if (a == 10) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  return false;
}

int? ipToInt(String ip) {
  final p = ip.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.any((x) => x == null || x < 0 || x > 255)) {
    return null;
  }
  return (p[0]! << 24) | (p[1]! << 16) | (p[2]! << 8) | p[3]!;
}

String intToIp(int n) =>
    '${(n >> 24) & 255}.${(n >> 16) & 255}.${(n >> 8) & 255}.${n & 255}';

/// Début (adresse du réseau) et fin (adresse « à tout le monde ») du réseau
/// de [ip]. Au-delà de 1022 adresses (préfixe < 22), on se limite au bloc de
/// 1024 adresses qui contient [ip] : appeler plus loin prendrait trop de temps.
(int, int)? subnetRange(String ip, int prefix) {
  final n = ipToInt(ip);
  if (n == null) return null;
  final pl = prefix.clamp(22, 30);
  final mask = (0xffffffff << (32 - pl)) & 0xffffffff;
  final start = n & mask;
  return (start, start | (~mask & 0xffffffff));
}

/// Longueur max d'une ligne reçue (un paquet fait au plus [kMaxFrame]).
const int kMaxLine = 4 * kMaxFrame;

/// Coupe un flux de texte en lignes, comme LineSplitter, mais avec une
/// longueur maximale : une ligne trop longue arrête tout avec une erreur.
Stream<String> boundedLines(Stream<String> input, int maxLine) async* {
  final buf = StringBuffer();
  await for (final chunk in input) {
    var start = 0;
    while (true) {
      final nl = chunk.indexOf('\n', start);
      if (nl < 0) break;
      buf.write(chunk.substring(start, nl));
      var line = buf.toString();
      buf.clear();
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      if (line.length > maxLine)
        throw const FormatException('ligne trop longue');
      if (line.isNotEmpty) yield line;
      start = nl + 1;
    }
    if (start < chunk.length) buf.write(chunk.substring(start));
    if (buf.length > maxLine) throw const FormatException('ligne trop longue');
  }
  if (buf.isNotEmpty && buf.length <= maxLine) yield buf.toString();
}
