import 'package:fiwichat/guest_server.dart';
import 'package:fiwichat/install_guide.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group("mode d'emploi joint à l'appli", () {
    test('le fichier se lit sans internet ni script, sur tout téléphone', () {
      final f = kInstallGuideFile;
      expect(f, startsWith('<!doctype html>'));
      expect(f, contains('<meta charset="utf-8">'));
      // Rien à charger ailleurs : pas de script, pas d'image ou de style externe.
      expect(f, isNot(contains('<script')));
      expect(f, isNot(contains('<link')));
      expect(f, isNot(contains('src=')));
      expect(f, isNot(contains('http')));
      // Pas de bouton de téléchargement (l'appli est déjà arrivée à côté).
      expect(f, isNot(contains('/fiwichat.apk')));
      expect(f, contains('Tu as reçu 2 fichiers'));
      expect(f, contains('fiwichat.apk'));
      expect(f, contains(kInstallGuideFileName));
    });

    test('il couvre les refus courants, marque par marque', () {
      for (final g in [kInstallGuideFile, kInstallerPage]) {
        for (final mot in [
          'Autoriser cette source',
          'Installer des applis inconnues',
          'Play Protect',
          'Installer quand même',
          'Application non installée',
          'Android 10',
          'Renommer',
          'Auto Blocker',
          'Xiaomi',
          'Mode pur',
          'Oppo',
          'Huawei',
          'Développeur non vérifié',
          'Family Link',
          'Discuter sans installer',
          'réactiver',
        ]) {
          expect(g, contains(mot), reason: mot);
        }
        // Chaque problème est une section qu'on ouvre d'un doigt.
        expect('<details>'.allMatches(g).length, greaterThanOrEqualTo(9));
        expect(
          '<details>'.allMatches(g).length,
          '</details>'.allMatches(g).length,
        );
      }
    });

    test('le nom du fichier est simple (accepté par le code Android)', () {
      expect(
        RegExp(r'^[A-Za-z0-9_-]{1,80}\.html$').hasMatch(kInstallGuideFileName),
        isTrue,
      );
      expect(kInstallGuideFileName, startsWith('LISEZ-MOI'));
    });

    test('le partage envoie le guide avec l\'appli', () {
      final a = shareApkArgs('bluetooth');
      expect(a['via'], 'bluetooth');
      expect(a['guide'], kInstallGuideFile);
      expect(a['guideName'], kInstallGuideFileName);
    });

    test('la page /installer a le bouton, et son seul script est autorisé', () {
      expect(kInstallerPage, contains('href="/fiwichat.apk"'));
      expect(kInstallerPage, isNot(contains('Tu as reçu 2 fichiers')));
      final csp = contentSecurityPolicy(kInstallerPage);
      expect(RegExp(r"'sha256-").allMatches(csp).length, 1);
    });
  });
}
