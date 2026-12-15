# FIWICHAT

Discuter entre téléphones **sans internet** : par le Wi-Fi, et de proche en proche.
Pas de serveur, pas de compte, pas de données mobiles.

## Ce que fait l'application

- **Salon général** : tout le monde à portée lit et écrit au même endroit.
- **Messages privés** : touche le nom d'une personne. Le message est **chiffré** : seule cette
  personne peut le lire. Un « ✓ reçu » s'affiche quand il est arrivé.
- **Relais automatique** : si Gaby est trop loin, le message passe par les téléphones FIWICHAT
  entre vous deux. Ces téléphones ne peuvent **ni lire le message, ni savoir pour qui il est**,
  et ils ne reçoivent **aucune notification**. Seul le destinataire est prévenu.
- **Mode invité** : bouton « Inviter ». Ton téléphone ouvre un Wi-Fi nommé **DIRECT-FC-FIWICHAT**
  (mot de passe **différent à chaque ouverture**, affiché avec un QR code). La personne s'y connecte, ouvre
  **http://192.168.49.1:8080** et discute dans son navigateur, sans rien installer.
  Les invités ont aussi le salon général et les messages privés chiffrés.
- **Donner l'appli sans internet** : sur la page invité, le bouton « Télécharger FIWICHAT »
  envoie l'appli directement depuis le téléphone (Android). Dans l'appli, « Partager l'appli »
  (icône de partage, ou dans « Inviter ») l'envoie par Quick Share, Bluetooth, etc.
  Chaque nouvel utilisateur peut la redonner à son tour.
- **Pseudos en double** : chaque personne a un code unique tiré de sa clé (ex. « Léa #4F2A9C »),
  affiché partout. Si deux personnes ont le même pseudo, un ⚠ le signale et le code les
  distingue. Les messages privés vont à la bonne personne (le code, pas le pseudo).
  Changer de pseudo pour un nom déjà pris à portée est refusé.
- L'historique reste sur le téléphone. L'appli continue de recevoir et relayer écran éteint.

## Photos et vidéos

Bouton 🖼 à gauche du champ de texte : photo de la galerie, photo prise sur le moment, vidéo de la
galerie ou vidéo filmée (30 s). Ça marche dans le salon général, en privé et sur la page invité.
Les photos sont réduites (1600 px, ~200 Ko) ; la taille maximale est de 8 Mo.
Le fichier est chiffré, découpé en morceaux de 9 Ko et envoyé doucement pour passer aussi en
Bluetooth. Les morceaux perdus sont redemandés automatiquement. En privé, seul le destinataire
peut ouvrir la photo : les relais transportent des morceaux illisibles.

## Messages vocaux

Bouton 🎤 à droite du champ de texte : on parle, puis ➤ pour envoyer (2 minutes maximum).
Le son est compressé (AAC mono, ~4 Ko par seconde) et voyage comme une photo : chiffré,
en morceaux, de téléphone en téléphone. On l'écoute dans l'appli avec ▶ / ⏸.
Page invité : écoute partout ; enregistrement avec le micro du navigateur quand il l'autorise,
sinon avec l'appli d'enregistrement du téléphone.

## Sécurité

- **Tout est signé** : présence, salon, messages privés. Personne ne peut écrire sous le nom
  d'un autre, changer son pseudo, ni modifier un message en route. Un faux est rejeté et
  n'est même pas relayé.
- **Messages privés chiffrés de bout en bout**, y compris pour les invités du navigateur
  (le chiffrement se fait dans leur page). Les relais ne voient ni le texte, ni qui écrit à qui.
- **Anti-rejeu** : un message déjà reçu, ou vieux de plus de 2 jours, est ignoré. Une vieille
  annonce ne peut pas remettre un ancien pseudo.
- **Anti-spam** : chaque voisin est limité en débit (60 paquets d'avance, puis 20 par seconde),
  et les paquets et messages trop gros sont refusés.
- **Wi-Fi invité** : nouveau mot de passe aléatoire à chaque ouverture.
- **Vérification en face à face** : dans une conversation privée, le bouclier affiche vos deux
  empreintes. Si elles sont identiques sur les deux téléphones, touchez « C'est bien elle/lui » :
  un badge ✓ vérifié apparaît.
- **Double verrou post-quantique** (depuis 1.0.22) : entre deux applis, les messages privés
  sont fermés avec ML-KEM-768 (norme FIPS 203, résiste aux futurs ordinateurs quantiques)
  ET X25519, comme Signal (PQXDH) et iMessage (PQ3). Il faut casser les deux pour lire.
  Les clés s'échangent toutes seules au premier message. Vérifié octet par octet contre une
  autre bibliothèque indépendante (noble-post-quantum).
- **Taille cachée** : les messages privés sont bourrés à une taille ronde (256, 512, 1024…).
- **Salons secrets** : un nom + un mot de passe (8 caractères minimum). Clé PBKDF2-HMAC-SHA512
  (60 000 tours), messages chiffrés et signés, qui ressemblent à des messages privés pour les
  relais. Disponible aussi sur la page invité.
- **Zone et portée signées** dans les annonces : un relais ne peut pas mentir sur la position
  de quelqu'un. Nouveaux venus : crédit anti-spam réduit pendant 10 minutes.
- **Effacement d'urgence** (Réglages) : identité, messages, photos et salons effacés.
- **Mises à jour** : empreinte SHA-256 publiée et vérifiée, signature Android vérifiée.
- Le **salon général** est public par nature : tout le monde à portée peut le lire. Pour un
  secret, utiliser les messages privés ou un salon secret.
- Les invités reçoivent la page du téléphone hôte : ils doivent faire confiance à cette
  personne. Pour une sécurité maximale, installer l'appli.

## Comment les téléphones se trouvent

1. **Même Wi-Fi** (une box, même sans abonnement, ou le partage de connexion d'un téléphone) :
   détection automatique.
2. **À proximité** (Android) : les téléphones FIWICHAT se relient tout seuls entre eux
   (Bluetooth pour se trouver, Wi-Fi direct pour transmettre). C'est ce qui permet le relais
   de proche en proche. Il faut accepter les autorisations « Appareils à proximité » /
   « Localisation » au premier lancement.
3. **Invités** : par le réseau DIRECT-FC-FIWICHAT, voir plus haut.
4. Si rien n'apparaît : bouton ⓘ, puis taper l'adresse de l'autre téléphone.

Radios utilisées, toutes en même temps : Wi-Fi (même réseau, partage de connexion, Wi-Fi
FIWICHAT), Bluetooth classique, Bluetooth basse consommation (BLE), Wi-Fi Direct et Wi-Fi Aware
(ces quatre-là via Nearby Connections, qui choisit la meilleure). Touche la barre
« Wi-Fi / Proches / Invités » pour voir l'écran **Connexions**. Si le Bluetooth, le Wi-Fi ou la
localisation est éteint, l'accueil propose de l'allumer, et la recherche repart toute seule.
Les téléphones n'ont pas d'autre radio utilisable entre eux (le NFC ne porte qu'à quelques
centimètres, le réseau mobile passe par l'opérateur).

### Messages manqués : le rattrapage

Quelqu'un sort de portée (il change de routeur, le Bluetooth coupe, le routeur redémarre,
l'appli était fermée) : en retrouvant un autre téléphone FIWICHAT, il récupère tout seul ce
qu'il a manqué pendant les 6 dernières heures (salon, messages privés, photos), dans le bon
ordre et sans doublon. Les messages privés voyagent encore chiffrés : un téléphone qui en
transporte un pour quelqu'un d'autre ne peut pas le lire et ne sait pas pour qui il est.
Un téléphone qui passe d'un routeur à l'autre apporte ainsi les messages d'un groupe à l'autre.

## Boîtier radio LoRa (en option)

Un petit boîtier LoRa compatible Meshtastic (Heltec V3, LilyGO T-Beam, RAK
WisBlock… environ 30 €) relié au téléphone en Bluetooth porte les messages à
plusieurs kilomètres, d'un quartier à l'autre. On le choisit une fois dans
**Connexions > Boîtier radio LoRa** ; ensuite FIWICHAT s'y relie tout seul
quand il est allumé et à portée. Sans boîtier, rien ne change : routeur,
Wi-Fi et Bluetooth comme avant.

- Le boîtier est une liaison de plus du maillage (`lib/lora.dart`,
  `lib/lora_device.dart`, `LoraBle.kt`). Il ne voit que des paquets déjà
  chiffrés et signés.
- Par la radio : messages privés et accusés, salon, annonces (une par personne
  toutes les 20 min). Jamais les photos, vidéos, vocaux, ni les rattrapages.
- Les paquets sont compactés sans perte (base64 → binaire), coupés en morceaux
  de 200 octets (canal PRIVATE_APP, n° 256) ; un morceau perdu est redemandé.
- Avant de relayer, on écoute un instant : si un autre boîtier a déjà envoyé
  le paquet, on se tait.
- La radio est lente : un privé fait environ 11 morceaux (≈ 20 s d'émission
  en LongFast). Le préréglage « MediumFast » (sur tous les boîtiers) en
  passe environ 3 fois plus.
- La région radio doit être réglée une fois avec l'appli Meshtastic (Europe :
  EU_868) ; sinon l'écran le signale.

## Pont internet par Tor (en option, éteint au départ)

Deux groupes FIWICHAT dans deux villes différentes peuvent être reliés si UN
téléphone de chaque groupe a internet. Ce téléphone « pont » fait passer tout
le maillage (salon général, privés, photos, vocaux) jusqu'au pont de l'autre
groupe, à travers Tor. Les autres téléphones restent sans internet.

On l'allume dans **Connexions > Pont internet par Tor**. Le pont affiche un
code (`fiwichat-pont:ADRESSE.SECRET`) ; un seul des deux groupes colle le code
de l'autre, et c'est relié dans les deux sens.

- Tor tourne dans l'appli (bibliothèque `info.guardianproject:tor-android`,
  `TorBridge.kt`). Chaque pont est un service caché `.onion` : personne ne voit
  l'adresse IP de l'autre, et il n'y a aucun serveur FIWICHAT au milieu.
- Le secret du code (100 bits) est demandé à chaque connexion ; « Nouveau
  code » coupe les groupes reliés avec l'ancien.
- Le pont est une liaison de plus du maillage (`lib/tor_bridge.dart`, type
  `tor`) : il ne voit que des paquets déjà chiffrés et signés.
- Routeur sans internet + données mobiles : FIWICHAT reste accroché au Wi-Fi,
  et Tor sort quand même par les données mobiles grâce à un petit relais
  SOCKS local (`SocksRelay.kt`).
- Pont éteint ou internet coupé : la liaison disparaît, chaque groupe continue
  comme avant.

## Installer sur Android

L'APK (le fichier d'installation) est fabriqué automatiquement par GitHub :

1. Mettre ce dossier dans un dépôt GitHub (branche `main`).
2. Attendre environ 10 minutes, puis télécharger :
   `https://github.com/<ton-compte>/<ton-dépôt>/releases/latest/download/fiwichat.apk`
3. Ouvrir le fichier sur le téléphone et autoriser « Installer des applis inconnues ».

Android 10 ou plus récent est nécessaire.

## Limites à connaître

- Android impose que le nom du réseau invité commence par « DIRECT-xx- » : il s'appelle donc
  **DIRECT-FC-FIWICHAT**, pas juste « FIWICHAT ». Un mot de passe est aussi obligatoire.
- Le téléphone de l'invité peut dire « pas d'internet » : il faut choisir « rester connecté ».
  La page ne s'ouvre pas toute seule, il faut taper l'adresse ou scanner le 2e QR code.
- Les messages ne sont transmis que si l'appli est ouverte (ou en arrière-plan) sur les
  téléphones qui relaient. Un message envoyé quand personne n'est à portée n'est pas gardé
  pour plus tard.
- Le salon général n'est pas chiffré (tout le monde doit pouvoir le lire).
- Les invités dans le navigateur ne peuvent pas relayer pour les autres, ni recevoir de
  notification quand la page est fermée.
- iPhone : le code est prévu, mais l'installation demande un Mac et un compte développeur
  Apple, et le relais « à proximité » n'existe que sur Android.

## Pour les développeurs

Flutter (Dart). Dossier `lib/` :
- `mesh.dart` : le maillage (inondation avec anti-doublons, 10 sauts max). Paquets `ann`
  (présence), `grp` (salon), `dm` (privé).
- `crypto.dart` : identité = clé Ed25519 (signature), plus une clé X25519 (chiffrement)
  annoncée et signée. `ann` et `grp` sont signés sur une liste JSON de champs. Un `dm` contient
  un corps signé (`['dm', de, à, mid, texte, ack, ts]`) enfermé dans une boîte NaCl avec une clé
  jetable vers la clé X25519 du destinataire, sans aucun identifiant visible. Chaque nœud essaie
  d'ouvrir chaque `dm` et le fait suivre dans tous les cas, destinataire compris : les relais
  ne peuvent pas savoir qui l'a lu. Les accusés de réception sont des `dm` comme les autres.
- `transport_lan.dart` : même Wi-Fi (UDP 45454 pour la découverte, TCP 45455 pour les paquets).
- `transport_nearby.dart` : Google Nearby Connections, stratégie P2P_CLUSTER.
- `guest_http.dart` (serveur, testable) + `guest_server.dart` + `assets/guest/` : page invité
  (HTTP + WebSocket sur le port 8080, et `/fiwichat.apk` qui sert l'appli installée).
  La page utilise tweetnacl-js, même format de chiffrement que l'appli.
- Android natif (`MainActivity.kt`, `KeepAliveService.kt`) : groupe Wi-Fi Direct pour les
  invités, verrou multicast, service de premier plan.

Commandes : `flutter test`, `flutter analyze`, `flutter build apk --release`.

Rattrapage (`mesh.dart`) : à chaque nouvelle liaison, un paquet `syn` (jamais relayé) dit
quels messages on a déjà (préfixes d'identifiants, 6 h) ; le voisin renvoie le reste, au
rythme de 8 paquets/s, marqué `bf: 1` (salon signé à l'identique, privés chiffrés gardés en
mémoire seulement, 300 au plus). Aussi toutes les 2 min avec un voisin au hasard, et 4 s après
un paquet refusé par l'anti-spam.

Simulation de vrais téléphones sur de faux routeurs (Linux, root) :
`dart compile exe tool/sim_phone.dart -o /tmp/sim_phone && python3 tool/sim_network.py /tmp/sim_phone`
(routeur normal, isolement des clients, signaux « à tout le monde » bloqués, grand réseau /22,
changement de routeur, coupure pendant une photo, fichier de 8 Mo, redémarrage, page invité
dans un vrai navigateur, signal instable, 8 téléphones, routeur avec pertes, panne du routeur).
