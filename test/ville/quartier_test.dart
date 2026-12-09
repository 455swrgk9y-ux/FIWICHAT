// Un quartier de la ville simulée (tool/ville) avec le VRAI code de l'appli :
// on vérifie que la simulation Python fait suivre les paquets comme l'appli
// (même nombre d'envois radio par message, même portée).
// Lancement : python3 tool/ville/export_patch.py 200 /tmp/quartier.json
//             QUARTIER=/tmp/quartier.json flutter test test/ville/quartier_test.dart
@Timeout(Duration(minutes: 40))
library;

import 'dart:convert';
import 'dart:io';

import 'package:fiwichat/mesh.dart';
import 'package:flutter_test/flutter_test.dart';

import '../sim.dart';

void main() {
  final path = Platform.environment['QUARTIER'];
  test('quartier de la ville : envois par message, appli vs simulation', () async {
    final j = jsonDecode(File(path!).readAsStringSync()) as Map<String, dynamic>;
    final n = j['n'] as int;
    final links = [for (final l in j['links'] as List) (l[0] as int, l[1] as int, l[2] as String)];
    final net = SimNet();
    String nm(int i) => 'q$i';
    final sw = Stopwatch()..start();
    // Arrivées une par une (comme en vrai), chacun se relie aux voisins déjà là.
    for (var i = 0; i < n; i++) {
      // Rythme « arrière-plan » (annonce toutes les 30 s) : un seul
      // processeur fait tourner tous les téléphones ; ça ne change pas le
      // nombre d'envois par message.
      net.add(nm(i)).setBackground(true);
      for (final (a, b, k) in links) {
        if ((a == i && b < i) || (b == i && a < i)) net.link(nm(a), nm(b), kind: k);
      }
      await Future.delayed(const Duration(milliseconds: 120));
    }
    print('arrivées : ${sw.elapsed.inSeconds} s');
    // listes de voisins échangées
    await Future.delayed(const Duration(seconds: 25));
    final out = [];
    for (final s in (j['sources'] as List).cast<int>()) {
      final text = 'message de q$s';
      net.nodes[nm(s)]!.send(kGroupId, text);
      final mid = net.nodes[nm(s)]!.conversations[kGroupId]!.last.mid!;
      await Future.delayed(const Duration(seconds: 6));
      final sends = net.wire.where((w) => w.$4.contains('"id":"$mid"')).length;
      final got = [for (var i = 0; i < n; i++) if (i != s && net.texts(nm(i)).contains(text)) i].length;
      out.add({'src': s, 'sends': sends, 'reach': got});
      print('q$s : $sends envois, reçu par $got/${n - 1}');
    }
    var dropped = 0;
    for (final x in net.nodes.values) { dropped += x.dropped; }
    print('APPLI ${jsonEncode({'dart': out, 'dropped': dropped, 'secs': sw.elapsed.inSeconds})}');
    File('${path}.dart.json').writeAsStringSync(jsonEncode({'dart': out, 'dropped': dropped}));
    net.stop();
  }, skip: path == null ? 'QUARTIER non défini' : null);
}
