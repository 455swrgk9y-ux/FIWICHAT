// FIWICHAT - file d'envoi d'une liaison, avec priorité aux messages.
//
// Quand le Wi-Fi ou le Bluetooth est encombré (photos, vocaux, beaucoup de
// monde), les paquets attendent ici plutôt que dans le téléphone. Les
// messages, annonces et accusés passent alors AVANT les morceaux de photos :
// un « coucou » n'attend plus derrière une vidéo de 8 Mo.
//
// Trois niveaux : 1) messages privés et accusés, 2) annonces, salon et le
// reste, 3) morceaux de photos. Quand la file déborde, on jette d'abord les
// annonces (elles se répètent toutes seules), jamais un privé avant elles.
import 'dart:async';
import 'dart:collection';

/// Vrai pour un morceau de photo, vidéo ou vocal.
bool isBulkFrame(String frame) => frame.startsWith('{"t":"fc"');

/// Vrai pour un message privé ou un accusé (paquet 'dm').
bool isPrivateFrame(String frame) => frame.startsWith('{"t":"dm"');

class LinkQueue {
  LinkQueue(
    this._write, {
    this.onError,
    this.maxHigh = 800,
    this.maxBulk = 200,
    this.maxPrivate = 400,
  });

  /// Écrit un lot de paquets ; le Future se termine quand la liaison a tout
  /// accepté (c'est ce qui fait attendre les paquets suivants).
  final Future<void> Function(List<String> frames) _write;
  final void Function(Object error)? onError;
  final int maxHigh, maxBulk, maxPrivate;

  final Queue<String> _private = Queue();
  final Queue<String> _high = Queue();
  final Queue<String> _bulk = Queue();
  bool _busy = false;

  /// Paquets jetés parce que la file était pleine (les morceaux de photos
  /// perdus sont redemandés plus tard).
  int dropped = 0;

  bool get isEmpty => _private.isEmpty && _high.isEmpty && _bulk.isEmpty;
  bool get busy => _busy;
  int get length => _private.length + _high.length + _bulk.length;

  void push(String frame) {
    final q = isBulkFrame(frame)
        ? _bulk
        : isPrivateFrame(frame)
        ? _private
        : _high;
    q.add(frame);
    final cap = identical(q, _bulk)
        ? maxBulk
        : identical(q, _private)
        ? maxPrivate
        : maxHigh;
    while (q.length > cap) {
      q.removeFirst();
      dropped++;
    }
  }

  void clear() {
    _private.clear();
    _high.clear();
    _bulk.clear();
  }

  /// Le prochain lot : tous les messages en attente d'abord (64 max), sinon
  /// quelques morceaux de photo.
  List<String> _next() {
    final out = <String>[];
    while (_private.isNotEmpty && out.length < 64) {
      out.add(_private.removeFirst());
    }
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
