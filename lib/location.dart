// FIWICHAT - envoyer sa position, sans internet.
//
// Le GPS capte les satellites directement : pas besoin d'internet ni de
// réseau mobile. La position voyage comme une simple ligne de texte à la fin
// du message ("📍 48.85661, 2.35222 · ±12 m"). Elle profite donc de tout ce
// qui protège déjà les messages : signature dans le salon, double chiffrement
// et taille cachée en privé, mot de passe dans un salon secret. Et un
// téléphone qui a une ancienne version de FIWICHAT (ou la page invité) voit
// quand même une ligne lisible, au lieu d'un message rejeté.
import 'dart:math';

/// Le petit symbole qui ouvre la ligne de position.
const String kGeoPin = '\u{1F4CD}';

/// Une position GPS.
class GeoPoint {
  const GeoPoint(this.lat, this.lon, {this.accuracy, this.ageMinutes});

  final double lat, lon;

  /// Précision en mètres (rayon), si connue.
  final int? accuracy;

  /// Âge de la position au moment de l'envoi (minutes), si elle n'était pas fraîche.
  final int? ageMinutes;

  bool get valid =>
      lat.isFinite &&
      lon.isFinite &&
      lat.abs() <= 90 &&
      lon.abs() <= 180 &&
      !(lat == 0 && lon == 0);

  @override
  bool operator ==(Object other) =>
      other is GeoPoint &&
      other.lat == lat &&
      other.lon == lon &&
      other.accuracy == accuracy &&
      other.ageMinutes == ageMinutes;

  @override
  int get hashCode => Object.hash(lat, lon, accuracy, ageMinutes);

  @override
  String toString() => geoLine(this);
}

/// La ligne de texte qui porte une position (5 décimales = environ 1 m).
String geoLine(GeoPoint p) {
  final b = StringBuffer(
    '$kGeoPin ${p.lat.toStringAsFixed(5)}, ${p.lon.toStringAsFixed(5)}',
  );
  if (p.accuracy != null) b.write(' · ±${p.accuracy!.clamp(1, 99999)} m');
  if (p.ageMinutes != null && p.ageMinutes! > 0) {
    b.write(' · il y a ${p.ageMinutes!.clamp(1, 9999)} min');
  }
  return b.toString();
}

final _geoRe = RegExp(
  r'^\u{1F4CD} (-?\d{1,2}\.\d{1,7}), (-?\d{1,3}\.\d{1,7})'
  r'(?: · ±(\d{1,5}) m)?(?: · il y a (\d{1,4}) min)?$',
  unicode: true,
);

/// Sépare un message en (texte, position) : la position est la dernière ligne.
(String, GeoPoint?) splitGeo(String text) {
  final cut = text.lastIndexOf('\n');
  final last = (cut < 0 ? text : text.substring(cut + 1)).trim();
  final m = _geoRe.firstMatch(last);
  if (m == null) return (text, null);
  final p = GeoPoint(
    double.parse(m[1]!),
    double.parse(m[2]!),
    accuracy: m[3] == null ? null : int.parse(m[3]!),
    ageMinutes: m[4] == null ? null : int.parse(m[4]!),
  );
  if (!p.valid) return (text, null);
  return (cut < 0 ? '' : text.substring(0, cut).trimRight(), p);
}

/// Ajoute la position à la fin d'un texte (légende raccourcie si besoin).
String withGeo(String caption, GeoPoint p, {int maxLength = 2000}) {
  final line = geoLine(p);
  var c = caption.trim();
  final room = maxLength - line.length - 1;
  if (c.length > room) c = c.substring(0, max(0, room)).trimRight();
  return c.isEmpty ? line : '$c\n$line';
}

/// Texte court pour une notification ou la liste des conversations.
String previewText(String text) {
  final (rest, p) = splitGeo(text);
  if (p == null) return text;
  return rest.isEmpty ? '$kGeoPin Position' : '$rest · $kGeoPin Position';
}

const double _earth = 6371000; // rayon moyen de la Terre (m)
double _rad(double d) => d * pi / 180;

/// Distance à vol d'oiseau, en mètres.
double distanceM(GeoPoint a, GeoPoint b) {
  final dLat = _rad(b.lat - a.lat), dLon = _rad(b.lon - a.lon);
  final h =
      pow(sin(dLat / 2), 2) +
      cos(_rad(a.lat)) * cos(_rad(b.lat)) * pow(sin(dLon / 2), 2);
  return 2 * _earth * asin(min(1, sqrt(h)));
}

/// Direction de a vers b, en degrés depuis le nord (0 à 360).
double bearingDeg(GeoPoint a, GeoPoint b) {
  final y = sin(_rad(b.lon - a.lon)) * cos(_rad(b.lat));
  final x =
      cos(_rad(a.lat)) * sin(_rad(b.lat)) -
      sin(_rad(a.lat)) * cos(_rad(b.lat)) * cos(_rad(b.lon - a.lon));
  return (atan2(y, x) * 180 / pi + 360) % 360;
}

/// "nord", "nord-est", ... pour une direction en degrés.
String compassWord(double deg) {
  const w = [
    'nord',
    'nord-est',
    'est',
    'sud-est',
    'sud',
    'sud-ouest',
    'ouest',
    'nord-ouest',
  ];
  return w[(((deg % 360) + 22.5) ~/ 45) % 8];
}

/// "350 m", "2,4 km", "18 km".
String formatDistance(double m) {
  if (m < 1000) {
    final r = m < 100 ? (m / 5).round() * 5 : (m / 10).round() * 10;
    return '${max(r, 0)} m';
  }
  final km = m / 1000;
  if (km < 10) return '${km.toStringAsFixed(1).replaceAll('.', ',')} km';
  return '${km.round()} km';
}

/// "à 350 m vers le nord-est" (de [me] vers [there]).
String distanceText(GeoPoint me, GeoPoint there) {
  final d = distanceM(me, there);
  if (d < 15) return 'juste ici, à côté de toi';
  return 'à ${formatDistance(d)} vers le ${compassWord(bearingDeg(me, there))}';
}

/// Lien que les applis de carte installées savent ouvrir (même hors ligne :
/// Organic Maps, OsmAnd, Google Maps avec une carte téléchargée...).
String geoUri(GeoPoint p, {String label = 'Position'}) {
  final ll = '${p.lat.toStringAsFixed(6)},${p.lon.toStringAsFixed(6)}';
  final l = label.replaceAll(RegExp(r'[()\n\r]'), ' ').trim();
  return 'geo:$ll?q=$ll(${Uri.encodeComponent(l.isEmpty ? 'Position' : l)})';
}

/// Une position lue par le GPS : point + âge.
class Fix {
  const Fix(this.point, this.age);
  final GeoPoint point;
  final Duration age;
  int get accuracy => point.accuracy ?? 9999;

  /// Assez bonne pour être envoyée sans attendre.
  bool get good => accuracy <= 25 && age < const Duration(minutes: 1);

  /// La position à envoyer (avec son âge si elle n'est plus fraîche).
  GeoPoint get toSend => GeoPoint(
    point.lat,
    point.lon,
    accuracy: point.accuracy,
    ageMinutes: age >= const Duration(minutes: 2) ? age.inMinutes : null,
  );

  static Fix? fromList(List<Object?>? l) {
    if (l == null || l.length < 4) return null;
    final v = [for (final x in l) x is num ? x.toDouble() : double.nan];
    final acc = v[2].isFinite ? v[2].round() : null;
    final p = GeoPoint(
      v[0],
      v[1],
      accuracy: acc == null || acc >= 9999 ? null : max(1, acc),
    );
    if (!p.valid || !v[3].isFinite) return null;
    return Fix(p, Duration(milliseconds: max(0, v[3].round())));
  }
}
