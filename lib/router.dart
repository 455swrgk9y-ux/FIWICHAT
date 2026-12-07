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

  factory WifiInfo.fromMap(Map<String, dynamic> m) => WifiInfo(
    known: true,
    connected: m['connected'] == true,
    ssid: (m['ssid'] is String && (m['ssid'] as String).isNotEmpty)
        ? m['ssid'] as String
        : null,
    internet: m['internet'] == true,
    stayOnWifi: m['stayOnWifi'] == true,
    gateway: m['gateway'] is String ? m['gateway'] as String : null,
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
      o.gateway == gateway;

  @override
  int get hashCode =>
      Object.hash(known, connected, ssid, internet, stayOnWifi, gateway);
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
