// FIWICHAT - le boîtier LoRa, côté téléphone.
//
// On choisit son boîtier une fois (écran « Connexions »). Ensuite FIWICHAT
// s'y relie tout seul dès qu'il est allumé et à portée Bluetooth, et
// l'ajoute au maillage. Boîtier éteint ou loin : la liaison LoRa disparaît,
// et les messages continuent par le routeur, le Wi-Fi ou le Bluetooth.
//
// Le Bluetooth basse consommation est géré en Kotlin (LoraBle.kt) ; ici, on
// lit et écrit les paquets du boîtier toutes les demi-secondes.
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'lora.dart';
import 'mesh.dart';

const _channel = MethodChannel('fiwichat/wifi');

/// Un boîtier trouvé pendant la recherche.
class LoraFound {
  const LoraFound(this.address, this.name, this.rssi);
  final String address, name;
  final int rssi;
}

/// Ce que le téléphone doit faire avec le boîtier (Kotlin) : séparé pour
/// pouvoir tester sans vrai boîtier.
abstract class LoraBridge {
  Future<bool> connect(String address);
  Future<void> disconnect();
  Future<Map<String, dynamic>> state();
  Future<bool> write(Uint8List toRadio);
  Future<List<Uint8List>> read();
}

class ChannelLoraBridge implements LoraBridge {
  @override
  Future<bool> connect(String address) async =>
      await _channel.invokeMethod<bool>('loraConnect', {'address': address}) ??
      false;

  @override
  Future<void> disconnect() => _channel.invokeMethod('loraDisconnect');

  @override
  Future<Map<String, dynamic>> state() async {
    final m = await _channel.invokeMethod<Map>('loraState');
    return m == null ? const {} : Map<String, dynamic>.from(m);
  }

  @override
  Future<bool> write(Uint8List toRadio) async =>
      await _channel.invokeMethod<bool>('loraWrite', {'data': toRadio}) ??
      false;

  @override
  Future<List<Uint8List>> read() async {
    final l = await _channel.invokeMethod<List>('loraRead');
    return [for (final x in l ?? const []) x as Uint8List];
  }

  static Future<bool> startScan() async =>
      await _channel.invokeMethod<bool>('loraStartScan') ?? false;

  static Future<List<LoraFound>> scanResults() async {
    final l = await _channel.invokeMethod<List>('loraScanResults') ?? const [];
    return [
      for (final x in l)
        LoraFound(
          (x as Map)['address'] as String,
          (x['name'] as String?) ?? 'Boîtier',
          (x['rssi'] as int?) ?? 0,
        ),
    ];
  }

  static Future<void> stopScan() => _channel.invokeMethod('loraStopScan');
}

/// État simple du boîtier, pour l'écran.
enum LoraState { none, searching, pairing, connected, noRegion, error }

class LoraBox extends ChangeNotifier {
  LoraBox(
    this.mesh, {
    LoraBridge? bridge,
    this.poll = const Duration(milliseconds: 500),
  }) : bridge = bridge ?? ChannelLoraBridge();

  final MeshNode mesh;
  final LoraBridge bridge;
  final Duration poll;

  String? address;
  String? name;
  LoraState state = LoraState.none;
  String error = '';
  int? myNode;
  int? region;

  LoraLink? link;
  Timer? _timer;
  bool _asked = false;
  bool _ready = false;
  bool _ticking = false;
  final _rnd = Random.secure();

  bool get hasBox => address != null;
  bool get active => link != null;

  Future<void> start() async {
    final prefs = await SharedPreferences.getInstance();
    address = prefs.getString('lora_addr');
    name = prefs.getString('lora_name');
    if (address != null) await _connect();
  }

  /// Retient ce boîtier et s'y relie (maintenant et aux prochains démarrages).
  Future<void> choose(LoraFound box) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('lora_addr', box.address);
    await prefs.setString('lora_name', box.name);
    await _drop();
    address = box.address;
    name = box.name;
    await _connect();
  }

  /// Oublie le boîtier (FIWICHAT continue sans).
  Future<void> forget() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('lora_addr');
    await prefs.remove('lora_name');
    await _drop();
    try {
      await bridge.disconnect();
    } catch (_) {}
    address = null;
    name = null;
    state = LoraState.none;
    notifyListeners();
  }

  Future<void> _connect() async {
    final a = address;
    if (a == null) return;
    state = LoraState.searching;
    notifyListeners();
    try {
      await bridge.connect(a);
    } catch (e) {
      state = LoraState.error;
      error = '$e';
    }
    _timer ??= Timer.periodic(poll, (_) => tick());
  }

  Future<void> _drop() async {
    _timer?.cancel();
    _timer = null;
    _down();
  }

  /// Le boîtier n'est plus là : on retire la liaison (le reste continue).
  void _down() {
    final l = link;
    link = null;
    _asked = false;
    _ready = false;
    if (l != null) {
      l.close();
      mesh.removeLink(l.key);
    }
  }

  /// Une lecture de l'état et des paquets du boîtier (appelée toutes les
  /// demi-secondes).
  @visibleForTesting
  Future<void> tick() async {
    if (_ticking || address == null) return;
    _ticking = true;
    try {
      final s = await bridge.state();
      final st = s['state'] as String? ?? 'off';
      final before = state;
      if (st != 'connected') {
        if (link != null || _asked) _down();
        state = switch (st) {
          'pairing' => LoraState.pairing,
          'error' => LoraState.error,
          _ => LoraState.searching,
        };
        error = s['error'] as String? ?? '';
        if (state != before) notifyListeners();
        return;
      }
      if (!_asked) {
        _asked = true;
        await bridge.write(loraWantConfig(_rnd.nextInt(0x7fffffff) + 1));
      }
      for (final b in await bridge.read()) {
        _onFromRadio(b);
      }
      if (state != before) notifyListeners();
    } catch (_) {
      // Le boîtier a disparu en pleine lecture : on réessaiera.
    } finally {
      _ticking = false;
    }
  }

  void _onFromRadio(Uint8List b) {
    final m = parseLoraFromRadio(b);
    if (m == null) return;
    if (m.myNode != null) myNode = m.myNode;
    if (m.region != null) region = m.region;
    if (m.rebooted) {
      _down();
      return;
    }
    if (m.configComplete != null && !_ready) {
      _ready = true;
      if (region == 0) {
        // Région pas réglée : le boîtier refuse d'émettre.
        state = LoraState.noRegion;
        notifyListeners();
      }
      _up();
    }
    if (m.queueFree != null) link?.radioFree = m.queueFree;
    final p = m.payload;
    if (p != null && m.port == kLoraPort && m.from != myNode) {
      link?.onAir(p);
    }
  }

  void _up() {
    if (link != null) return;
    if (state != LoraState.noRegion) state = LoraState.connected;
    final l = LoraLink(
      transmit: (payload) {
        bridge
            .write(loraToRadio(payload, packetId: _rnd.nextInt(0x7fffffff) + 1))
            .catchError((_) => false);
      },
      deliver: (frame) => mesh.receive(frame, 'lora:boitier'),
    );
    link = l;
    mesh.addLink(l);
    notifyListeners();
  }

  @override
  void dispose() {
    _drop();
    super.dispose();
  }
}
