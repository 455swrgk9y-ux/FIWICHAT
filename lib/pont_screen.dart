// FIWICHAT - écran du pont internet par Tor (en option).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'tor_bridge.dart';

const _channel = MethodChannel('fiwichat/wifi');
const _green = Color(0xFF2E7D32);

/// Carte dans l'écran « Connexions ».
class PontCard extends StatelessWidget {
  const PontCard({super.key, required this.bridge});
  final TorBridge bridge;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: bridge,
      builder: (context, _) {
        final (text, ok) = pontStatusText(bridge);
        return Card(
          key: const Key('pont-card'),
          margin: const EdgeInsets.only(bottom: 10),
          child: ListTile(
            leading: Icon(Icons.public, color: ok ? _green : scheme.outline),
            title: const Text('Pont internet par Tor (en option)'),
            subtitle: Text(text),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => PontScreen(bridge: bridge)),
            ),
          ),
        );
      },
    );
  }
}

/// Phrase simple qui dit où en est le pont, et si tout va bien.
(String, bool) pontStatusText(TorBridge b) {
  if (!b.enabled) {
    return (
      'Éteint. Relie ton groupe à un groupe FIWICHAT d\'une autre ville, '
          'à travers internet, sans montrer qui tu es. Touchez pour en '
          'savoir plus.',
      false,
    );
  }
  final n = b.links.length;
  if (n > 0) {
    return (
      'Allumé : relié à $n groupe${n > 1 ? 's' : ''} loin d\'ici.',
      true,
    );
  }
  if (b.tor.error != null) return ('Problème : ${b.tor.error}', false);
  if (!b.tor.ready) {
    return (
      'Connexion à Tor… ${b.tor.progress} % (il faut internet sur ce '
          'téléphone).',
      false,
    );
  }
  return (
    b.peers.isEmpty
        ? 'Prêt. Envoie ton code de pont à l\'autre groupe, ou colle le sien.'
        : 'Prêt. On appelle l\'autre groupe…',
    false,
  );
}

class PontScreen extends StatelessWidget {
  const PontScreen({super.key, required this.bridge});
  final TorBridge bridge;

  Future<void> _add(BuildContext context) async {
    final ctrl = TextEditingController();
    String? err;
    final added = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => AlertDialog(
          title: const Text('Code de l\'autre groupe'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Colle ici le code de pont que l\'autre groupe t\'a envoyé '
                '(il commence par « fiwichat-pont: »).',
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('pont-code-field'),
                controller: ctrl,
                minLines: 2,
                maxLines: 4,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  hintText: 'fiwichat-pont:…',
                  errorText: err,
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.content_paste),
                  label: const Text('Coller'),
                  onPressed: () async {
                    final d = await Clipboard.getData(Clipboard.kTextPlain);
                    if (d?.text != null) ctrl.text = d!.text!;
                  },
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Annuler'),
            ),
            FilledButton(
              onPressed: () async {
                final e = await bridge.addPeer(ctrl.text);
                if (e == null) {
                  if (ctx.mounted) Navigator.pop(ctx, true);
                } else {
                  setState(() => err = e);
                }
              },
              child: const Text('Relier'),
            ),
          ],
        ),
      ),
    );
    if (added == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Code ajouté. La première connexion peut prendre 1 à 2 minutes.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Pont internet (Tor)')),
      body: ListenableBuilder(
        listenable: bridge,
        builder: (context, _) {
          final code = bridge.myCode;
          final (status, ok) = pontStatusText(bridge);
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const _Explain(),
              const SizedBox(height: 12),
              Card(
                child: SwitchListTile(
                  key: const Key('pont-switch'),
                  value: bridge.enabled,
                  onChanged: (v) => bridge.setEnabled(v),
                  title: const Text(
                    'Ce téléphone sert de pont',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: const Text(
                    'Utilise internet (données mobiles ou Wi-Fi avec '
                    'internet) de ce téléphone. Un seul pont par groupe suffit.',
                  ),
                ),
              ),
              if (bridge.enabled) ...[
                ListTile(
                  leading: ok
                      ? const Icon(Icons.check_circle, color: _green)
                      : bridge.tor.ready || bridge.tor.error != null
                      ? const Icon(Icons.info_outline)
                      : const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 3),
                        ),
                  title: Text(status),
                ),
                const SizedBox(height: 8),
                Text(
                  '1. Ton code de pont',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                if (code == null)
                  const Text(
                    'Il apparaît ici dès que Tor est prêt (souvent moins d\'une '
                    'minute, parfois plus la première fois).',
                  )
                else
                  _MyCode(bridge: bridge, code: code),
                const SizedBox(height: 16),
                Text(
                  '2. Les groupes que tu appelles',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                const Text(
                  'Un seul des deux groupes colle le code de l\'autre : ça '
                  'suffit pour être reliés dans les deux sens.',
                ),
                for (final p in bridge.peers)
                  Card(
                    child: ListTile(
                      leading: Icon(
                        Icons.groups,
                        color:
                            bridge.peerState[p.onion] ==
                                PontPeerState.connected
                            ? _green
                            : null,
                      ),
                      title: Text('Groupe ${p.short}…'),
                      subtitle: Text(switch (bridge.peerState[p.onion]) {
                        PontPeerState.connected => 'Relié',
                        PontPeerState.connecting =>
                          'Connexion en cours (jusqu\'à 1 à 2 minutes)…',
                        PontPeerState.waiting =>
                          'Pas joignable pour l\'instant (leur pont est '
                              'peut-être éteint). Nouvel essai bientôt.',
                        null => 'En attente de Tor…',
                      }),
                      trailing: IconButton(
                        tooltip: 'Oublier ce groupe',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => bridge.removePeer(p),
                      ),
                    ),
                  ),
                if (bridge.incoming > 0)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.call_received, color: _green),
                      title: Text(
                        '${bridge.incoming} groupe${bridge.incoming > 1 ? 's' : ''} '
                        'relié${bridge.incoming > 1 ? 's' : ''} avec ton code',
                      ),
                    ),
                  ),
                const SizedBox(height: 4),
                OutlinedButton.icon(
                  key: const Key('pont-add'),
                  icon: const Icon(Icons.add_link),
                  label: const Text('Coller le code d\'un autre groupe'),
                  onPressed: () => _add(context),
                ),
              ],
              const SizedBox(height: 16),
              const _Privacy(),
            ],
          );
        },
      ),
    );
  }
}

class _MyCode extends StatelessWidget {
  const _MyCode({required this.bridge, required this.code});
  final TorBridge bridge;
  final PontCode code;

  @override
  Widget build(BuildContext context) {
    void snack(String t) =>
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Envoie ce code à UNE personne de l\'autre groupe qui sert de '
              'pont (SMS, messagerie…). Ne le publie pas : avec ce code, on '
              'peut rejoindre ton groupe.',
            ),
            const SizedBox(height: 8),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(8),
                child: QrImageView(
                  key: const Key('pont-qr'),
                  data: code.text,
                  size: 180,
                ),
              ),
            ),
            const SizedBox(height: 8),
            SelectableText(
              code.text,
              key: const Key('pont-code'),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                FilledButton.icon(
                  icon: const Icon(Icons.send),
                  label: const Text('Envoyer'),
                  onPressed: () async {
                    try {
                      await _channel.invokeMethod('shareText', {
                        'text':
                            'Code de pont FIWICHAT (à coller dans Connexions › '
                            'Pont internet) :\n${code.text}',
                      });
                    } catch (_) {
                      await Clipboard.setData(ClipboardData(text: code.text));
                      snack('Code copié.');
                    }
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.copy),
                  label: const Text('Copier'),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: code.text));
                    snack('Code copié.');
                  },
                ),
                TextButton.icon(
                  icon: const Icon(Icons.refresh),
                  label: const Text('Nouveau code'),
                  onPressed: () async {
                    final yes = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('Changer de code ?'),
                        content: const Text(
                          'L\'ancien code ne marchera plus : les groupes '
                          'reliés avec lui seront coupés jusqu\'à ce que tu '
                          'leur envoies le nouveau.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: const Text('Annuler'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: const Text('Changer'),
                          ),
                        ],
                      ),
                    );
                    if (yes == true) await bridge.newSecret();
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Explain extends StatelessWidget {
  const _Explain();

  @override
  Widget build(BuildContext context) {
    return Card(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Padding(
        padding: EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.public),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Relier deux groupes éloignés',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                  ),
                ),
              ],
            ),
            SizedBox(height: 8),
            Text(
              'Ton groupe est à Paris, un autre à Lyon ? Si UN téléphone de '
              'chaque groupe a internet, il sert de pont : le salon général, '
              'les messages privés, les photos et les vocaux passent d\'un '
              'groupe à l\'autre.\n\n'
              'Les autres téléphones n\'ont besoin de rien : ils restent sans '
              'internet, par le Wi-Fi et le Bluetooth comme d\'habitude.\n\n'
              'Pont éteint ou plus d\'internet : FIWICHAT marche exactement '
              'comme avant dans chaque groupe.',
            ),
          ],
        ),
      ),
    );
  }
}

class _Privacy extends StatelessWidget {
  const _Privacy();

  @override
  Widget build(BuildContext context) {
    return const Card(
      child: Padding(
        padding: EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.shield_outlined),
                SizedBox(width: 8),
                Text(
                  'Ce que Tor cache',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ],
            ),
            SizedBox(height: 8),
            Text(
              '• Personne ne voit l\'adresse internet (IP) des ponts : ni '
              'l\'autre groupe, ni l\'opérateur, ni un espion sur internet. '
              'Ils voient seulement que ce téléphone utilise Tor.\n'
              '• Pas de serveur FIWICHAT au milieu : les deux ponts se parlent '
              'directement à travers Tor.\n'
              '• Les messages privés restent chiffrés de bout en bout : les '
              'ponts les font passer sans pouvoir les lire.\n'
              '• Le salon général est lisible par tous ceux qui sont reliés, '
              'comme d\'habitude.',
            ),
          ],
        ),
      ),
    );
  }
}
