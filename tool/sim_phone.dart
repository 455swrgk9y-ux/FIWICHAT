// FIWICHAT - un « téléphone » sans écran, pour les simulations de réseau.
//
// Il fait tourner le vrai maillage et le vrai transport Wi-Fi (UDP + TCP)
// de l'appli. tool/sim_network.py en lance plusieurs, chacun dans son propre
// réseau virtuel Linux, branchés sur de faux routeurs : routeur normal,
// routeur qui isole les téléphones, signaux « à tout le monde » bloqués,
// changement de routeur, grand réseau, coupures pendant une photo…
//
// Utilisation : dart run tool/sim_phone.dart <nom> <dossier>
// Ordres reçus sur l'entrée standard (une ligne JSON par ordre) :
//   {"cmd":"send","to":"tous"|"<nom>","text":"..."}
//   {"cmd":"photo","to":"tous"|"<nom>","size":123456,"seed":1,"caption":"..."}
//   {"cmd":"prefix","ip":"10.20.0.10","prefix":22}
//   {"cmd":"state"}  -> une ligne JSON avec tout l'état
//   {"cmd":"save"} / {"cmd":"quit"}
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fiwichat/crypto.dart';
import 'package:fiwichat/guest_http.dart';
import 'package:fiwichat/mesh.dart';
import 'package:fiwichat/transport_lan.dart';
import 'package:pinenacl/tweetnacl.dart';

Future<void> main(List<String> args) async {
  final name = args[0];
  final dir = Directory(args[1])..createSync(recursive: true);
  final idFile = File('${dir.path}/identity');
  final stateFile = File('${dir.path}/state.json');
  final me = idFile.existsSync()
      ? Identity.fromBase64(idFile.readAsStringSync())
      : Identity.generate();
  idFile.writeAsStringSync(me.secretBase64);
  final mesh = MeshNode(me: me, myName: name);
  if (stateFile.existsSync()) mesh.importState(stateFile.readAsStringSync());
  mesh.attachMedia(Directory('${dir.path}/media'));
  mesh.start();
  final lan = LanTransport(mesh);
  await lan.start();
  // FW_GUEST_ASSETS=assets/guest : sert aussi la page invité (port 8080).
  final assets = Platform.environment['FW_GUEST_ASSETS'];
  if (assets != null) {
    await serveGuests(
      mesh,
      html: File('$assets/index.html').readAsStringSync(),
      nacl: File('$assets/nacl-fast.min.js').readAsStringSync(),
      apkPath: () => null,
    );
  }
  final started = DateTime.now();
  final firstSeen = <String, int>{};
  mesh.changes.listen((_) {
    for (final p in mesh.people.values) {
      firstSeen.putIfAbsent(
        p.name,
        () => DateTime.now().difference(started).inMilliseconds,
      );
    }
  });

  void out(Map<String, dynamic> m) => stdout.writeln(jsonEncode(m));
  void save() => stateFile.writeAsStringSync(mesh.exportState());

  String? convoOf(String to) {
    if (to == 'tous') return kGroupId;
    for (final p in mesh.people.values) {
      if (p.name == to) return p.id;
    }
    return null;
  }

  String nameOf(String id) =>
      id == kGroupId ? 'tous' : (mesh.people[id]?.name ?? id.substring(0, 8));

  String sha(List<int> b) {
    final h = Uint8List(64);
    TweetNaCl.crypto_hash(h, Uint8List.fromList(b));
    return h
        .sublist(0, 8)
        .map((x) => x.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Map<String, dynamic> state() => {
    'name': name,
    'id': mesh.myId,
    'addresses': lan.routerAddresses,
    'lanPeers': lan.peerCount,
    'links': mesh.links.keys.toList(),
    'people': [
      for (final p in mesh.people.values)
        if (p.online) p.name,
    ],
    'firstSeenMs': firstSeen,
    'alone': lan.aloneSince != null,
    'sweeps': lan.sweeps,
    'caughtUpSent': mesh.caughtUpSent,
    'caughtUpReceived': mesh.caughtUpReceived,
    'convos': {
      for (final e in mesh.conversations.entries)
        nameOf(e.key): [
          for (final m in e.value)
            {
              'from': m.fromName,
              'text': m.text,
              'mine': m.mine,
              'delivered': m.delivered,
              if (m.media != null) 'media': m.media!.size,
              if (m.path != null && File(m.path!).existsSync())
                'sha': sha(File(m.path!).readAsBytesSync()),
            },
        ],
    },
  };

  out({'ready': mesh.myId, 'name': name});
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    Map<String, dynamic> c;
    try {
      c = jsonDecode(line) as Map<String, dynamic>;
    } catch (_) {
      continue;
    }
    switch (c['cmd']) {
      case 'send':
        final convo = convoOf(c['to'] as String);
        if (convo == null) {
          out({'error': 'inconnu ${c['to']}'});
        } else {
          mesh.send(convo, c['text'] as String);
          out({'ok': 'send'});
        }
      case 'photo':
        final convo = convoOf(c['to'] as String);
        final size = c['size'] as int, seed = c['seed'] as int;
        var x = seed;
        final bytes = Uint8List(size);
        for (var i = 0; i < size; i++) {
          x = (x * 1103515245 + 12345) & 0x7fffffff;
          bytes[i] = x >> 16;
        }
        if (convo == null) {
          out({'error': 'inconnu'});
          break;
        }
        final t0 = DateTime.now();
        final ok = await mesh.sendMedia(
          convo,
          bytes,
          kind: 'photo',
          mime: 'image/jpeg',
          caption: (c['caption'] as String?) ?? '',
        );
        out({
          'ok': 'photo',
          'sent': ok,
          'sha': sha(bytes),
          'ms': DateTime.now().difference(t0).inMilliseconds,
        });
      case 'prefix':
        lan.notePrefix(c['ip'] as String?, c['prefix'] as int?);
        out({'ok': 'prefix'});
      case 'state':
        out({'state': state()});
      case 'save':
        save();
        out({'ok': 'save'});
      case 'quit':
        save();
        await lan.stop();
        mesh.stop();
        out({'ok': 'quit'});
        exit(0);
    }
  }
}
