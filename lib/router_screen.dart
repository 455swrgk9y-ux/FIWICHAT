// FIWICHAT - écran « Utiliser un routeur Wi-Fi » : état en direct, QR code du
// Wi-Fi pour faire venir les autres, guide simple et idées pour aller plus loin.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'guest_http.dart';
import 'main.dart';
import 'radios.dart';
import 'router.dart';

const _channel = MethodChannel('fiwichat/wifi');

Future<void> _openUrl(String url) async {
  try {
    await _channel.invokeMethod('openUrl', {'url': url});
  } catch (_) {}
}

void openRouterScreen(BuildContext context, AppServices services) {
  Navigator.of(
    context,
  ).push(MaterialPageRoute(builder: (_) => RouterScreen(services: services)));
}

class RouterScreen extends StatefulWidget {
  const RouterScreen({super.key, required this.services});
  final AppServices services;

  @override
  State<RouterScreen> createState() => _RouterScreenState();
}

class _RouterScreenState extends State<RouterScreen> {
  Timer? _timer;
  SavedRouter? _saved;
  bool _loaded = false;

  AppServices get s => widget.services;

  @override
  void initState() {
    super.initState();
    SavedRouter.load().then((r) {
      if (mounted) setState(() => (_saved = r, _loaded = true));
    });
    _refresh();
    // L'écran se met à jour tout seul (téléphones trouvés, Wi-Fi…).
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
  }

  Future<void> _refresh() async {
    final w = await WifiInfo.read();
    if (!mounted) return;
    s.wifi.value = w;
    setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _editWifi() async {
    final r = await showDialog<SavedRouter>(
      context: context,
      builder: (_) => _WifiDialog(
        ssid: _saved?.ssid ?? s.wifi.value.ssid ?? '',
        password: _saved?.password ?? '',
      ),
    );
    if (r == null) return;
    await r.save();
    if (mounted) setState(() => _saved = r);
  }

  @override
  Widget build(BuildContext context) {
    final w = s.wifi.value;
    final scheme = Theme.of(context).colorScheme;
    final ips = s.lan.routerAddresses;
    // Sur un iPhone ou dans les tests, on se fie aux adresses du téléphone.
    final onWifi = w.known ? w.connected : ips.isNotEmpty;
    return Scaffold(
      appBar: AppBar(title: const Text('Utiliser un routeur Wi-Fi')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
        children: [
          const Text(
            'Un routeur Wi-Fi (une box, même sans internet) relie tous les '
            'téléphones connectés à son Wi-Fi : environ 30 à 50 m dans une maison, '
            'et plus en plein air. FIWICHAT les trouve tout seul, et le Bluetooth '
            'continue en plus pour ceux qui sont trop loin du routeur.',
            style: TextStyle(fontSize: 16, height: 1.35),
          ),
          const SizedBox(height: 16),
          _statusCard(context, w, onWifi),
          const SizedBox(height: 12),
          _qrCard(context),
          if (onWifi && ips.isNotEmpty) ...[
            const SizedBox(height: 12),
            _guestCard(context, ips.first),
          ],
          const SizedBox(height: 20),
          const _Title('En 4 étapes'),
          const _Step(
            1,
            'Branche le routeur sur une prise (ou une batterie). Pas besoin d\'internet ni de câble.',
          ),
          const _Step(
            2,
            'Connecte chaque téléphone à son Wi-Fi. Le plus simple : montre-leur le QR code ci-dessus.',
          ),
          const _Step(
            3,
            'Si le téléphone dit « Ce réseau n\'a pas accès à internet », choisis « Rester connecté » '
            '(ou « Oui », « Garder »). Coche « Ne plus demander » si c\'est proposé.',
          ),
          const _Step(
            4,
            'Ouvre FIWICHAT : les autres apparaissent tout seuls en quelques secondes.',
          ),
          const SizedBox(height: 8),
          Card(
            child: ExpansionTile(
              key: const Key('router-help'),
              initiallyExpanded: s.routerAlert.value,
              leading: Icon(Icons.help_outline, color: scheme.primary),
              title: const Text(
                'Si les téléphones ne se voient pas',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const _Tip(
                  'Vérifie que tout le monde est sur le même Wi-Fi (même nom). '
                  'Le Wi-Fi « invité » de certaines box bloque les échanges : prends le Wi-Fi principal.',
                ),
                const _Tip(
                  'Dans les réglages du routeur, désactive l\'option « Isolation des clients » '
                  '(aussi appelée « AP isolation », « Isolement des appareils » ou « Client isolation »). '
                  'Elle empêche les téléphones de se parler entre eux.',
                ),
                const _Tip(
                  'Samsung et quelques autres : désactive « Passer aux données mobiles » / '
                  '« Wi-Fi intelligent » dans les réglages Wi-Fi, sinon le téléphone quitte '
                  'le Wi-Fi sans internet.',
                ),
                const _Tip(
                  'Garde FIWICHAT ouvert ou en arrière-plan (ne le ferme pas complètement).',
                ),
                if (w.gateway != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    'La page du routeur est à l\'adresse http://${w.gateway} '
                    '(identifiants souvent écrits sous le routeur).',
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () => _openUrl('http://${w.gateway}'),
                    icon: const Icon(Icons.router_outlined),
                    label: const Text('Ouvrir la page du routeur'),
                  ),
                ],
                const SizedBox(height: 8),
                TextButton.icon(
                  onPressed: () => showDialog(
                    context: context,
                    builder: (_) => ManualConnectDialog(services: s),
                  ),
                  icon: const Icon(Icons.link),
                  label: const Text('Dernier recours : relier à la main'),
                ),
              ],
            ),
          ),
          Card(
            child: ExpansionTile(
              key: const Key('router-ideas'),
              leading: Icon(Icons.lightbulb_outline, color: scheme.primary),
              title: const Text(
                'Idées pour aller encore plus loin',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                _Tip(
                  'Répéteur Wi-Fi (15 à 30 €) : il se branche sur une prise à mi-chemin et '
                  'répète le Wi-Fi du routeur, sous le même nom.',
                ),
                _Tip(
                  'Wi-Fi « mesh » (2 ou 3 bornes qui se relaient) : le plus simple pour '
                  'couvrir une grande maison ou plusieurs bâtiments. Marche sans internet.',
                ),
                _Tip(
                  'Vieux routeur en « mode point d\'accès » : relié au premier par un câble '
                  'réseau, avec le même nom et le même mot de passe Wi-Fi.',
                ),
                _Tip(
                  'Plusieurs routeurs reliés par câble, même avec des réseaux différents : '
                  'FIWICHAT les traverse, car chaque téléphone présente ses voisins aux autres.',
                ),
                _Tip(
                  'Borne d\'extérieur (« outdoor ») : jusqu\'à 100 à 300 m dehors. Deux bornes '
                  'en « pont » (point à point) peuvent relier deux lieux à plusieurs kilomètres.',
                ),
                _Tip(
                  'Routeur de voyage sur batterie (petit routeur 4G/Wi-Fi) : un Wi-Fi qu\'on '
                  'emporte partout, sans prise, même sans carte SIM.',
                ),
                _Tip(
                  'Un vieux téléphone laissé branché avec FIWICHAT ouvert, au milieu du groupe : '
                  'il relaie tout seul les messages entre le Wi-Fi et le Bluetooth.',
                ),
                _Tip(
                  'Placer le routeur en hauteur et au centre (pas dans un placard ni par terre) : '
                  'ça peut doubler la portée.',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusCard(BuildContext context, WifiInfo w, bool onWifi) {
    final scheme = Theme.of(context).colorScheme;
    final n = s.lan.peerCount;
    final alert = s.routerAlert.value;
    final lines = <String>[];
    String title;
    IconData icon;
    Color color;
    if (!onWifi) {
      title = 'Tu n\'es connecté à aucun Wi-Fi';
      icon = Icons.wifi_off;
      color = scheme.error;
      lines.add(
        'Connecte-toi au Wi-Fi du routeur pour discuter avec ceux qui y sont.',
      );
    } else {
      title = w.ssid != null
          ? 'Connecté au Wi-Fi « ${w.ssid} »'
          : 'Connecté à un Wi-Fi';
      icon = Icons.wifi;
      color = alert ? scheme.error : brand;
      lines.add(
        n == 0
            ? 'Recherche des autres téléphones FIWICHAT sur ce Wi-Fi…'
            : '$n téléphone${n > 1 ? 's' : ''} FIWICHAT trouvé${n > 1 ? 's' : ''} sur ce Wi-Fi.',
      );
      final q = w.signalLabel;
      if (q != null) {
        lines.add(
          'Signal : $q${q == 'Faible' || q == 'Moyen' ? ' — rapproche-toi du routeur, mets-le en hauteur, ou ajoute un répéteur.' : '.'}',
        );
      }
      if (w.known && !w.internet) {
        lines.add(
          'Ce Wi-Fi n\'a pas internet : c\'est normal, FIWICHAT n\'en a pas besoin.',
        );
      }
      if (w.stayOnWifi) {
        lines.add(
          'FIWICHAT reste sur ce Wi-Fi même si les données mobiles sont allumées.',
        );
      }
      if (alert) {
        lines.add(
          'Des téléphones sont tout près (Bluetooth) mais aucun sur ce Wi-Fi. '
          'S\'ils sont sur le même Wi-Fi, le routeur bloque sans doute les échanges : '
          'regarde « Si les téléphones ne se voient pas » plus bas.',
        );
      }
    }
    return Card(
      key: const Key('router-status'),
      color: alert ? scheme.errorContainer : null,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: color, size: 28),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final l in lines)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(l, style: const TextStyle(height: 1.3)),
              ),
            if (!onWifi || (w.known && w.ssid == null))
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => openRadioSettings('wifi'),
                  icon: const Icon(Icons.settings),
                  label: const Text('Choisir un Wi-Fi'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _qrCard(BuildContext context) {
    final r = _saved;
    return Card(
      key: const Key('router-qr'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Faire venir les autres sur ce Wi-Fi',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            const SizedBox(height: 8),
            if (!_loaded)
              const SizedBox.shrink()
            else if (r == null) ...[
              const Text(
                'Écris une fois le nom et le mot de passe du Wi-Fi : FIWICHAT en fait '
                'un QR code. Les autres le visent avec l\'appareil photo et leur téléphone '
                'se connecte tout seul, sans rien taper.',
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const Key('router-qr-create'),
                onPressed: _editWifi,
                icon: const Icon(Icons.qr_code_2),
                label: const Text('Créer le QR code du Wi-Fi'),
              ),
            ] else ...[
              Center(
                child: Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(8),
                  child: QrImageView(
                    key: const Key('router-qr-code'),
                    data: wifiQrData(r.ssid, r.password),
                    size: 200,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Center(
                child: Text(
                  'Wi-Fi « ${r.ssid} »',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Les autres ouvrent l\'appareil photo et visent ce code : leur téléphone '
                'propose de se connecter. Ensuite ils ouvrent FIWICHAT.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Center(
                child: FilledButton.tonalIcon(
                  key: const Key('router-remember'),
                  onPressed: () async {
                    final res = await rememberWifi(r.ssid, r.password);
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(switch (res) {
                          'dialog' => 'Accepte « Enregistrer » : ce téléphone se connectera tout seul à ce Wi-Fi.',
                          'suggested' => 'C\'est noté : accepte la notification d\'Android si elle s\'affiche.',
                          _ => 'Impossible ici : connecte-toi au Wi-Fi depuis les réglages du téléphone.',
                        }),
                      ),
                    );
                  },
                  icon: const Icon(Icons.wifi_password),
                  label: const Text('Se connecter tout seul à ce Wi-Fi'),
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Ce téléphone rejoindra ce Wi-Fi automatiquement dès qu\'il sera à portée, '
                'même après un redémarrage.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13),
              ),
              Center(
                child: TextButton.icon(
                  onPressed: _editWifi,
                  icon: const Icon(Icons.edit),
                  label: const Text('Modifier'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _guestCard(BuildContext context, String ip) {
    final url = 'http://$ip:$kGuestPort';
    return Card(
      key: const Key('router-guest'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Quelqu\'un n\'a pas FIWICHAT (ou a un iPhone) ?',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            const SizedBox(height: 8),
            Text(
              'Une fois sur ce Wi-Fi, il scanne ce code ou tape $url dans son '
              'navigateur : il discute sans rien installer. Sur Android, il peut aussi '
              'télécharger FIWICHAT depuis cette page.',
            ),
            const SizedBox(height: 12),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(8),
                child: QrImageView(data: '$url/', size: 160),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WifiDialog extends StatefulWidget {
  const _WifiDialog({required this.ssid, required this.password});
  final String ssid, password;
  @override
  State<_WifiDialog> createState() => _WifiDialogState();
}

class _WifiDialogState extends State<_WifiDialog> {
  late final _ssid = TextEditingController(text: widget.ssid);
  late final _pass = TextEditingController(text: widget.password);
  bool _show = false;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Le Wi-Fi du routeur'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          key: const Key('router-ssid'),
          controller: _ssid,
          decoration: const InputDecoration(labelText: 'Nom du Wi-Fi'),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const Key('router-pass'),
          controller: _pass,
          obscureText: !_show,
          decoration: InputDecoration(
            labelText: 'Mot de passe (vide s\'il n\'y en a pas)',
            suffixIcon: IconButton(
              icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
              onPressed: () => setState(() => _show = !_show),
            ),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Souvent écrits sur une étiquette sous le routeur. Gardés seulement sur ce téléphone.',
          style: TextStyle(fontSize: 13),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Annuler'),
      ),
      FilledButton(
        key: const Key('router-save'),
        onPressed: () {
          final n = _ssid.text.trim();
          if (n.isEmpty) return;
          Navigator.pop(context, SavedRouter(n, _pass.text));
        },
        child: const Text('Créer le QR code'),
      ),
    ],
  );
}

class _Title extends StatelessWidget {
  const _Title(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      text,
      style: TextStyle(
        fontWeight: FontWeight.bold,
        fontSize: 16,
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );
}

class _Step extends StatelessWidget {
  const _Step(this.n, this.text);
  final int n;
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 13,
          backgroundColor: brand,
          foregroundColor: Colors.white,
          child: Text('$n', style: const TextStyle(fontSize: 13)),
        ),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: const TextStyle(height: 1.35))),
      ],
    ),
  );
}

class _Tip extends StatelessWidget {
  const _Tip(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('•  ', style: TextStyle(fontWeight: FontWeight.bold)),
        Expanded(child: Text(text, style: const TextStyle(height: 1.35))),
      ],
    ),
  );
}
