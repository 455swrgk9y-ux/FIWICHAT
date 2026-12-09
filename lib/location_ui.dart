// FIWICHAT - écrans de la position : envoyer, afficher, rejoindre.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'gps.dart';
import 'location.dart';
import 'radios.dart';

const _channel = MethodChannel('fiwichat/wifi');

/// Réglage : joindre ma position aux photos, vidéos et vocaux.
const String kGeoAttachPref = 'geo_attach';

Future<bool> askLocationPermission() async {
  if (!Platform.isAndroid) return true;
  try {
    final s = await Permission.locationWhenInUse.request();
    return s.isGranted;
  } catch (_) {
    return true;
  }
}

/// Ouvre la position dans une appli de carte installée (false s'il n'y en a pas).
Future<bool> openInMaps(GeoPoint p, String label) async {
  try {
    return await _channel.invokeMethod<bool>('openUrl', {
          'url': geoUri(p, label: label),
        }) ??
        false;
  } catch (_) {
    return false;
  }
}

String _ago(Duration d) {
  if (d.inMinutes < 2) return 'à l\'instant';
  if (d.inMinutes < 60) return 'il y a ${d.inMinutes} min';
  return 'il y a ${d.inHours} h';
}

/// Fenêtre "Envoyer ma position" : cherche le GPS et montre la précision.
/// Renvoie la position choisie, ou null.
Future<GeoPoint?> showSendLocation(
  BuildContext context, {
  bool public = false,
}) => showModalBottomSheet<GeoPoint>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (_) => SendLocationSheet(public: public),
);

class SendLocationSheet extends StatefulWidget {
  const SendLocationSheet({super.key, this.public = false});

  /// Salon général : tout le monde la verra (on le dit clairement).
  final bool public;

  @override
  State<SendLocationSheet> createState() => _SendLocationSheetState();
}

class _SendLocationSheetState extends State<SendLocationSheet> {
  final _gps = GpsReader();
  StreamSubscription<Fix?>? _sub;
  Fix? _fix;
  bool _starting = true, _on = true;
  final _since = DateTime.now();
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _begin();
  }

  Future<void> _begin() async {
    await askLocationPermission();
    _sub = _gps.fixes.listen((f) {
      if (mounted) setState(() => _fix = f);
    });
    final ok = await _gps.start();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!mounted) return;
      // La localisation peut être rallumée pendant qu'on attend.
      if (!_on) {
        final r = await RadioStatus.read();
        if (r.known && r.locationOn) {
          await _gps.start();
          _on = true;
        }
      }
      if (mounted) setState(() {});
    });
    if (mounted) {
      setState(() {
        _starting = false;
        _on = ok;
      });
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _sub?.cancel();
    _gps.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final f = _fix;
    final waited = DateTime.now().difference(_since);
    final Widget status;
    if (!_starting && !_on && f == null) {
      status = Column(
        children: [
          Icon(Icons.location_off_outlined, size: 48, color: scheme.error),
          const SizedBox(height: 8),
          const Text(
            'La localisation de ton téléphone est éteinte.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 16),
          ),
          const SizedBox(height: 8),
          FilledButton.tonalIcon(
            onPressed: () => openRadioSettings('location'),
            icon: const Icon(Icons.location_on_outlined),
            label: const Text('Allumer la localisation'),
          ),
        ],
      );
    } else if (f == null) {
      status = Column(
        children: [
          const SizedBox(
            width: 40,
            height: 40,
            child: CircularProgressIndicator(),
          ),
          const SizedBox(height: 12),
          const Text(
            'Recherche de ta position…',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            waited.inSeconds < 15
                ? 'Le GPS marche sans internet : il capte les satellites.'
                : 'La première fois, ça peut prendre une minute. '
                      'Dehors ou près d\'une fenêtre, c\'est bien plus rapide.',
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
        ],
      );
    } else {
      final acc = f.accuracy;
      final (color, word) = acc <= 25
          ? (Colors.green.shade700, 'précise')
          : acc <= 100
          ? (Colors.orange.shade800, 'assez précise')
          : (scheme.error, 'peu précise');
      status = Column(
        children: [
          Icon(Icons.my_location, size: 44, color: color),
          const SizedBox(height: 8),
          Text(
            acc >= 9999 ? 'Position trouvée' : 'Position $word : ±$acc m',
            key: const Key('geo-accuracy'),
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
          if (f.age >= const Duration(minutes: 2))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Dernière position connue, ${_ago(f.age)}. '
                'Attends un peu pour une position fraîche.',
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            )
          else if (acc > 25)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Elle s\'affine toute seule. Dehors, c\'est plus précis.',
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ),
          const SizedBox(height: 4),
          Text(
            '${f.point.lat.toStringAsFixed(5)}, ${f.point.lon.toStringAsFixed(5)}',
            style: TextStyle(
              fontFamily: 'monospace',
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    }
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Envoyer ma position',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 16),
            status,
            const SizedBox(height: 16),
            Text(
              widget.public
                  ? 'Salon général : tout le monde ici verra ta position.'
                  : 'Chiffrée comme tes messages : les relais ne la voient pas.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Annuler'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('geo-send'),
                    onPressed: f == null
                        ? null
                        : () => Navigator.pop(context, f.toSend),
                    icon: const Icon(Icons.send),
                    label: const Text('Envoyer'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// La carte affichée dans la conversation pour une position reçue ou envoyée.
class LocationCard extends StatelessWidget {
  const LocationCard({
    super.key,
    required this.point,
    required this.who,
    required this.mine,
    required this.sent,
  });

  final GeoPoint point;
  final String who;
  final bool mine;
  final DateTime sent;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final me = MyPosition.last;
    final label = mine ? 'Ma position' : 'Position de $who';
    final details = <String>[
      if (point.accuracy != null) 'précision ±${point.accuracy} m',
      if (point.ageMinutes != null)
        'relevée ${point.ageMinutes} min avant l\'envoi',
    ];
    return Container(
      key: const Key('geo-card'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.location_on, color: scheme.error, size: 28),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                    if (!mine && me != null)
                      Text(
                        distanceText(me, point),
                        key: const Key('geo-distance'),
                        style: TextStyle(color: scheme.primary),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${point.lat.toStringAsFixed(5)}, ${point.lon.toStringAsFixed(5)}',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (details.isNotEmpty)
            Text(
              details.join(' · '),
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (!mine)
                FilledButton.tonalIcon(
                  key: const Key('geo-find'),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) =>
                          FindScreen(point: point, who: who, sent: sent),
                    ),
                  ),
                  icon: const Icon(Icons.explore_outlined),
                  label: const Text('Y aller'),
                ),
              OutlinedButton.icon(
                onPressed: () async {
                  final ok = await openInMaps(point, label);
                  if (!ok && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Aucune appli de carte installée. '
                          '« Y aller » marche sans carte ni internet.',
                        ),
                      ),
                    );
                  }
                },
                icon: const Icon(Icons.map_outlined),
                label: const Text('Carte'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// "Y aller" : une flèche qui montre la direction et la distance, sans
/// carte ni internet (GPS + boussole du téléphone).
class FindScreen extends StatefulWidget {
  const FindScreen({
    super.key,
    required this.point,
    required this.who,
    required this.sent,
  });

  final GeoPoint point;
  final String who;
  final DateTime sent;

  @override
  State<FindScreen> createState() => _FindScreenState();
}

class _FindScreenState extends State<FindScreen> {
  final _gps = GpsReader();
  final _compass = Compass();
  StreamSubscription<Fix?>? _sub;
  Fix? _fix;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _begin();
  }

  Future<void> _begin() async {
    await askLocationPermission();
    _sub = _gps.fixes.listen((f) {
      if (mounted) setState(() => _fix = f);
    });
    await _gps.start();
    _compass.onChange = () {
      if (mounted) setState(() {});
    };
    await _compass.start();
    if (mounted) setState(() => _ready = true);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _gps.dispose();
    _compass.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final f = _fix;
    final target = widget.point;
    final hh =
        '${widget.sent.hour.toString().padLeft(2, '0')}:${widget.sent.minute.toString().padLeft(2, '0')}';
    Widget body;
    if (f == null) {
      body = Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(
            _ready
                ? 'Recherche de ta position…\nDehors, c\'est plus rapide.'
                : 'Démarrage du GPS…',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 17),
          ),
        ],
      );
    } else {
      final d = distanceM(f.point, target);
      final bearing = bearingDeg(f.point, target);
      final heading = _compass.heading;
      final margin =
          max(15, f.accuracy.clamp(0, 200)) +
          (target.accuracy ?? 0).clamp(0, 200);
      final arrived = d <= margin;
      final turn = (bearing - (heading ?? 0)) * pi / 180;
      body = Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (arrived)
            Icon(Icons.where_to_vote, size: 160, color: Colors.green.shade700)
          else
            Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: 240,
                  height: 240,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: scheme.outlineVariant, width: 2),
                  ),
                ),
                // Le nord, quand la boussole marche.
                if (heading != null)
                  Transform.rotate(
                    angle: -heading * pi / 180,
                    child: SizedBox(
                      width: 240,
                      height: 240,
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: Text(
                          'N',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: scheme.error,
                            fontSize: 18,
                          ),
                        ),
                      ),
                    ),
                  ),
                Transform.rotate(
                  key: const Key('geo-arrow'),
                  angle: turn,
                  child: Icon(
                    Icons.navigation,
                    size: 170,
                    color: scheme.primary,
                  ),
                ),
              ],
            ),
          const SizedBox(height: 20),
          Text(
            arrived ? 'Tu y es !' : formatDistance(d),
            key: const Key('geo-find-distance'),
            style: const TextStyle(fontSize: 44, fontWeight: FontWeight.bold),
          ),
          if (!arrived)
            Text(
              'vers le ${compassWord(bearing)}',
              style: const TextStyle(fontSize: 20),
            ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              heading == null
                  ? 'Pas de boussole sur ce téléphone : la flèche suppose que '
                        'le haut de l\'écran pointe vers le nord.'
                  : 'Tiens le téléphone à plat, le haut devant toi. '
                        'Si la flèche hésite, fais un grand 8 avec le téléphone.',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Ta précision : ±${f.accuracy >= 9999 ? '?' : f.accuracy} m',
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text('Rejoindre ${widget.who}')),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                'Position envoyée à $hh. Si la personne a bougé, '
                'demande-lui de la renvoyer.',
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ),
            Expanded(child: Center(child: body)),
            Padding(
              padding: const EdgeInsets.all(16),
              child: OutlinedButton.icon(
                onPressed: () => openInMaps(target, widget.who),
                icon: const Icon(Icons.map_outlined),
                label: const Text('Ouvrir dans une appli de carte'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
