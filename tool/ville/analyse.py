"""Lance toute la simulation de la ville et écrit les résultats (JSON) et les
données des images dans le dossier donné.

    python3 tool/ville/analyse.py /tmp/ville
"""
import json
import os
import pickle
import sys
import time

import numpy as np

sys.path.insert(0, os.path.dirname(__file__))
import city as C  # noqa: E402

OUT = sys.argv[1] if len(sys.argv) > 1 else "/tmp/ville"
K = int(os.environ.get("VILLE_K", "200"))

TODAY = C.Plan()
NEAR = C.Plan(ann_near_ttl=4, ann_mid_every=300)
ALL = C.Plan(ann_near_ttl=4, ann_mid_every=300, geo=True, salon_auto=500, dm_adaptive=True)
# Tours 3 et 4 : 3 essais, poche des quartiers coupés, privés d'abord.
V3 = C.Plan(ann_near_ttl=4, ann_mid_every=300, geo=True, salon_auto=500, dm_adaptive=True,
            geo_tries=3, dtn=True, dm_priority=True)


def bridge_relays():
    """5 vieux téléphones branchés le long de chaque pont, tous les 15 m."""
    out = []
    for bx in C.BRIDGES:
        y = float(C.river_y(bx))
        out += [(bx, y + k) for k in (-30, -15, 0, 15, 30)]
    return out


def island_relays(net, follow=0.3, max_gap=75.0, seed=21):
    """Alerte « groupe coupé » : dans un groupe de moins de 150 téléphones,
    une fois sur trois quelqu'un suit le conseil et laisse un vieux téléphone
    branché vers les maisons d'à côté. On le compte seulement si le trou fait
    moins de 75 m (1 à 4 téléphones relais, un tous les 18 m, sur la ligne la
    plus courte : l'appli ne connaît pas la direction, d'où 1 sur 3 seulement)."""
    from scipy.spatial import cKDTree
    rng = np.random.default_rng(seed)
    comp = C.components(net)
    c = comp[: net.people]
    sz = np.bincount(c)
    xy = net.pos[: net.people, :2]
    out = []
    for g in np.where((sz > 0) & (sz < 150))[0]:
        if rng.random() >= follow:
            continue
        mine = np.where(c == g)[0]
        other = np.where((c != g) & (sz[c] > sz[g]))[0]
        if not len(other):
            continue
        d, k = cKDTree(xy[other]).query(xy[mine])
        i = int(np.argmin(d))
        gap = float(d[i])
        if gap > max_gap:
            continue
        a, b = xy[mine[i]], xy[other[k[i]]]
        m = max(1, int(np.ceil(gap / 18.0)) - 1)
        out += [tuple(a + (b - a) * (j + 1) / (m + 1)) for j in range(m)]
    return out


def summarize(net, plan, label):
    t0 = time.time()
    L = C.load2(net, plan, k=K)
    dl = C.deliveries2(net, L, plan, samples=int(os.environ.get("VILLE_DM", "2500")))
    reach, sdelay, radius = C.salon2(net, L, plan, samples=150)
    comp = C.components(net)
    sizes = np.bincount(comp[: net.people])

    def ok(lo, hi):
        x = [d["ok"] for d in dl if lo <= d["dist"] < hi]
        return round(100 * float(np.mean(x)), 0) if x else None

    def okd(lo, hi):
        x = [1.0 if d["ok"] else d.get("dtn", 0.0) for d in dl if lo <= d["dist"] < hi]
        return round(100 * float(np.mean(x)), 0) if x else None

    def med(lo, hi):
        x = [d["delay_ms"] for d in dl if lo <= d["dist"] < hi and d["delay_ms"] is not None]
        return round(float(np.median(x)) / 1000, 1) if x else None

    res = {
        "label": label,
        "phones": int(net.people),
        "share_in_biggest": round(float(sizes.max() / net.people), 3),
        "overloaded": round(float((L["rho"] > 1).mean()), 3),
        "radio_median": round(float(np.median(L["radio"])), 2),
        "cpu_median": round(float(np.median(L["cpu"])), 2),
        "wifi_p99": round(float(np.percentile(L["wifi"], 99)), 2),
        "salon_people": int(np.median(reach)),
        "salon_radius_m": int(np.median(radius)),
        "salon_delay_s": round(float(np.median(sdelay)) / 1000, 1),
        "dm_street": ok(0, 150), "dm_street_s": med(0, 150),
        "dm_quarter": ok(150, 600), "dm_quarter_s": med(150, 600),
        "dm_town": ok(600, 1500), "dm_town_s": med(600, 1500),
        "dm_far": ok(1500, 1e9), "dm_far_s": med(1500, 1e9),
        # avec la poche des quartiers coupés (livré dans les 6 h)
        "dm_town_6h": okd(600, 1500), "dm_far_6h": okd(1500, 1e9),
        "dm_quarter_6h": okd(150, 600),
        "secs": round(time.time() - t0, 1),
    }
    print(json.dumps(res, ensure_ascii=False), flush=True)
    return res, L


def main():
    os.makedirs(OUT, exist_ok=True)
    city = C.make_city()
    ad = C.spread(city)
    active = np.isfinite(ad.t_adopt)
    results = {"city": {
        "inhabitants": int(len(city.pos)),
        "smartphones": int((city.phone > 0).sum()),
        "android": int((city.phone == 1).sum()),
        "iphone": int((city.phone == 2).sum()),
        "buildings": len(city.bkind),
        "households": int(city.household.max() + 1),
    }}
    results["adoption"] = [(round(h, 2), k) for h, k in ad.curve]
    users = int(active.sum())
    for frac in (0.25, 0.5, 0.9):
        h = next(h for h, k in ad.curve if k >= frac * users)
        results["adoption_" + str(int(frac * 100))] = round(h, 2)

    n0 = C.build_net(city, active)
    nbox = C.build_net(city, active, share=0.5)
    nall = C.build_net(city, active, share=0.5, relays=bridge_relays())
    scen = {}
    scen["today"], L0 = summarize(n0, TODAY, "Appli de départ")
    scen["near"], L1 = summarize(n0, NEAR, "+ annonces de quartier")
    scen["box"], _ = summarize(nbox, NEAR, "+ box partagées avec les voisins")
    scen["compass"], _ = summarize(nbox, ALL, "+ boussole des quartiers, salon et privés à la bonne portée")
    scen["all"], L4 = summarize(nall, ALL, "+ relais sur les ponts (tout)")
    scen["v3"], _ = summarize(nall, V3, "+ privés d'abord, 3 essais, poche des quartiers coupés")
    ntrim = C.build_net(city, active, share=0.5, relays=bridge_relays(), trim_bt=4)
    scen["v4"], _ = summarize(ntrim, V3, "+ liaisons Bluetooth en double lâchées dans la foule")
    isl = island_relays(ntrim)
    print("relais posés après l'alerte groupe coupé :", len(isl), flush=True)
    n5 = C.build_net(city, active, share=0.5, relays=bridge_relays() + isl, trim_bt=4)
    scen["v5"], L5 = summarize(n5, V3, "+ alerte « groupe coupé » (relais posés par les habitants)")
    results["island_relays"] = len(isl)
    results["scenarios"] = scen

    # Box partagées : plus ou moins de box ouvertes aux voisins.
    boxes = []
    for share in (0.0, 0.25, 0.5, 0.8):
        net = C.build_net(city, active, share=share)
        L = C.load2(net, NEAR, k=K // 2)
        r, _, rad = C.salon2(net, L, NEAR, samples=80)
        boxes.append({"share": share, "radio_median": round(float(np.median(L["radio"])), 2),
                      "overloaded": round(float((L["rho"] > 1).mean()), 3),
                      "reach16": int(np.median(r)), "radius16_m": int(np.median(rad))})
        print("box", boxes[-1], flush=True)
    results["boxes"] = boxes

    growth = []
    for target in (500, 2000, 5000, 10000, 20000, users):
        h = next(h for h, k in ad.curve if k >= min(target, users))
        act = ad.t_adopt <= h + 1e-9
        row = {"users": int(act.sum())}
        for key, plan, share, rel, tb in (("today", TODAY, 0, (), 0), ("all", V3, 0.5, bridge_relays(), 4)):
            net = C.build_net(city, act, share=share, relays=rel, trim_bt=tb)
            L = C.load2(net, plan, k=K // 2)
            row[key] = {"overloaded": round(float((L["rho"] > 1).mean()), 3)}
        print("croissance", row, flush=True)
        growth.append(row)
    results["growth"] = growth
    json.dump(results, open(os.path.join(OUT, "resultats.json"), "w"), ensure_ascii=False, indent=1)
    pickle.dump({
        "xy": city.pos[:, :2], "phone": city.phone, "t_adopt": ad.t_adopt, "first": ad.first,
        "frames": [(h, np.where(f)[0]) for h, f in ad.frames],
        "net0_nodes": n0.nodes, "rho0": L0["rho"][: n0.people],
        "net4_nodes": nall.nodes, "rho4": L4["rho"][: nall.people],
        "net5_nodes": n5.nodes, "rho5": L5["rho"][: n5.people], "comp5": C.components(n5),
        "island_relays": isl,
        "comp0": C.components(n0), "comp4": C.components(nall),
        "relays": bridge_relays(),
    }, open(os.path.join(OUT, "data.pkl"), "wb"))


if __name__ == "__main__":
    main()
