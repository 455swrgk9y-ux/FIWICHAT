// FIWICHAT - file d'envoi d'une liaison, avec priorité aux messages.
//
// Quand le Wi-Fi ou le Bluetooth est encombré (photos, vocaux, beaucoup de
// monde), les paquets attendent ici plutôt que dans le téléphone. Les
// messages, annonces et accusés passent alors AVANT les morceaux de photos :
// un « coucou » n'attend plus derrière une vidéo de 8 Mo.
import 'dart:async';
import 'dart:collection';

/// Vrai pour un morceau de photo, vidéo ou vocal.
bool isBulkFrame(String frame) => frame.startsWith('{"t":"fc"');

class LinkQueue {
  LinkQueue(
    this._write, {
    this.onError,
    this.maxHigh = 800,
    this.maxBulk = 200,
  });

  /// Écrit un lot de paquets ; le Future se termine quand la liaison a tout
  /// accepté (c'est ce qui fait attendre les paquets suivants).
  final Future<void> Function(List<String> frames) _write;
  final void Function(Object error)? onError;
  final int maxHigh, maxBulk;

  final Queue<String> _high = Queue();
  final Queue<String> _bulk = Queue();
  bool _busy = false;

  /// Paquets jetés parce que la file était pleine (les morceaux de photos
  /// perdus sont redemandés plus tard).
  int dropped = 0;

  bool get isEmpty => _high.isEmpty && _bulk.isEmpty;
  bool get busy => _busy;
  int get length => _high.length + _bulk.length;

  void push(String frame) {
    final q = isBulkFrame(frame) ? _bulk : _high;
    q.add(frame);
    final cap = identical(q, _bulk) ? maxBulk : maxHigh;
    while (q.length > cap) {
      q.removeFirst();
      dropped++;
    }
  }

  void clear() {
    _high.clear();
    _bulk.clear();
  }

  /// Le prochain lot : tous les messages en attente d'abord (64 max), sinon
  /// quelques morceaux de photo.
  List<String> _next() {
    final out = <String>[];
    while (_high.isNotEmpty && out.length < 64) {
      out.add(_high.removeFirst());
    }
    if (out.isEmpty) {
      while (_bulk.isNotEmpty && out.length < 3) {
        out.add(_bulk.removeFirst());
      }
    }
    return out;
  }

  /// Vide la file, un lot après l'autre. [canSend] dit si la liaison est
  /// encore utilisable.
  Future<void> pump({bool Function()? canSend}) async {
    if (_busy) return;
    _busy = true;
    try {
      while (!isEmpty && (canSend?.call() ?? true)) {
        final batch = _next();
        try {
          await _write(batch);
        } catch (e) {
          onError?.call(e);
          return;
        }
      }
    } finally {
      _busy = false;
    }
  }
}
