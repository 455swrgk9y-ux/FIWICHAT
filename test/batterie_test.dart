// Économie de batterie : recherche Bluetooth par moments, et relais qui
// n'essaient plus d'ouvrir les messages pour une autre zone.
import 'dart:convert';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/scan_duty.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recherche Bluetooth : 30 s toutes les 3 min quand on a assez de voisins', () {
    final d = ScanDuty();
    var t = DateTime(2026, 12, 9, 20);
    expect(d.decide(t, 1), ScanAction.start); // seul : on cherche
    expect(d.decide(t = t.add(const Duration(seconds: 20)), 4), ScanAction.none);
    // 4 voisins depuis plus d'une minute : pause.
    expect(d.decide(t = t.add(const Duration(seconds: 61)), 5), ScanAction.stop);
    expect(d.discovering, isFalse);
    expect(d.decide(t = t.add(const Duration(minutes: 2)), 5), ScanAction.none);
    // Au bout de 3 min : 30 s de recherche, puis pause.
    expect(d.decide(t = t.add(const Duration(minutes: 1, seconds: 1)), 5), ScanAction.start);
    expect(d.decide(t = t.add(const Duration(seconds: 10)), 5), ScanAction.none);
    expect(d.decide(t = t.add(const Duration(seconds: 21)), 5), ScanAction.stop);
    // Une liaison tombe : on recherche tout de suite.
    expect(d.decide(t = t.add(const Duration(seconds: 5)), 3), ScanAction.start);
    expect(d.decide(t = t.add(const Duration(seconds: 4)), 3), ScanAction.none);
  });

  test('sur une soirée, la recherche tourne bien moins souvent', () {
    final d = ScanDuty();
    var t = DateTime(2026, 12, 9, 20);
    final end = t.add(const Duration(hours: 4));
    while (t.isBefore(end)) {
      d.decide(t, 5);
      t = t.add(const Duration(seconds: 4));
    }
    d.decide(t, 1); // compte la dernière recherche
    // ~30 s sur 3 min 30 : moins d'un cinquième du temps.
    expect(d.scanTime.inMinutes, lessThan(4 * 60 ~/ 5));
  });

  test('nouveaux voisins en série : un privé en attente ne repart pas à chaque fois', () {
    final a = MeshNode(me: Identity.generate(), myName: 'A');
    final b = Identity.generate();
    final sent = <String>[];
    a.addLink(_Sink(sent.add));
    a.people[b.id] = Person(b.id, 'B')..encId = b.encId;
    a.send(b.id, 'tu es là ?');
    final before = sent.where((f) => f.startsWith('{"t":"dm"')).length;
    // Un nouveau voisin : il repart une fois…
    expect(a.resendPending(b.id, force: true, backoff: true), 1);
    // …puis pas avant une minute, même avec d'autres nouveaux voisins.
    expect(a.resendPending(b.id, force: true, backoff: true), 0);
    expect(a.resendPending(b.id, force: true, backoff: true), 0);
    // Le destinataire réapparaît : ça repart tout de suite.
    expect(a.resendPending(b.id, force: true), 1);
    expect(sent.where((f) => f.startsWith('{"t":"dm"')).length, before + 2);
    a.stop();
  });

  test('ville : des milliers de personnes entendues, la sauvegarde reste petite', () {
    final a = MeshNode(me: Identity.generate(), myName: 'A');
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < 6000; i++) {
      a.people['p$i'] = Person('p$i', 'x')
        ..lastAnnTs = now - i * 1000
        ..lastSeen = DateTime.now().subtract(Duration(seconds: 200 + i));
    }
    a.people['ami'] = Person('ami', 'Ami')..lastSeen = DateTime(2020);
    a.conversations['ami'] = [
      ChatMessage(fromId: 'ami', fromName: 'Ami', text: 'salut', time: DateTime.now()),
    ];
    final saved = jsonDecode(a.exportState()) as Map<String, dynamic>;
    final kept = (saved['people'] as Map).keys.toSet();
    expect(kept.length, 2001);
    expect(kept, containsAll(['ami', 'p0', 'p1999']));
    expect(kept.contains('p2500'), isFalse);
    // En mémoire : 5 000 au plus, l'ami jamais oublié.
    a.prunePeople();
    expect(a.people.length, kMaxPeople);
    expect(a.people.containsKey('ami'), isTrue);
    expect(a.people.containsKey('p0'), isTrue);
    expect(a.people.containsKey('p5999'), isFalse);
  });
}

class _Sink implements Link {
  _Sink(this.f);
  final void Function(String) f;
  @override
  String get key => 'wifi:x';
  @override
  String get kind => 'wifi';
  @override
  void send(String frame) => f(frame);
}
