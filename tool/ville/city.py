"""Ville FIWICHAT : simulation d'une ville entière pendant une coupure d'internet.

1. Une ville de 40 000 habitants est fabriquée (centre dense en immeubles,
   faubourgs en maisons, une rivière avec 3 ponts, un grand parc, une zone
   industrielle).
2. Bouche-à-oreille : une seule personne a FIWICHAT au début ; chacun
   l'explique et l'envoie (Quick Share / QR) à ses voisins, qui font pareil.
3. Le soir où tout le monde est en ligne en même temps : on construit le
   réseau radio (Wi-Fi de la box de chaque foyer + Bluetooth/Wi-Fi Direct
   Nearby entre téléphones proches, 7 liaisons max par téléphone, invités
   iPhone accrochés à un téléphone Android), puis on fait circuler les paquets
   avec les MÊMES règles que lib/mesh.dart (16 relais max, relais malin 'nb',
   annonces toutes les 22 s, anti-spam 40 paquets/s par liaison).

Les chiffres de calcul (temps de vérification d'une signature, taille des
paquets) viennent de test/ville/bench_test.dart (vrai code de l'appli).
"""
from __future__ import annotations

import json
import math
import random
from collections import defaultdict, deque
from dataclasses import dataclass, field

import numpy as np
from scipy.spatial import cKDTree

# ---------------------------------------------------------------- ville
W = 6000.0  # côté de la carte en mètres
CENTER = np.array([3000.0, 3000.0])
POP = 40_000
SMARTPHONE = 0.85  # part des habitants avec un smartphone
ANDROID = 0.72  # part d'Android parmi les smartphones (France)
BOX_ON = 0.80  # foyers dont la box Wi-Fi reste allumée (sans internet)


def river_y(x):
    return 3550 + 180 * np.sin(x / 900.0)


RIVER_HALF = 30.0  # rivière de 60 m de large
BRIDGES = [2250.0, 3050.0, 3800.0]  # abscisses des ponts
PARK = (3300, 2200, 3900, 2650)  # x0, y0, x1, y1 (parc, personne n'y habite)
INDUS = (4300, 1100, 5400, 1900)  # zone industrielle, presque vide


def in_rect(x, y, r):
    return (x >= r[0]) & (x <= r[2]) & (y >= r[1]) & (y <= r[3])


@dataclass
class City:
    pos: np.ndarray  # (n,3) mètres (x, y, hauteur)
    household: np.ndarray  # n° de foyer
    building: np.ndarray  # n° d'immeuble
    phone: np.ndarray  # 0 : pas de smartphone, 1 : Android, 2 : iPhone
    box: np.ndarray  # par foyer : box allumée ?
    bkind: list  # par immeuble : 'centre', 'ville', 'maison'


ZONES = [
    # (part de la population, nom, écart entre immeubles en m, personnes par
    #  immeuble (min, max), demi-largeur du bâtiment en m, étages max)
    (0.45, "centre", 40.0, (10, 30), 10.0, 6),
    (0.30, "ville", 32.0, (4, 10), 6.0, 3),
    (0.25, "maison", 26.0, (1, 5), 4.0, 1),
]


def make_city(seed=1) -> City:
    """La ville grandit du centre vers l'extérieur : immeubles au centre,
    petits immeubles autour, maisons en périphérie. Des terrains vides
    (commerces, écoles, parkings), une rivière de 60 m avec 3 ponts, un parc
    et une zone industrielle presque vide."""
    rng = np.random.default_rng(seed)
    pts, hh, bl, kinds = [], [], [], []
    people = 0
    b_id = h_id = 0
    for share, kind, step, (pmin, pmax), half, floors in ZONES:
        target = people + share * POP
        g = np.arange(step / 2, W, step)
        sx, sy = np.meshgrid(g, g)
        sites = np.c_[sx.ravel(), sy.ravel()] + rng.uniform(-step / 4, step / 4, (sx.size, 2))
        r = np.hypot(*(sites - CENTER).T) * (1 + 0.25 * np.sin(np.arctan2(*(sites - CENTER).T) * 3))
        order = np.argsort(r + rng.normal(0, 60, len(r)))
        used = set()
        for k in order:
            if people >= target:
                break
            x, y = sites[k]
            if abs(y - river_y(x)) < RIVER_HALF + half or in_rect(x, y, PARK):
                continue
            if in_rect(x, y, INDUS) and rng.random() > 0.03:
                continue
            # déjà pris par une zone plus centrale ?
            cx, cy = int(x // 10), int(y // 10)
            md = 0.8 * step
            rr = int(md // 10) + 1
            if any(
                math.hypot(px - x, py - y) < md
                for i in range(-rr, rr + 1)
                for j in range(-rr, rr + 1)
                for (px, py) in OCC.get((cx + i, cy + j), ())
            ):
                continue
            OCC.setdefault((cx, cy), []).append((x, y))
            if rng.random() < 0.15:
                continue  # terrain vide : commerce, école, parking
            size = int(rng.integers(pmin, pmax + 1))
            kinds.append(kind)
            left = size
            while left > 0:
                n_p = min(left, int(rng.choice([1, 1, 2, 2, 2, 3, 3, 4])))
                left -= n_p
                fx, fy = rng.uniform(-half, half, 2)
                fz = 3.0 * int(rng.integers(0, floors))
                for _ in range(n_p):
                    pts.append((x + fx + rng.uniform(-2, 2), y + fy + rng.uniform(-2, 2), fz))
                    hh.append(h_id)
                    bl.append(b_id)
                    people += 1
                h_id += 1
            b_id += 1
    OCC.clear()
    pos = np.array(pts)
    n = len(pos)
    phone = np.zeros(n, dtype=np.int8)
    has = rng.random(n) < SMARTPHONE
    andr = rng.random(n) < ANDROID
    phone[has & andr] = 1
    phone[has & ~andr] = 2
    box = rng.random(h_id) < BOX_ON
    return City(pos, np.array(hh), np.array(bl), phone, box, kinds)


OCC: dict = {}


# ------------------------------------------------------- bouche-à-oreille
@dataclass
class Adoption:
    t_adopt: np.ndarray  # heure d'adoption (inf si jamais)
    frames: list  # (heure, tableau booléen) pour l'animation
    curve: list  # (heure, nb d'utilisateurs)
    first: int


def awake(hour):
    h = hour % 24
    return 7.5 <= h < 22.5


def spread(city: City, seed=2, days=6, step_min=10):
    """Une personne commence. Chaque utilisateur, quand il est réveillé,
    explique l'appli à quelqu'un environ une fois par heure les premiers
    jours (moins ensuite : la nouveauté passe). La personne accepte souvent
    (c'est la seule façon de communiquer), un peu plus si beaucoup de ses
    voisins l'ont déjà. Android : l'appli est envoyée sans internet
    (Quick Share / QR). iPhone : il faut un Android à côté (mode invité)."""
    rng = np.random.default_rng(seed)
    n = len(city.pos)
    xy = city.pos[:, :2]
    tree = cKDTree(xy)
    users = city.phone > 0
    t = np.full(n, np.inf)
    refused = np.zeros(n, dtype=np.int16)
    # La première personne : un Android près du centre.
    d = np.hypot(*(xy - CENTER).T)
    cand = np.where((city.phone == 1) & (d < 300))[0]
    first = int(rng.choice(cand))
    start = 9.0  # coupure à 9 h du matin, jour 1
    t[first] = start
    # Voisins proches (même immeuble ou rue) : < 120 m ; quartier : < 600 m.
    near = tree.query_ball_point(xy, 120.0)
    quarter_r = 600.0
    by_house = defaultdict(list)
    for i, h in enumerate(city.household):
        by_house[h].append(i)
    frames, curve = [], []
    adopters = [first]
    hour = start
    end = start + days * 24
    dt = step_min / 60.0
    next_frame = start
    while hour < end:
        if awake(hour):
            day = (hour - start) / 24.0
            rate = 1.1 * math.exp(-day / 2.5) + 0.15  # explications par heure
            new = []
            for a in adopters:
                if rng.random() > rate * dt:
                    continue
                # Le foyer d'abord (tout de suite), puis les voisins.
                fam = [j for j in by_house[city.household[a]] if users[j] and not np.isfinite(t[j])]
                if fam:
                    new.append((fam[0], a))
                    continue
                u = rng.random()
                if u < 0.70:
                    pool = near[a]
                elif u < 0.92:
                    pool = tree.query_ball_point(xy[a], quarter_r)
                else:
                    pool = None  # famille/amis ailleurs en ville (à pied, à vélo)
                if pool is None:
                    j = int(rng.integers(0, n))
                else:
                    j = pool[int(rng.integers(0, len(pool)))]
                if not users[j] or np.isfinite(t[j]):
                    continue
                new.append((j, a))
            for j, a in new:
                if np.isfinite(t[j]):
                    continue
                # Fraction des voisins proches qui l'ont déjà : ça convainc.
                nb = near[j]
                frac = float(np.isfinite(t[nb]).mean()) if len(nb) else 0
                p = 0.55 + 0.4 * frac - 0.15 * refused[j]
                if city.phone[j] == 2:
                    # iPhone : il faut un Android à moins de 30 m qui ouvre
                    # le mode invité. On regarde s'il y en a un.
                    close = tree.query_ball_point(xy[j], 30.0)
                    if not any(city.phone[k] == 1 and np.isfinite(t[k]) for k in close):
                        p = 0
                if rng.random() < p:
                    t[j] = hour
                    for k in by_house[city.household[j]]:
                        pass
                    adopters.append(j)
                else:
                    refused[j] += 1
        if hour >= next_frame - 1e-9:
            frames.append((hour, np.isfinite(t).copy()))
            curve.append((hour, int(np.isfinite(t).sum())))
            next_frame += 0.5
        hour += dt
    frames.append((hour, np.isfinite(t).copy()))
    curve.append((hour, int(np.isfinite(t).sum())))
    return Adoption(t, frames, curve, first)


# ------------------------------------------------------------- réseau radio
@dataclass
class Net:
    nodes: np.ndarray  # indices (habitants) des téléphones Android qui relaient
    adj: list  # liste de voisins (indices locaux)
    kind: dict  # (a,b) -> 'wifi' | 'bt'
    guests: dict  # hôte local -> liste d'habitants iPhone invités
    no_host: int  # iPhones qui voudraient mais sans Android à côté
    extra: list = field(default_factory=list)  # relais ajoutés (positions)
    pos: np.ndarray = None  # positions (relais compris, à la fin)

    @property
    def people(self):
        return len(self.nodes)  # téléphones de vraies personnes (pas les relais)


def p_link(d):
    """Chance qu'une liaison Nearby (Bluetooth / Wi-Fi Direct) tienne à la
    distance d (mètres), murs compris."""
    if d < 10:
        return 0.95
    if d > 38:
        return 0.0
    return 0.95 - 0.85 * (d - 10) / 28


CALL_MAX = 5
MAX_NEARBY = 7  # appels 5 + acceptés 7, en pratique ~7 liaisons Bluetooth


WIFI_RANGE = 30.0  # portée d'une box à travers les murs (m)


def build_net(city: City, active: np.ndarray, seed=3, relays=(), share=0.0, trim_bt=0) -> Net:
    rng = np.random.default_rng(seed)
    idx = np.where(active & (city.phone == 1))[0]
    pos = city.pos[idx]
    if relays:
        pos = np.vstack([pos, np.array([(x, y, 1.0) for x, y in relays])])
    n = len(pos)
    local_house = np.concatenate([city.household[idx], -1 - np.arange(len(relays))])
    tree = cKDTree(pos)
    adj = [set() for _ in range(n)]
    kind = {}
    # Wi-Fi des box. Chaque téléphone est sur la box de son foyer (si elle
    # est allumée). Avec [share] : une partie des box est partagée aux
    # voisins (QR code de l'écran « Routeur » de l'appli) ; les téléphones à
    # portée Wi-Fi (30 m, murs compris) d'une box partagée la rejoignent (la
    # plus proche). Tous les téléphones d'une même box se voient directement.
    router = np.full(n, -1)
    for li, h in enumerate(local_house):
        if h >= 0 and city.box[h]:
            router[li] = h
    if share > 0:
        boxes = np.unique(router[router >= 0])
        opened = boxes[rng.random(len(boxes)) < share]
        if len(opened):
            bpos = np.array([pos[router == b].mean(0) for b in opened])
            btree = cKDTree(bpos)
            dist, k = btree.query(pos[: len(idx)], distance_upper_bound=WIFI_RANGE)
            ok = np.isfinite(dist)
            router[: len(idx)][ok] = opened[k[ok]]
    by_r = defaultdict(list)
    for li, r in enumerate(router):
        if r >= 0:
            by_r[r].append(li)
    for members in by_r.values():
        for a in members:
            for b in members:
                if a < b:
                    adj[a].add(b)
                    adj[b].add(a)
                    kind[(a, b)] = kind[(b, a)] = "wifi"
    # Nearby (comme transport_nearby.dart) : chaque téléphone appelle les
    # téléphones dans l'ordre où il les découvre (au hasard, un peu plus vite
    # les proches), tant qu'il a moins de 5 liaisons ; l'appelé accepte s'il
    # en a moins de 7. Un seul des deux appelle (shouldInitiate).
    deg = np.zeros(n, dtype=int)
    pairs = tree.query_pairs(38.0, output_type="ndarray")
    if len(pairs):
        d = np.linalg.norm(pos[pairs[:, 0]] - pos[pairs[:, 1]], axis=1)
        keep = rng.random(len(d)) < np.array([p_link(x) for x in d])
        # Relais fixes : posés exprès pour se voir l'un l'autre (< 20 m).
        isr = (pairs[:, 0] >= len(idx)) & (pairs[:, 1] >= len(idx))
        keep |= isr & (d < 20)
        pairs, d = pairs[keep], d[keep]
        key = rng.exponential(1.0, len(d)) * (1 + d / 40.0)
        # Les relais fixes (posés avant) ont pris leurs liaisons en premier.
        key[(pairs[:, 0] >= len(idx)) | (pairs[:, 1] >= len(idx))] = -1
        order = np.argsort(key)
        flip = rng.random(len(d)) < 0.5
        for k in order:
            a, b = int(pairs[k, 0]), int(pairs[k, 1])
            if flip[k]:
                a, b = b, a  # a appelle, b accepte
            if b in adj[a]:
                continue  # déjà reliés par la box (lien Bluetooth en trop)
            if deg[a] >= CALL_MAX or deg[b] >= MAX_NEARBY:
                continue
            adj[a].add(b)
            adj[b].add(a)
            kind[(a, b)] = kind[(b, a)] = "bt"
            deg[a] += 1
            deg[b] += 1
    if trim_bt:
        # Foule : un téléphone qui a plus de [trim_bt] liaisons Bluetooth lâche
        # celles vers un voisin qu'un autre de ses voisins touche déjà
        # (triangle) : le paquet arrive quand même, la radio respire.
        for a in range(n):
            bts = [b for b in adj[a] if kind.get((a, b)) == "bt"]
            if len(bts) <= trim_bt:
                continue
            # les plus « redondants » d'abord (le plus de voisins en commun)
            bts.sort(key=lambda b: -len(adj[a] & adj[b]))
            for b in bts:
                if sum(1 for c in adj[a] if kind.get((a, c)) == "bt") <= trim_bt:
                    break
                if b >= len(idx) or a >= len(idx):
                    continue  # on garde les relais fixes
                if not (adj[a] & adj[b]):
                    continue  # pas de triangle : liaison utile
                adj[a].discard(b)
                adj[b].discard(a)
                kind.pop((a, b), None)
                kind.pop((b, a), None)
    # Invités iPhone : accrochés au téléphone Android le plus proche (< 30 m,
    # 8 invités max par hôte).
    guests = defaultdict(list)
    no_host = 0
    gi = np.where(active & (city.phone == 2))[0]
    for g in gi:
        cand = tree.query_ball_point(city.pos[g], 30.0)
        cand = [c for c in cand if c < len(idx)]
        cand.sort(key=lambda c: np.linalg.norm(pos[c] - city.pos[g]))
        for c in cand:
            if len(guests[c]) < 8:
                guests[c].append(int(g))
                break
        else:
            no_host += 1
    net = Net(idx, [sorted(s) for s in adj], kind, dict(guests), no_host, list(relays), pos)
    net.router = router
    return net


def components(net: Net):
    n = len(net.adj)
    comp = np.full(n, -1)
    c = 0
    for s in range(n):
        if comp[s] >= 0:
            continue
        comp[s] = c
        q = [s]
        while q:
            a = q.pop()
            for b in net.adj[a]:
                if comp[b] < 0:
                    comp[b] = c
                    q.append(b)
        c += 1
    return comp


# ------------------------------------------------------ relais (règles appli)
@dataclass
class Flood:
    hop: dict  # noeud -> distance (nombre de liaisons)
    parent: dict  # noeud -> voisin qui l'a donné en premier
    sends: list  # (de, vers) chaque envoi radio
    firsts: list  # (de, vers) envoi qui a apporté le paquet en premier


def flood(net: Net, src: int, ttl=16, rng=None, drop=None, prune=True, inside=None, relay=None) -> Flood:
    """Comme MeshNode._flood / receive : le paquet part avec h=0 ; un
    téléphone qui le reçoit pour la première fois le traite puis le refait
    suivre si h+1 < 16, sauf vers un voisin que le précédent a déjà servi
    (précédent et voisin se listent mutuellement dans leurs paquets 'nb')."""
    rng = rng or random
    hop = {src: 0}
    parent = {src: None}
    sends, firsts = [], []
    frontier = [src]
    d = 0
    adj = net.adj
    while frontier and d < ttl:
        nxt = []
        rng.shuffle(frontier)
        for v in frontier:
            u = parent[v]
            uadj = set(adj[u]) if (prune and u is not None) else ()
            for w in adj[v]:
                if w == u:
                    continue
                if u is not None and prune and w in uadj:
                    continue  # le précédent l'a déjà envoyé à w
                sends.append((v, w))
                if w in hop:
                    continue
                if drop is not None and rng.random() < drop[w]:
                    continue  # téléphone débordé : paquet perdu chez lui
                hop[w] = d + 1
                parent[w] = v
                firsts.append((v, w))
                if (inside is None or inside[w]) and (relay is None or relay(v, w)):
                    nxt.append(w)  # hors du couloir : le reçoit mais ne relaie pas
        frontier = nxt
        d += 1
    return Flood(hop, parent, sends, firsts)


# ---------------------------------------------------------- charge du réseau
SIZES = {"ann": 284, "grp": 300, "dm": 618, "ack": 560, "nb": 120}
CPU_MS = 5.0  # vérification d'une signature / essai d'ouverture sur téléphone
BT_BPS = 60_000  # débit Bluetooth utile d'un téléphone (envoi + réception)
BT_HOP_MS = 40.0  # temps de base d'un relais Bluetooth
WIFI_HOP_MS = 5.0
LINK_LIMIT = 40.0  # anti-spam : paquets nouveaux par seconde et par liaison
QUEUE_MAX = 800  # file d'attente d'une liaison (link_queue.dart)


@dataclass
class Traffic:
    ann_every: float = 22.0  # secondes
    ann_ttl: int = 16
    far_ann_every: float = 0.0  # >0 : annonce lointaine plus rare
    grp_every: float = 1200.0  # un message au salon toutes les 20 min
    dm_every: float = 600.0  # un message privé toutes les 10 min (+ accusé)
    ttl: int = 16


def _flood_stats(net, srcs, ttl, rng):
    n = len(net.adj)
    recv = np.zeros(n)
    bt = np.zeros(n)
    first_edge = defaultdict(float)
    sends = 0
    reach = []
    for s in srcs:
        f = flood(net, int(s), ttl=ttl, rng=rng)
        sends += len(f.sends)
        reach.append(len(f.hop))
        for v in f.hop:
            if v != s:
                recv[v] += 1
        for a, b in f.sends:
            if net.kind.get((a, b)) == "bt":
                bt[a] += 1
                bt[b] += 1
        for e in f.firsts:
            first_edge[e] += 1
    return recv, bt, first_edge, sends / len(srcs), float(np.mean(reach))


def load(net: Net, tr: Traffic, samples=300, seed=5):
    """Charge moyenne de chaque téléphone le soir où tout le monde est en
    ligne : calcul (vérifications) et radio Bluetooth, par seconde."""
    rng = random.Random(seed)
    n = len(net.adj)
    n_guest = np.array([len(net.guests.get(i, [])) for i in range(n)])
    weight = (1 + n_guest).astype(float)  # un hôte émet aussi pour ses invités
    weight[net.people:] = 0  # les relais posés sur les ponts ne parlent pas
    total_src = weight.sum()
    srcs = np.random.default_rng(seed).choice(n, size=min(samples, n), p=weight / total_src)
    scale = total_src / len(srcs)  # chaque tirage représente `scale` personnes
    msg_rate = 1.0 / tr.grp_every + 2.0 / tr.dm_every
    msg_bytes = (SIZES["grp"] / tr.grp_every + (SIZES["dm"] + SIZES["ack"]) / tr.dm_every) / msg_rate
    ann_rate = 1.0 / tr.ann_every
    far = tr.ann_ttl < tr.ttl
    far_rate = (1.0 / tr.far_ann_every) if far else ann_rate
    r16, bt16, fe16, spf, reach = _flood_stats(net, srcs, tr.ttl, rng)
    rate16 = msg_rate + far_rate  # floods qui vont à 16 relais, par personne
    bytes16 = msg_rate * msg_bytes + far_rate * SIZES["ann"]
    recv_rate = r16 * rate16
    bt_bytes = bt16 * bytes16
    edge = {e: c * rate16 for e, c in fe16.items()}
    if far:
        rl, btl, fel, _, _ = _flood_stats(net, srcs, tr.ann_ttl, rng)
        recv_rate = recv_rate + rl * ann_rate
        bt_bytes = bt_bytes + btl * ann_rate * SIZES["ann"]
        for e, c in fel.items():
            edge[e] = edge.get(e, 0) + c * ann_rate
    unique_rate = recv_rate * scale
    cpu = unique_rate * CPU_MS / 1000.0
    radio = bt_bytes * scale / BT_BPS
    edge_rate = {e: c * scale for e, c in edge.items()}
    return {
        "cpu": cpu,
        "radio": radio,
        "unique_rate": unique_rate,
        "edge_rate": edge_rate,
        "sends_per_flood": spf,
        "reach": reach,
        "total_src": int(total_src),
    }


def drop_prob(cpu, radio, edge_rate, n):
    """Part des paquets perdus par chaque téléphone débordé (file pleine)."""
    rho = np.maximum(cpu, radio)
    p = np.where(rho > 1, 1 - 1 / np.maximum(rho, 1e-9), 0.0)
    # anti-spam par liaison : au-delà de 40 paquets nouveaux/s, refusés
    over = np.zeros(n)
    for (a, b), r in edge_rate.items():
        if r > LINK_LIMIT:
            over[b] = max(over[b], 1 - LINK_LIMIT / r)
    return np.clip(np.maximum(p, over * 0.5), 0, 0.99)


def hop_delay_ms(rho_cpu, rho_radio, kind):
    def wait(rho, service):
        if rho >= 0.98:
            return QUEUE_MAX * service  # file pleine
        return service * rho / (2 * (1 - rho))

    cpu = CPU_MS + wait(rho_cpu, CPU_MS)
    if kind == "bt":
        service = 1000.0 * 450 / BT_BPS
        return BT_HOP_MS + cpu + service + wait(rho_radio, service)
    return WIFI_HOP_MS + cpu


def deliveries(net: Net, cpu, radio, edge_rate, tr: Traffic, city: City, samples=400, seed=9):
    """Messages privés : on choisit un expéditeur et un destinataire (moitié
    dans le quartier < 600 m, moitié n'importe où en ville), et on regarde
    s'il arrive en direct, en combien de temps."""
    rng = random.Random(seed)
    n = len(net.adj)
    drop = drop_prob(cpu, radio, edge_rate, n)
    xy = net.pos[: net.people, :2]
    tree = cKDTree(xy)
    out = []
    for _ in range(samples):
        s = rng.randrange(net.people)
        u = rng.random()
        if u < 1 / 3:
            cand = tree.query_ball_point(xy[s], 150.0)
            r = cand[rng.randrange(len(cand))]
        elif u < 2 / 3:
            cand = [k for k in tree.query_ball_point(xy[s], 600.0)
                    if np.hypot(*(xy[k] - xy[s])) >= 150]
            r = cand[rng.randrange(len(cand))] if cand else s
        else:
            r = rng.randrange(net.people)
        if r == s:
            continue
        dist = float(np.hypot(*(xy[s] - xy[r])))
        f = flood(net, s, ttl=tr.ttl, rng=rng, drop=drop)
        ok = r in f.hop
        delay = None
        if ok:
            delay = 0.0
            v = r
            while f.parent[v] is not None:
                u = f.parent[v]
                delay += hop_delay_ms(cpu[v], radio[u], net.kind.get((u, v), "bt"))
                v = u
        out.append({"dist": dist, "ok": ok, "hops": f.hop.get(r), "delay_ms": delay})
    return out


def salon_reach(net: Net, cpu, radio, edge_rate, tr: Traffic, samples=150, seed=11):
    """Salon général : combien de personnes lisent un message, et en combien
    de temps (médiane)."""
    rng = random.Random(seed)
    n = len(net.adj)
    drop = drop_prob(cpu, radio, edge_rate, n)
    reach, reach_nodrop, delays = [], [], []
    for _ in range(samples):
        s = rng.randrange(net.people)
        f0 = flood(net, s, ttl=tr.ttl, rng=rng)
        f = flood(net, s, ttl=tr.ttl, rng=rng, drop=drop)
        reach_nodrop.append(len(f0.hop))
        reach.append(len(f.hop))
        # délai moyen d'arrivée
        dl = {s: 0.0}
        for v in sorted(f.hop, key=f.hop.get):
            u = f.parent[v]
            if u is None:
                continue
            dl[v] = dl[u] + hop_delay_ms(cpu[v], radio[u], net.kind.get((u, v), "bt"))
        delays.append(float(np.median(list(dl.values()))))
    return np.array(reach), np.array(reach_nodrop), np.array(delays)


# ------------------------------------------------- version 2 : tout corrigé
# Plusieurs sortes de paquets, chacune avec sa portée (nombre de relais) :
#   annonce proche (4 relais, toutes les 22 s), annonce du quartier (16,
#   toutes les 5 min), annonce lointaine (FAR, toutes les 15 min, seulement
#   avec la correction « loin »), salon, messages privés (+ accusé).
WIFI_BPS = 2_500_000  # débit utile partagé d'une box (octets/s)


@dataclass
class Plan:
    ann_near_ttl: int = 16  # 16 = appli actuelle (annonce à 16 relais / 22 s)
    ann_mid_every: float = 0.0  # >0 : annonce à 16 relais seulement toutes les X s
    far_ttl: int = 0  # >0 : annonce lointaine (X relais) toutes les far_every s
    far_every: float = 900.0
    dm_adaptive: bool = False  # portée du privé = distance du destinataire + 3
    salon_auto: int = 0  # >0 : le salon s'arrête quand il a touché ~X personnes
    geo: bool = False  # privé au loin par couloir géographique
    geo_tries: int = 2  # essais du privé au loin (2 = tour 1 ; 3 = avec l'essai à 10 min)
    dtn: bool = False  # poche des quartiers coupés (6 h)
    dm_priority: bool = False  # privés d'abord dans la file de chaque liaison
    skip_open: bool = False  # relais hors de la zone : n'essaient pas d'ouvrir
    grp_every: float = 1200.0
    dm_every: float = 600.0


def _ball_ttl(net, s, want):
    """Plus petit nombre de relais pour toucher [want] personnes (max 16)."""
    hop = {s: 0}
    fr = [s]
    d = 0
    while fr and d < 16:
        nx = []
        for v in fr:
            for w in net.adj[v]:
                if w not in hop:
                    hop[w] = d + 1
                    nx.append(w)
        fr = nx
        d += 1
        if len(hop) >= want:
            return d
    return 16


def _dist(net, s, r, cap):
    hop = {s: 0}
    fr = [s]
    d = 0
    while fr and d < cap:
        nx = []
        for v in fr:
            for w in net.adj[v]:
                if w not in hop:
                    if w == r:
                        return d + 1
                    hop[w] = d + 1
                    nx.append(w)
        fr = nx
        d += 1
    return None


def pick_recipient(net, tree, xy, s, rng):
    u = rng.random()
    if u < 1 / 3:
        c = tree.query_ball_point(xy[s], 150.0)
    elif u < 2 / 3:
        c = [k for k in tree.query_ball_point(xy[s], 600.0) if np.hypot(*(xy[k] - xy[s])) >= 150]
    else:
        return rng.randrange(net.people)
    return c[rng.randrange(len(c))] if c else s


def dm_ttl(net, plan, s, r):
    """Portée choisie par l'expéditeur : la distance (en relais) de la
    dernière annonce reçue du destinataire, + 4 ; 16 si inconnue."""
    if not plan.dm_adaptive:
        return 16
    cap = plan.far_ttl or 16
    d = _dist(net, s, r, cap)
    return 16 if d is None else min(cap, max(4, d + 4))


def load2(net: Net, plan: Plan, k=150, seed=5):
    rng = random.Random(seed)
    n = len(net.adj)
    n_guest = np.array([len(net.guests.get(i, [])) for i in range(n)])
    weight = (1 + n_guest).astype(float)
    weight[net.people:] = 0
    total = weight.sum()
    nprng = np.random.default_rng(seed)
    xy = net.pos[: net.people, :2]
    tree = cKDTree(xy)
    recv = np.zeros(n)
    bt = np.zeros(n)
    bt_dm = np.zeros(n)
    cpu_ms = np.zeros(n)  # calcul (ms par seconde) : batterie
    rbytes = defaultdict(float)
    edge = defaultdict(float)
    edge_dm = defaultdict(float)
    router = getattr(net, "router", np.full(n, -1))

    def run(ttl_of, rate, size, dm=False):
        srcs = nprng.choice(n, size=k, p=weight / total)
        f_scale = total / k * rate
        for s in srcs:
            t = ttl_of(int(s))
            if isinstance(t, tuple) and t[0] == "compass":
                f = compass_flood(net, int(s), t[1], rng)
                if t[1] not in f.hop:  # pas arrivé : 2e essai plus large
                    f2 = compass_flood(net, int(s), t[1], rng, loose=True)
                    f = Flood({**f2.hop, **f.hop}, f.parent, f.sends + f2.sends, f.firsts + f2.firsts)
            else:
                ttl, inside = t if isinstance(t, tuple) else (t, None)
                f = flood(net, int(s), ttl=ttl, rng=rng, inside=inside)
            target = t[1] if isinstance(t, tuple) and t[0] == "compass" else None
            tz = zone_id(net.pos[target, :2]) if target is not None else None
            for v in f.hop:
                if v != s:
                    recv[v] += f_scale
                    if not dm:
                        cpu_ms[v] += f_scale * CPU_MS
                    elif tz is not None and plan.skip_open and zone_id(net.pos[v, :2]) != tz:
                        cpu_ms[v] += f_scale * DM_PASS_MS  # relayé sans l'ouvrir
                    else:
                        cpu_ms[v] += f_scale * DM_OPEN_MS
            for a, b in f.sends:
                if net.kind.get((a, b)) == "bt":
                    bt[a] += f_scale * size
                    bt[b] += f_scale * size
                    if dm:
                        bt_dm[a] += f_scale * size
                        bt_dm[b] += f_scale * size
                else:
                    rbytes[router[a]] += 2 * f_scale * size  # téléphone -> box -> téléphone
            for e in f.firsts:
                edge[e] += f_scale
                if dm:
                    edge_dm[e] += f_scale

    run(lambda s: plan.ann_near_ttl, 1 / 22, SIZES["ann"])
    if plan.ann_mid_every:
        run(lambda s: 16, 1 / plan.ann_mid_every, SIZES["ann"])
    if plan.far_ttl:
        run(lambda s: plan.far_ttl, 1 / plan.far_every, SIZES["ann"])
    run(lambda s: _ball_ttl(net, s, plan.salon_auto) if plan.salon_auto else 16, 1 / plan.grp_every, SIZES["grp"])

    def dmt(s):
        r = pick_recipient(net, tree, xy, s, rng) if s < net.people else s
        if r == s:
            return 4
        if plan.geo and geo_needed(net, s, r):
            return ("compass", r)
        return dm_ttl(net, plan, s, r)

    run(dmt, 2 / plan.dm_every, (SIZES["dm"] + SIZES["ack"]) / 2, dm=True)
    cpu = recv * CPU_MS / 1000
    radio = bt / BT_BPS
    rload = {r: b / WIFI_BPS for r, b in rbytes.items() if r >= 0}
    # un téléphone sur une box saturée est aussi débordé
    wifi = np.array([rload.get(router[i], 0.0) for i in range(n)])
    return {"cpu": cpu, "radio": radio, "wifi": wifi, "unique_rate": recv,
            "edge_rate": dict(edge), "rho": np.maximum(np.maximum(cpu, radio), wifi),
            "radio_dm": bt_dm / BT_BPS, "edge_dm": dict(edge_dm), "cpu_ms": cpu_ms}


def hop_ms2(cpu_v, radio_u, kind):
    return hop_delay_ms(cpu_v, radio_u, kind)


def deliveries2(net, L, plan, samples=600, seed=9, pairs=None):
    rng = random.Random(seed)
    n = len(net.adj)
    radio = np.maximum(L["radio"], L["wifi"])
    edges = L["edge_rate"]
    if plan.dm_priority and "radio_dm" in L:
        # Les privés et accusés passent avant tout le reste dans la file de
        # chaque liaison et ont leur propre anti-spam : seuls les autres
        # privés les retardent (la box, elle, ne trie pas).
        radio = np.maximum(L["radio_dm"], L["wifi"])
        edges = L["edge_dm"]
    drop = drop_prob(L["cpu"], radio, edges, n)
    xy = net.pos[: net.people, :2]
    tree = cKDTree(xy)
    out = []
    comp = components(net) if plan.geo else None
    todo = pairs if pairs is not None else [None] * samples
    for pr in todo:
        if pr is None:
            s = rng.randrange(net.people)
            r = pick_recipient(net, tree, xy, s, rng)
        else:
            s, r = pr
        if r == s:
            continue
        tries = 1
        if plan.geo and geo_needed(net, s, r):
            f = compass_flood(net, s, r, rng, drop=drop)
            # Pas d'accusé : nouvel essai plus large après 1 min, puis après 10 min.
            for _t in range(plan.geo_tries - 1):
                if r in f.hop:
                    break
                tries += 1
                f = compass_flood(net, s, r, rng, drop=drop, loose=True)
        else:
            f = flood(net, s, ttl=dm_ttl(net, plan, s, r), rng=rng, drop=drop)
        cut = bool(comp is not None and comp[s] != comp[r])
        dtn = 0.0
        if plan.geo and plan.dtn and r not in f.hop and cut:
            # Quartier coupé : le message attend (6 h) dans la poche de ceux qui
            # l'ont relayé. Il passe dès que l'un d'eux marche jusqu'au groupe du
            # destinataire (probabilité DTN_Q par porteur, estimation prudente).
            # Seuls comptent les porteurs à moins de 300 m du bord le plus proche.
            hs = np.fromiter(f.hop.keys(), int)
            hs = hs[hs < net.people]
            if len(hs):
                dd = np.hypot(*(net.pos[hs, :2] - net.pos[r, :2]).T)
                near = int((dd <= dd.min() + 300.0).sum())
                dtn = 1.0 - (1.0 - DTN_Q) ** near
        ok = r in f.hop
        delay = None
        if ok:
            delay = 0.0
            v = r
            while f.parent[v] is not None:
                u = f.parent[v]
                delay += hop_delay_ms(L["cpu"][v], radio[u], net.kind.get((u, v), "bt"))
                v = u
        out.append({"dist": float(np.hypot(*(xy[s] - xy[r]))), "ok": ok, "delay_ms": delay,
                    "tries": tries, "dtn": dtn, "cut": cut})
    return out


def salon2(net, L, plan, samples=120, seed=11):
    rng = random.Random(seed)
    n = len(net.adj)
    drop = drop_prob(L["cpu"], np.maximum(L["radio"], L["wifi"]), L["edge_rate"], n)
    reach, delays, radius = [], [], []
    xy = net.pos[:, :2]
    for _ in range(samples):
        s = rng.randrange(net.people)
        ttl = _ball_ttl(net, s, plan.salon_auto) if plan.salon_auto else 16
        f = flood(net, s, ttl=ttl, rng=rng, drop=drop)
        reach.append(len(f.hop))
        dl = {s: 0.0}
        for v in sorted(f.hop, key=f.hop.get):
            u = f.parent[v]
            if u is None:
                continue
            dl[v] = dl[u] + hop_delay_ms(L["cpu"][v], max(L["radio"][u], L["wifi"][u]), net.kind.get((u, v), "bt"))
        delays.append(float(np.median(list(dl.values()))))
        radius.append(float(np.percentile([np.hypot(*(xy[v] - xy[s])) for v in f.hop], 90)))
    return np.array(reach), np.array(delays), np.array(radius)


# ------------------------------------- privé « au loin » : couloir géographique
# Chaque téléphone connaît sa zone (GPS, arrondie à ~100 m) et l'annonce. Un
# message privé pour quelqu'un hors de portée (plus de 16 relais) porte la
# zone de départ et la zone d'arrivée : seuls les téléphones dans un couloir
# de GEO_MARGIN mètres autour de la ligne départ -> arrivée le relaient,
# jusqu'à 200 relais.
GEO_CELL = 100.0
GEO_MARGIN = 150.0
GEO_HOPS = 200
DM_OPEN_MS = 8.0  # essayer 5 clés (mesuré 0,8 ms par clé ici, x2 sur un téléphone)
DM_PASS_MS = 0.5  # lire et faire suivre sans ouvrir
DTN_Q = 0.01  # chance qu'un porteur proche du bord rejoigne l'autre groupe en 6 h (prudent)


def zone(p):
    return np.round(p / GEO_CELL) * GEO_CELL


def corridor(net, s, r, margin=GEO_MARGIN):
    xy = zone(net.pos[:, :2])
    a, b = xy[s], xy[r]
    ab = b - a
    L2 = float(ab @ ab) or 1.0
    t = np.clip(((xy - a) @ ab) / L2, 0, 1)
    proj = a + t[:, None] * ab
    return np.hypot(*(xy - proj).T) <= margin


def geo_needed(net, s, r):
    return _dist(net, s, r, 16) is None


# ------------------------------- privé « au loin » : boussole des quartiers
# La ville est découpée en zones de ZONE m (GPS arrondi ; un téléphone sans
# GPS prend la zone la plus fréquente chez ses voisins). Chaque téléphone
# donne à ses voisins directs sa distance (en relais) vers chaque zone
# (petit paquet 'zv', jamais relayé, comme 'nb'). Un privé pour quelqu'un hors
# de portée porte la zone du destinataire : un téléphone ne le relaie que
# s'il est au moins aussi près de cette zone (en relais) que celui qui le lui
# a donné. Le message suit donc les vrais chemins (il contourne la rivière
# par un pont, le parc par les rues) au lieu d'inonder toute la ville.
ZONE = 250.0


def zone_id(p):
    return tuple(np.floor(p / ZONE).astype(int))


def zone_dist(net, target_zone):
    xy = net.pos[:, :2]
    zs = np.floor(xy / ZONE).astype(int)
    m = (zs[:, 0] == target_zone[0]) & (zs[:, 1] == target_zone[1])
    D = np.full(len(net.adj), 10**6)
    q = deque(np.where(m)[0])
    D[m] = 0
    while q:
        v = q.popleft()
        for w in net.adj[v]:
            if D[w] > D[v] + 1:
                D[w] = D[v] + 1
                q.append(w)
    return D


def compass_flood(net, s, r, rng, drop=None, local=3, loose=False):
    D = zone_dist(net, zone_id(net.pos[r, :2]))
    if D[s] >= 10**6:
        return flood(net, s, ttl=1, rng=rng, drop=drop)

    def relay(v, w):
        # plus près (ou aussi près) de la zone, ou déjà dedans / à côté
        # 1er essai : seulement en se rapprochant ; 2e essai (pas d'accusé
        # au bout d'une minute) : aussi de côté, chemin plus large.
        return D[w] < D[v] or D[w] <= 1 or (loose and D[w] == D[v])

    return flood(net, s, ttl=min(GEO_HOPS, 2 * int(D[s]) + 16), rng=rng, drop=drop, relay=relay)
