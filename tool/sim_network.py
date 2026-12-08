#!/usr/bin/env python3
"""FIWICHAT - simulation de vrais téléphones sur de faux routeurs Wi-Fi.

Chaque « téléphone » (tool/sim_phone.dart, compilé) tourne dans son propre
réseau virtuel Linux (namespace) avec le vrai code réseau de l'appli. Les
« routeurs » sont des ponts Linux, qu'on peut rendre méchants : isolement
des clients, signaux « à tout le monde » bloqués, coupures, grand réseau…

À lancer en root (Linux) :
  dart compile exe tool/sim_phone.dart -o /tmp/sim_phone
  python3 tool/sim_network.py /tmp/sim_phone            # tous les scénarios
  python3 tool/sim_network.py /tmp/sim_phone isolement  # un seul
"""
import json
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time

PHONE = sys.argv[1] if len(sys.argv) > 1 else '/tmp/sim_phone'
ONLY = sys.argv[2:]
R = 'fwr'  # le namespace des routeurs
RESULTS = []


def sh(cmd, check=True):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f'{cmd}\n{r.stderr}')
    return r.stdout


def rns(cmd, check=True):
    return sh(f'ip netns exec {R} {cmd}', check)


class Phone:
    def __init__(self, name, data):
        self.name = name
        self.ns = f'fwp-{name}'
        self.data = data
        self.proc = None
        self.q = queue.Queue()
        self.ifaces = []

    # ----- réseau -----
    def plug(self, bridge, ip, prefix=24, iface='eth0', up=True):
        """Branche le téléphone sur un routeur (un pont Linux)."""
        peer = f'{self.name[:6]}-{iface}'[:15]
        sh(f'ip link add {iface} netns {self.ns} type veth peer name {peer} netns {R}')
        rns(f'ip link set {peer} master {bridge} up')
        self.ifaces.append((iface, peer, bridge))
        if up:
            self.addr(iface, ip, prefix)
        return peer

    def addr(self, iface, ip, prefix):
        self.nsx(f'ip addr add {ip}/{prefix} dev {iface}')
        self.nsx(f'ip link set {iface} up')
        self.nsx(f'ip route replace default dev {iface}', check=False)

    def unplug(self, iface):
        self.nsx(f'ip addr flush dev {iface}')
        self.nsx(f'ip link set {iface} down')

    def nsx(self, cmd, check=True):
        return sh(f'ip netns exec {self.ns} {cmd}', check)

    def signal(self, on):
        """Coupe / rétablit le signal (tous les paquets perdus)."""
        if on:
            self.nsx('iptables -F')
        else:
            self.nsx('iptables -A INPUT ! -i lo -j DROP')
            self.nsx('iptables -A OUTPUT ! -o lo -j DROP')

    # ----- l'appli -----
    def start(self, env=None):
        self.proc = subprocess.Popen(
            ['ip', 'netns', 'exec', self.ns, PHONE, self.name, self.data],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, bufsize=1,
            env={**os.environ, **(env or {})})
        threading.Thread(target=self._read, daemon=True).start()
        msg = self._wait(lambda m: 'ready' in m, 20)
        self.id = msg['ready']

    def _read(self):
        for line in self.proc.stdout:
            try:
                self.q.put(json.loads(line))
            except ValueError:
                print(f'  [{self.name}] {line.rstrip()}')

    def _wait(self, pred, timeout):
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = self.q.get(timeout=max(0.05, end - time.time()))
            except queue.Empty:
                break
            if 'error' in m:
                raise RuntimeError(f'{self.name}: {m}')
            if pred(m):
                return m
        raise TimeoutError(f'{self.name}: pas de réponse')

    def cmd(self, c, timeout=60):
        self.proc.stdin.write(json.dumps(c) + '\n')
        self.proc.stdin.flush()
        key = 'state' if c['cmd'] == 'state' else 'ok'
        return self._wait(lambda m: key in m, timeout)

    def send(self, to, text):
        self.cmd({'cmd': 'send', 'to': to, 'text': text})

    def state(self):
        return self.cmd({'cmd': 'state'})['state']

    def texts(self, convo='tous'):
        return [m['text'] for m in self.state()['convos'].get(convo, [])]

    def stop(self):
        if self.proc and self.proc.poll() is None:
            try:
                self.cmd({'cmd': 'quit'}, 5)
            except Exception:
                pass
            try:
                self.proc.wait(3)
            except Exception:
                self.proc.kill()


HERE = os.path.dirname(os.path.abspath(__file__))


class Guest(Phone):
    """Un invité sans l'appli : la page FIWICHAT dans un vrai navigateur."""

    def start(self, env=None):
        self.proc = subprocess.Popen(
            ['ip', 'netns', 'exec', self.ns, 'node',
             os.path.join(HERE, 'sim_guest.js')],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True, bufsize=1)
        threading.Thread(target=self._read, daemon=True).start()
        self._wait(lambda m: 'ready' in m, 30)

    def cmd(self, c, timeout=60):
        self.proc.stdin.write(json.dumps(c) + '\n')
        self.proc.stdin.flush()
        m = self._wait(lambda m: m.get('ok') == c['cmd'], timeout)
        if 'fail' in m:
            raise TimeoutError(m['fail'])
        return m

    def texts(self, convo='Salon général'):
        return [x['text'] for x in self.cmd({'cmd': 'texts', 'convo': convo})['msgs']]

    def send(self, convo, text):
        self.cmd({'cmd': 'send', 'convo': convo, 'text': text})


class Net:
    def __init__(self):
        self.phones = {}
        self.tmp = tempfile.mkdtemp(prefix='fwsim')
        # Beaucoup de téléphones = beaucoup d'adresses à retenir : la table
        # ARP de Linux (partagée par tous les faux téléphones) déborde vers
        # 50 téléphones si on ne l'agrandit pas.
        sh('sysctl -qw net.ipv4.neigh.default.gc_thresh1=4096 '
           'net.ipv4.neigh.default.gc_thresh2=8192 '
           'net.ipv4.neigh.default.gc_thresh3=16384', check=False)
        sh(f'ip netns add {R}')
        rns('ip link set lo up')

    def router(self, name):
        rns(f'ip link add {name} type bridge')
        rns(f'ip link set {name} up')
        # Pas d'attente de 15 s avant que le pont laisse passer les paquets.
        rns(f'ip link set {name} type bridge forward_delay 0', check=False)
        return name

    def phone(self, name, cls=None):
        p = (cls or Phone)(name, os.path.join(self.tmp, name))
        sh(f'ip netns add {p.ns}')
        p.nsx('ip link set lo up')
        self.phones[name] = p
        return p

    def close(self):
        for p in self.phones.values():
            p.stop()
        for p in self.phones.values():
            sh(f'ip netns del {p.ns}', check=False)
        sh(f'ip netns del {R}', check=False)
        shutil.rmtree(self.tmp, ignore_errors=True)


def wait_until(pred, timeout, step=0.5):
    end = time.time() + timeout
    t0 = time.time()
    last = None
    while time.time() < end:
        try:
            last = pred()
            if last:
                return time.time() - t0
        except TimeoutError:
            pass
        time.sleep(step)
    return None


def check(scenario, what, ok, detail=''):
    RESULTS.append((scenario, what, bool(ok), detail))
    mark = 'OK ' if ok else 'ÉCHEC'
    print(f'  [{mark}] {what}' + (f' — {detail}' if detail else ''))


def knows_all(phones):
    names = {p.name for p in phones}

    def f():
        for p in phones:
            st = p.state()
            if not (names - {p.name}) <= set(st['people']):
                return False
        return True
    return f


# ======================= Scénarios =======================

def s_routeur_normal(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe', 'Dan']]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
    t = wait_until(knows_all(ps), 30)
    check('routeur', '4 téléphones se trouvent tout seuls', t is not None,
          f'en {t:.1f} s' if t else '')
    ps[0].send('tous', 'bonjour le salon')
    ps[1].send('Dan', 'secret pour Dan')
    t = wait_until(lambda: all('bonjour le salon' in p.texts() for p in ps[1:]), 15)
    check('routeur', 'message du salon reçu par tous', t is not None,
          f'en {t:.2f} s' if t else '')
    t = wait_until(lambda: ps[3].texts('Ben') == ['secret pour Dan'], 15)
    check('routeur', 'message privé reçu par le bon destinataire', t is not None)
    leak = [p.name for p in (ps[0], ps[2])
            if 'Ben' in p.state()['convos'] or 'Dan' in p.state()['convos']]
    check('routeur', 'les autres ne voient pas le message privé', not leak, str(leak))
    t = wait_until(lambda: ps[1].state()['convos']['Dan'][0]['delivered'], 15)
    check('routeur', 'accusé de réception revenu à l\'expéditeur', t is not None)


def s_isolement(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    peers = []
    for i, p in enumerate(ps):
        peers.append(p.plug(br, f'10.10.0.{10 + i}'))
    for x in peers:  # le routeur isole les clients (Wi-Fi « invités »)
        rns(f'bridge link set dev {x} isolated on')
    for p in ps:
        p.start()
    time.sleep(12)
    sts = [p.state() for p in ps]
    check('isolement', 'routeur qui isole : personne ne se voit (attendu)',
          all(s['lanPeers'] == 0 for s in sts), str([s['lanPeers'] for s in sts]))
    check('isolement', 'l\'appli sait qu\'elle est seule sur ce Wi-Fi (alerte)',
          all(s['alone'] for s in sts))
    check('isolement', 'appel adresse par adresse tenté',
          all(s['sweeps'] >= 1 for s in sts), str([s['sweeps'] for s in sts]))
    ps[0].send('tous', 'écrit pendant l\'isolement')
    # On désactive l'isolement (réglage du routeur corrigé).
    for x in peers:
        rns(f'bridge link set dev {x} isolated off')
    t = wait_until(knows_all(ps), 40)
    check('isolement', 'réglage corrigé : ils se retrouvent tout seuls',
          t is not None, f'en {t:.1f} s' if t else '')
    t = wait_until(lambda: all('écrit pendant l\'isolement' in p.texts()
                               for p in ps[1:]), 20)
    check('isolement', 'le message écrit pendant l\'isolement arrive', t is not None)


def s_broadcast_bloque(net):
    br = net.router('br0')
    rns('ebtables -A FORWARD -p IPv4 --ip-proto udp --ip-dport 45454 '
        '-d ff:ff:ff:ff:ff:ff -j DROP')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    for i, p in enumerate(ps):
        p.plug(br, f'192.168.1.{20 + 40 * i}')
        p.start()
    t = wait_until(knows_all(ps), 45)
    check('broadcast', 'signaux « à tout le monde » bloqués : trouvés quand même',
          t is not None, f'en {t:.1f} s' if t else '')
    ps[2].send('tous', 'ça passe')
    t = wait_until(lambda: all('ça passe' in p.texts() for p in ps[:2]), 15)
    check('broadcast', 'messages qui passent', t is not None)


def s_grand_reseau(net):
    br = net.router('br0')
    rns('ebtables -A FORWARD -p IPv4 --ip-proto udp --ip-dport 45454 '
        '-d ff:ff:ff:ff:ff:ff -j DROP')
    a, b = net.phone('Ana'), net.phone('Ben')
    a.plug(br, '10.20.0.10', 22)
    b.plug(br, '10.20.3.200', 22)
    a.start()
    b.start()
    # Sans connaître la taille du réseau : FIWICHAT n'appelle que 254 adresses.
    time.sleep(8)
    before = a.state()['lanPeers']
    check('grand réseau', 'sans la taille du réseau : pas trouvé (témoin)',
          before == 0, f'voisins={before}')
    # Android donne la taille du réseau (/22 = 1022 adresses).
    a.cmd({'cmd': 'prefix', 'ip': '10.20.0.10', 'prefix': 22})
    b.cmd({'cmd': 'prefix', 'ip': '10.20.3.200', 'prefix': 22})
    t = wait_until(knows_all([a, b]), 45)
    check('grand réseau', 'avec la taille du réseau (/22) : trouvés',
          t is not None, f'en {t:.1f} s' if t else '')


def s_changement_routeur(net):
    """Un téléphone part d'un routeur à l'autre (pas reliés entre eux) et
    apporte les messages d'un groupe à l'autre."""
    r1, r2 = net.router('br1'), net.router('br2')
    ana, ben = net.phone('Ana'), net.phone('Ben')
    max_, zoe = net.phone('Max'), net.phone('Zoe')
    ana.plug(r1, '10.1.0.10')
    ben.plug(r1, '10.1.0.11')
    max_.plug(r1, '10.1.0.12')
    max_.plug(r2, '10.2.0.12', iface='eth1', up=False)
    zoe.plug(r2, '10.2.0.13')
    for p in (ana, ben, max_, zoe):
        p.start()
    # Zoe a croisé Ana avant (elles connaissent leurs clés) : Max passe
    # d'abord par le routeur 2 puis revient.
    max_.unplug('eth0')
    max_.addr('eth1', '10.2.0.12', 24)
    t = wait_until(knows_all([max_, zoe]), 40)
    check('changement', 'Max passe au routeur 2 et retrouve Zoé', t is not None,
          f'en {t:.1f} s' if t else '')
    max_.unplug('eth1')
    max_.addr('eth0', '10.1.0.12', 24)
    t = wait_until(knows_all([ana, ben, max_]), 40)
    check('changement', 'Max revient au routeur 1', t is not None,
          f'en {t:.1f} s' if t else '')
    # Pendant que Max est au routeur 1, Ana écrit au salon et à Zoé (absente).
    ana.send('tous', 'nouvelles du routeur 1')
    ana.send('Zoe', 'privé pour Zoé') if 'Zoe' in ana.state()['people'] else None
    wait_until(lambda: 'nouvelles du routeur 1' in max_.texts(), 10)
    # Max repart au routeur 2 : il apporte le salon à Zoé.
    max_.unplug('eth0')
    max_.addr('eth1', '10.2.0.12', 24)
    t = wait_until(lambda: 'nouvelles du routeur 1' in zoe.texts(), 60)
    check('changement', 'Zoé (routeur 2) reçoit le salon du routeur 1 grâce à Max',
          t is not None, f'en {t:.1f} s' if t else '')
    zoe.send('tous', 'réponse du routeur 2')
    wait_until(lambda: 'réponse du routeur 2' in max_.texts(), 10)
    max_.unplug('eth1')
    max_.addr('eth0', '10.1.0.12', 24)
    t = wait_until(lambda: 'réponse du routeur 2' in ana.texts()
                   and 'réponse du routeur 2' in ben.texts(), 60)
    check('changement', 'la réponse de Zoé revient au routeur 1', t is not None,
          f'en {t:.1f} s' if t else '')
    for p in (ana, ben, max_, zoe):
        tx = p.texts()
        check('changement', f'pas de doublon chez {p.name}',
              len(tx) == len(set(tx)), str(tx))


def s_coupure_photo(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
    wait_until(knows_all(ps), 30)
    size = 2_500_000
    # Ben perd le signal en plein milieu de l'envoi, pendant 25 s.
    def cut():
        time.sleep(3)
        ps[1].signal(False)
        time.sleep(25)
        ps[1].signal(True)
    th = threading.Thread(target=cut)
    th.start()
    r = ps[0].cmd({'cmd': 'photo', 'to': 'tous', 'size': size, 'seed': 5,
                   'caption': 'grosse photo'}, 120)
    th.join()

    def got(p):
        c = p.state()['convos'].get('tous', [])
        return any(m.get('sha') == r['sha'] for m in c)
    t = wait_until(lambda: got(ps[2]), 60)
    check('coupure', 'photo 2,5 Mo reçue par Chloé (sans coupure)', t is not None,
          f'envoi {r["ms"] / 1000:.1f} s')
    t = wait_until(lambda: got(ps[1]), 120)
    check('coupure', 'Ben, coupé 25 s pendant l\'envoi, reçoit la photo entière '
          '(empreinte identique)', t is not None,
          f'{t:.1f} s après le retour' if t else '')


def s_grosse_photo(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
    wait_until(knows_all(ps), 30)
    t0 = time.time()
    r = ps[0].cmd({'cmd': 'photo', 'to': 'Ben', 'size': 8_000_000, 'seed': 9,
                   'caption': 'vidéo privée'}, 240)

    def got(p):
        return any(m.get('sha') == r['sha']
                   for m in p.state()['convos'].get('Ana', []))
    t = wait_until(lambda: got(ps[1]), 180)
    total = time.time() - t0
    check('grosse photo', 'fichier privé de 8 Mo reçu entier par le routeur',
          t is not None, f'{total:.0f} s au total (envoi {r["ms"] / 1000:.0f} s)')
    c = ps[2].state()['convos']
    check('grosse photo', 'le relais / voisin ne l\'a pas',
          'Ana' not in c and all('sha' not in m for m in c.get('tous', [])))


def s_redemarrage(net):
    br = net.router('br0')
    a, b = net.phone('Ana'), net.phone('Ben')
    a.plug(br, '10.10.0.10')
    b.plug(br, '10.10.0.11')
    a.start()
    b.start()
    wait_until(knows_all([a, b]), 30)
    a.send('tous', 'avant')
    wait_until(lambda: 'avant' in b.texts(), 10)
    b.stop()  # Ben ferme l'appli (ou son téléphone s'éteint)
    a.send('tous', 'pendant que Ben était éteint')
    a.send('Ben', 'privé pendant l\'arrêt')
    time.sleep(2)
    b.start()  # même identité, historique gardé
    t = wait_until(lambda: b.texts() == ['avant', 'pendant que Ben était éteint']
                   and b.texts('Ana') == ['privé pendant l\'arrêt'], 60)
    check('redémarrage', 'après redémarrage, Ben récupère salon et privé, '
          'sans doublon', t is not None, str(b.texts()) if t is None else f'en {t:.1f} s')
    t = wait_until(lambda: a.state()['convos']['Ben'][0]['delivered'], 30)
    check('redémarrage', 'Ana voit « reçu »', t is not None)


def s_invite(net):
    br = net.router('br0')
    ana, ben = net.phone('Ana'), net.phone('Ben')
    gina = net.phone('Gina', Guest)
    ana.plug(br, '10.10.0.10')
    ben.plug(br, '10.10.0.11')
    gina.plug(br, '10.10.0.50')
    ana.start(env={'FW_GUEST_ASSETS': os.path.join(HERE, '..', 'assets', 'guest')})
    ben.start()
    wait_until(knows_all([ana, ben]), 30)
    ana.send('tous', 'avant l\'invité')
    wait_until(lambda: 'avant l\'invité' in ben.texts(), 10)
    gina.start()
    gina.cmd({'cmd': 'open', 'url': 'http://10.10.0.10:8080', 'name': 'Gina'})
    t = wait_until(lambda: {'Ana', 'Ben'} <= set(
        gina.cmd({'cmd': 'people'})['people']), 30)
    check('invité', 'la page invité voit Ana et Ben', t is not None)
    t = wait_until(lambda: 'avant l\'invité' in gina.texts(), 15)
    check('invité', 'l\'invité reçoit les messages d\'avant son arrivée', t is not None)
    gina.send('Salon général', 'bonjour de l\'invité')
    t = wait_until(lambda: 'bonjour de l\'invité' in ben.texts()
                   and 'bonjour de l\'invité' in ana.texts(), 15)
    check('invité', 'message de l\'invité reçu par les téléphones', t is not None)
    wait_until(lambda: 'Gina' in ben.state()['people'], 20)
    ben.send('Gina', 'privé pour Gina')
    t = wait_until(lambda: 'privé pour Gina' in gina.texts('Ben'), 20)
    check('invité', 'message privé reçu par l\'invité', t is not None)
    t = wait_until(lambda: ben.state()['convos']['Gina'][0]['delivered'], 20)
    check('invité', 'Ben voit « reçu » (accusé envoyé par la page)', t is not None)
    gina.send('Ben', 'réponse privée')
    t = wait_until(lambda: ben.texts('Gina')[-1:] == ['réponse privée'], 20)
    check('invité', 'message privé de l\'invité reçu par Ben', t is not None)
    sa = ana.state()['convos']
    check('invité', 'le téléphone hôte (relais) ne lit pas les privés',
          'Gina' not in sa and 'Ben' not in sa, str(list(sa)))
    gina.cmd({'cmd': 'reload'})
    t = wait_until(lambda: gina.texts() == ['avant l\'invité', 'bonjour de l\'invité'], 20)
    check('invité', 'page rechargée : le salon revient (y compris mes messages)',
          t is not None, '' if t else str(gina.texts()))
    t = wait_until(lambda: 'privé pour Gina' in gina.texts('Ben'), 20)
    check('invité', 'page rechargée : le message privé revient (chiffré pour moi)',
          t is not None)
    q = gina.cmd({'cmd': 'quit'})
    check('invité', 'aucune erreur dans la page', not q['errors'], str(q['errors'])[:200])


def s_signal_instable(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
    wait_until(knows_all(ps), 30)
    sent = []
    # Ben a un signal qui va et vient pendant 70 s ; tout le monde écrit.
    for k in range(14):
        ps[1].signal(k % 2 == 1)
        for p in ps:
            txt = f'{p.name} {k}'
            p.send('tous', txt)
            sent.append(txt)
        time.sleep(5 if k % 3 else 9)
    ps[1].signal(True)
    t = wait_until(lambda: all(sorted(p.texts()) == sorted(sent) for p in ps), 120, 2)
    check('signal instable', f'{len(sent)} messages : tout le monde a tout, une fois',
          t is not None, '' if t else str([len(p.texts()) for p in ps]))


def s_foule(net):
    br = net.router('br0')
    names = ['Ana', 'Ben', 'Chloe', 'Dan', 'Eva', 'Fred', 'Gus', 'Hugo']
    ps = [net.phone(n) for n in names]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
    t = wait_until(knows_all(ps), 40)
    check('foule', '8 téléphones sur le même routeur se trouvent', t is not None,
          f'en {t:.1f} s' if t else '')
    sent = []
    for k in range(10):
        for p in ps:
            txt = f'{p.name} dit {k}'
            p.send('tous', txt)
            sent.append(txt)
    for i, p in enumerate(ps):
        p.send(names[(i + 3) % 8], f'privé de {p.name}')
    t = wait_until(lambda: all(sorted(p.texts()) == sorted(sent) for p in ps), 60, 1)
    check('foule', '80 messages envoyés en même temps : tous reçus par tous',
          t is not None, f'en {t:.1f} s' if t else str([len(p.texts()) for p in ps]))
    t = wait_until(lambda: all(
        ps[(i + 3) % 8].texts(p.name) == [f'privé de {p.name}']
        for i, p in enumerate(ps)), 30, 1)
    check('foule', '8 messages privés croisés bien arrivés', t is not None)
    r = ps[0].cmd({'cmd': 'photo', 'to': 'tous', 'size': 1_500_000, 'seed': 4}, 120)
    t = wait_until(lambda: all(any(m.get('sha') == r['sha']
                                   for m in p.state()['convos']['tous'])
                               for p in ps[1:]), 120, 1)
    check('foule', 'photo de 1,5 Mo reçue entière par les 7 autres', t is not None,
          f'en {t + r["ms"] / 1000:.1f} s' if t is not None else '')


def s_grande_foule(net):
    """30 vrais téléphones sur un routeur : tout le monde se trouve, le salon
    marche, et un message passe vite même pendant l'envoi d'une photo."""
    br = net.router('br0')
    n = int(os.environ.get('FOULE_N', '30'))
    names = [f'P{i:02d}' for i in range(n)]
    ps = [net.phone(x) for x in names]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
        time.sleep(0.2)  # les gens arrivent un par un
    t = wait_until(knows_all(ps), 120, 1)
    check('grande foule', f'{n} téléphones sur le même routeur se trouvent',
          t is not None, f'en {t:.1f} s' if t else
          str({p.name: len(p.state()['people']) for p in ps
               if len(p.state()['people']) < n - 1}))
    sent = []
    for k in range(3):
        for p in ps:
            txt = f'{p.name} dit {k}'
            p.send('tous', txt)
            sent.append(txt)
    t = wait_until(lambda: all(sorted(p.texts()) == sorted(sent) for p in ps), 90, 1)
    check('grande foule', f'{len(sent)} messages envoyés en même temps : tous reçus par tous',
          t is not None, f'en {t:.1f} s' if t else str([len(p.texts()) for p in ps]))
    # Une photo de 2 Mo part ; pendant ce temps, quelqu'un écrit.
    res = {}
    th = threading.Thread(target=lambda: res.update(
        ps[0].cmd({'cmd': 'photo', 'to': 'tous', 'size': 2_000_000, 'seed': 9}, 180)))
    th.start()
    time.sleep(1.0)
    ps[1].send('tous', 'message pendant la photo')
    # (ps[0] ne répond qu'une fois sa photo partie : on regarde les autres.)
    t = wait_until(lambda: all('message pendant la photo' in p.texts() for p in ps[2:]), 30, 0.2)
    check('grande foule', 'un message passe en quelques secondes pendant une photo',
          t is not None and t < 8, f'en {t:.1f} s' if t is not None else '')
    th.join()
    t = wait_until(lambda: all(any(m.get('sha') == res.get('sha')
                                   for m in p.state()['convos']['tous'])
                               for p in ps[1:]), 240, 2)
    check('grande foule', f'photo de 2 Mo reçue entière par les {n - 1} autres',
          t is not None, f'en {t:.1f} s' if t is not None else '')


def s_routeur_lent(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
    # Routeur loin et saturé : 15 % des paquets perdus dans chaque sens.
    for p in ps:
        for chain in ('INPUT', 'OUTPUT'):
            p.nsx(f'iptables -A {chain} ! -i lo -m statistic --mode random '
                  '--probability 0.15 -j DROP' if chain == 'INPUT' else
                  f'iptables -A {chain} ! -o lo -m statistic --mode random '
                  '--probability 0.15 -j DROP')
    for p in ps:
        p.start()
    t = wait_until(knows_all(ps), 60)
    check('routeur lent', 'trouvés malgré 15 % de pertes dans chaque sens', t is not None,
          f'en {t:.1f} s' if t else '')
    sent = []
    for k in range(10):
        for p in ps:
            sent.append(f'{p.name} {k}')
            p.send('tous', sent[-1])
        time.sleep(0.5)
    t = wait_until(lambda: all(sorted(p.texts()) == sorted(sent) for p in ps), 90, 2)
    check('routeur lent', '30 messages tous arrivés', t is not None,
          f'en {t:.1f} s' if t else str([len(p.texts()) for p in ps]))
    r = ps[0].cmd({'cmd': 'photo', 'to': 'tous', 'size': 600_000, 'seed': 2}, 120)
    t = wait_until(lambda: all(any(m.get('sha') == r['sha']
                                   for m in p.state()['convos']['tous'])
                               for p in ps[1:]), 180, 2)
    check('routeur lent', 'photo de 600 Ko arrivée entière', t is not None,
          f'en {t:.1f} s' if t else '')


def s_routeur_redemarre(net):
    br = net.router('br0')
    ps = [net.phone(n) for n in ['Ana', 'Ben', 'Chloe']]
    for i, p in enumerate(ps):
        p.plug(br, f'10.10.0.{10 + i}')
        p.start()
    wait_until(knows_all(ps), 30)
    rns('ip link set br0 down')  # le routeur redémarre (40 s)
    ps[0].send('tous', 'pendant la panne A')
    ps[2].send('tous', 'pendant la panne C')
    time.sleep(40)
    rns('ip link set br0 up')
    t = wait_until(lambda: all({'pendant la panne A', 'pendant la panne C'}
                               <= set(p.texts()) for p in ps), 60)
    check('routeur redémarré', 'après la panne, les messages écrits pendant '
          'la panne arrivent partout', t is not None, f'en {t:.1f} s' if t else '')


SCENARIOS = {
    'routeur': s_routeur_normal,
    'isolement': s_isolement,
    'broadcast': s_broadcast_bloque,
    'grand': s_grand_reseau,
    'changement': s_changement_routeur,
    'coupure': s_coupure_photo,
    'grosse': s_grosse_photo,
    'redemarrage': s_redemarrage,
    'invite': s_invite,
    'instable': s_signal_instable,
    'foule': s_foule,
    'lent': s_routeur_lent,
    'grandefoule': s_grande_foule,
    'panne': s_routeur_redemarre,
}


def main():
    for name, fn in SCENARIOS.items():
        if ONLY and name not in ONLY:
            continue
        print(f'\n=== {name} ===')
        sh(f'ip netns del {R}', check=False)
        net = Net()
        try:
            fn(net)
        except Exception as e:  # un scénario planté compte comme un échec
            check(name, 'scénario terminé sans erreur', False, repr(e)[:300])
        finally:
            net.close()
    bad = [r for r in RESULTS if not r[2]]
    print(f'\n{len(RESULTS) - len(bad)}/{len(RESULTS)} vérifications réussies')
    for r in bad:
        print('  ÉCHEC', r[0], '-', r[1], r[3])
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
