// FIWICHAT - transport "à proximité" (Android) : Google Nearby Connections.
// Les téléphones FIWICHAT proches se trouvent et se relient tout seuls
// (Bluetooth pour se trouver, puis Bluetooth ou Wi-Fi direct pour transmettre),
// sans box ni internet. Chaque téléphone relié devient un relais du maillage.
//
// Points importants (corrigés après les essais sur de vrais téléphones) :
//  * Deux téléphones qui se trouvent en même temps ne doivent pas s'appeler tous
//    les deux : les deux appels se percutent et la liaison échoue. Chacun a un
//    petit numéro tiré au hasard ; seul le plus petit appelle (l'autre attend,
//    puis appelle quand même s'il ne se passe rien).
//  * Un appel raté est réessayé toutes les quelques secondes, tant que l'autre
//    téléphone est visible.
//  * Les autorisations (appareils à proximité, localisation) sont vérifiées et
//    l'appli explique lesquelles manquent.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:nearby_connections/nearby_connections.dart';
import 'package:permission_handler/permission_handler.dart';

import 'link_queue.dart';
import 'mesh.dart';
import 'scan_duty.dart';

const _serviceId = 'com.fiwichat.mesh';
const _prefix = 'fw:';

/// Nom annoncé : "fw:" + numéro au hasard (jamais le pseudo).
String nearbyName(String token) => '$_prefix$token';

/// Vrai si c'est à MOI d'appeler l'autre téléphone (le plus petit numéro appelle).
/// Un ancien FIWICHAT (sans numéro) : on appelle toujours.
bool shouldInitiate(String myToken, String theirName) {
  if (!theirName.startsWith(_prefix)) return true;
  final theirs = theirName.substring(_prefix.length);
  if (theirs.isEmpty || theirs == myToken) return true;
  return myToken.compareTo(theirs) < 0;
}

class NearbyLink implements Link {
  NearbyLink(this.endpointId, {this.onError});
  final String endpointId;
  final void Function(String endpointId)? onError;
  @override
  String get key => 'nb:$endpointId';
  @override
  String get kind => 'proche';

  /// Un paquet à la fois vers le Bluetooth, messages avant photos : un
  /// message n'attend plus derrière tous les morceaux d'une vidéo.
  late final LinkQueue queue = LinkQueue(
    (frames) async {
      for (final f in frames) {
        await Nearby().sendBytesPayload(
          endpointId,
          Uint8List.fromList(utf8.encode(f)),
        );
      }
    },
    onError: (_) => onError?.call(endpointId),
    maxBulk: 60,
  );

  @override
  void send(String frame) {
    queue.push(frame);
    queue.pump();
  }
}

/// Un téléphone FIWICHAT vu à proximité, pas encore (ou plus) relié.
class _Seen {
  _Seen(this.name);
  final String name;
  final DateTime found = DateTime.now();
  DateTime? lastTry;
  int tries = 0;
}

class NearbyTransport {
  NearbyTransport(this.mesh);
  final MeshNode mesh;

  /// Mon numéro pour cette session (sert à décider qui appelle).
  final String token = List.generate(
    8,
    (_) => Random.secure().nextInt(16).toRadixString(16),
  ).join();

  final Map<String, _Seen> _seen = {};
  final Set<String> _connecting = {};
  final Set<String> _connected = {};

  /// Pour chaque téléphone relié : son nom et le dernier paquet reçu de lui.
  final Map<String, String> _names = {};
  final Map<String, DateTime> _lastRx = {};

  /// Le Bluetooth d'un téléphone ne tient pas des dizaines de liaisons : au
  /// milieu d'une foule, on appelle au plus 5 voisins, et on en accepte au
  /// plus 7 (de la place pour les nouveaux venus). Le maillage relie les
  /// autres de proche en proche.
  static const int kCallMax = 5;
  static const int kAcceptMax = 7;

  int get _busyCount => _connected.length + _connecting.length;

  /// Liaisons lâchées parce qu'en double (foule) : pas rappelées, et refusées
  /// si elles rappellent, pendant 10 min.
  final Map<String, DateTime> _trimmed = {};
  static const Duration kTrimRest = Duration(minutes: 10);
  DateTime _nextTrim = DateTime.now().add(const Duration(seconds: 60));
  DateTime? _crowdUntil;

  /// En foule (une liaison lâchée il y a moins de 10 min), on n'appelle plus
  /// que jusqu'à [kTrimAbove] voisins : inutile d'en prendre plus pour les
  /// lâcher ensuite.
  int get _callMax {
    final c = _crowdUntil;
    return c != null && DateTime.now().isBefore(c) ? kTrimAbove : kCallMax;
  }

  bool _resting(String id, DateTime now) {
    final t = _trimmed[id];
    if (t == null) return false;
    if (now.difference(t) < kTrimRest) return true;
    _trimmed.remove(id);
    return false;
  }

  /// Une liaison en double de moins, au plus une par minute environ (au
  /// hasard entre 45 et 75 s : deux voisins ne lâchent pas en même temps).
  void _trim(DateTime now) {
    if (now.isBefore(_nextTrim)) return;
    _trimmed.removeWhere((_, t) => now.difference(t) >= kTrimRest);
    _nextTrim = now.add(Duration(seconds: 45 + Random().nextInt(31)));
    final key = mesh.trimCandidate();
    if (key == null || !key.startsWith('nb:')) return;
    final id = key.substring(3);
    if (!_connected.contains(id)) return;
    _trimmed[id] = now;
    _crowdUntil = now.add(kTrimRest);
    try {
      Nearby().disconnectFromEndpoint(id);
    } catch (_) {}
    _onDisconnected(id);
  }

  /// Une liaison vers quelqu'un qu'on joint déjà par le Wi-Fi (à libérer en
  /// premier quand c'est plein).
  String? _redundant() {
    for (final id in _connected) {
      if (mesh.redundantLink('nb:$id')) return id;
    }
    return null;
  }

  /// Une liaison qui ne reçoit plus rien depuis 75 s est à moitié cassée
  /// (un seul des deux téléphones la croit ouverte) : on la refait.
  static const Duration kSilent = Duration(seconds: 75);
  Timer? _timer;
  bool running = false;
  String? error;

  /// Autorisations encore refusées (vide si tout va bien).
  List<Permission> missing = [];

  /// Nombre de téléphones reliés par Bluetooth / Wi-Fi direct.
  int get connectedCount => _connected.length;

  /// Nombre de téléphones vus mais pas encore reliés.
  int get waitingCount => _seen.length;

  static List<Permission> get needed => [
    Permission.locationWhenInUse,
    Permission.bluetoothScan,
    Permission.bluetoothAdvertise,
    Permission.bluetoothConnect,
    Permission.nearbyWifiDevices,
  ];

  /// Vérifie (et demande si [ask]) les autorisations nécessaires.
  Future<List<Permission>> checkPermissions({bool ask = false}) async {
    if (!Platform.isAndroid) return const [];
    final out = <Permission>[];
    try {
      if (ask) await needed.request();
      for (final p in needed) {
        final s = await p.status;
        // "restricted"/"limited" n'existent pas sur Android ; une autorisation
        // qui n'existe pas sur cette version d'Android est déjà "accordée".
        if (!s.isGranted) out.add(p);
      }
    } catch (_) {}
    missing = out;
    return out;
  }

  /// Ouvre les réglages de l'appli (si une autorisation a été refusée pour de bon).
  static Future<void> openSettings() async {
    try {
      await openAppSettings();
    } catch (_) {}
  }

  Future<void> start({bool askPermissions = true}) async {
    if (!Platform.isAndroid) return;
    error = null;
    await checkPermissions(ask: askPermissions);
    // On s'arrête d'abord proprement (sinon "déjà en cours" fait tout échouer).
    try {
      await Nearby().stopAdvertising();
      await Nearby().stopDiscovery();
    } catch (_) {}
    final name = nearbyName(token);
    var ok = 0;
    try {
      await Nearby().startAdvertising(
        name,
        Strategy.P2P_CLUSTER,
        serviceId: _serviceId,
        onConnectionInitiated: _onInitiated,
        onConnectionResult: _onResult,
        onDisconnected: _onDisconnected,
      );
      ok++;
    } catch (e) {
      error = 'annonce : ${_short(e)}';
    }
    if (await _startDiscovery()) ok++;
    running = ok > 0;
    _timer ??= Timer.periodic(const Duration(seconds: 4), (_) => _retry());
  }

  /// Recherche par moments quand on a assez de voisins (batterie).
  final ScanDuty scan = ScanDuty();

  Future<bool> _startDiscovery() async {
    scan.discovering = true;
    try {
      await Nearby().startDiscovery(
        nearbyName(token),
        Strategy.P2P_CLUSTER,
        serviceId: _serviceId,
        onEndpointFound: (id, theirName, serviceId) {
          if (_connected.contains(id)) return;
          _seen[id] = _Seen(theirName);
          _names[id] = theirName;
          if (shouldInitiate(token, theirName) && _busyCount < kCallMax) {
            _call(id);
          }
        },
        onEndpointLost: (id) {
          if (id == null) return;
          _seen.remove(id);
          // Parti pour de bon : on oublie aussi son nom (en marchant toute une
          // journée en ville, on croise des milliers de téléphones).
          if (!_connected.contains(id) && !_connecting.contains(id)) {
            _names.remove(id);
          }
        },
      );
      return true;
    } catch (e) {
      error = 'recherche : ${_short(e)}';
      return false;
    }
  }

  void _scanDuty(DateTime now) {
    // Toutes les liaisons comptent (Bluetooth et Wi-Fi) : sur une box partagée,
    // les téléphones cherchent chacun à un moment différent, et à plusieurs ils
    // couvrent presque tout le temps.
    // (Pas le boîtier LoRa : il ne remplace pas les voisins d'à côté.)
    final links = mesh.links.values
        .where((l) => l.kind != 'invite' && l.kind != 'lora')
        .length;
    switch (scan.decide(now, links)) {
      case ScanAction.start:
        _startDiscovery();
      case ScanAction.stop:
        Nearby().stopDiscovery().catchError((_) {});
      case ScanAction.none:
        break;
    }
  }

  static String _short(Object e) {
    final s = '$e';
    return s.length > 120 ? s.substring(0, 120) : s;
  }

  /// Réessaie les téléphones vus mais pas reliés.
  void _retry() {
    final now = DateTime.now();
    for (final id in _connected.toList()) {
      final last = _lastRx[id];
      if (last != null && now.difference(last) > kSilent) _reconnect(id);
    }
    _trim(now);
    if (running) _scanDuty(now);
    for (final e in _seen.entries.toList()) {
      final id = e.key, s = e.value;
      if (_connected.contains(id) || _connecting.contains(id)) continue;
      if (_resting(id, now)) continue;
      // Déjà assez de voisins : on laisse les autres nous appeler.
      if (_busyCount >= _callMax) break;
      // Si c'est à l'autre d'appeler, on lui laisse 8 secondes.
      final mine = shouldInitiate(token, s.name);
      if (!mine && now.difference(s.found) < const Duration(seconds: 8)) {
        continue;
      }
      // Attente croissante entre deux essais : 4 s, 8 s, 16 s... (60 s max).
      final wait = Duration(seconds: min(60, 4 << min(s.tries, 4)));
      if (s.lastTry != null && now.difference(s.lastTry!) < wait) continue;
      _call(id);
    }
  }

  void _call(String id) {
    if (_connecting.contains(id) || _connected.contains(id)) return;
    _connecting.add(id);
    final s = _seen[id];
    if (s != null) {
      s.lastTry = DateTime.now();
      s.tries++;
    }
    Nearby()
        .requestConnection(
          nearbyName(token),
          id,
          onConnectionInitiated: _onInitiated,
          onConnectionResult: _onResult,
          onDisconnected: _onDisconnected,
        )
        .catchError((Object e) {
          _connecting.remove(id);
          return false;
        });
  }

  void _onInitiated(String id, ConnectionInfo info) {
    _names[id] = info.endpointName;
    // Plein : on libère une liaison en trop (déjà joint par le Wi-Fi), sinon
    // on refuse poliment ; le nouveau venu se reliera à un autre voisin.
    // Liaison lâchée il y a peu parce qu'en double : on ne la reprend pas
    // tant qu'on a assez de voisins.
    if (!_connecting.contains(id) &&
        _resting(id, DateTime.now()) &&
        _connected.length >= kTrimAbove) {
      Nearby().rejectConnection(id).catchError((_) => false);
      return;
    }
    if (!_connecting.contains(id) && _busyCount >= kAcceptMax) {
      final spare = _redundant();
      if (spare == null) {
        Nearby().rejectConnection(id).catchError((_) => false);
        return;
      }
      // Elle n'est pas rappelée : cette personne reste joignable par le Wi-Fi.
      _reconnect(spare);
      _seen.remove(spare);
    }
    _connecting.add(id);
    Nearby()
        .acceptConnection(
          id,
          onPayLoadRecieved: (endpointId, payload) {
            final bytes = payload.bytes;
            if (payload.type != PayloadType.BYTES || bytes == null) return;
            _lastRx[endpointId] = DateTime.now();
            try {
              mesh.receive(utf8.decode(bytes), 'nb:$endpointId');
            } catch (_) {}
          },
        )
        .catchError((_) {
          _connecting.remove(id);
          return false;
        });
  }

  void _onResult(String id, Status status) {
    _connecting.remove(id);
    if (status == Status.CONNECTED) {
      _connected.add(id);
      _seen.remove(id);
      _lastRx[id] = DateTime.now();
      mesh.addLink(NearbyLink(id, onError: _onSendError));
    }
    // Sinon : l'essai suivant se fera tout seul (_retry).
  }

  void _onDisconnected(String id) {
    _connecting.remove(id);
    _connected.remove(id);
    _lastRx.remove(id);
    mesh.removeLink('nb:$id');
    // On le garde dans la liste : il sera rappelé s'il est encore là.
    final name = _names[id];
    if (name != null) _seen.putIfAbsent(id, () => _Seen(name));
  }

  /// Coupe une liaison muette et la refait.
  void _reconnect(String id) {
    try {
      Nearby().disconnectFromEndpoint(id);
    } catch (_) {}
    _onDisconnected(id);
    _seen[id]?.lastTry = null;
  }

  /// Un envoi impossible : la liaison est sûrement coupée.
  void _onSendError(String id) {
    if (!_connected.contains(id)) return;
    _reconnect(id);
  }

  /// Relance la recherche (ex. quand le Bluetooth ou la localisation vient d'être allumé).
  /// Les liens déjà établis restent en place.
  Future<void> restartSearch({bool askPermissions = false}) async {
    if (!Platform.isAndroid) return;
    _seen.clear();
    _connecting.clear();
    running = false;
    await start(askPermissions: askPermissions);
  }

  Future<void> stop() async {
    running = false;
    _timer?.cancel();
    _timer = null;
    try {
      await Nearby().stopAdvertising();
      await Nearby().stopDiscovery();
      await Nearby().stopAllEndpoints();
    } catch (_) {}
    _connected.clear();
  }
}
