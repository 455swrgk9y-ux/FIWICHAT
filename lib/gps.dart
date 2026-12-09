// FIWICHAT - lecture du GPS et de la boussole du téléphone (Android).
// Sans internet : le GPS capte les satellites directement.
import 'dart:async';

import 'package:flutter/services.dart';

import 'location.dart';

const _channel = MethodChannel('fiwichat/wifi');

/// Le GPS du téléphone (rien ne se passe hors d'Android : les tests).
class GpsReader {
  Timer? _poll;
  final _ctrl = StreamController<Fix?>.broadcast();
  Fix? last;
  bool started = false;

  Stream<Fix?> get fixes => _ctrl.stream;

  Future<bool> start() async {
    try {
      started = await _channel.invokeMethod<bool>('startLocating') ?? false;
    } catch (_) {
      started = false;
    }
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 500), (_) => _read());
    unawaited(_read());
    return started;
  }

  Future<void> _read() async {
    try {
      final l = await _channel.invokeListMethod<Object?>('locating');
      final f = Fix.fromList(l);
      if (f != null) {
        last = f;
        MyPosition.note(f.point);
      }
    } catch (_) {}
    if (!_ctrl.isClosed) _ctrl.add(last);
  }

  Future<void> stop() async {
    _poll?.cancel();
    _poll = null;
    try {
      await _channel.invokeMethod('stopLocating');
    } catch (_) {}
  }

  Future<void> dispose() async {
    await stop();
    await _ctrl.close();
  }

  /// Position rapide pour joindre à une photo / vidéo / vocal : une bonne
  /// position dès qu'elle arrive, sinon la meilleure trouvée en [wait].
  static Future<Fix?> quick({
    Duration wait = const Duration(seconds: 6),
  }) async {
    final g = GpsReader();
    await g.start();
    try {
      await g.fixes
          .firstWhere((f) => f != null && f.good)
          .timeout(wait, onTimeout: () => null);
    } catch (_) {}
    final f = g.last;
    await g.dispose();
    return f;
  }
}

/// Boussole du téléphone : direction du haut de l'écran, en degrés depuis le nord.
class Compass {
  Timer? _poll;
  double? heading;
  bool available = false;
  void Function()? onChange;

  Future<void> start() async {
    try {
      available = await _channel.invokeMethod<bool>('startHeading') ?? false;
    } catch (_) {
      available = false;
    }
    if (!available) return;
    _poll = Timer.periodic(const Duration(milliseconds: 200), (_) async {
      try {
        final h = await _channel.invokeMethod<double>('heading');
        if (h != null && h.isFinite) {
          heading = h;
          onChange?.call();
        }
      } catch (_) {}
    });
  }

  Future<void> stop() async {
    _poll?.cancel();
    _poll = null;
    if (!available) return;
    try {
      await _channel.invokeMethod('stopHeading');
    } catch (_) {}
  }
}

/// Ma dernière position connue (pour dire "à 350 m vers le nord").
class MyPosition {
  static GeoPoint? last;
  static DateTime? at;

  static void note(GeoPoint p) {
    last = p;
    at = DateTime.now();
  }
}
