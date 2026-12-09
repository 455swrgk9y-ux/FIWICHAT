/// Le mode d'emploi d'installation de FIWICHAT, pour quelqu'un qui n'y connaît rien.
///
/// Il existe en deux versions faites du même texte :
///  - un fichier HTML (sans internet, sans script) envoyé AVEC l'appli quand on
///    la partage : la personne reçoit 2 fichiers, fiwichat.apk et ce guide ;
///  - la page /installer du téléphone qui partage (avec le gros bouton).
library;

/// Nom du fichier guide envoyé à côté de fiwichat.apk.
/// « LISEZ-MOI » en tête : c'est le premier mot qu'on voit dans la liste des fichiers.
const kInstallGuideFileName = 'LISEZ-MOI-installer-FIWICHAT.html';

/// Le guide en fichier, joint à l'APK quand on partage l'appli.
final String kInstallGuideFile = installGuideHtml(web: false);

/// Le guide en page web (/installer) : même texte, plus le bouton de téléchargement.
final String kInstallerPage = installGuideHtml(web: true);

String installGuideHtml({required bool web}) {
  final top = web
      ? '''
<div id="android">
<a class="big" href="/fiwichat.apk" download="fiwichat.apk">⬇ Télécharger FIWICHAT</a>
'''
      : '''
<div id="android">
<div class="box ok"><b>Tu as reçu 2 fichiers :</b><br>
📦 <b>fiwichat.apk</b> : c'est l'appli.<br>
📄 <b>$kInstallGuideFileName</b> : c'est ce mode d'emploi.<br>
Garde-le ouvert et suis les étapes.</div>
''';
  final first = web
      ? 'Appuie sur le gros bouton vert. Si le téléphone demande, appuie sur <b class="q">« Télécharger quand même »</b>. Quand c\'est fini, appuie sur <b class="q">« Ouvrir »</b>.'
      : 'Ouvre le fichier <b>fiwichat.apk</b> : appuie sur la notification de réception, ou va dans <b>Fichiers › Téléchargements</b> (ou le dossier <b>Bluetooth</b>, ou <b>Quick Share</b>).';
  final tail = web
      ? '''
</div>
<div class="box ios" id="ios">Sur iPhone, l'appli ne s'installe pas comme ça. Mais tu peux discuter tout de suite : <a href="/">ouvrir le chat</a>.</div>
</main><script>
if(/iPhone|iPad|iPod/.test(navigator.userAgent)){document.getElementById('android').style.display='none';document.getElementById('ios').style.display='block'}
</script></body></html>'''
      : '''
</div>
</main></body></html>''';
  return '''<!doctype html>
<html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Installer FIWICHAT</title>
<style>
:root{--brand:#0E7C66;--bg:#f4f7f6;--card:#fff;--txt:#1b2421;--muted:#55635e;--warn:#fff4d6}
@media (prefers-color-scheme:dark){:root{--bg:#101614;--card:#1a2320;--txt:#e8efec;--muted:#9fb0aa;--warn:#3a3218}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--txt);font:18px/1.45 system-ui,sans-serif}
main{max-width:560px;margin:0 auto;padding:20px 16px 40px}
h1{font-size:26px;margin:8px 0 4px;color:var(--brand)}h2{font-size:21px;margin:28px 0 10px;color:var(--brand)}
p.sub{margin:0 0 20px;color:var(--muted)}
a.big{display:block;text-align:center;background:var(--brand);color:#fff;text-decoration:none;font-weight:700;font-size:22px;padding:20px;border-radius:16px;margin:0 0 24px}
ol.steps{list-style:none;padding:0;margin:0;counter-reset:s}
ol.steps>li{background:var(--card);border-radius:14px;padding:14px 14px 14px 58px;margin:0 0 12px;position:relative;counter-increment:s}
ol.steps>li:before{content:counter(s);position:absolute;left:14px;top:14px;width:32px;height:32px;border-radius:50%;background:var(--brand);color:#fff;font-weight:700;display:flex;align-items:center;justify-content:center}
details{background:var(--card);border-radius:14px;margin:0 0 10px;padding:0 14px}
summary{cursor:pointer;font-weight:700;padding:14px 0;list-style-position:outside}
details[open] summary{border-bottom:1px solid var(--bg);margin-bottom:8px}
details ul,details ol{margin:6px 0 14px;padding-left:22px}details li{margin:0 0 6px}
.box{background:var(--card);border-radius:14px;padding:14px;margin:0 0 16px}.ok{border-left:6px solid var(--brand)}
.warn{background:var(--warn)}b.q{white-space:nowrap}.ios{display:none}small{color:var(--muted)}
</style></head><body><main>
<h1>Installer FIWICHAT</h1>
<p class="sub">Le chat qui marche sans internet. L'appli vient directement du téléphone d'à côté.</p>
$top
<h2>Installer en 5 étapes</h2>
<ol class="steps">
<li>$first</li>
<li>Si Android bloque : appuie sur <b class="q">« Paramètres »</b>, active <b class="q">« Autoriser cette source »</b>, puis reviens en arrière.</li>
<li>Appuie sur <b class="q">« Installer »</b>.</li>
<li>Si <b>Play Protect</b> s'affiche : <b class="q">« Plus de détails »</b> puis <b class="q">« Installer quand même »</b>.</li>
<li>Ouvre FIWICHAT, choisis un pseudo et appuie sur <b class="q">« Autoriser »</b> partout.</li>
</ol>

<div class="box warn">💡 <b>Astuce qui marche sur tous les téléphones :</b> si tu ne trouves pas un réglage, ouvre <b>Paramètres</b>, appuie sur la <b>loupe 🔍</b> en haut et tape le mot écrit ci-dessous (par exemple <b>inconnues</b>).</div>

<h2>Ça bloque ? Trouve ton message</h2>
<p class="sub">Appuie sur la phrase qui ressemble à ce que ton téléphone affiche.</p>

<details><summary>« Installation bloquée », « source inconnue », « pas autorisé à installer des applis inconnues »</summary>
<p>C'est normal : Android bloque toute appli qui ne vient pas du Play Store. Il faut donner la permission <b>une seule fois</b> à l'appli qui ouvre le fichier.</p>
<ol>
<li>Sur le message, appuie sur <b class="q">« Paramètres »</b>.</li>
<li>Active <b class="q">« Autoriser cette source »</b> (ou <b>« Autoriser à partir de cette source »</b>).</li>
<li>Reviens en arrière avec la flèche, puis appuie sur <b class="q">« Installer »</b>.</li>
</ol>
<p>Pas de bouton « Paramètres » ? Va dans <b>Paramètres › Applications › Accès spécial › Installer des applis inconnues</b> (loupe 🔍 : <b>inconnues</b>), choisis l'appli avec laquelle tu ouvres le fichier (<b>Fichiers</b>, <b>Mes fichiers</b>, <b>Chrome</b>, <b>Quick Share</b> ou <b>Bluetooth</b>) et active-la.</p>
</details>

<details><summary>Play Protect : « Appli bloquée », « Appli dangereuse », « Appli non sécurisée »</summary>
<p>Play Protect ne connaît pas FIWICHAT parce qu'elle n'est pas sur le Play Store. Elle vient directement du téléphone de la personne qui te l'a donnée.</p>
<ol>
<li>Appuie sur <b class="q">« Plus de détails »</b> (ou la petite flèche ⌄).</li>
<li>Appuie sur <b class="q">« Installer quand même »</b>.</li>
<li>Si on te propose d'envoyer l'appli pour analyse, tu peux dire <b>« Ne pas envoyer »</b> (il n'y a peut-être pas internet de toute façon).</li>
</ol>
<p>Pas de bouton « Installer quand même » ? Ouvre <b>Play Store</b> › ta <b>photo</b> en haut à droite › <b>Play Protect</b> › roue ⚙ › désactive <b>« Analyser les applis avec Play Protect »</b>. Installe FIWICHAT, puis <b>réactive-le</b>.</p>
</details>

<details><summary>« Application non installée », « Le package semble non valide », « conflit avec un package existant »</summary>
<ul>
<li><b>Le fichier est arrivé à moitié</b> (envoi coupé) : supprime-le et demande qu'on te le renvoie. Il doit faire environ <b>50 Mo</b>.</li>
<li><b>Tu as déjà une ancienne FIWICHAT</b> : désinstalle-la (appui long sur l'icône › <b>Désinstaller</b>), puis recommence.</li>
<li><b>Plus de place</b> : il faut environ 200 Mo libres. Supprime quelques vidéos ou applis.</li>
<li><b>Téléphone trop ancien</b> : FIWICHAT demande <b>Android 10</b> ou plus récent (Paramètres › À propos du téléphone › Version d'Android). Sinon, va à « Discuter sans installer » plus bas.</li>
</ul>
</details>

<details><summary>Je ne trouve pas le fichier, ou il a un nom bizarre</summary>
<ul>
<li>Ouvre l'appli <b>Fichiers</b> (ou <b>Mes fichiers</b> chez Samsung) et regarde dans <b>Téléchargements</b>, puis dans les dossiers <b>Bluetooth</b> et <b>Quick Share</b>. Tape <b>fiwichat</b> dans la recherche 🔍.</li>
<li>Le fichier s'appelle <b>fiwichat.apk.zip</b>, <b>fiwichat.bin</b> ou <b>fiwichat</b> tout court ? Le Bluetooth l'a renommé. Appui long sur le fichier › <b>Renommer</b> › écris <b>fiwichat.apk</b> › OK, puis ouvre-le.</li>
<li>Le Bluetooth a <b>refusé l'appli</b> et tu n'as reçu que ce guide ? Certains téléphones refusent les applis par Bluetooth. Demande à l'autre personne de t'envoyer FIWICHAT avec <b>Quick Share</b> ou de te montrer le <b>QR code</b> (bouton « Partager FIWICHAT » › « Avec un QR code »).</li>
</ul>
</details>

<details><summary>Samsung : « Bloqué par Auto Blocker » (Blocage automatique)</summary>
<ol>
<li>Ouvre <b>Paramètres › Sécurité et confidentialité › Auto Blocker</b> (loupe 🔍 : <b>Auto Blocker</b> ou <b>Blocage automatique</b>).</li>
<li>Désactive-le, puis installe FIWICHAT.</li>
<li>Ensuite, tu peux le <b>réactiver</b> : FIWICHAT restera installée.</li>
</ol>
</details>

<details><summary>Xiaomi, Redmi, POCO : « Analyse de sécurité », « Mode pur », compte Mi</summary>
<ul>
<li>Un écran d'analyse s'affiche : attends la fin, puis appuie sur <b class="q">« Continuer l'installation »</b> ou <b class="q">« Installer quand même »</b>.</li>
<li>Message « bloqué par le mode pur / mode de sécurité » : <b>Paramètres</b> › loupe 🔍 : <b>mode pur</b> (ou <b>mode de sécurité</b>) › désactive-le, installe, puis réactive-le.</li>
<li>On te demande de te connecter au <b>compte Mi</b> ou d'attendre quelques secondes : c'est une étape de plus, accepte-la.</li>
</ul>
</details>

<details><summary>Oppo, Realme, OnePlus, Vivo : « Vérification de sécurité », mot de passe demandé</summary>
<ul>
<li>Appuie sur <b class="q">« Installer quand même »</b>, <b class="q">« Ignorer »</b> ou <b class="q">« Continuer »</b>.</li>
<li>On te demande le mot de passe de ton compte (Oppo, Vivo…) et tu ne l'as pas : <b>Paramètres</b> › loupe 🔍 : <b>vérification</b> ou <b>installer</b> › désactive la <b>vérification des applis installées</b>, puis recommence.</li>
</ul>
</details>

<details><summary>Huawei, Honor : « Mode pur », « Installation interdite »</summary>
<ul>
<li><b>Paramètres › Système et mises à jour › Mode pur</b> (loupe 🔍 : <b>mode pur</b>) › <b>Désactiver</b>, installe, puis réactive-le si tu veux.</li>
<li>Sinon, comme plus haut : active <b>« Autoriser l'installation d'applis inconnues »</b> pour l'appli Fichiers.</li>
</ul>
</details>

<details><summary>« Développeur non vérifié » ou « Ce développeur n'est pas vérifié »</summary>
<p>C'est une nouvelle règle de Google (depuis fin 2026 dans certains pays) pour les applis venues d'ailleurs que le Play Store. Il y a d'abord un simple avertissement : appuie sur <b class="q">« Installer quand même »</b>.</p>
<p>Si le téléphone refuse complètement, Google a prévu un chemin « avancé », fait exprès pour être lent :</p>
<ol>
<li>Active les <b>Options pour les développeurs</b> : <b>Paramètres › À propos du téléphone</b>, puis appuie <b>7 fois</b> sur <b>Numéro de build</b>.</li>
<li>Dans les Options pour les développeurs, ouvre le réglage des <b>applis non vérifiées</b> (loupe 🔍 : <b>non vérifié</b>) et suis les écrans : redémarrage, puis <b>attente d'un jour</b>.</li>
<li>Le lendemain, confirme avec ton empreinte ou ton code, puis installe FIWICHAT.</li>
</ol>
<p><small>Personne ne doit te guider au téléphone pendant cette étape : le téléphone te posera la question, c'est normal.</small></p>
</details>

<details><summary>Téléphone de travail, ou téléphone d'enfant (Family Link)</summary>
<p>Ces téléphones sont verrouillés par l'entreprise ou par un parent : on ne peut pas y installer d'appli soi-même. Demande au parent ou au service informatique, ou va à « Discuter sans installer » juste en dessous.</p>
</details>

<h2>Discuter sans installer</h2>
<div class="box">Rien ne marche, ou c'est un iPhone ? Tu peux discuter <b>dans le navigateur</b>, sans rien installer et sans internet. Demande à la personne qui a FIWICHAT d'appuyer sur <b>« Partager FIWICHAT » › « Il a un iPhone »</b> : scanne les codes avec l'appareil photo et le chat s'ouvre.</div>

<h2>C'est installé ? Remets la sécurité</h2>
<div class="box">Si tu as désactivé Play Protect, Auto Blocker ou le mode pur, tu peux les <b>réactiver</b> maintenant : FIWICHAT restera installée. Et toi aussi, tu peux donner l'appli à d'autres avec le bouton <b>« Partager FIWICHAT »</b> : ils recevront aussi ce mode d'emploi.</div>
$tail''';
}
