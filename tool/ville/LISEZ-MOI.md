# Simulation d'une ville entière sur FIWICHAT

Une ville de 40 000 habitants pendant une coupure d'internet : une personne
commence, l'appli se répand de voisin à voisin, puis tout le monde est en
ligne le même soir. On mesure la charge de chaque téléphone, les messages
livrés et les délais, avec les règles de `lib/mesh.dart`.

    pip install numpy scipy matplotlib
    python3 tool/ville/analyse.py /tmp/ville     # simulation (~2 min)
    python3 tool/ville/render.py /tmp/ville      # images + animation (ffmpeg)

Vérification avec le vrai code de l'appli (un quartier de 200 téléphones) :

    python3 tool/ville/export_patch.py 200 /tmp/quartier.json
    QUARTIER=/tmp/quartier.json flutter test test/ville/quartier_test.dart

`test/ville/bench_test.dart` mesure la taille des paquets et le temps de
calcul (signature, essai d'ouverture d'un message privé) utilisés par le
modèle.
