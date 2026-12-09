// FIWICHAT - serveur HTTP de la page invité (dart:io pur, testable sans Flutter).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pinenacl/digests.dart';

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

/// Page d'installation, pensée pour quelqu'un qui n'y connaît rien.
const kInstallerPage = r"""<!doctype html>
<html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Installer FIWICHAT</title>
<style>
:root{--brand:#0E7C66;--bg:#f4f7f6;--card:#fff;--txt:#1b2421;--muted:#55635e}
@media (prefers-color-scheme:dark){:root{--bg:#101614;--card:#1a2320;--txt:#e8efec;--muted:#9fb0aa}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--txt);font:18px/1.45 system-ui,sans-serif}
main{max-width:520px;margin:0 auto;padding:20px 16px 40px}
h1{font-size:26px;margin:8px 0 4px;color:var(--brand)}p.sub{margin:0 0 20px;color:var(--muted)}
a.big{display:block;text-align:center;background:var(--brand);color:#fff;text-decoration:none;font-weight:700;font-size:22px;padding:20px;border-radius:16px;margin:0 0 24px}
ol{list-style:none;padding:0;margin:0;counter-reset:s}
li{background:var(--card);border-radius:14px;padding:14px 14px 14px 58px;margin:0 0 12px;position:relative;counter-increment:s}
li:before{content:counter(s);position:absolute;left:14px;top:14px;width:32px;height:32px;border-radius:50%;background:var(--brand);color:#fff;font-weight:700;display:flex;align-items:center;justify-content:center}
b.q{white-space:nowrap}.ios{display:none;background:var(--card);border-radius:14px;padding:14px}
</style></head><body><main>
<h1>Installer FIWICHAT</h1>
<p class="sub">Le chat qui marche sans internet. L'appli vient directement du téléphone d'à côté.</p>
<div id="android">
<a class="big" href="/fiwichat.apk" download="fiwichat.apk">⬇ Télécharger FIWICHAT</a>
<ol>
<li>Appuie sur le gros bouton vert. Si le téléphone demande, appuie sur <b class="q">« Télécharger quand même »</b>.</li>
<li>Quand c'est fini, appuie sur <b class="q">« Ouvrir »</b> (ou ouvre <b>fiwichat.apk</b> dans <b>Fichiers › Téléchargements</b>).</li>
<li>Si Android bloque : appuie sur <b class="q">« Paramètres »</b>, active <b class="q">« Autoriser cette source »</b>, puis reviens en arrière.</li>
<li>Appuie sur <b class="q">« Installer »</b>. Si <b>Play Protect</b> s'affiche : <b class="q">« Plus de détails »</b> puis <b class="q">« Installer quand même »</b>.</li>
<li>Ouvre FIWICHAT, choisis un pseudo et appuie sur <b class="q">« Autoriser »</b> partout.</li>
</ol>
<p class="sub" style="margin-top:16px">Ensuite, toi aussi tu pourras la donner à d'autres avec le bouton « Partager FIWICHAT ».</p>
</div>
<div class="ios" id="ios">Sur iPhone, l'appli ne s'installe pas comme ça. Mais tu peux discuter tout de suite : <a href="/">ouvrir le chat</a>.</div>
</main><script>
if(/iPhone|iPad|iPod/.test(navigator.userAgent)){document.getElementById('android').style.display='none';document.getElementById('ios').style.display='block'}
</script></body></html>""";
