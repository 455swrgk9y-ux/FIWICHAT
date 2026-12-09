// FIWICHAT - recherche Bluetooth par moments (économie de batterie).
//
// Chercher les téléphones autour (scan Bluetooth) est ce qui use le plus la
// batterie. Quand le téléphone a déjà assez de voisins solides (4 liaisons,
// Bluetooth ou Wi-Fi), il ne cherche plus que 30 s toutes les 3 min ; il
// reste visible (les nouveaux venus le trouvent et l'appellent). Dès qu'une
// liaison tombe, il recherche en continu.
import 'mesh.dart' show kTrimAbove;

enum ScanAction { none, start, stop }

class ScanDuty {
  ScanDuty({
    this.stableFor = const Duration(seconds: 60),
    this.window = const Duration(seconds: 30),
    this.rest = const Duration(minutes: 3),
  });

  final Duration stableFor, window, rest;
  bool discovering = false;
  DateTime? _enoughSince, _startedAt, _stoppedAt;

  /// Temps total passé à chercher (pour l'écran Connexions et les tests).
  Duration scanTime = Duration.zero;

  ScanAction decide(DateTime now, int links) {
    if (links < kTrimAbove) {
      _enoughSince = null;
      return discovering ? ScanAction.none : _start(now);
    }
    _enoughSince ??= now;
    if (discovering) {
      final stable = now.difference(_enoughSince!) >= stableFor;
      final windowDone =
          _startedAt == null || now.difference(_startedAt!) >= window;
      return stable && windowDone ? _stop(now) : ScanAction.none;
    }
    final since = _stoppedAt;
    return since == null || now.difference(since) >= rest
        ? _start(now)
        : ScanAction.none;
  }

  ScanAction _start(DateTime now) {
    discovering = true;
    _startedAt = now;
    return ScanAction.start;
  }

  ScanAction _stop(DateTime now) {
    discovering = false;
    if (_startedAt != null) scanTime += now.difference(_startedAt!);
    _stoppedAt = now;
    return ScanAction.stop;
  }
}
