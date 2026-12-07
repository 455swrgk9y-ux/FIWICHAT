// Petit réseau simulé de téléphones FIWICHAT, pour les tests.
// Chaque liaison peut être coupée et rétablie (sortie de portée, changement
// de routeur, Bluetooth coupé…), et chaque paquet qui passe est noté.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';

class SimLink implements Link {
  SimLink(
    this.net,
    this.key,
    this.kind,
    this.from,
    this.to,
    this.backKey, [
    this.tag = '',
  ]);
  final SimNet net;
  final String tag;
  @override
  final String key;
  @override
  final String kind;
  final String from, to, backKey;
  bool up = true;

  @override
  void send(String frame) {
    if (!up) return;
    if (net.loss > 0 && net.rnd.nextDouble() < net.loss) return; // perdu
    net.wire.add((from, to, kind, frame));
    Timer.run(() {
      if (!up) return; // coupé pendant le trajet : paquet perdu
      net.nodes[to]!.receive(frame, backKey);
    });
  }
}

class SimNet {
  SimNet({this.loss = 0, int seed = 1}) : rnd = Random(seed);

  /// Part des paquets perdus en route (0 à 1), pour simuler un mauvais signal.
  double loss;
  final Random rnd;
  final Map<String, MeshNode> nodes = {};
  final Map<String, List<IncomingNotice>> notices = {};

  /// Tous les paquets envoyés : (de, vers, sorte de liaison, paquet).
  final List<(String, String, String, String)> wire = [];
  final Map<String, (SimLink, SimLink)> _pairs = {};

  MeshNode add(String name, {bool guest = false}) {
    final n = MeshNode(me: Identity.generate(), myName: name, guest: guest);
    nodes[name] = n;
    notices[name] = [];
    n.notices.listen(notices[name]!.add);
    n.start();
    return n;
  }

  static String _pk(String a, String b, String kind) =>
      a.compareTo(b) < 0 ? '$kind:$a~$b' : '$kind:$b~$a';

  /// Relie [a] et [b] ([kind] : 'wifi', 'proche' ou 'invite').
  /// [tag] permet d'avoir une nouvelle adresse (ex. changement de routeur).
  void link(String a, String b, {String kind = 'wifi', String tag = ''}) {
    final pk = _pk(a, b, kind + tag);
    if (_pairs.containsKey(pk)) return;
    final ka = '$kind$tag:$b', kb = '$kind$tag:$a';
    final ab = SimLink(this, ka, kind, a, b, kb, tag);
    final ba = SimLink(this, kb, kind, b, a, ka, tag);
    _pairs[pk] = (ab, ba);
    nodes[a]!.addLink(ab);
    nodes[b]!.addLink(ba);
  }

  void cut(String a, String b, {String kind = 'wifi', String tag = ''}) {
    final pair = _pairs.remove(_pk(a, b, kind + tag));
    if (pair == null) return;
    pair.$1.up = false;
    pair.$2.up = false;
    nodes[pair.$1.from]!.removeLink(pair.$1.key);
    nodes[pair.$2.from]!.removeLink(pair.$2.key);
  }

  /// Coupe toutes les liaisons de [a] (il part loin de tout le monde).
  void isolate(String a) {
    for (final pk in _pairs.keys.toList()) {
      final (x, _) = _pairs[pk]!;
      if (x.from == a || x.to == a) {
        cut(x.from, x.to, kind: x.kind, tag: x.tag);
      }
    }
  }

  bool get busy => nodes.values.any((n) => n.catchUpPending);

  /// Attend que plus rien ne circule (rattrapages finis).
  Future<void> settle({Duration max = const Duration(seconds: 60)}) async {
    final end = DateTime.now().add(max);
    await Future.delayed(const Duration(milliseconds: 400));
    while (DateTime.now().isBefore(end)) {
      final before = wire.length;
      await Future.delayed(const Duration(milliseconds: 300));
      if (!busy && wire.length == before) return;
    }
  }

  void stop() {
    for (final n in nodes.values) {
      n.stop();
    }
  }

  List<String> texts(String who, [String convo = kGroupId]) =>
      (nodes[who]!.conversations[convo] ?? const <ChatMessage>[])
          .map((m) => m.text)
          .toList();

  String id(String who) => nodes[who]!.myId;

  /// Paquets d'une sorte donnée ('grp', 'dm', 'fc'…) passés sur le fil.
  Iterable<(String, String, String, String)> frames(String t) =>
      wire.where((w) => w.$4.startsWith('{"t":"$t"'));

  static Map<String, dynamic> decode(String f) =>
      jsonDecode(f) as Map<String, dynamic>;
}
