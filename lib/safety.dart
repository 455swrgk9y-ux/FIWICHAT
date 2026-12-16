// FIWICHAT - petites règles de sécurité partagées (sans Flutter, testables).
//
// Tout ce qui arrive du réseau est vérifié ici avant d'être utilisé :
//  * identifiants de fichiers (jamais de « ../ » qui sortirait du dossier) ;
//  * types de photos / vidéos / sons (jamais de page web déguisée en photo) ;
//  * pseudos (caractères invisibles et lettres sosies retirés, pour qu'on ne
//    puisse pas se faire passer pour quelqu'un d'autre) ;
//  * dates (un message « venu du futur » est refusé).

/// Un identifiant de fichier : lettres, chiffres, '-', '_' (et '=' de fin).
/// Jamais de '/', de '.' ni de '\' : impossible de sortir du dossier des photos.
final RegExp _fidRe = RegExp(r'^[A-Za-z0-9_-]{1,40}={0,2}$');
bool validFid(Object? fid) =>
    fid is String && fid.length <= 40 && _fidRe.hasMatch(fid);

final RegExp _mimeRe = RegExp(r'^(image|video|audio)/[a-z0-9.+-]{1,30}$');

/// Type de fichier accepté pour une photo / vidéo / message vocal.
/// Refuse tout ce qui pourrait contenir du code (page web, SVG, XML...).
bool validMime(String kind, Object? mime) {
  if (mime is! String || mime.length > 40) return false;
  final m = mime.toLowerCase();
  if (m != mime || !_mimeRe.hasMatch(m)) return false;
  if (m.contains('svg') || m.contains('xml') || m.contains('html')) {
    return false;
  }
  return switch (kind) {
    'photo' => m.startsWith('image/'),
    'video' => m.startsWith('video/'),
    // Certains téléphones enregistrent le son dans un fichier « vidéo ».
    'audio' => m.startsWith('audio/') || m.startsWith('video/'),
    _ => false,
  };
}

/// Caractères invisibles ou qui retournent le texte (U+202E...) : ils servent
/// à fabriquer des pseudos qui ressemblent à ceux des autres.
final RegExp _invisible = RegExp(
  '[\u0000-\u001F\u007F-\u009F\u00AD\u034F\u061C\u115F\u1160\u17B4\u17B5'
  '\u180B-\u180F\u200B-\u200F\u202A-\u202E\u2060-\u206F\u3164\uFE00-\uFE0F'
  '\uFEFF\uFFA0\uFFF0-\uFFFB]',
);
final RegExp _spaces = RegExp(
  r'[\s\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]+',
);

/// Pseudo nettoyé : sans caractères invisibles, espaces simples, 40 max.
String cleanName(String name) {
  var s = name.replaceAll(_invisible, '').replaceAll(_spaces, ' ').trim();
  if (s.length > 40) s = s.substring(0, 40);
  return s;
}

/// Longueur max d'un pseudo (en unités UTF-16, comme le vérifient les autres
/// téléphones et la page invité). Un emoji compte pour 2.
const int kMaxPseudo = 30;

/// Pseudo prêt à être annoncé : nettoyé et coupé à [kMaxPseudo] sans casser
/// un emoji. Avant, un pseudo trop long (ou plein d'emojis) était refusé par
/// tous les autres téléphones : la personne restait invisible.
String pseudoOf(String raw) {
  final s = cleanName(raw);
  final out = StringBuffer();
  for (final r in s.runes) {
    final c = String.fromCharCode(r);
    if (out.length + c.length > kMaxPseudo) break;
    out.write(c);
  }
  return out.toString().trim();
}

/// Texte affiché : on retire seulement les caractères qui retournent le
/// texte ou le cachent (le reste, emojis compris, ne bouge pas).
final RegExp _bidi = RegExp('[\u202A-\u202E\u2066-\u2069\u200E\u200F\u061C]');
String cleanText(String text) => text.replaceAll(_bidi, '');

/// Lettres qui se ressemblent (cyrillique, grec, chiffres...) ramenées à
/// une seule forme : « Аlice » (A cyrillique) = « alice » = « ALICE ».
const Map<String, String> _sosies = {
  'а': 'a',
  'в': 'b',
  'е': 'e',
  'ё': 'e',
  'к': 'k',
  'м': 'm',
  'н': 'h',
  'о': 'o',
  'р': 'p',
  'с': 'c',
  'т': 't',
  'у': 'y',
  'х': 'x',
  'ѕ': 's',
  'і': 'i',
  'ї': 'i',
  'ј': 'j',
  'ԁ': 'd',
  'ɡ': 'g',
  'һ': 'h',
  'ӏ': 'l',
  'α': 'a',
  'β': 'b',
  'ε': 'e',
  'η': 'n',
  'ι': 'i',
  'κ': 'k',
  'ν': 'v',
  'ο': 'o',
  'ρ': 'p',
  'τ': 't',
  'υ': 'u',
  'χ': 'x',
  'γ': 'y',
  'ω': 'w',
  '0': 'o',
  '1': 'l',
  '|': 'l',
  '3': 'e',
  '5': 's',
  '@': 'a',
  '\$': 's',
  'à': 'a',
  'á': 'a',
  'â': 'a',
  'ä': 'a',
  'ã': 'a',
  'å': 'a',
  'ç': 'c',
  'è': 'e',
  'é': 'e',
  'ê': 'e',
  'ë': 'e',
  'ì': 'i',
  'í': 'i',
  'î': 'i',
  'ï': 'i',
  'ñ': 'n',
  'ò': 'o',
  'ó': 'o',
  'ô': 'o',
  'ö': 'o',
  'õ': 'o',
  'ù': 'u',
  'ú': 'u',
  'û': 'u',
  'ü': 'u',
  'ý': 'y',
  'ÿ': 'y',
  'ı': 'i',
};

/// « Squelette » d'un pseudo : deux pseudos qui se ressemblent à l'œil ont le
/// même squelette. Sert à repérer les imitations.
String nameSkeleton(String name) {
  final s = cleanName(name).toLowerCase();
  final b = StringBuffer();
  for (final r in s.runes) {
    final c = String.fromCharCode(r);
    // Lettres « pleine largeur » (ｅ) -> lettres normales.
    if (r >= 0xFF01 && r <= 0xFF5E) {
      final n = String.fromCharCode(r - 0xFEE0).toLowerCase();
      b.write(_sosies[n] ?? n);
      continue;
    }
    if (c == ' ' || c == '_' || c == '-' || c == '.') continue;
    b.write(_sosies[c] ?? c);
  }
  // « rn » ressemble à « m », « vv » à « w ».
  return b.toString().replaceAll('rn', 'm').replaceAll('vv', 'w');
}

/// Marge acceptée pour l'horloge d'un téléphone qui avance.
const Duration kMaxFuture = Duration(hours: 24);

/// Message daté du futur (plus d'un jour d'avance) : refusé. Sinon il
/// resterait « récent » pour toujours et pourrait être rejoué sans fin.
bool tooNew(int ts, [DateTime? now]) =>
    ts - (now ?? DateTime.now()).millisecondsSinceEpoch >
    kMaxFuture.inMilliseconds;
