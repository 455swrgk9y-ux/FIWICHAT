// FIWICHAT - le "maillage" : chaque téléphone fait suivre les paquets aux autres.
//
// Trois sortes de paquets circulent (en JSON) :
//  * "ann" : « je m'appelle X, voici ma clé publique » (pour la liste des gens).
//  * "grp" : un message du salon général (lisible par tous, c'est le but).
//  * "dm"  : un message privé, chiffré, SANS nom d'expéditeur ni de destinataire
//            visible. Chaque téléphone essaie de l'ouvrir avec sa clé : seul le
//            destinataire y arrive. Tous les téléphones (destinataire compris) le
//            font suivre de la même façon, donc personne ne peut savoir qui l'a lu,
//            et les relais ne voient rien et ne reçoivent aucune notification.
//  * "fc" / "fneed" : morceaux chiffrés d'une photo ou vidéo, et redemande des
//            morceaux perdus (voir media.dart).
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'crypto.dart';
import 'location.dart';
import 'media.dart';
import 'rooms.dart';
import 'safety.dart';
import 'link_queue.dart' show isPrivateFrame;

const String kGroupId = 'tous';

/// Nombre de relais max. 16 : une foule éparpillée en Bluetooth (80
/// téléphones dans un grand espace) peut demander plus de 10 relais.
const int kMaxHops = 16;
const int kMaxFrame = 16 * 1024; // taille max d'un paquet
const int kMaxText = 2000; // longueur max d'un message
const Duration kMaxAge = Duration(
  days: 2,
); // au-delà, un message est considéré comme rejoué

/// Rattrapage : en retrouvant un voisin, on récupère ce qu'on a manqué
/// pendant les dernières heures (salon et messages privés chiffrés).
const Duration kCatchUpWindow = Duration(hours: 6);

/// Messages privés chiffrés gardés en mémoire (jamais sur le disque) pour les
/// apporter à quelqu'un qui revient à portée plus tard.
const int kCarryMax = 300;

/// Rythme du rattrapage : un paquet toutes les 125 ms par voisin (8 par
/// seconde), bien en dessous de la limite anti-spam du voisin.
const Duration kCatchUpTick = Duration(milliseconds: 125);

/// Quelqu'un est « en ligne » s'il s'est annoncé il y a moins de 75 s.
const Duration kOnline = Duration(seconds: 75);

/// Un voisin direct compte comme tel s'il s'est annoncé il y a moins de 70 s.
const Duration kPeerFresh = Duration(seconds: 70);

/// Une liste de voisins reçue (paquet 'nb') reste valable 150 s. La liste
/// complète est redonnée toutes les 4 annonces ; entre-temps, seuls les
/// nouveaux voisins sont signalés (tout petit paquet), et un voisin parti
/// fait renvoyer la liste complète tout de suite.
const Duration kNbFresh = Duration(seconds: 150);

/// Au-delà de ce nombre de personnes en ligne, on s'annonce un peu moins
/// souvent (22 s au lieu de 15 s) : moins de bruit quand il y a foule.
const int kCrowd = 30;

/// Annonces de quartier (simulation d'une ville entière, tool/ville) : quand
/// il y a foule, mon annonce habituelle ne va qu'à 4 relais (mes voisins
/// proches savent que je suis là). Toutes les 5 min, une annonce va jusqu'au
/// bout (16 relais) pour que le reste du quartier connaisse ma clé et puisse
/// m'écrire. Sans ça, une ville où tout le monde est en ligne noie chaque
/// téléphone sous des centaines d'annonces par seconde.
const int kNearHops = 4;

/// Personnes gardées en mémoire au plus (une ville entière en annonce des
/// milliers).
const int kMaxPeople = 5000;

/// Au-delà de 4 liaisons Bluetooth, on lâche celles en double (foule).
const int kTrimAbove = 4;

/// Petit groupe coupé : moins de 150 téléphones et 3 quartiers au plus,
/// après 10 min d'écoute.
const kSmallGroup = 150;
const kSmallGroupAfter = Duration(minutes: 10);
const Duration kFarEvery = Duration(minutes: 5);

/// Quelqu'un de loin (annonce venue de plus de 4 relais) reste « en ligne »
/// 6 min : son annonce lointaine ne revient que toutes les 5 min.
const Duration kOnlineFar = Duration(minutes: 6);

/// Boussole des quartiers (pour joindre l'autre bout de la ville) : la ville
/// est découpée en zones de 250 m (position du téléphone, arrondie ; sans
/// position, on prend la zone de ses voisins). Chaque téléphone dit à ses
/// voisins directs à combien de relais il est de chaque zone (paquet 'zv',
/// jamais relayé). Un message privé pour quelqu'un de loin porte la zone du
/// destinataire ('gz') : un téléphone ne le relaie que s'il est plus près de
/// cette zone que celui qui le lui a donné. Le message suit les vrais chemins
/// (ponts, rues) jusqu'à 200 relais, sans inonder toute la ville.
const double kZoneMeters = 250;
const int kGeoHops = 200;

/// Au-delà de 12 relais (ou si la personne n'est plus vue), le privé prend
/// la boussole.
const int kGeoFar = 12;

/// Pas d'accusé au bout d'une minute : 2e essai, chemin plus large.
const Duration kGeoRetry = Duration(minutes: 1);

/// Salon : il s'arrête quand il a touché environ 500 personnes (sinon, en
/// pleine ville, des dizaines de messages par minute : illisible).
const int kSalonTarget = 500;

/// Zone de 250 m qui contient (lat, lon), ex. "1234:-56".
String zoneOf(double lat, double lon) {
  const mLat = 110540.0;
  final mLon = 111320.0 * cos(lat * pi / 180);
  final zy = (lat * mLat / kZoneMeters).floor();
  final zx = (lon * mLon / kZoneMeters).floor();
  return '$zx:$zy';
}

/// Une liaison vers un voisin (Wi-Fi local, Nearby, ou invité dans le navigateur).
abstract class Link {
  String get key;
  String get kind; // 'wifi', 'proche', 'invite', 'lora', 'tor' (pont internet)
  void send(String frame);
}

class Person {
  Person(this.id, this.name);
  final String id; // clé publique de signature
  String name;
  String? encId; // clé publique de chiffrement (annoncée et signée)
  int lastAnnTs = 0;
  bool verified = false; // codes comparés en face à face
  bool guest = false;

  /// Sa clé post-quantique (ML-KEM-768), reçue dans un de ses messages.
  String? pqKey;

  /// Il m'a déjà écrit avec le double verrou : il a donc ma clé
  /// post-quantique, inutile de la lui redonner.
  bool pqOk = false;

  /// Vu pour la première fois (les nouveaux venus ont un crédit anti-spam
  /// plus petit : fabriquer mille fausses identités ne sert plus à rien).
  DateTime firstSeen = DateTime.now();
  DateTime lastSeen = DateTime.now();

  /// Nombre de relais de sa dernière annonce (loin : plus de [kNearHops]).
  /// 99 tant qu'on n'a reçu aucune annonce (connu par un message, ou rechargé).
  int hops = 99;

  /// Sa zone (boussole des quartiers), si connue.
  String? zone;
  bool get online =>
      DateTime.now().difference(lastSeen) <
      (hops >= kNearHops ? kOnlineFar : kOnline);
  String get tag => shortTag(id);
}

class ChatMessage {
  ChatMessage({
    required this.fromId,
    required this.fromName,
    required this.text,
    required this.time,
    this.mine = false,
    this.mid,
    this.delivered = false,
    this.failed = false,
    this.media,
    this.path,
    this.sig,
  });
  final String fromId, fromName, text;
  final DateTime time;
  final bool mine;
  final String? mid;
  bool delivered;
  bool failed;

  /// Photo ou vidéo jointe (null pour un simple message).
  final MediaMeta? media;

  /// Fichier sur ce téléphone, dès qu'il est complet.
  String? path;

  /// Signature d'origine (salon) : permet de renvoyer le message tel quel à
  /// ceux qui l'ont manqué, sans pouvoir le modifier.
  String? sig;

  /// Avancement de l'envoi ou de la réception (0 à 1), null quand c'est fini.
  double? progress;

  Map<String, dynamic> toJson() => {
    'f': fromId,
    'n': fromName,
    'x': text,
    't': time.millisecondsSinceEpoch,
    if (mine) 'm': true,
    if (mid != null) 'i': mid,
    if (delivered) 'd': true,
    if (media != null) 'md': media!.toJson(),
    if (path != null) 'p': path,
    if (sig != null) 'sg': sig,
  };

  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
    fromId: j['f'] as String,
    fromName: j['n'] as String,
    text: j['x'] as String,
    time: DateTime.fromMillisecondsSinceEpoch((j['t'] as num).toInt()),
    mine: j['m'] == true,
    mid: j['i'] as String?,
    delivered: j['d'] == true,
    media: MediaMeta.fromJson(j['md']),
    path: j['p'] as String?,
    sig: j['sg'] as String?,
  );
}

/// Notification à afficher (uniquement pour MES messages, jamais pour un relais).
class IncomingNotice {
  IncomingNotice(this.convo, this.title, this.body);
  final String convo, title, body;
}

class MeshNode {
  MeshNode({required this.me, required this.myName, this.guest = false});

  /// Mon identité. La clé de chiffrement change chaque jour (voir crypto.dart).
  Identity me;
  String myName;

  /// Appelé quand [me] change (nouvelle clé du jour) : il faut la sauvegarder.
  void Function()? onIdentityChanged;
  final bool guest;

  final Map<String, Link> links = {};
  final Map<String, Person> people = {};
  final Map<String, List<ChatMessage>> conversations = {kGroupId: []};
  final Map<String, int> unread = {};
  String? openConversation;

  /// Dernière annonce connue de chaque personne (pour présenter tout le monde aux nouveaux voisins).
  final Map<String, (String, DateTime)> _lastAnnounce = {};
  final LinkedHashSet<String> _seen = LinkedHashSet();
  final _rng = Random.secure();
  Timer? _timer;
  // Anti-spam : chaque liaison a un "seau" de jetons (120 paquets d'avance, +40 par seconde : de la marge quand il y a foule).
  final Map<String, (double, DateTime)> _buckets = {};
  int dropped = 0;

  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  final _notices = StreamController<IncomingNotice>.broadcast();

  /// Photos et vidéos (null tant que [attachMedia] n'a pas été appelé).
  MediaStore? media;
  final Map<String, DateTime> _chunkBuckets = {};
  Stream<IncomingNotice> get notices => _notices.stream;

  String get myId => me.id;

  bool _background = false;
  int _ticks = 0;

  /// Seuil de foule pour les annonces de quartier (modifiable pour les tests).
  int crowd = kCrowd;
  DateTime? _lastFarAnn;

  void start() {
    startedAt ??= DateTime.now();
    rotateKeyIfNeeded();
    _announce();
    _startTimer();
  }

  /// Nombre de personnes en ligne (moi non compris).
  int get onlineCount => people.values.where((p) => p.online).length;

  DateTime? startedAt;

  /// Nombre de téléphones FIWICHAT (sans les invités) joignables en ce
  /// moment, moi compris.
  int get groupSize =>
      1 + people.values.where((p) => p.online && !p.guest).length;

  /// Nombre de quartiers (zones de 250 m) que je sais joindre.
  int get zonesReachable => _best().length;

  /// Petit groupe sans doute coupé du reste de la ville : moins de
  /// [kSmallGroup] téléphones et 3 quartiers au plus, après 10 min.
  /// Les messages pour plus loin attendent dans les poches ; l'appli conseille
  /// comment relier le groupe (box partagée, vieux téléphone relais).
  bool get smallGroup {
    final t = startedAt;
    if (t == null || DateTime.now().difference(t) < kSmallGroupAfter) {
      return false;
    }
    return groupSize < kSmallGroup && zonesReachable <= 3;
  }

  /// Intervalle entre deux annonces : 15 s, 22 s quand il y a foule, 30 s en
  /// arrière-plan (batterie).
  Duration get announceEvery =>
      Duration(seconds: _background ? 30 : (onlineCount > kCrowd ? 22 : 15));

  void _startTimer() {
    _timer?.cancel();
    final every = announceEvery;
    _timer = Timer.periodic(every, (_) {
      rotateKeyIfNeeded();
      final now = DateTime.now();
      final far =
          onlineCount <= crowd ||
          _lastFarAnn == null ||
          now.difference(_lastFarAnn!) >= kFarEvery;
      _announce(far: far);
      _sendNb(full: _ticks % 4 == 3);
      _sendZv(refresh: _ticks % 3 == 2);
      // Foule qui arrive ou qui part : on adapte le rythme.
      if (announceEvery != every) _startTimer();
      // Toutes les 2 min (4 min en arrière-plan) : petit rattrapage avec un
      // voisin au hasard, pour retrouver un paquet perdu en route même si
      // personne n'a bougé.
      if (++_ticks % 8 == 0) syncNow(one: true);
      if (_ticks % 40 == 0) prunePeople();
      _notify();
    });
  }

  /// Au plus [kMaxPeople] personnes en mémoire : on oublie d'abord celles
  /// qu'on n'entend plus depuis le plus longtemps (jamais celles avec qui on a
  /// parlé, ni les vérifiées, ni celles en ligne).
  void prunePeople() {
    if (people.length <= kMaxPeople) return;
    final drop =
        people.values
            .where(
              (p) =>
                  !p.online &&
                  !p.verified &&
                  !(conversations[p.id]?.isNotEmpty ?? false),
            )
            .toList()
          ..sort((a, b) => a.lastSeen.compareTo(b.lastSeen));
    for (final p in drop.take(people.length - kMaxPeople)) {
      people.remove(p.id);
      _lastAnnounce.remove(p.id);
    }
  }

  /// Économie de batterie quand l'appli n'est pas à l'écran.
  void setBackground(bool bg) {
    if (bg == _background) return;
    _background = bg;
    if (_timer != null) _startTimer();
  }

  bool get inBackground => _background;

  /// Change la clé de chiffrement si elle a plus d'un jour.
  bool rotateKeyIfNeeded([DateTime? now]) {
    if (!me.needsRotation(now)) return false;
    me = me.rotated(now);
    onIdentityChanged?.call();
    return true;
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _paceTimer?.cancel();
    _paceTimer = null;
    _nbTimer?.cancel();
    _nbTimer = null;
    _resyncTimer?.cancel();
    _resyncTimer = null;
    _outQ.clear();
    media?.stop();
  }

  /// Active les photos et vidéos, rangées dans [dir].
  void attachMedia(Directory dir) {
    final store = MediaStore(
      dir,
      sendFrame: _flood,
      newId: () {
        final id = _newId();
        _markSeen(id);
        return id;
      },
    );
    store.chunkGap = () => fastChunks ? kFastChunkGap : kSlowChunkGap;
    store.onProgress = (fid, got, n) {
      for (final m in _messagesWith(fid)) {
        if (m.path == null) m.progress = got / n;
      }
      _notify();
    };
    store.onComplete = (fid, path) {
      for (final m in _messagesWith(fid)) {
        m.path = path;
        if (!m.mine) m.progress = null;
      }
      _notify();
    };
    media = store;
    // Reprend les fichiers déjà connus (après un redémarrage).
    for (final convo in conversations.values) {
      for (final m in convo) {
        final md = m.media;
        if (md == null) continue;
        final p = m.path;
        if (p != null && File(p).existsSync()) {
          store.hold(md, p);
        } else {
          m.path = null;
          store.expect(md);
        }
      }
    }
    store.start();
  }

  Iterable<ChatMessage> _messagesWith(String fid) =>
      conversations.values.expand((c) => c).where((m) => m.media?.fid == fid);

  String _newId() => List.generate(
    12,
    (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  bool _markSeen(String id) {
    if (_seen.contains(id)) return false;
    _seen.add(id);
    if (_seen.length > 20000) _seen.remove(_seen.first);
    return true;
  }

  // ---------- Liaisons ----------

  void addLink(Link link) {
    final isNew = !links.containsKey(link.key);
    final wasAlone = links.isEmpty;
    links[link.key] = link;
    // Nouveau voisin : il reçoit vite mes distances vers les zones.
    if (link.kind != 'invite') _zvSoon();
    if (isNew) {
      // On se présente, et on présente les gens qu'on connaît déjà.
      // Ma dernière annonce (si elle est récente) suffit : les autres
      // voisins l'ont déjà, elle ne refait pas le tour de tout le monde à
      // chaque nouvelle liaison (sinon, 100 personnes qui arrivent sur un
      // routeur = des centaines de milliers de paquets).
      final mine = _myAnn;
      // Si j'étais seul juste avant, je reviens : nouvelle annonce pour que
      // tout le monde le sache. Sinon, ma dernière annonce, pour ce voisin
      // seulement ('r' : à ne pas relayer ; ma prochaine annonce normale
      // fera le tour).
      if (!wasAlone && mine != null) {
        final p = jsonDecode(mine.$1) as Map<String, dynamic>;
        p['r'] = 1;
        link.send(jsonEncode(p));
      } else {
        _announce();
      }
      _nbSoon();
      // On lui présente ensuite les gens qu'on connaît… sauf ceux qu'il voit
      // déjà en direct (sur un routeur : tout le monde). On attend un peu de
      // recevoir sa liste de voisins.
      _presenting++;
      Timer(const Duration(milliseconds: 4000), () {
        _presenting--;
        _present(link.key);
      });
      // Un nouveau chemin (Wi-Fi ou Bluetooth) : on renvoie ce qui n'était pas parti.
      Timer(const Duration(milliseconds: 300), _resendFailed);
      // Et on rattrape ce qu'on a manqué pendant qu'on était hors de portée.
      if (link.kind == 'invite') {
        // La page invité ne sait pas demander : on lui apporte directement
        // les derniers messages du salon et les messages privés en route.
        final all = _catchUpFor(since: _windowStart(), have: const {});
        _pace(link.key, all.sublist(all.length > 150 ? all.length - 150 : 0));
      } else {
        link.send(_synFrame());
      }
      // Les photos à moitié reçues sont redemandées tout de suite.
      media?.retryAll();
    }
    _notify();
  }

  void removeLink(String key) {
    links.remove(key);
    _outQ.remove(key);
    _linkPeer.remove(key);
    _nb.remove(key);
    _nbSent.remove(key);
    if (_zv.remove(key) != null) {
      _zvDirty = true;
      _zvSoon();
    }
    _zvSent.remove(key);
    // Limites anti-spam de cette liaison : oubliées (en marchant, on croise des
    // milliers de liaisons Bluetooth dans la journée).
    _buckets.remove(key);
    _dmBuckets.remove(key);
    _chunkBuckets.remove(key);
    _chunkTokens.remove(key);
    _resyncAt.remove(key);
    // Un voisin en moins : on le dit TOUT DE SUITE aux autres. Sinon, pendant
    // quelques secondes, ils croiraient que ce voisin reçoit encore nos
    // paquets et ne les lui feraient plus suivre (un paquet pourrait se
    // perdre jusqu'au prochain rattrapage).
    _sendNb();
    _resyncSoon();
    _notify();
  }

  Timer? _resyncTimer;
  DateTime? _lastLossSync;

  /// Une liaison vient de tomber : un paquet était peut-être en route sur
  /// elle (perdu), et les voisins, qui comptaient sur elle, ne me l'ont pas
  /// refait suivre. Dans 2 s, petit rattrapage avec deux voisins au hasard
  /// (au plus une fois toutes les 10 s) au lieu d'attendre le rattrapage
  /// régulier de 2 minutes.
  void _resyncSoon() {
    if (_resyncTimer != null) return;
    final now = DateTime.now();
    final last = _lastLossSync;
    final wait =
        last == null || now.difference(last) >= const Duration(seconds: 10)
        ? const Duration(seconds: 2)
        : const Duration(seconds: 10) -
              now.difference(last) +
              const Duration(seconds: 2);
    _resyncTimer = Timer(wait, () {
      _resyncTimer = null;
      _lastLossSync = DateTime.now();
      final ls = links.values.where((l) => l.kind != 'invite').toList()
        ..shuffle(_rng);
      for (final l in ls.take(2)) {
        try {
          l.send(_synFrame());
        } catch (_) {}
      }
    });
  }

  // ---------- Relais malin : ne pas renvoyer à qui l'a déjà ----------
  //
  // Chaque téléphone dit à ses voisins directs qui sont SES voisins directs
  // (paquet 'nb', jamais relayé). Quand A me fait suivre un paquet, je ne le
  // renvoie pas à B si A et B sont voisins directs (A l'a déjà envoyé à B).
  // Il faut que A ET B le disent : un tricheur ne peut pas faire croire qu'il
  // est relié à tout le monde pour couper le chemin des autres. Sur un
  // routeur avec 100 personnes, un message passe ainsi par ~100 envois au
  // lieu de ~10 000.

  /// Liste de voisins reçue sur chaque liaison : (identifiants courts, heure).
  final Map<String, (Set<String>, DateTime)> _nb = {};

  /// Ma liste de voisins telle que chaque voisin la connaît.
  final Map<String, Set<String>> _nbSent = {};
  Timer? _nbTimer;

  /// Envois évités grâce au relais malin (pour les tests).
  int pruned = 0;

  static String _nbId(String id) => id.length > 8 ? id.substring(0, 8) : id;

  /// Ma dernière annonce (paquet, heure) : redonnée telle quelle aux nouveaux voisins.
  (String, DateTime)? _myAnn;

  /// Présentations en attente (voir [addLink]).
  int _presenting = 0;

  void _present(String linkKey) {
    final link = links[linkKey];
    if (link == null) return;
    final now = DateTime.now();
    final peer = _linkPeer[linkKey]?.$1;
    final theirs = _freshNb(linkKey, now) ?? const <String>{};
    final out = <String>[];
    for (final e in _lastAnnounce.entries) {
      final (f, at) = e.value;
      // Seulement les gens encore là (vus récemment).
      final far = (people[e.key]?.hops ?? 0) >= kNearHops;
      if (now.difference(at) >= (far ? kOnlineFar : kOnline)) continue;
      if (e.key == peer || theirs.contains(_nbId(e.key))) continue;
      // Jamais avec 'h' à 0 : le voisin croirait que c'est cette personne
      // qui est au bout de la liaison (et choisirait mal ses chemins).
      // 'bf' : envoyé à ce voisin seul (pas à tout le monde), voir [_flood].
      final g = f.contains('"h":0,') ? f.replaceFirst('"h":0,', '"h":1,') : f;
      out.add(
        g.endsWith('}') && !g.contains('"bf":1')
            ? '${g.substring(0, g.length - 1)},"bf":1}'
            : g,
      );
    }
    // Les 20 premiers tout de suite, le reste en douceur.
    for (final f in out.take(20)) {
      try {
        link.send(f);
      } catch (_) {}
    }
    if (out.length > 20) _pace(linkKey, out.sublist(20));
  }

  /// Mes voisins directs (pas les invités : ils ne relaient pas).
  Set<String> _myNeighbours(DateTime now) => {
    for (final e in _linkPeer.entries)
      if (links[e.key] != null &&
          links[e.key]!.kind != 'invite' &&
          now.difference(e.value.$2) < kPeerFresh)
        _nbId(e.value.$1),
  };

  /// Liste de voisins à envoyer bientôt (les liaisons viennent de changer).
  void _nbSoon() {
    _nbTimer ??= Timer(const Duration(milliseconds: 1500), () {
      _nbTimer = null;
      _sendNb();
    });
  }

  /// Donne ma liste de voisins : complète ([full], nouveau voisin, ou un
  /// voisin est parti), sinon seulement les nouveaux venus.
  void _sendNb({bool full = false}) {
    final now = DateTime.now();
    final mine = _myNeighbours(now);
    String? fullFrame;
    final deltas = <String, String>{};
    for (final l in links.values.toList()) {
      if (l.kind == 'invite') continue;
      final last = _nbSent[l.key];
      String frame;
      if (full || last == null || last.any((x) => !mine.contains(x))) {
        fullFrame ??= _nbFrame({'n': mine.toList()..sort()});
        frame = fullFrame;
      } else {
        final add = mine.where((x) => !last.contains(x)).toList()..sort();
        if (add.isEmpty) continue;
        frame = deltas[add.join(',')] ??= _nbFrame({'a': add});
      }
      _nbSent[l.key] = mine;
      try {
        l.send(frame);
      } catch (_) {}
    }
  }

  String _nbFrame(Map<String, Object> body) {
    final p = {'t': 'nb', 'id': _newId(), 'h': 0, ...body};
    _markSeen(p['id'] as String);
    return jsonEncode(p);
  }

  void _onNb(Map<String, dynamic> p, String fromLink) {
    if (!links.containsKey(fromLink)) return;
    final n = p['n'], a = p['a'];
    Set<String> ids(List l) => {
      for (final x in l)
        if (x is String && x.length <= 12) x,
    };
    if (n is List && n.length <= 500) {
      _nb[fromLink] = (ids(n), DateTime.now());
    } else if (a is List && a.length <= 500) {
      // Nouveaux voisins à ajouter à sa liste (si on l'a déjà).
      final cur = _nb[fromLink];
      if (cur == null) return;
      _nb[fromLink] = ({...cur.$1, ...ids(a)}, cur.$2);
    }
  }

  /// Pour les tests : la liste de voisins connue pour cette liaison.
  Set<String>? neighboursOf(String linkKey) =>
      _freshNb(linkKey, DateTime.now());

  Set<String>? _freshNb(String linkKey, DateTime now) {
    final e = _nb[linkKey];
    if (e == null || now.difference(e.$2) >= kNbFresh) return null;
    return e.$1;
  }

  /// Vrai si [prev] (la personne qui vient de me donner le paquet) l'a forcément déjà envoyé au bout de la liaison [l].
  bool _coveredBy(String? prev, Set<String>? prevNb, Link l, DateTime now) {
    if (prev == null || prevNb == null) return false;
    final peer = _linkPeer[l.key];
    if (peer == null || now.difference(peer.$2) >= kPeerFresh) return false;
    if (peer.$1 == prev) return true; // c'est lui-même
    if (!prevNb.contains(_nbId(peer.$1))) return false;
    final theirs = _freshNb(l.key, now);
    return theirs != null && theirs.contains(_nbId(prev));
  }

  // ---------- Boussole des quartiers ----------

  /// Zones que j'ai annoncées (ou mises dans mes messages) ces 4 derniers
  /// jours : un message « au loin » ne peut être pour moi que s'il va vers
  /// l'une d'elles.
  final Map<String, DateTime> _myZones = {};

  /// Depuis quand je note mes zones. Tant que ça fait moins de 4 jours (appli
  /// nouvelle ou mise à jour), j'essaie d'ouvrir tous les messages : je
  /// pourrais avoir annoncé une zone avant de commencer à les noter.
  DateTime? _myZonesSince;

  /// Messages « au loin » relayés sans essayer de les ouvrir (pour les tests).
  int skippedOpens = 0;

  /// Pour les tests : fait comme si je notais mes zones depuis [d].
  void debugZonesSince(DateTime d) => _myZonesSince = d;

  String? _noteMyZone() {
    final z = myZone;
    final now = DateTime.now();
    if (z != null) {
      _myZones[z] = now;
      _myZonesSince ??= now;
    }
    _myZones.removeWhere((_, t) => now.difference(t) > const Duration(days: 4));
    return z;
  }

  /// Faux seulement si je connais mes zones et que [gz] n'en fait pas partie.
  bool mayBeMine(String gz) {
    final since = _myZonesSince;
    if (since == null ||
        DateTime.now().difference(since) < const Duration(days: 4)) {
      return true;
    }
    final t = _myZones[gz];
    return t != null && DateTime.now().difference(t) <= const Duration(days: 4);
  }

  String? _gpsZone;

  /// Ma position (GPS, sans internet) : seule la zone de 250 m est gardée.
  void setPosition(double lat, double lon) => setZone(zoneOf(lat, lon));

  /// Pour les tests (et [setPosition]) : ma zone.
  void setZone(String? z) {
    if (z == _gpsZone) return;
    _gpsZone = z;
    _zvDirty = true;
    _zvSoon();
  }

  /// Ma zone : la mienne (position), sinon la plus fréquente chez mes voisins.
  String? get myZone {
    if (_gpsZone != null) return _gpsZone;
    final now = DateTime.now();
    final count = <String, int>{};
    for (final e in _linkPeer.entries) {
      if (now.difference(e.value.$2) >= kPeerFresh) continue;
      final z = people[e.value.$1]?.zone;
      if (z != null) count[z] = (count[z] ?? 0) + 1;
    }
    if (count.isEmpty) return null;
    return (count.entries.toList()..sort(
          (a, b) => b.value != a.value
              ? b.value.compareTo(a.value)
              : a.key.compareTo(b.key),
        ))
        .first
        .key;
  }

  static String? _validZone(Object? z) =>
      z is String && z.length <= 24 && RegExp(r'^-?\d+:-?\d+$').hasMatch(z)
      ? z
      : null;

  /// Distances de chaque voisin vers les zones : liaison -> (zones, heure).
  final Map<String, (Map<String, int>, DateTime)> _zv = {};
  final Map<String, Map<String, int>> _zvSent = {};
  final Map<String, DateTime> _zvSentAt = {};
  Map<String, (int, String?)>? _zvBest;
  DateTime _zvBestAt = DateTime(2000);
  bool _zvDirty = true;
  Timer? _zvTimer;

  /// Meilleure distance vers chaque zone, et la liaison qui y mène.
  Map<String, (int, String?)> _best() {
    final now = DateTime.now();
    // Recalculé si un paquet a changé, ou toutes les 2 s (zone des voisins).
    if (!_zvDirty &&
        _zvBest != null &&
        now.difference(_zvBestAt) < const Duration(seconds: 2)) {
      return _zvBest!;
    }
    _zvBestAt = now;
    final best = <String, (int, String?)>{};
    final mine = myZone;
    if (mine != null) best[mine] = (0, null);
    for (final e in _zv.entries) {
      if (!links.containsKey(e.key) || now.difference(e.value.$2) >= kNbFresh) {
        continue;
      }
      e.value.$1.forEach((z, d) {
        final n = d + 1;
        if (n > kGeoHops) return;
        final cur = best[z];
        if (cur == null || n < cur.$1) best[z] = (n, e.key);
      });
    }
    _zvBest = best;
    _zvDirty = false;
    return best;
  }

  /// À combien de relais je suis de la zone [z] (null : je ne sais pas).
  int? zoneDist(String z) => _best()[z]?.$1;

  /// Ce que je dis à la liaison [linkKey] : sans les zones que je joins
  /// par elle (sinon deux voisins se renverraient une vieille distance).
  Map<String, int> _zvFor(String linkKey) {
    final out = <String, int>{};
    final best = _best();
    final list = best.entries.toList()
      ..sort((a, b) => a.value.$1.compareTo(b.value.$1));
    for (final e in list) {
      if (e.value.$2 == linkKey) continue;
      out[e.key] = e.value.$1;
      if (out.length >= 900) break;
    }
    return out;
  }

  void _zvSoon() {
    _zvTimer ??= Timer(const Duration(milliseconds: 800), () {
      _zvTimer = null;
      _sendZv();
    });
  }

  /// Envoie mes distances aux voisins dont la vue a changé ([refresh] : à
  /// tous, de temps en temps). Au plus un paquet toutes les 1,5 s par voisin.
  void _sendZv({bool refresh = false}) {
    final now = DateTime.now();
    var later = false;
    for (final l in links.values.toList()) {
      if (l.kind == 'invite') continue;
      final v = _zvFor(l.key);
      final last = _zvSent[l.key];
      final same = last != null && _sameMap(last, v);
      if (v.isEmpty && (last == null || last.isEmpty)) continue;
      if (same && !refresh) continue;
      final at = _zvSentAt[l.key];
      if (at != null &&
          now.difference(at) < const Duration(milliseconds: 1500)) {
        later = true;
        continue;
      }
      _zvSent[l.key] = v;
      _zvSentAt[l.key] = now;
      final p = {'t': 'zv', 'id': _newId(), 'h': 0, 'v': v};
      _markSeen(p['id'] as String);
      try {
        l.send(jsonEncode(p));
      } catch (_) {}
    }
    if (later) {
      _zvTimer ??= Timer(const Duration(milliseconds: 1500), () {
        _zvTimer = null;
        _sendZv();
      });
    }
  }

  static bool _sameMap(Map<String, int> a, Map<String, int> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

  void _onZv(Map<String, dynamic> p, String fromLink) {
    if (!links.containsKey(fromLink)) return;
    final v = p['v'];
    if (v is! Map || v.length > 1000) return;
    final m = <String, int>{};
    v.forEach((k, d) {
      if (k is String && _validZone(k) != null && d is int && d >= 0) {
        if (d < kGeoHops) m[k] = d;
      }
    });
    final before = _best();
    final isNew = !_zv.containsKey(fromLink);
    _zv[fromLink] = (m, DateTime.now());
    if (isNew) _geoOffer(fromLink, m);
    _zvDirty = true;
    final after = _best();
    if (before.length != after.length ||
        after.entries.any((e) => before[e.key]?.$1 != e.value.$1)) {
      _zvSoon();
    }
  }

  /// Messages « au loin » que je relaie, gardés 6 h (en mémoire seulement) :
  /// si un nouveau voisin est plus près de leur zone, je les lui passe. Un
  /// message peut ainsi attendre qu'un chemin apparaisse (quelqu'un qui
  /// traverse le pont, un téléphone qui se rallume) au lieu d'être perdu.
  final LinkedHashMap<String, (String, DateTime)> _geoPocket = LinkedHashMap();
  static const int kGeoPocketMax = 2000;

  void _geoKeep(String id, String frame) {
    _geoPocket.remove(id);
    _geoPocket[id] = (frame, DateTime.now());
    while (_geoPocket.length > kGeoPocketMax) {
      _geoPocket.remove(_geoPocket.keys.first);
    }
  }

  void _geoOffer(String linkKey, Map<String, int> theirs) {
    final now = DateTime.now();
    final out = <String>[];
    _geoPocket.removeWhere(
      (_, v) => now.difference(v.$2) > const Duration(hours: 6),
    );
    for (final e in _geoPocket.entries) {
      Map<String, dynamic> p;
      try {
        p = jsonDecode(e.value.$1) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      final gz = p['gz'];
      if (gz is! String) continue;
      final their = theirs[gz];
      final mine = zoneDist(gz);
      if (their == null || (mine != null && their >= mine)) continue;
      // Il est plus près : je le lui passe, avec ma distance (il le relaiera).
      p['gd'] = mine ?? their + 1;
      out.add(jsonEncode(p));
    }
    if (out.isNotEmpty) _pace(linkKey, out);
  }

  /// Pour les tests : messages « au loin » gardés.
  int get geoPocketSize => _geoPocket.length;

  /// Nombre de relais du salon : assez pour toucher ~[kSalonTarget]
  /// personnes en ligne (16 s'il y a moins de monde).
  int salonHops() {
    final byHops = List<int>.filled(kMaxHops + 1, 0);
    var total = 0;
    for (final p in people.values) {
      if (!p.online || p.hops >= kMaxHops) continue;
      byHops[p.hops]++;
      total++;
    }
    if (total < kSalonTarget) return kMaxHops;
    var n = 0;
    for (var h = 0; h < kMaxHops; h++) {
      n += byHops[h];
      // personnes à « h » relais d'annonce = à h+1 liaisons : portée h+1
      if (n >= kSalonTarget) return max(4, h + 1);
    }
    return kMaxHops;
  }

  // ---------- Rattrapage (messages manqués hors de portée) ----------

  /// Vrai pendant le traitement d'un paquet apporté par un rattrapage.
  bool _catchingUp = false;

  /// Messages privés chiffrés récents (illisibles pour moi, sauf les miens) :
  /// identifiant -> (paquet, heure). En mémoire seulement.
  final LinkedHashMap<String, (String, DateTime)> _carry = LinkedHashMap();

  /// Messages du salon effacés ici : on ne les fait pas revenir.
  final LinkedHashSet<String> _deleted = LinkedHashSet();

  /// Paquets de rattrapage en attente, par voisin.
  final Map<String, Queue<String>> _outQ = {};
  Timer? _paceTimer;

  /// Nombre de paquets envoyés par rattrapage (pour les tests).
  int caughtUpSent = 0;

  /// Nombre de messages récupérés grâce au rattrapage (pour les tests).
  int caughtUpReceived = 0;

  DateTime _windowStart() => DateTime.now().subtract(kCatchUpWindow);

  static String _short(String id) => id.length > 10 ? id.substring(0, 10) : id;

  void _carryFrame(String id, String frame) {
    _carry.remove(id);
    _carry[id] = (frame, DateTime.now());
    while (_carry.length > kCarryMax) {
      _carry.remove(_carry.keys.first);
    }
  }

  /// Demande un rattrapage à un voisin au hasard ([one]) ou à tous.
  void syncNow({bool one = false}) {
    final ls = links.values.where((l) => l.kind != 'invite').toList();
    if (ls.isEmpty) return;
    if (one) {
      ls.shuffle(_rng);
      ls.removeRange(1, ls.length);
    }
    for (final l in ls) {
      try {
        l.send(_synFrame());
      } catch (_) {}
    }
  }

  /// « Voici ce que j'ai déjà » : le voisin m'envoie seulement le reste.
  String _synFrame() {
    final start = _windowStart();
    final group = (conversations[kGroupId] ?? const <ChatMessage>[])
        .where((m) => m.mid != null && !m.time.isBefore(start))
        .toList();
    var since = start;
    const maxGroup = 400;
    final kept = group.length > maxGroup
        ? group.sublist(group.length - maxGroup)
        : group;
    if (group.length > maxGroup) since = kept.first.time;
    final have = <String>{
      for (final m in kept) _short(m.mid!),
      for (final d in _deleted.toList().reversed.take(200)) _short(d),
      for (final e in _carry.entries)
        if (!e.value.$2.isBefore(start)) _short(e.key),
    };
    final p = {
      't': 'syn',
      'id': _newId(),
      'h': 0,
      'since': since.millisecondsSinceEpoch,
      'have': have.toList(),
    };
    _markSeen(p['id'] as String);
    return jsonEncode(p);
  }

  void _onSyn(Map<String, dynamic> p, String fromLink) {
    if (!links.containsKey(fromLink)) return;
    final rawSince = p['since'], rawHave = p['have'];
    if (rawSince is! int || rawHave is! List || rawHave.length > 1200) return;
    final start = _windowStart();
    var since = DateTime.fromMillisecondsSinceEpoch(rawSince);
    if (since.isBefore(start)) since = start;
    final have = {
      for (final h in rawHave)
        if (h is String) h,
    };
    _pace(fromLink, _catchUpFor(since: since, have: have));
  }

  /// Les paquets que le voisin n'a pas (salon signé + privés chiffrés).
  List<String> _catchUpFor({
    required DateTime since,
    required Set<String> have,
  }) {
    final out = <(DateTime, String)>[];
    for (final m in conversations[kGroupId] ?? const <ChatMessage>[]) {
      final mid = m.mid, sig = m.sig;
      if (mid == null || sig == null || m.time.isBefore(since)) continue;
      if (have.contains(_short(mid)) ||
          _tooOld(m.time.millisecondsSinceEpoch)) {
        continue;
      }
      out.add((
        m.time,
        jsonEncode({
          't': 'grp',
          'id': mid,
          'h': 0,
          'src': m.fromId,
          'name': m.fromName,
          'text': m.text,
          'ts': m.time.millisecondsSinceEpoch,
          if (m.media != null) 'm': m.media!.toJson(),
          'sig': sig,
          'bf': 1,
        }),
      ));
    }
    for (final e in _carry.entries) {
      final at = e.value.$2;
      if (at.isBefore(since) || have.contains(_short(e.key))) continue;
      final Map<String, dynamic> p;
      try {
        p = jsonDecode(e.value.$1) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      p['bf'] = 1;
      out.add((at, jsonEncode(p)));
    }
    out.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final o in out) o.$2];
  }

  /// Envoie doucement une file de paquets à un voisin.
  void _pace(String linkKey, List<String> frames) {
    if (frames.isEmpty) return;
    final q = _outQ.putIfAbsent(linkKey, Queue.new);
    q.addAll(frames);
    while (q.length > 1000) {
      q.removeFirst();
    }
    _paceTimer ??= Timer.periodic(kCatchUpTick, (_) => _paceTick());
  }

  void _paceTick() {
    for (final key in _outQ.keys.toList()) {
      final q = _outQ[key]!;
      final link = links[key];
      if (link == null || q.isEmpty) {
        _outQ.remove(key);
        continue;
      }
      try {
        link.send(q.removeFirst());
        caughtUpSent++;
      } catch (_) {}
      if (q.isEmpty) _outQ.remove(key);
    }
    if (_outQ.isEmpty) {
      _paceTimer?.cancel();
      _paceTimer = null;
    }
  }

  /// Vrai quand chaque voisin direct est sur le Wi-Fi (ou joignable par le
  /// Wi-Fi) : les photos peuvent partir deux fois plus vite.
  bool get fastChunks {
    if (links.isEmpty) return false;
    final now = DateTime.now();
    return links.values.every((l) => l.kind == 'wifi' || _skipBulk(l, now));
  }

  /// Rattrapage en cours vers au moins un voisin.
  bool get catchUpPending => _outQ.isNotEmpty || _presenting > 0;

  final Map<String, DateTime> _lastNotice = {};

  /// Notification ; pendant un rattrapage, une seule toutes les 3 s par
  /// conversation (pas une vibration par message récupéré).
  void _notice(IncomingNotice n) {
    if (_catchingUp) {
      caughtUpReceived++;
      final last = _lastNotice[n.convo];
      final now = DateTime.now();
      if (last != null && now.difference(last) < const Duration(seconds: 3)) {
        return;
      }
      _lastNotice[n.convo] = now;
    }
    _notices.add(n);
  }

  // ---------- Meilleur chemin pour les photos ----------

  /// Pour chaque liaison : la personne qui est directement au bout, et quand
  /// elle s'est annoncée la dernière fois par là.
  final Map<String, (String, DateTime)> _linkPeer = {};

  void _notePeer(String linkKey, String src) {
    if (src == myId || !links.containsKey(linkKey)) return;
    // La radio LoRa parle à beaucoup de monde à la fois : ce n'est pas « une
    // personne au bout du fil ».
    if (links[linkKey]!.kind == 'lora') return;
    final old = _linkPeer[linkKey];
    _linkPeer[linkKey] = (src, DateTime.now());
    // Nouveau voisin direct : ma liste de voisins change, je la redonne.
    if (old == null ||
        old.$1 != src ||
        DateTime.now().difference(old.$2) >= kPeerFresh) {
      _nbSoon();
    }
  }

  void _notePeerChecked(String linkKey, Map<String, dynamic> p) {
    final src = p['src'];
    if (src is! String) return;
    final known = _linkPeer[linkKey];
    if (known != null &&
        known.$1 == src &&
        DateTime.now().difference(known.$2) < const Duration(seconds: 20)) {
      _linkPeer[linkKey] = (src, DateTime.now());
      return;
    }
    // Signature vérifiée : personne ne peut se faire passer pour un autre.
    if (verifySig(src, annFields(p), p['sig'])) _notePeer(linkKey, src);
  }

  /// Personne directement au bout de cette liaison (null si inconnue).
  String? peerOn(String linkKey) => _linkPeer[linkKey]?.$1;

  /// Vrai si la personne au bout de cette liaison Bluetooth est aussi
  /// joignable en direct par le Wi-Fi : la liaison Bluetooth est alors en
  /// trop, on peut la libérer pour quelqu'un d'autre.
  bool redundantLink(String linkKey) {
    final l = links[linkKey];
    return l != null && _skipBulk(l, DateTime.now());
  }

  /// Foule : au-delà de [kTrimAbove] liaisons Bluetooth, la radio déborde
  /// (trouvé avec la simulation de la ville). Rend la liaison Bluetooth la plus
  /// « en double » à lâcher : la personne au bout est aussi reliée à un autre
  /// de mes voisins (les deux le disent) et garde au moins 2 autres liaisons.
  /// Les paquets lui arrivent donc quand même. Null s'il n'y en a pas.
  String? trimCandidate() {
    final now = DateTime.now();
    final bt = links.values.where((l) => l.kind == 'proche').toList();
    if (bt.length <= kTrimAbove) return null;
    String? best;
    var bestScore = 0;
    for (final l in bt) {
      if (redundantLink(l.key)) return l.key; // déjà joint par le Wi-Fi
      final peer = _linkPeer[l.key];
      if (peer == null || now.difference(peer.$2) >= kPeerFresh) continue;
      final theirs = _freshNb(l.key, now);
      if (theirs == null || theirs.length < 3) continue;
      final pid = _nbId(peer.$1);
      var common = 0;
      for (final o in links.values) {
        if (o.key == l.key || o.kind == 'invite') continue;
        final op = _linkPeer[o.key];
        if (op == null ||
            op.$1 == peer.$1 ||
            now.difference(op.$2) >= kPeerFresh) {
          continue;
        }
        final oNb = _freshNb(o.key, now);
        if (oNb != null && oNb.contains(pid) && theirs.contains(_nbId(op.$1))) {
          common++;
        }
      }
      if (common > bestScore) {
        bestScore = common;
        best = l.key;
      }
    }
    return best;
  }

  /// Vrai si [peer] est joignable en direct par le Wi-Fi (routeur, box…).
  bool _onWifi(String peer, DateTime now) => _linkPeer.entries.any(
    (e) =>
        e.value.$1 == peer &&
        links[e.key]?.kind == 'wifi' &&
        now.difference(e.value.$2) < const Duration(seconds: 70),
  );

  /// Un gros paquet (morceau de photo) n'a pas besoin de passer aussi par le
  /// Bluetooth vers un voisin qu'on joint déjà par le Wi-Fi : le Bluetooth,
  /// lent, reste libre pour les messages.
  bool _skipBulk(Link l, DateTime now) {
    if (l.kind != 'proche') return false;
    final peer = _linkPeer[l.key]?.$1;
    return peer != null && _onWifi(peer, now);
  }

  String get myTag => shortTag(myId);

  /// Deux pseudos qui se RESSEMBLENT (majuscules, accents, lettres
  /// cyrilliques sosies, caractères invisibles...) comptent comme le même.
  static String _norm(String n) => nameSkeleton(n);

  /// Vrai si une autre personne (en ligne ou avec qui j'ai parlé) a ce pseudo.
  bool nameUsedByOther(String name, {String? exceptId}) => people.values.any(
    (p) =>
        p.id != exceptId &&
        _norm(p.name) == _norm(name) &&
        (p.online || (conversations[p.id]?.isNotEmpty ?? false)),
  );

  /// Vrai si ce pseudo est porté par plusieurs personnes (moi compris).
  /// Imitation probable : quelqu'un (pas vérifié) qui porte le même pseudo,
  /// ou un pseudo qui lui ressemble, qu'une personne que je CONNAIS déjà
  /// (vérifiée en face à face, ou avec qui j'ai déjà discuté) mais avec une
  /// autre clé. Le vrai contact garde sa clé : l'imitateur ne peut pas la
  /// voler, il ne peut que copier le pseudo.
  bool isImpostor(Person p) {
    if (p.verified) return false;
    final n = _norm(p.name);
    if (n.isEmpty) return false;
    final pKnown = _known(p);
    return people.values.any(
      (o) =>
          o.id != p.id &&
          _norm(o.name) == n &&
          (o.verified || (!pKnown && _known(o))),
    );
  }

  /// Contact « connu » : vérifié, ou à qui j'ai déjà écrit moi-même (un
  /// imitateur qui m'écrit ne devient pas connu pour autant).
  bool _known(Person p) =>
      p.verified || (conversations[p.id]?.any((m) => m.mine) ?? false);

  /// Préfixe d'alerte pour les notifications ('' si rien à signaler).
  String impostorWarning(String id) {
    final p = people[id];
    return p != null && isImpostor(p) ? '⛔ Imitation ? ' : '';
  }

  bool isDuplicate(Person p) =>
      _norm(p.name) == _norm(myName) || nameUsedByOther(p.name, exceptId: p.id);

  int linkCount(String kind) =>
      links.values.where((l) => l.kind == kind).length;

  /// [prune] : faux pour un paquet que le voisin d'avant m'a envoyé à MOI
  /// seul (rattrapage, présentation, marqués 'bf') : ses autres voisins ne
  /// l'ont pas forcément reçu, il faut donc le leur faire suivre.
  void _flood(String frame, {String? except, bool prune = true}) {
    final bulk = frame.startsWith('{"t":"fc"');
    final now = DateTime.now();
    final fromNet = except == null ? null : lanNet(except);
    final prevPeer = except == null ? null : _linkPeer[except];
    final prev = prevPeer != null && now.difference(prevPeer.$2) < kPeerFresh
        ? prevPeer.$1
        : null;
    final prevNb = except == null ? null : _freshNb(except, now);
    for (final l in links.values.toList()) {
      if (l.key == except) continue;
      if (bulk && (l.kind == 'lora' || _skipBulk(l, now))) continue;
      if (prune && _coveredBy(prev, prevNb, l, now)) {
        pruned++;
        continue;
      }
      // Morceau de photo reçu d'un voisin du même routeur : les autres
      // voisins de ce routeur l'ont déjà reçu directement de lui. Le refaire
      // suivre ne ferait qu'encombrer le Wi-Fi (s'il en manque, ils le
      // redemandent).
      if (bulk &&
          fromNet != null &&
          lanNet(l.key) == fromNet &&
          !_askedBy(frame, l.key, now)) {
        continue;
      }
      try {
        l.send(frame);
      } catch (_) {}
    }
  }

  // ---------- Réception ----------

  /// Appelé par les transports pour chaque paquet reçu.
  void receive(String frame, String fromLink) {
    // Les morceaux de photos ont leur propre limite (plus large) pour ne pas
    // bloquer les messages pendant un envoi.
    final isChunk =
        frame.length > 12 && frame.substring(0, 12).contains('"fc"');
    // Les messages privés (et leurs accusés) ont aussi leur propre limite :
    // une foule d'annonces ne peut plus les faire refuser.
    final isPrivate = !isChunk && isPrivateFrame(frame);
    if (frame.length > kMaxFrame) {
      dropped++;
      return;
    }
    // Copie d'un paquet déjà reçu par un autre chemin (très courant quand
    // tout le monde est sur le même routeur) : ignorée tout de suite, sans
    // compter dans la limite anti-spam du voisin.
    final head = _idHead.firstMatch(
      frame.length > 90 ? frame.substring(0, 90) : frame,
    );
    if (head != null &&
        _seen.contains(head[1]) &&
        (!frame.contains('"ann"') || !frame.contains('"h":0,'))) {
      return;
    }
    if (!(isChunk
        ? _allowChunk(fromLink)
        : isPrivate
        ? _allowPrivate(fromLink)
        : _allow(fromLink))) {
      _dropFrom(fromLink);
      return;
    }
    Map<String, dynamic> p;
    try {
      p = jsonDecode(frame) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final id = p['id'];
    if (id is! String || id.isEmpty || id.length > 40) return;
    // Demande de rattrapage : elle ne concerne que le voisin direct, on ne
    // la fait jamais suivre.
    if (p['t'] == 'syn') {
      if (_markSeen(id)) _onSyn(p, fromLink);
      return;
    }
    // Distances de mon voisin vers chaque zone : pour lui seul.
    if (p['t'] == 'zv') {
      if (_markSeen(id)) _onZv(p, fromLink);
      return;
    }
    // Liste des voisins de mon voisin : pour lui seul, jamais relayée.
    if (p['t'] == 'nb') {
      if (_markSeen(id)) _onNb(p, fromLink);
      return;
    }
    if (!_markSeen(id)) {
      // Annonce déjà vue par un autre chemin : elle dit quand même qui est
      // au bout de CETTE liaison (utile pour choisir le chemin des photos).
      if (p['t'] == 'ann' && p['h'] == 0) _notePeerChecked(fromLink, p);
      return;
    }
    final hops = (p['h'] as num?)?.toInt() ?? 0;
    if (hops < 0) return;
    _catchingUp = p['bf'] == 1;
    _rx = (frame, fromLink);

    // Les paquets mal signés ou trop vieux ne sont ni affichés ni relayés.
    final ok = switch (p['t']) {
      'ann' => _onAnnounce(p, frame),
      'grp' => _onGroup(p),
      'dm' => _onPrivate(p),
      'fc' => _onChunk(p),
      'fneed' => _onNeed(p, fromLink),
      _ => false,
    };
    _catchingUp = false;
    _rx = null;
    if (!ok) return;
    if (p['t'] == 'dm') _carryFrame(id, frame);
    if (p['t'] == 'ann' && hops == 0) _notePeer(fromLink, p['src'] as String);
    // 'r' : annonce redonnée à un seul nouveau voisin, pas à relayer.
    // Privé « au loin » : il suit la boussole des quartiers.
    final gz = p['gz'];
    if (p['t'] == 'dm' && gz is String && gz.length <= 24) {
      final myD = zoneDist(gz);
      final prevD = p['gd'];
      final bool go;
      if (myD == null || prevD is! int) {
        // Pas de boussole ici : comme un message normal (près du départ).
        go = hops + 1 < kMaxHops;
      } else {
        go =
            hops + 1 < kGeoHops &&
            (myD < prevD || myD <= 1 || (p['gl'] == 1 && myD == prevD));
      }
      if (go) {
        p['h'] = hops + 1;
        if (myD != null) p['gd'] = myD;
        final f = jsonEncode(p);
        _geoKeep(id, f);
        _flood(f, except: fromLink, prune: p['bf'] != 1);
      } else if (hops + 1 < kGeoHops) {
        // Pas plus près ici… mais un boîtier LoRa porte à des kilomètres :
        // le privé y passe quand même (c'est souvent le raccourci).
        _toLora(p, hops, fromLink);
      }
      return;
    }
    // 'hm' : nombre de relais max voulu par l'expéditeur (annonce de quartier,
    // salon qui s'arrête quand il a touché assez de monde).
    final hm = p['hm'];
    final maxHops = hm is int && hm > 0 && hm < kMaxHops ? hm : kMaxHops;
    if (hops + 1 < maxHops && p['r'] != 1) {
      p['h'] = hops + 1;
      _flood(jsonEncode(p), except: fromLink, prune: p['bf'] != 1);
    }
  }

  void _toLora(Map<String, dynamic> p, int hops, String fromLink) {
    // Le pont internet (Tor) relie un groupe d'une autre ville : comme la
    // radio, c'est souvent le seul chemin vers une zone lointaine.
    final lora = links.values.where(
      (l) => (l.kind == 'lora' || l.kind == 'tor') && l.key != fromLink,
    );
    if (lora.isEmpty) return;
    final f = jsonEncode(Map.of(p)..['h'] = hops + 1);
    for (final l in lora.toList()) {
      try {
        l.send(f);
      } catch (_) {}
    }
  }

  static final _idHead = RegExp(r'"id":"([^"]{1,40})"');
  final Map<String, DateTime> _resyncAt = {};

  /// Paquet refusé (voisin trop bavard) : dans 4 s, petit rattrapage avec ce
  /// voisin pour récupérer ce qui a été refusé (au plus une fois toutes les 10 s).
  void _dropFrom(String linkKey) {
    dropped++;
    if (!links.containsKey(linkKey)) return;
    final now = DateTime.now();
    final last = _resyncAt[linkKey];
    if (last != null && now.difference(last) < const Duration(seconds: 10)) {
      return;
    }
    _resyncAt[linkKey] = now;
    Timer(const Duration(seconds: 4), () {
      final l = links[linkKey];
      if (l == null || l.kind == 'invite') return;
      try {
        l.send(_synFrame());
      } catch (_) {}
    });
  }

  bool _allow(String link) {
    final now = DateTime.now();
    final (tokens, at) = _buckets[link] ?? (120.0, now);
    final t = (tokens + now.difference(at).inMilliseconds / 25)
        .clamp(0, 120)
        .toDouble();
    if (t < 1) {
      _buckets[link] = (t, now);
      return false;
    }
    _buckets[link] = (t - 1, now);
    return true;
  }

  /// Messages privés et accusés : leur propre limite, aussi large que la
  /// limite générale (120 d'avance, +40 par seconde et par voisin).
  bool _allowPrivate(String link) {
    final now = DateTime.now();
    final (tokens, at) = _dmBuckets[link] ?? (120.0, now);
    final t = (tokens + now.difference(at).inMilliseconds / 25)
        .clamp(0, 120)
        .toDouble();
    if (t < 1) {
      _dmBuckets[link] = (t, now);
      return false;
    }
    _dmBuckets[link] = (t - 1, now);
    return true;
  }

  final Map<String, (double, DateTime)> _dmBuckets = {};

  /// Morceaux de photos : 150 d'avance, +60 par seconde et par voisin.
  bool _allowChunk(String link) {
    final now = DateTime.now();
    final last = _chunkBuckets[link];
    final tokens = _chunkTokens[link] ?? 150.0;
    final t =
        (tokens +
                (last == null ? 0 : now.difference(last).inMilliseconds * 0.06))
            .clamp(0, 150)
            .toDouble();
    _chunkBuckets[link] = now;
    if (t < 1) {
      _chunkTokens[link] = t;
      return false;
    }
    _chunkTokens[link] = t - 1;
    return true;
  }

  final Map<String, double> _chunkTokens = {};

  // Anti-spam par personne (et pas seulement par voisin) : quelqu'un qui inonde
  // le salon est freiné partout, même s'il passe par plusieurs chemins.
  // 20 paquets d'avance, puis 1 par seconde. Compté seulement après la
  // signature : personne ne peut épuiser le crédit d'un autre.
  final Map<String, (double, DateTime)> _senderBuckets = {};
  static const double kSenderBurst = 20;

  /// Crédit restant au dernier refus (pour savoir quand réessayer).
  double _lastSenderTokens = 0;

  /// Durée pendant laquelle une personne compte comme « nouvelle ».
  static const Duration kNewcomer = Duration(minutes: 10);

  /// [ann] : les annonces ont leur propre crédit (10 d'avance, 1 toutes les
  /// 2 s), sinon beaucoup d'allers-retours à portée (Bluetooth qui se coupe,
  /// changement de routeur) mangeraient le crédit des vrais messages.
  bool _allowSender(String src, {bool ann = false}) {
    if (src == myId) return true;
    final now = DateTime.now();
    // Rattrapage : crédit à part, large (300 d'avance, +5 par seconde), mais
    // borné, pour qu'un tricheur ne puisse pas s'en servir pour inonder.
    final bf = _catchingUp && !ann;
    final key = ann ? 'a:$src' : (bf ? 'b:$src' : src);
    // Nouveau venu (vu depuis moins de 10 minutes) : crédit réduit de
    // moitié. Fabriquer des milliers de fausses identités pour inonder ne
    // donne presque plus rien ; les vrais habitués ne sont pas gênés.
    final fresh =
        DateTime.now().difference(people[src]?.firstSeen ?? DateTime.now()) <
        kNewcomer;
    final burst = ann
        ? 10.0
        : (bf ? 300.0 : (fresh ? kSenderBurst / 2 : kSenderBurst));
    final perMs = ann ? 1 / 2000 : (bf ? 5 / 1000 : 1 / 1000);
    final (tokens, at) = _senderBuckets[key] ?? (burst, now);
    final t = (tokens + now.difference(at).inMilliseconds * perMs)
        .clamp(0, burst)
        .toDouble();
    // Trop de monde en mémoire : on oublie les plus anciens, pas tout le
    // monde (sinon un tricheur aux milliers de fausses identités remettrait
    // à zéro le frein de tous les autres).
    if (_senderBuckets.length > 4000) {
      final old = _senderBuckets.keys.take(1000).toList();
      for (final k in old) {
        _senderBuckets.remove(k);
      }
    }
    if (t < 1) {
      _senderBuckets[key] = (t, now);
      _lastSenderTokens = t;
      dropped++;
      return false;
    }
    _senderBuckets[key] = (t - 1, now);
    return true;
  }

  bool _onChunk(Map<String, dynamic> p) {
    final f = p['f'], i = p['i'], d = p['d'];
    if (f is! String || i is! int || d is! String) return false;
    final Uint8List data;
    try {
      data = base64Decode(d);
    } catch (_) {
      return false;
    }
    return media?.onChunk(f, i, data) ?? true;
  }

  /// Qui a redemandé des morceaux de quel fichier (et quand) : ces voisins-là
  /// reçoivent les morceaux même s'ils sont sur le même routeur (ils n'ont
  /// peut-être pas de chemin direct vers celui qui les envoie).
  final Map<String, Map<String, DateTime>> _needers = {};
  static final _fidRe = RegExp(r'"f":"([^"]{1,40})"');

  bool _askedBy(String frame, String linkKey, DateTime now) {
    final m = _fidRe.firstMatch(frame);
    final at = m == null ? null : _needers[m[1]]?[linkKey];
    return at != null && now.difference(at) < const Duration(seconds: 60);
  }

  bool _onNeed(Map<String, dynamic> p, String fromLink) {
    final f = p['f'], miss = p['miss'];
    if (f is! String || miss is! List || miss.length > 1000) return false;
    final now = DateTime.now();
    if (_needers.length > 200) {
      _needers.removeWhere(
        (_, m) => m.values.every(
          (t) => now.difference(t) > const Duration(seconds: 60),
        ),
      );
    }
    (_needers[f] ??= {})[fromLink] = now;
    final ints = miss.whereType<int>().toList();
    media?.onNeed(f, ints);
    return true;
  }

  static List<Object?> annFields(Map<String, dynamic> p) => [
    'ann',
    p['id'],
    p['src'],
    p['x'],
    p['name'],
    p['guest'] == true,
    p['ts'],
  ];

  /// Champs de la 2e signature d'une annonce (zone et portée).
  static List<Object?> annExtraFields(Map<String, dynamic> p) => [
    'ann2',
    p['id'],
    p['src'],
    p['z'],
    p['hm'],
    p['ts'],
  ];

  static List<Object?> grpFields(Map<String, dynamic> p) => [
    'grp',
    p['id'],
    p['src'],
    p['name'],
    p['text'],
    p['ts'],
    if (p['m'] != null) p['m'],
  ];

  static String mediaLabel(MediaMeta m) =>
      m.isAudio ? '🎤 Message vocal' : (m.isVideo ? '🎬 Vidéo' : '📷 Photo');

  /// Texte d'une notification : "📷 Photo", "📍 Position", "Salut · 📍"...
  static String noticeBody(String text, MediaMeta? md) {
    final (rest, geo) = splitGeo(text);
    final base = rest.isEmpty && md != null ? mediaLabel(md) : rest;
    if (geo == null) return base;
    return base.isEmpty ? '$kGeoPin Position' : '$base · $kGeoPin';
  }

  bool _tooOld(int ts) =>
      DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ts)) >
      kMaxAge;

  bool _onAnnounce(Map<String, dynamic> p, String frame) {
    final src = p['src'], name = p['name'], x = p['x'], ts = p['ts'];
    if (src is! String || name is! String || x is! String || ts is! int)
      return false;
    if (name.trim().isEmpty || name.length > 40) return false;
    if (!verifySig(src, annFields(p), p['sig'])) return _forged(p);
    // Pseudo affiché sans caractères invisibles ni texte retourné.
    final shown = cleanName(name);
    if (shown.isEmpty) return false;
    if (src == myId) return true;
    if (!_allowSender(src, ann: true)) return _later(p);
    // Zone et portée signées : vérifiées. Quelqu'un qui a déjà signé les
    // siennes doit toujours le faire (un relais ne peut pas retirer la
    // signature pour mentir sur sa zone).
    final sx = p['sx'];
    final extraOk = sx != null && verifySig(src, annExtraFields(p), sx);
    if (sx != null && !extraOk) return _forged(p);
    if (!extraOk && _signsZone.contains(src)) return _forged(p);
    if (extraOk) _signsZone.add(src);
    final person = people.putIfAbsent(src, () => Person(src, shown));
    // Une vieille annonce rejouée ne peut pas remettre un ancien pseudo.
    if (ts < person.lastAnnTs) return false;
    final wasAway = !person.online || person.encId != x;
    person
      ..lastAnnTs = ts
      ..name = shown
      ..encId = x
      ..guest = p['guest'] == true
      ..hops = (p['h'] as num?)?.toInt() ?? 0
      ..zone = _validZone(p['z']) ?? person.zone
      ..lastSeen = DateTime.now();
    // Une annonce « pour ce voisin seul » ('r') est gardée sans cette marque :
    // quand je la présente plus tard à d'autres, elle doit pouvoir continuer
    // son chemin (sinon les gens au bout de la chaîne ne connaissent pas
    // cette personne et ne peuvent pas lui écrire en privé).
    _lastAnnounce[src] = (
      p['r'] == 1 ? jsonEncode(Map.of(p)..remove('r')) : frame,
      DateTime.now(),
    );
    if (wasAway) resendPending(src);
    _sendLateAcks(src);
    _notify();
    return true;
  }

  /// Personnes qui signent leur zone (on l'exige ensuite).
  final Set<String> _signsZone = {};

  /// Accusés de réception en attente de la clé de l'expéditeur.
  final Map<String, Set<String>> _lateAcks = {};

  void _sendLateAcks(String src) {
    final mids = _lateAcks.remove(src);
    if (mids == null) return;
    for (final mid in mids) {
      final ack = _seal({'ack': mid}, src);
      if (ack != null) _flood(ack);
    }
  }

  /// Paquet mal signé : refusé, et son identifiant n'est PAS retenu, sinon
  /// un tricheur pourrait bloquer le vrai message en envoyant un faux avec le
  /// même identifiant avant lui.
  bool _forged(Map<String, dynamic> p) {
    _seen.remove(p['id']);
    return false;
  }

  /// Le paquet en cours de traitement et la liaison d'où il vient.
  (String, String)? _rx;

  /// Messages du salon refusés pour l'instant (expéditeur trop rapide) :
  /// repris dès que son crédit revient (environ 1 s par message), au lieu
  /// d'attendre le prochain rattrapage (jusqu'à 2 minutes). Avant, une photo
  /// envoyée juste après une dizaine de messages arrivait 2 min plus tard.
  /// Le frein ne change pas (toujours 1 par seconde) ; la file est bornée.
  final Map<String, int> _laterPerSender = {};
  int _laterTotal = 0;
  static const int kLaterPerSender = 5;
  static const int kLaterTotal = 200;

  bool _later(Map<String, dynamic> p, {double tokens = 0}) {
    final rx = _rx, src = p['src'];
    if (rx != null &&
        src is String &&
        p['t'] == 'grp' &&
        _timer != null &&
        _laterTotal < kLaterTotal) {
      final queued = _laterPerSender[src] ?? 0;
      if (queued < kLaterPerSender) {
        _laterPerSender[src] = queued + 1;
        _laterTotal++;
        final ms = ((1 - tokens) + queued) * 1000 + 50;
        Timer(Duration(milliseconds: ms.ceil()), () {
          _laterTotal--;
          final left = (_laterPerSender[src] ?? 1) - 1;
          if (left <= 0) {
            _laterPerSender.remove(src);
          } else {
            _laterPerSender[src] = left;
          }
          if (_timer == null) return;
          receive(rx.$1, rx.$2);
        });
      }
    }
    return _forged(p);
  }

  final Map<String, DateTime> _lastResend = {};

  /// Pour chaque message privé à moi pas encore reçu : (essais, dernier essai).
  final Map<String, (int, DateTime)> _msgTries = {};

  /// Renvoie mes messages restés « personne à portée » (salon et privés).
  void _resendFailed() {
    if (links.isEmpty) return;
    for (final m in conversations[kGroupId] ?? const <ChatMessage>[]) {
      if (!m.mine || !m.failed || m.mid == null) continue;
      if (_tooOld(m.time.millisecondsSinceEpoch)) continue;
      if (m.media != null && m.path == null) continue;
      final p = <String, dynamic>{
        't': 'grp',
        'id': m.mid,
        'h': 0,
        'src': myId,
        'name': m.fromName,
        'text': m.text,
        'ts': m.time.millisecondsSinceEpoch,
        if (m.media != null) 'm': m.media!.toJson(),
      };
      p['sig'] = me.sign(grpFields(p));
      _flood(jsonEncode(p));
      m.failed = false;
    }
    for (final convo in conversations.keys.toList()) {
      if (convo == kGroupId) continue;
      if (convo.startsWith(kRoomPrefix)) {
        // Salon secret : mes messages « non envoyés » repartent.
        final room = roomOf(convo);
        if (room == null) continue;
        for (final m in conversations[convo]!) {
          if (!m.mine || !m.failed || m.mid == null) continue;
          if (_tooOld(m.time.millisecondsSinceEpoch)) continue;
          _flood(_roomFrame(room, m.mid!, m.text, m.time));
          m.failed = false;
        }
        continue;
      }
      if (conversations[convo]!.any((m) => m.mine && !m.delivered)) {
        resendPending(convo, backoff: true);
      }
    }
    _notify();
  }

  /// Renvoie mes messages privés pas encore reçus par [to] (il vient de
  /// réapparaître). Même identifiant : il ne les verra pas deux fois.
  ///
  /// [backoff] : renvoi parce qu'un nouveau voisin est apparu (en ville, ça
  /// arrive tout le temps) : chaque message attend de plus en plus entre deux
  /// essais (1 min, 2, 4… 1 h max) au lieu de retraverser la ville toutes les
  /// 20 s. Quand le destinataire réapparaît, ça part tout de suite.
  int resendPending(String to, {bool force = false, bool backoff = false}) {
    final now = DateTime.now();
    final last = _lastResend[to];
    if (!force &&
        last != null &&
        now.difference(last) < const Duration(seconds: 20)) {
      return 0;
    }
    final convo = conversations[to];
    if (convo == null || to == kGroupId) return 0;
    var n = 0;
    for (final m in convo) {
      if (!m.mine || m.delivered || m.mid == null) continue;
      if (_tooOld(m.time.millisecondsSinceEpoch)) continue;
      if (m.media != null && m.path == null) continue;
      final tried = _msgTries[m.mid!];
      if (backoff && tried != null) {
        final wait = Duration(minutes: min(60, 1 << min(tried.$1, 6)));
        if (now.difference(tried.$2) < wait) continue;
      }
      final frame = _seal(
        {'mid': m.mid},
        to,
        text: m.text,
        ts: m.time.millisecondsSinceEpoch,
        mediaJson: m.media?.toJson(),
        carry: false,
      );
      if (frame == null) continue;
      if (links.isEmpty) break;
      if (frame.contains('"gz":')) {
        _geoKeep(
          (jsonDecode(frame) as Map<String, dynamic>)['id'] as String,
          frame,
        );
      }
      _flood(frame);
      _msgTries[m.mid!] = ((tried?.$1 ?? 0) + 1, now);
      if (_msgTries.length > 2000) _msgTries.remove(_msgTries.keys.first);
      m.failed = false;
      n++;
    }
    if (n > 0) {
      _lastResend[to] = now;
      _notify();
    }
    return n;
  }

  bool _onGroup(Map<String, dynamic> p) {
    final src = p['src'],
        name = p['name'],
        text = p['text'],
        ts = p['ts'],
        id = p['id'];
    if (src is! String || name is! String || text is! String || ts is! int)
      return false;
    // Trop vieux (rejeu) ou daté du futur (pour être rejoué sans fin) : refusé.
    if (text.length > kMaxText || _tooOld(ts) || tooNew(ts)) return false;
    final md = p['m'] == null ? null : MediaMeta.fromJson(p['m']);
    if (p['m'] != null && md == null) return false;
    if (!verifySig(src, grpFields(p), p['sig'])) return _forged(p);
    if (src == myId) return true;
    // Trop de messages d'un coup : refusé pour l'instant, mais pas oublié (il
    // pourra revenir par le rattrapage).
    if (!_allowSender(src)) return _later(p, tokens: _lastSenderTokens);
    // Déjà reçu (même après un redémarrage) : c'est un rejeu, on l'ignore.
    if ((conversations[kGroupId] ?? const []).any(
      (m) => m.mid == id && m.fromId == src,
    )) {
      return false;
    }
    // Effacé ici par l'utilisateur : on le fait suivre, sans le réafficher.
    if (_deleted.contains(id)) return true;
    final shown = cleanName(name).isEmpty ? '?' : cleanName(name);
    people.putIfAbsent(src, () => Person(src, shown)).lastSeen = DateTime.now();
    _addMessage(
      kGroupId,
      ChatMessage(
        fromId: src,
        fromName: shown,
        text: text,
        mid: id as String,
        media: md,
        time: DateTime.fromMillisecondsSinceEpoch(ts),
        sig: p['sig'] as String?,
      ),
    );
    if (md != null) media?.expect(md);
    if (openConversation != kGroupId) {
      final body = noticeBody(text, md);
      _notice(
        IncomingNotice(
          kGroupId,
          'Salon général',
          '${impostorWarning(src)}$shown #${shortTag(src)} : $body',
        ),
      );
    }
    return true;
  }

  bool _onPrivate(Map<String, dynamic> p) {
    final e = p['e'], c = p['c'];
    if (e is! String || c is! String) return false;
    // Message « au loin » pour une zone où je n'ai jamais été (ces 4 derniers
    // jours) : il ne peut pas être pour moi, l'expéditeur ne connaît que les
    // zones que j'ai annoncées. Je le fais suivre sans essayer de l'ouvrir
    // (4 ms de calcul en moins par message, sur tout le trajet).
    final gz = p['gz'];
    if (gz is String && !mayBeMine(gz)) {
      skippedOpens++;
      return true;
    }
    final opened = openPrivate(me, e, c);
    if (opened == null) {
      // Peut-être un message d'un de mes salons secrets.
      if (rooms.isNotEmpty) _onRoom(c);
      return true; // pas pour moi : je fais juste suivre, sans rien afficher.
    }
    final convo = conversations[opened.fromId] ?? const <ChatMessage>[];
    if (_tooOld(opened.ts) || tooNew(opened.ts)) return true;
    final fromName = cleanName(opened.fromName).isEmpty
        ? '?'
        : cleanName(opened.fromName);
    final person = people.putIfAbsent(
      opened.fromId,
      () => Person(opened.fromId, fromName),
    );
    person.lastSeen = DateTime.now();
    final oz = _validZone(opened.zone);
    if (oz != null) person.zone = oz;
    // Clé jointe par quelqu'un de loin (jamais annoncé ici) : pour répondre.
    if (person.encId == null && opened.encKey != null) {
      person.encId = opened.encKey;
    }
    // Clé post-quantique jointe : mes prochains messages auront le double verrou.
    if (opened.pqKey != null && person.pqKey != opened.pqKey) {
      person.pqKey = opened.pqKey;
      _notify();
    }
    if (opened.hybrid) person.pqOk = true;
    if (opened.ack != null) {
      // Accusé de réception : le destinataire a bien reçu mon message.
      for (final m in convo) {
        if (m.mine && m.mid == opened.ack) m.delivered = true;
      }
      _notify();
      return true;
    }
    final text = opened.text;
    if (text == null || text.length > kMaxText) return true;
    final md = opened.media == null ? null : MediaMeta.fromJson(opened.media);
    if (opened.media != null && md == null) return true;
    // Déjà reçu : rejeu, on ne l'affiche pas deux fois (mais on renvoie l'accusé).
    final dup =
        opened.mid != null && convo.any((m) => !m.mine && m.mid == opened.mid);
    // On répond "bien reçu", lui aussi chiffré : les relais ne voient pas la différence.
    // Clé de l'expéditeur pas encore connue : l'accusé partira dès que son
    // annonce arrivera (sinon il croirait le message jamais reçu).
    if (opened.mid != null && person.encId == null) {
      final later = _lateAcks.putIfAbsent(opened.fromId, () => <String>{});
      if (_lateAcks.length <= 200 && later.length < 50) later.add(opened.mid!);
    }
    // (Sans sa clé du jour, l'accusé part avec sa clé de secours permanente.)
    if (opened.mid != null) {
      final ack = _seal({'ack': opened.mid}, opened.fromId);
      if (ack != null) _flood(ack);
    }
    if (dup) return true;
    _addMessage(
      opened.fromId,
      ChatMessage(
        fromId: opened.fromId,
        fromName: fromName,
        text: text,
        mid: opened.mid,
        media: md,
        time: DateTime.fromMillisecondsSinceEpoch(opened.ts),
      ),
    );
    if (md != null) media?.expect(md);
    if (openConversation != opened.fromId) {
      final body = noticeBody(text, md);
      _notice(
        IncomingNotice(
          opened.fromId,
          '${impostorWarning(opened.fromId)}$fromName #${shortTag(opened.fromId)}',
          body,
        ),
      );
    }
    return true;
  }

  // ---------- Salons secrets ----------

  /// Mes salons secrets (identifiant -> salon).
  final Map<String, SecretRoom> rooms = {};

  SecretRoom? roomOf(String convo) => convo.startsWith(kRoomPrefix)
      ? rooms[convo.substring(kRoomPrefix.length)]
      : null;

  /// Rejoint (ou crée) un salon secret.
  void joinRoom(SecretRoom r) {
    rooms[r.id] = r;
    conversations.putIfAbsent(r.convo, () => []);
    _notify();
  }

  /// Quitte un salon secret : sa clé et ses messages sont effacés ici.
  void leaveRoom(String id) {
    final r = rooms.remove(id);
    if (r != null) conversations.remove(r.convo);
    _notify();
  }

  String _roomFrame(SecretRoom r, String mid, String text, DateTime time) {
    final p = <String, dynamic>{
      't': 'dm',
      'id': _newId(),
      'h': 0,
      ...sealRoom(
        room: r,
        me: me,
        myName: myName,
        mid: mid,
        text: text,
        ts: time.millisecondsSinceEpoch,
      ),
    };
    // Même portée que le salon général.
    final sh = salonHops();
    if (sh < kMaxHops) p['hm'] = sh;
    _markSeen(p['id'] as String);
    final frame = jsonEncode(p);
    _carryFrame(p['id'] as String, frame);
    return frame;
  }

  void _onRoom(String c) {
    final o = openRoom(rooms.values, c);
    if (o == null || o.fromId == myId) return;
    if (_tooOld(o.ts) || tooNew(o.ts) || o.text.length > kMaxText) return;
    final convo = o.room.convo;
    final list = conversations[convo] ?? const <ChatMessage>[];
    if (list.any((m) => m.mid == o.mid && m.fromId == o.fromId)) return;
    if (!_allowSender(o.fromId)) return;
    final name = cleanName(o.fromName).isEmpty ? '?' : cleanName(o.fromName);
    people.putIfAbsent(o.fromId, () => Person(o.fromId, name)).lastSeen =
        DateTime.now();
    _addMessage(
      convo,
      ChatMessage(
        fromId: o.fromId,
        fromName: name,
        text: o.text,
        mid: o.mid,
        time: DateTime.fromMillisecondsSinceEpoch(o.ts),
      ),
    );
    if (openConversation != convo) {
      _notice(
        IncomingNotice(
          convo,
          '🔐 ${o.room.name}',
          '${impostorWarning(o.fromId)}$name #${shortTag(o.fromId)} : ${noticeBody(o.text, null)}',
        ),
      );
    }
  }

  /// Fabrique un paquet privé chiffré et signé (null si la clé du destinataire est inconnue).
  String? _seal(
    Map<String, String?> body,
    String to, {
    String? text,
    int? ts,
    Map<String, dynamic>? mediaJson,
    bool carry = true,
    bool loose = false,
  }) {
    final person = people[to];
    if (person == null) return null;
    // Clé du jour connue et récente (moins de 2 jours et demi) : on s'en sert.
    // Sinon (jamais reçue, ou on ne s'est pas vus depuis), la clé de secours
    // permanente tirée de son code d'identité.
    final fresh =
        person.encId != null &&
        (person.lastAnnTs == 0 ||
            DateTime.now().millisecondsSinceEpoch - person.lastAnnTs <
                const Duration(hours: 60).inMilliseconds);
    final enc = fresh ? person.encId : longTermEncId(to);
    if (enc == null) return null;
    final p = <String, dynamic>{
      't': 'dm',
      'id': _newId(),
      'h': 0,
      ...sealPrivate(
        me: me,
        myName: myName,
        recipientId: to,
        recipientEncId: enc,
        text: text,
        ts: ts ?? DateTime.now().millisecondsSinceEpoch,
        mid: body['mid'],
        ack: body['ack'],
        media: mediaJson,
        zone: _noteMyZone(),
        withKey: person.hops >= kGeoFar || !person.online,
        recipientPq: person.guest ? null : person.pqKey,
        // Ma clé post-quantique, dans les vrais messages (pas les accusés),
        // tant qu'il ne s'en sert pas encore.
        withPq: !person.guest && !person.pqOk && body['ack'] == null,
      ),
    };
    // Loin (ou plus vu) et sa zone connue : boussole des quartiers.
    final tz = person.zone;
    if (tz != null && (person.hops >= kGeoFar || !person.online)) {
      // Distance inconnue (pas de chemin en ce moment) : 999, le message
      // part autour de moi et attend chez les relais qu'un chemin apparaisse.
      p['gz'] = tz;
      p['gd'] = zoneDist(tz) ?? 999;
      if (loose) p['gl'] = 1;
    }
    // Proche et en ligne : juste la portée qu'il faut (sa distance + 4
    // relais de marge), pas tout le quartier.
    if (p['gz'] == null && person.online && person.hops + 4 < kMaxHops) {
      p['hm'] = person.hops + 5;
    }
    _markSeen(p['id'] as String);
    final frame = jsonEncode(p);
    if (carry) _carryFrame(p['id'] as String, frame);
    return frame;
  }

  // ---------- Envoi ----------

  /// Pour les tests : s'annoncer tout de suite.
  void announceNow({bool far = true}) => _announce(far: far);

  /// [far] : faux pour une annonce de quartier (4 relais max, voir [kNearHops]).
  void _announce({bool far = true}) {
    if (far) _lastFarAnn = DateTime.now();
    final zone = _noteMyZone();
    final p = <String, dynamic>{
      't': 'ann',
      'id': _newId(),
      'h': 0,
      if (!far) 'hm': kNearHops,
      if (zone != null) 'z': zone,
      'src': myId,
      'x': me.encId,
      'name': myName,
      if (guest) 'guest': true,
      'ts': DateTime.now().millisecondsSinceEpoch,
    };
    p['sig'] = me.sign(annFields(p));
    // 2e signature (depuis 1.0.22) : zone et portée ne peuvent plus être
    // changées en route par un relais tricheur.
    p['sx'] = me.sign(annExtraFields(p));
    final frame = jsonEncode(p);
    _markSeen(p['id'] as String);
    _myAnn = (frame, DateTime.now());
    _flood(frame);
  }

  /// Envoie un message dans le salon général ([convo] == kGroupId) ou en privé.
  void send(String convo, String text) {
    final now = DateTime.now();
    final mid = _newId();
    final msg = ChatMessage(
      fromId: myId,
      fromName: myName,
      text: text,
      time: now,
      mine: true,
      mid: mid,
    );
    _addMessage(convo, msg);
    final String? frame;
    if (convo == kGroupId) {
      final p = <String, dynamic>{
        't': 'grp',
        'id': mid,
        'h': 0,
        'src': myId,
        'name': myName,
        'text': text,
        'ts': now.millisecondsSinceEpoch,
      };
      final sh = salonHops();
      if (sh < kMaxHops) p['hm'] = sh;
      p['sig'] = me.sign(grpFields(p));
      msg.sig = p['sig'] as String;
      _markSeen(mid);
      frame = jsonEncode(p);
    } else if (convo.startsWith(kRoomPrefix)) {
      final room = roomOf(convo);
      frame = room == null ? null : _roomFrame(room, mid, text, now);
    } else {
      frame = _seal(
        {'mid': mid},
        convo,
        text: text,
        ts: now.millisecondsSinceEpoch,
      );
    }
    if (links.isEmpty || frame == null) msg.failed = true;
    if (frame != null) _flood(frame);
    if (frame != null && convo != kGroupId && frame.contains('"gz":')) {
      final id = (jsonDecode(frame) as Map<String, dynamic>)['id'] as String;
      _geoKeep(id, frame);
      // Pas d'accusé dans une minute : 2e essai par un chemin plus large ;
      // toujours rien au bout de 10 min : 3e essai.
      for (final wait in [kGeoRetry, kGeoRetry * 10]) {
        Timer(wait, () {
          if (msg.delivered || _timer == null) return;
          final again = _seal(
            {'mid': mid},
            convo,
            text: text,
            ts: now.millisecondsSinceEpoch,
            loose: true,
          );
          if (again == null) return;
          final aid =
              (jsonDecode(again) as Map<String, dynamic>)['id'] as String;
          if (again.contains('"gz":')) _geoKeep(aid, again);
          _flood(again);
        });
      }
    }
    _notify();
  }

  /// Envoie une photo ou une vidéo (déjà compressée) dans [convo].
  /// Renvoie false si c'est impossible (trop lourd, photos pas activées).
  Future<bool> sendMedia(
    String convo,
    Uint8List bytes, {
    required String kind,
    required String mime,
    String caption = '',
    int? durationMs,
  }) async {
    final store = media;
    if (store == null || bytes.isEmpty || bytes.length > kMaxMediaBytes)
      return false;
    if (caption.length > kMaxText) return false;
    if (kind != 'photo' && kind != 'video' && kind != 'audio') return false;
    final prepared = await prepareMedia(
      bytes,
      kind,
      mime,
      durationMs: durationMs,
    );
    final meta = prepared.meta;
    final path = store.pathFor(meta);
    await store.dir.create(recursive: true);
    await File(path).writeAsBytes(bytes, flush: true);
    store.hold(meta, path);

    final now = DateTime.now();
    final mid = _newId();
    final msg = ChatMessage(
      fromId: myId,
      fromName: myName,
      text: caption,
      time: now,
      mine: true,
      mid: mid,
      media: meta,
      path: path,
    )..progress = 0;
    _addMessage(convo, msg);
    final String? frame;
    if (convo == kGroupId) {
      final p = <String, dynamic>{
        't': 'grp',
        'id': mid,
        'h': 0,
        'src': myId,
        'name': myName,
        'text': caption,
        'ts': now.millisecondsSinceEpoch,
        'm': meta.toJson(),
      };
      p['sig'] = me.sign(grpFields(p));
      msg.sig = p['sig'] as String;
      _markSeen(mid);
      frame = jsonEncode(p);
    } else {
      frame = _seal(
        {'mid': mid},
        convo,
        text: caption,
        ts: now.millisecondsSinceEpoch,
        mediaJson: meta.toJson(),
      );
    }
    if (links.isEmpty || frame == null) msg.failed = true;
    if (frame == null) {
      msg.progress = null;
      _notify();
      return false;
    }
    _flood(frame);
    _notify();
    var lastShown = 0.0;
    await store.sendAll(
      prepared,
      progress: (x) {
        msg.progress = x;
        if (x - lastShown >= 0.02 || x >= 1) {
          lastShown = x;
          _notify();
        }
      },
    );
    msg.progress = null;
    _notify();
    return true;
  }

  void rename(String name) {
    myName = name;
    _announce();
  }

  void _addMessage(String convo, ChatMessage msg) {
    final list = conversations.putIfAbsent(convo, () => []);
    // Un message rattrapé arrive en retard : on le range à sa place.
    var at = list.length;
    while (at > 0 && list[at - 1].time.isAfter(msg.time)) {
      at--;
    }
    list.insert(at, msg);
    if (!msg.mine && openConversation != convo) {
      unread[convo] = (unread[convo] ?? 0) + 1;
    }
    _notify();
  }

  /// Sauvegarde (conversations + noms) pour retrouver l'historique après redémarrage.
  ///
  /// En ville, on entend des milliers de personnes : on ne garde que celles
  /// avec qui on a parlé, vérifiées, ou vues ces 3 derniers jours (2 000 au
  /// plus, les plus récentes).
  String exportState() => jsonEncode({
    'del': _deleted.toList(),
    if (_myZonesSince != null)
      'mz': {
        's': _myZonesSince!.millisecondsSinceEpoch,
        for (final e in _myZones.entries) e.key: e.value.millisecondsSinceEpoch,
      },
    'rooms': {for (final r in rooms.values) r.id: r.toJson()},
    'people': {
      for (final p in _peopleToKeep())
        p.id: {
          'n': p.name,
          'g': p.guest,
          'x': p.encId,
          'v': p.verified,
          'a': p.lastAnnTs,
          if (p.pqKey != null) 'q': p.pqKey,
          if (p.pqOk) 'qo': true,
          if (p.zone != null) 'z': p.zone,
        },
    },
    'convos': conversations.map(
      (k, v) => MapEntry(
        k,
        v
            .skip(v.length > 300 ? v.length - 300 : 0)
            .map((m) => m.toJson())
            .toList(),
      ),
    ),
  });

  Iterable<Person> _peopleToKeep() {
    final now = DateTime.now().millisecondsSinceEpoch;
    const days3 = 3 * 24 * 3600 * 1000;
    final must = <Person>[], recent = <Person>[];
    for (final p in people.values) {
      if (p.verified || (conversations[p.id]?.isNotEmpty ?? false)) {
        must.add(p);
      } else if (p.lastAnnTs > 0 && now - p.lastAnnTs < days3) {
        recent.add(p);
      }
    }
    recent.sort((a, b) => b.lastAnnTs.compareTo(a.lastAnnTs));
    return [...must, ...recent.take(2000)];
  }

  void importState(String raw) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      (j['people'] as Map<String, dynamic>).forEach((id, v) {
        final p = people.putIfAbsent(
          id,
          () => Person(id, (v as Map)['n'] as String),
        );
        p.guest = (v as Map)['g'] == true;
        p.encId = v['x'] as String?;
        p.verified = v['v'] == true;
        p.lastAnnTs = (v['a'] as num?)?.toInt() ?? 0;
        if (validPqKey(v['q'])) p.pqKey = v['q'] as String;
        p.pqOk = v['qo'] == true;
        p.firstSeen = DateTime.fromMillisecondsSinceEpoch(0);
        p.zone = _validZone(v['z']) ?? p.zone;
        p.lastSeen = DateTime.fromMillisecondsSinceEpoch(0);
      });
      (j['convos'] as Map<String, dynamic>).forEach((k, v) {
        conversations[k] = (v as List)
            .map((m) => ChatMessage.fromJson(m as Map<String, dynamic>))
            .toList();
      });
      conversations.putIfAbsent(kGroupId, () => []);
      final rs = j['rooms'];
      if (rs is Map) {
        rs.forEach((id, v) {
          final r = id is String ? SecretRoom.fromJson(id, v) : null;
          if (r != null) joinRoom(r);
        });
      }
      final del = j['del'];
      if (del is List) _deleted.addAll(del.whereType<String>());
      final mz = j['mz'];
      if (mz is Map && mz['s'] is int) {
        _myZonesSince = DateTime.fromMillisecondsSinceEpoch(mz['s'] as int);
        mz.forEach((k, v) {
          if (k != 's' && v is int && _validZone(k) != null) {
            _myZones[k as String] = DateTime.fromMillisecondsSinceEpoch(v);
          }
        });
      }
    } catch (_) {}
    _notify();
  }

  /// Efface un message de CE téléphone (les autres gardent leur copie).
  void deleteMessage(String convo, ChatMessage m) {
    conversations[convo]?.remove(m);
    _tombstone(convo, m);
    _deleteFileIfUnused(m);
    _notify();
  }

  /// Vide une conversation sur ce téléphone.
  void clearConversation(String convo) {
    final list = conversations[convo];
    if (list == null) return;
    final old = List.of(list);
    list.clear();
    for (final m in old) {
      _tombstone(convo, m);
      _deleteFileIfUnused(m);
    }
    unread.remove(convo);
    _notify();
  }

  void _tombstone(String convo, ChatMessage m) {
    final mid = m.mid;
    if (convo != kGroupId || mid == null) return;
    _deleted.add(mid);
    while (_deleted.length > 1000) {
      _deleted.remove(_deleted.first);
    }
  }

  void _deleteFileIfUnused(ChatMessage m) {
    final md = m.media, p = m.path;
    if (md == null || p == null) return;
    if (_messagesWith(md.fid).isNotEmpty) return;
    media?.forget(md.fid);
    try {
      File(p).deleteSync();
    } catch (_) {}
  }

  void setVerified(String id, bool v) {
    people[id]?.verified = v;
    _notify();
  }

  void markRead(String convo) {
    unread.remove(convo);
    _notify();
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }
}

/// Réseau d'une liaison Wi-Fi locale ('lan:192.168.1.23' -> '192.168.1'),
/// null pour une autre sorte de liaison.
String? lanNet(String linkKey) {
  if (!linkKey.startsWith('lan:')) return null;
  final ip = linkKey.substring(4);
  final i = ip.lastIndexOf('.');
  return i > 0 ? ip.substring(0, i) : null;
}
