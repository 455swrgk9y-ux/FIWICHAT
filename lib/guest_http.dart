// FIWICHAT - serveur HTTP de la page invité (dart:io pur, testable sans Flutter).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pinenacl/digests.dart';

import 'install_guide.dart';
import 'mesh.dart';

const int kGuestPort = 8080;

class GuestLink implements Link {
  GuestLink(this.n, this.socket);
  final int n;
  final WebSocket socket;
  @override
  String get key => 'web:$n';
  @override
  String get kind => 'invite';
  @override
  void send(String frame) {
    try {
      socket.add(frame);
    } catch (_) {}
  }
}

/// Serveur HTTP de la page invité (séparé pour pouvoir le tester).
///  /            -> la page du chat
///  /nacl.js     -> la bibliothèque de chiffrement
///  /ws          -> la connexion en direct au maillage
///  /fiwichat.apk -> l'appli elle-même, pour l'installer sans internet
///  /installer   -> une page toute simple : un gros bouton + les étapes d'installation
Future<HttpServer> serveGuests(
  MeshNode mesh, {
  required String html,
  required String nacl,
  required String? Function() apkPath,
  InternetAddress? address,
  int port = kGuestPort,
}) async {
  var n = 0;
  // Connexions invité ouvertes (au total et par adresse) : quelqu'un ne peut
  // pas en ouvrir des milliers pour bloquer le téléphone.
  final open = <String, int>{};
  var openTotal = 0;
  final pageCsp = contentSecurityPolicy(html);
  final installerCsp = contentSecurityPolicy(kInstallerPage);
  final http = await HttpServer.bind(
    address ?? InternetAddress.anyIPv4,
    port,
    shared: true,
  );
  http.listen((req) async {
    try {
      // Seulement des adresses en chiffres (192.168.49.1:8080) : un site
      // internet ne peut pas se faire passer pour ce téléphone (« DNS
      // rebinding »).
      if (!hostIsIp(req.headers.value(HttpHeaders.hostHeader))) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      if (req.uri.path == '/ws' && WebSocketTransformer.isUpgradeRequest(req)) {
        // Seule la page FIWICHAT servie par CE téléphone peut se connecter :
        // un autre site ouvert dans le navigateur ne peut pas lire le salon
        // ni écrire à la place de l'invité.
        if (!sameOrigin(
          req.headers.value('origin'),
          req.headers.value(HttpHeaders.hostHeader),
        )) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        final ip = req.connectionInfo?.remoteAddress.address ?? '?';
        if ((open[ip] ?? 0) >= kMaxGuestPerIp || openTotal >= kMaxGuests) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(
          req,
          // Pas de compression : un petit paquet ne peut pas se
          // « décompresser » en un énorme.
          compression: CompressionOptions.compressionOff,
        );
        ws.pingInterval = const Duration(seconds: 30);
        open[ip] = (open[ip] ?? 0) + 1;
        openTotal++;
        final link = GuestLink(n++, ws);
        mesh.addLink(link);
        var gone = false;
        void bye() {
          if (gone) return;
          gone = true;
          openTotal--;
          final left = (open[ip] ?? 1) - 1;
          if (left <= 0) {
            open.remove(ip);
          } else {
            open[ip] = left;
          }
          mesh.removeLink(link.key);
        }

        ws.listen(
          (data) {
            // Seulement du texte, de taille raisonnable.
            if (data is String && data.length <= kMaxFrame) {
              mesh.receive(data, link.key);
            }
          },
          onDone: bye,
          onError: (_) => bye(),
          cancelOnError: true,
        );
        return;
      }
      final res = req.response;
      res.headers.set('Cache-Control', 'no-store');
      // Protections du navigateur : pas de code venu d'ailleurs, pas
      // d'affichage dans un cadre d'un autre site, pas de fuite d'adresse.
      res.headers.set('X-Content-Type-Options', 'nosniff');
      res.headers.set('X-Frame-Options', 'DENY');
      res.headers.set('Referrer-Policy', 'no-referrer');
      res.headers.set('Cross-Origin-Opener-Policy', 'same-origin');
      res.headers.set('Cross-Origin-Resource-Policy', 'same-origin');
      res.headers.set(
        'Permissions-Policy',
        'camera=(self), microphone=(self), geolocation=(self)',
      );
      if (req.uri.path == '/fiwichat.apk') {
        final path = apkPath();
        final file = path == null ? null : File(path);
        if (file == null || !file.existsSync()) {
          res.statusCode = HttpStatus.notFound;
          res.headers.contentType = ContentType.text;
          res.write(
            "L'appli n'est disponible que depuis un téléphone Android.",
          );
        } else {
          res.headers.contentType = ContentType(
            'application',
            'vnd.android.package-archive',
          );
          res.headers.set(
            'Content-Disposition',
            'attachment; filename="fiwichat.apk"',
          );
          res.contentLength = file.lengthSync();
          await res.addStream(file.openRead());
        }
      } else if (req.uri.path == '/installer' ||
          req.uri.path == '/installer/') {
        res.headers.contentType = ContentType.html;
        res.headers.set('Content-Security-Policy', installerCsp);
        res.write(kInstallerPage);
      } else if (req.uri.path == '/nacl.js') {
        res.headers.contentType = ContentType(
          'application',
          'javascript',
          charset: 'utf-8',
        );
        res.write(nacl);
      } else {
        // Toute autre adresse renvoie la page du chat.
        res.headers.contentType = ContentType.html;
        res.headers.set('Content-Security-Policy', pageCsp);
        res.write(html);
      }
      await res.close();
    } catch (_) {}
  }, onError: (_) {});
  return http;
}

/// Connexions invité max (au total, et depuis une même adresse).
const int kMaxGuests = 64;
const int kMaxGuestPerIp = 4;

/// « 192.168.49.1:8080 », « [fe80::1]:8080 », « localhost » : oui.
/// Un nom de site (« exemple.com ») : non.
bool hostIsIp(String? host) {
  if (host == null || host.isEmpty) return true; // vieux navigateurs
  var h = host;
  if (h.startsWith('[')) {
    final end = h.indexOf(']');
    if (end < 0) return false;
    h = h.substring(1, end);
  } else {
    final colon = h.lastIndexOf(':');
    if (colon >= 0) h = h.substring(0, colon);
  }
  return h == 'localhost' || InternetAddress.tryParse(h) != null;
}

/// La connexion vient bien d'une page servie par ce téléphone.
bool sameOrigin(String? origin, String? host) {
  // Pas d'en-tête Origin : ce n'est pas un navigateur (les navigateurs
  // l'envoient toujours pour une connexion en direct).
  if (origin == null) return true;
  if (host == null) return false;
  final o = Uri.tryParse(origin);
  if (o == null || (o.scheme != 'http' && o.scheme != 'https')) return false;
  final want = host.toLowerCase();
  final got = o.hasPort ? '${o.host}:${o.port}' : o.host;
  final gotBracket = o.host.contains(':')
      ? (o.hasPort ? '[${o.host}]:${o.port}' : '[${o.host}]')
      : got;
  return gotBracket.toLowerCase() == want;
}

/// Règles de sécurité du navigateur pour une page : seuls les scripts de
/// CETTE page (repérés par leur empreinte) et /nacl.js peuvent tourner. Un
/// message piégé qui glisserait du code dans la page ne serait pas exécuté.
String contentSecurityPolicy(String page) {
  final hashes = RegExp(r'<script>([\s\S]*?)</script>')
      .allMatches(page)
      .map(
        (m) =>
            "'sha256-${base64Encode(Hash.sha256(Uint8List.fromList(utf8.encode(m[1]!))))}'",
      )
      .join(' ');
  return [
    "default-src 'none'",
    "script-src 'self' $hashes",
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' blob: data:",
    "media-src 'self' blob:",
    "connect-src 'self' ws: wss:",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
  ].join('; ');
}
