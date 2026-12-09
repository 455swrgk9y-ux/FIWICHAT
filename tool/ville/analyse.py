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
os.makedirs(OUT, exist_ok=True)

TODAY = C.Traffic()
FIXED = C.Traffic(ann_ttl=4, far_ann_every=300.0)


def bridge_relays():
    """5 vieux téléphones branchés le long de chaque pont, tous les 15 m."""
    out = []
    for bx in C.BRIDGES:
        y = float(C.river_y(bx))
        out += [(bx, y + k) for k in (-30, -15, 0, 15, 30)]
    return out


def summarize(city, net, tr, label, samples=400):
    t0 = time.time()
    L = C.load(net, tr, samples=samples)
    n = len(net.adj)
    comp = C.components(net)
    sizes = np.bincount(comp)
    rho = np.maximum(L["cpu"], L["radio"])
    er = np.array(list(L["edge_rate"].values()) or [0])
    dl = C.deliveries(net, L["cpu"], L["radio"], L["edge_rate"], tr, city, samples=900)
    reach, reach0, sdelay = C.salon_reach(net, L["cpu"], L["radio"], L["edge_rate"], tr, samples=150)
    street = [d for d in dl if d["dist"] < 150]
    near = [d for d in dl if 150 <= d["dist"] < 600]
    far = [d for d in dl if d["dist"] >= 1500]
    pocket_rate = L["unique_rate"] * (2 / tr.dm_every) / (
        2 / tr.dm_every + 1 / tr.grp_every + 1 / tr.ann_every
    )

    def pct(x):
        return round(100 * float(np.mean(x)), 1) if len(x) else None

    def med(x):
        x = [v for v in x if v is not None]
        return round(float(np.median(x)), 0) if x else None

    def p90(x):
        x = [v for v in x if v is not None]
        return round(float(np.percentile(x, 90)), 0) if x else None

    res = {
        "label": label,
        "phones": n,
        "guests": int(sum(len(v) for v in net.guests.values())),
        "islands": int(len(sizes)),
        "biggest_islands": [int(s) for s in sorted(sizes)[::-1][:4]],
        "share_in_biggest": round(float(sizes.max() / n), 3),
        "reach_16": round(L["reach"], 0),
        "sends_per_msg": round(L["sends_per_flood"], 0),
        "unique_per_s_median": round(float(np.median(L["unique_rate"])), 1),
        "unique_per_s_p90": round(float(np.percentile(L["unique_rate"], 90)), 1),
        "cpu_median": round(float(np.median(L["cpu"])), 2),
        "cpu_p90": round(float(np.percentile(L["cpu"], 90)), 2),
        "radio_median": round(float(np.median(L["radio"])), 2),
        "radio_p90": round(float(np.percentile(L["radio"], 90)), 2),
        "overloaded_share": round(float((rho > 1).mean()), 3),
        "links_over_limit": round(float((er > C.LINK_LIMIT).mean()), 3),
        "dm_ok_all": pct([d["ok"] for d in dl]),
        "dm_ok_street": pct([d["ok"] for d in street]),
        "dm_ok_near": pct([d["ok"] for d in near]),
        "dm_ok_far": pct([d["ok"] for d in far]),
        "dm_delay_med_ms": med([d["delay_ms"] for d in dl]),
        "dm_delay_p90_ms": p90([d["delay_ms"] for d in dl]),
        "salon_reach_med": int(np.median(reach)),
        "salon_reach_nodrop_med": int(np.median(reach0)),
        "salon_delay_med_ms": round(float(np.median(sdelay)), 0),
        "salon_msgs_per_min": round(float(np.median(reach0)) * 60 / tr.grp_every, 1),
        "pocket_seconds": round(300 / (L["reach"] * L["total_src"] / net.people * 2 / tr.dm_every), 0),
        "secs": round(time.time() - t0, 1),
    }
    print(json.dumps(res, ensure_ascii=False))
    return res, L, dl


def main():
    city = C.make_city()
    ad = C.spread(city)
    print("adoption finale", ad.curve[-1])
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

    scen = {}
    net0 = C.build_net(city, active)
    scen["today"], L0, dl0 = summarize(city, net0, TODAY, "Aujourd'hui")
    scen["fixed"], L1, dl1 = summarize(city, net0, FIXED, "Annonces de quartier")
    net2 = C.build_net(city, active, relays=bridge_relays())
    scen["fixed_bridges"], L2, dl2 = summarize(city, net2, FIXED, "Annonces de quartier + relais sur les ponts")
    scen["today_bridges"], _, _ = summarize(city, net2, TODAY, "Aujourd'hui + relais sur les ponts")
    results["scenarios"] = scen

    # Charge selon le nombre d'utilisateurs (soirée où tous sont en ligne).
    growth = []
    for target in (500, 2000, 5000, 10000, 20000, users):
        h = next(h for h, k in ad.curve if k >= min(target, users))
        act = ad.t_adopt <= h + 1e-9
        net = C.build_net(city, act)
        row = {"users": int(act.sum())}
        for key, tr in (("today", TODAY), ("fixed", FIXED)):
            L = C.load(net, tr, samples=250)
            rho = np.maximum(L["cpu"], L["radio"])
            row[key] = {
                "overloaded": round(float((rho > 1).mean()), 3),
                "radio_median": round(float(np.median(L["radio"])), 2),
                "cpu_median": round(float(np.median(L["cpu"])), 2),
                "reach": round(L["reach"], 0),
            }
        print("croissance", row)
        growth.append(row)
    results["growth"] = growth
    json.dump(results, open(os.path.join(OUT, "resultats.json"), "w"), ensure_ascii=False, indent=1)
    xy = city.pos[:, :2]
    pickle.dump({
        "xy": xy, "phone": city.phone, "t_adopt": ad.t_adopt, "first": ad.first,
        "frames": [(h, np.where(f)[0]) for h, f in ad.frames],
        "net0_nodes": net0.nodes, "rho0": np.maximum(L0["cpu"], L0["radio"]),
        "rho1": np.maximum(L1["cpu"], L1["radio"]),
        "net2_nodes": net2.nodes, "rho2": np.maximum(L2["cpu"], L2["radio"]),
        "comp0": C.components(net0), "comp2": C.components(net2),
        "edges0": [(a, b) for a in range(len(net0.adj)) for b in net0.adj[a] if a < b],
        "dl0": dl0, "dl1": dl1, "dl2": dl2,
        "relays": bridge_relays(),
    }, open(os.path.join(OUT, "data.pkl"), "wb"))


if __name__ == "__main__":
    main()
