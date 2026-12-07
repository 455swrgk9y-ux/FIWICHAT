// FIWICHAT - utiliser un routeur Wi-Fi (sans internet) pour aller plus loin.
//
// Tous les téléphones se connectent au Wi-Fi du même routeur : FIWICHAT les
// trouve tout seul (voir transport_lan.dart). Ce fichier sait :
//  * lire le Wi-Fi du téléphone (nom, internet ou pas, adresse du routeur) ;
//  * garder le nom et le mot de passe du Wi-Fi pour fabriquer un QR code
//    que les autres scannent avec l'appareil photo pour s'y connecter ;
//  * deviner quand le routeur bloque les échanges entre téléphones.
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _channel = MethodChannel('fiwichat/wifi');

class WifiInfo {
  const WifiInfo({
    this.known = false,
    this.connected = false,
    this.ssid,
    this.internet = false,
    this.stayOnWifi = false,
    this.gateway,
    this.rssi,
    this.ip,
    this.prefix,
  });

  /// false quand on n'a pas pu interroger le téléphone (tests, iPhone).
  final bool known;

  /// Connecté à un Wi-Fi (box, routeur, partage de connexion).
  final bool connected;

  /// Nom du Wi-Fi (null si Android ne le donne pas, ex. localisation coupée).
  final String? ssid;

  /// Ce Wi-Fi donne accès à internet.
  final bool internet;

  /// FIWICHAT reste sur ce Wi-Fi même si les données mobiles sont allumées.
  final bool stayOnWifi;

  /// Adresse du routeur (pour ouvrir sa page de réglages).
  final String? gateway;

  /// Force du signal Wi-Fi en dBm (de -30 = excellent à -90 = presque rien).
  final int? rssi;

  /// Mon adresse sur ce Wi-Fi, et la taille du réseau (24 = 254 adresses).
  final String? ip;
  final int? prefix;

  /// Qualité du signal, en mots simples (null si inconnue).
  String? get signalLabel => signalQuality(rssi);

  factory WifiInfo.fromMap(Map<String, dynamic> m) => WifiInfo(
    known: true,
    connected: m['connected'] == true,
    ssid: (m['ssid'] is String && (m['ssid'] as String).isNotEmpty)
        ? m['ssid'] as String
        : null,
    internet: m['internet'] == true,
    stayOnWifi: m['stayOnWifi'] == true,
    gateway: m['gateway'] is String ? m['gateway'] as String : null,
    rssi: m['rssi'] is int ? m['rssi'] as int : null,
    ip: m['ip'] is String ? m['ip'] as String : null,
    prefix: m['prefix'] is int ? m['prefix'] as int : null,
  );

  static Future<WifiInfo> read() async {
    try {
      final m = await _channel.invokeMapMethod<String, dynamic>('wifiInfo');
      return m == null ? const WifiInfo() : WifiInfo.fromMap(m);
    } catch (_) {
      return const WifiInfo();
    }
  }

  @override
  bool operator ==(Object o) =>
      o is WifiInfo &&
      o.known == known &&
      o.connected == connected &&
      o.ssid == ssid &&
      o.internet == internet &&
      o.stayOnWifi == stayOnWifi &&
      o.gateway == gateway &&
      o.rssi == rssi &&
      o.ip == ip &&
      o.prefix == prefix;

  @override
  int get hashCode =>
      Object.hash(
        known,
        connected,
        ssid,
        internet,
        stayOnWifi,
        gateway,
        rssi,
        ip,
        prefix,
      );
}

/// Qualité du signal Wi-Fi en mots simples.
String? signalQuality(int? rssi) {
  if (rssi == null) return null;
  if (rssi >= -55) return 'Excellent';
  if (rssi >= -67) return 'Bon';
  if (rssi >= -75) return 'Moyen';
  return 'Faible';
}

/// Enregistre le Wi-Fi du routeur dans le téléphone pour qu'il s'y connecte
/// tout seul dès qu'il est à portée. Réponse : "dialog", "suggested" ou "error".
Future<String> rememberWifi(String ssid, String password) async {
  try {
    return await _channel.invokeMethod<String>('rememberWifi', {
          'ssid': ssid,
          'password': password,
        }) ??
        'error';
  } catch (_) {
    return 'error';
  }
}

/// Texte d'un QR code « Wi-Fi » : l'appareil photo d'Android et d'iPhone
/// propose alors de se connecter tout seul.
String wifiQrData(String ssid, String password) {
  String esc(String s) =>
      s.replaceAllMapped(RegExp(r'([\\;,:"])'), (m) => '\\${m[1]}');
  if (password.isEmpty) return 'WIFI:T:nopass;S:${esc(ssid)};;';
  return 'WIFI:T:WPA;S:${esc(ssid)};P:${esc(password)};;';
}

/// Le Wi-Fi du routeur enregistré sur ce téléphone (pour le QR code).
class SavedRouter {
  const SavedRouter(this.ssid, this.password);
  final String ssid, password;

  static const _kSsid = 'router_ssid', _kPass = 'router_pass';

  static Future<SavedRouter?> load() async {
    final p = await SharedPreferences.getInstance();
    final s = p.getString(_kSsid);
    if (s == null || s.isEmpty) return null;
    return SavedRouter(s, p.getString(_kPass) ?? '');
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kSsid, ssid);
    await p.setString(_kPass, password);
  }

  static Future<void> clear() async {
    final p = await SharedPreferences.getInstance();
    await p.remove(_kSsid);
    await p.remove(_kPass);
  }
}

/// Faut-il prévenir que le routeur bloque peut-être les échanges ?
///
/// Oui quand ce téléphone est sur un Wi-Fi depuis au moins 45 s, n'y trouve
/// aucun téléphone FIWICHAT, alors que quelqu'un est bien là par Bluetooth
/// (donc tout près, et sans doute sur le même Wi-Fi).
bool isolationSuspected({
  required DateTime? aloneOnWifiSince,
  required int nearbyPhones,
  DateTime? now,
}) {
  if (aloneOnWifiSince == null || nearbyPhones == 0) return false;
  final t = now ?? DateTime.now();
  return t.difference(aloneOnWifiSince) >= const Duration(seconds: 45);
}
