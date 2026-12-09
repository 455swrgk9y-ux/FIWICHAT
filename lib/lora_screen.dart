// FIWICHAT - écran du boîtier LoRa (en option).
import 'dart:async';

import 'package:flutter/material.dart';

import 'lora_device.dart';

/// Petite carte dans « Connexions » : où en est le boîtier LoRa.
class LoraCard extends StatelessWidget {
  const LoraCard({super.key, required this.box});
  final LoraBox box;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: box,
      builder: (context, _) {
        final (text, ok) = loraStatusText(box);
        return Card(
          key: const Key('lora-card'),
          margin: const EdgeInsets.only(bottom: 10),
          child: ListTile(
            leading: Icon(
              Icons.settings_input_antenna,
              color: ok ? const Color(0xFF2E7D32) : scheme.outline,
            ),
            title: const Text('Boîtier radio LoRa (en option)'),
            subtitle: Text(text),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => LoraScreen(box: box))),
          ),
        );
      },
    );
  }
}

/// Phrase simple qui dit où en est le boîtier, et si tout va bien.
(String, bool) loraStatusText(LoraBox box) {
  final n = box.name ?? 'boîtier';
  if (!box.hasBox) {
    return (
      'Pas de boîtier. Un petit boîtier radio (environ 30 €) porte les '
          'messages à plusieurs kilomètres. Touchez pour en savoir plus.',
      false,
    );
  }
  return switch (box.state) {
    LoraState.connected => (
      '« $n » relié : les messages portent à plusieurs kilomètres.',
      true,
    ),
    LoraState.noRegion => (
      '« $n » relié, mais sa région radio n\'est pas réglée : il ne peut '
          'pas émettre. Touchez pour savoir comment faire.',
      false,
    ),
    LoraState.pairing => (
      'Tapez le code affiché sur le boîtier (souvent 123456) dans la '
          'fenêtre d\'Android.',
      false,
    ),
    LoraState.error => (
      '« $n » : ${box.error.isEmpty ? 'problème de connexion' : box.error}. '
          'FIWICHAT continue par le Wi-Fi et le Bluetooth.',
      false,
    ),
    _ => (
      '« $n » pas à portée (éteint ou trop loin). FIWICHAT passe par le '
          'routeur, le Wi-Fi et le Bluetooth en attendant.',
      false,
    ),
  };
}

class LoraScreen extends StatefulWidget {
  const LoraScreen({super.key, required this.box});
  final LoraBox box;

  @override
  State<LoraScreen> createState() => _LoraScreenState();
}

class _LoraScreenState extends State<LoraScreen> {
  bool _searching = false;
  List<LoraFound> _found = const [];
  Timer? _scan;

  Future<void> _search() async {
    setState(() {
      _searching = true;
      _found = const [];
    });
    var ok = false;
    try {
      ok = await ChannelLoraBridge.startScan();
    } catch (_) {}
    if (!ok) {
      if (mounted) {
        setState(() => _searching = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Allumez le Bluetooth pour chercher le boîtier.'),
          ),
        );
      }
      return;
    }
    var ticks = 0;
    _scan?.cancel();
    _scan = Timer.periodic(const Duration(seconds: 1), (t) async {
      ticks++;
      List<LoraFound> found = const [];
      try {
        found = await ChannelLoraBridge.scanResults();
      } catch (_) {}
      if (!mounted) return t.cancel();
      setState(() => _found = found);
      if (ticks >= 15) {
        t.cancel();
        try {
          await ChannelLoraBridge.stopScan();
        } catch (_) {}
        if (mounted) setState(() => _searching = false);
      }
    });
  }

  @override
  void dispose() {
    _scan?.cancel();
    if (_searching) ChannelLoraBridge.stopScan().catchError((_) {});
    super.dispose();
  }

  Future<void> _choose(LoraFound f) async {
    _scan?.cancel();
    try {
      await ChannelLoraBridge.stopScan();
    } catch (_) {}
    setState(() => _searching = false);
    await widget.box.choose(f);
  }

  @override
  Widget build(BuildContext context) {
    final box = widget.box;
    final muted = TextStyle(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      height: 1.4,
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Boîtier radio LoRa')),
      body: ListenableBuilder(
        listenable: box,
        builder: (context, _) {
          final (status, ok) = loraStatusText(box);
          final l = box.link;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              const Text(
                'Un petit boîtier radio LoRa, relié au téléphone par Bluetooth, '
                'envoie les messages à plusieurs kilomètres : d\'un quartier à '
                'l\'autre, de l\'autre côté du fleuve. Sans internet, sans '
                'opérateur.',
                style: TextStyle(fontSize: 16, height: 1.4),
              ),
              const SizedBox(height: 12),
              Card(
                color: ok ? const Color(0x1A2E7D32) : null,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        status,
                        key: const Key('lora-status'),
                        style: const TextStyle(fontSize: 16),
                      ),
                      if (l != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          'Envoyés : ${l.sentFrames} · reçus : ${l.receivedFrames}'
                          '${l.queued > 0 ? ' · en attente : ${l.queued}' : ''}',
                          style: muted,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'C\'est automatique : quand le boîtier est allumé et près du '
                'téléphone, FIWICHAT s\'en sert. Sinon, FIWICHAT passe par le '
                'routeur, le Wi-Fi ou le Bluetooth, comme d\'habitude. Les '
                'messages restent chiffrés : le boîtier ne peut pas les lire.\n\n'
                'La radio LoRa est lente : elle transporte les messages écrits, '
                'les positions et les alertes, mais pas les photos, vidéos ni '
                'vocaux (eux passent par le Wi-Fi et le Bluetooth).',
                style: muted,
              ),
              const SizedBox(height: 16),
              if (box.hasBox)
                OutlinedButton.icon(
                  key: const Key('lora-forget'),
                  onPressed: () => box.forget(),
                  icon: const Icon(Icons.link_off),
                  label: const Text('Ne plus utiliser ce boîtier'),
                ),
              FilledButton.icon(
                key: const Key('lora-search'),
                onPressed: _searching ? null : _search,
                icon: _searching
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.bluetooth_searching),
                label: Text(
                  _searching
                      ? 'Recherche… (boîtier allumé, tout près)'
                      : box.hasBox
                      ? 'Choisir un autre boîtier'
                      : 'Chercher mon boîtier',
                ),
              ),
              for (final f in _found)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.settings_input_antenna),
                    title: Text(f.name),
                    subtitle: Text(
                      f.rssi > -70 ? 'Tout près' : 'Un peu plus loin',
                    ),
                    trailing: const Text('Choisir'),
                    onTap: () => _choose(f),
                  ),
                ),
              if (!_searching && _found.isEmpty && box.hasBox == false)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Mettez le boîtier en marche, posez-le à côté du téléphone, '
                    'puis touchez « Chercher mon boîtier ».',
                    style: muted,
                  ),
                ),
              const SizedBox(height: 24),
              const Text(
                'Quel boîtier, et comment le préparer ?',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 8),
              Text(
                '1. Achetez un boîtier LoRa compatible « Meshtastic » (par '
                'exemple Heltec V3, LilyGO T-Beam ou RAK WisBlock, environ '
                '30 €), avec son antenne. En Europe, prenez la version 868 MHz.\n\n'
                '2. Une seule fois, avec l\'appli gratuite Meshtastic : '
                'choisissez la région (Europe : EU_868). Sans région, le '
                'boîtier n\'a pas le droit d\'émettre. Si Meshtastic n\'est '
                'pas déjà installé sur le boîtier, le vendeur ou le site '
                'flasher.meshtastic.org le fait en 2 minutes.\n\n'
                '3. Fermez l\'appli Meshtastic (le boîtier ne parle qu\'à un '
                'téléphone à la fois), puis ici : « Chercher mon boîtier ». '
                'Android peut demander un code : il est affiché sur le '
                'boîtier, sinon c\'est souvent 123456.\n\n'
                'Beaucoup de messages ? Sur tous les boîtiers, choisissez le '
                'préréglage « MediumFast » dans l\'appli Meshtastic : environ 3 '
                'fois plus de messages par heure (un peu moins loin).\n\n'
                'Astuce : plus l\'antenne est haute (fenêtre, toit), plus ça '
                'porte loin. Un boîtier posé en hauteur de chaque côté du '
                'fleuve suffit à relier les deux quartiers.',
                style: muted,
              ),
            ],
          );
        },
      ),
    );
  }
}
