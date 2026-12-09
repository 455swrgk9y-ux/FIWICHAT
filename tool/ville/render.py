"""Images et animation de la simulation (lit /tmp/ville/data.pkl et resultats.json).

    python3 tool/ville/render.py /tmp/ville
"""
import json
import os
import pickle
import subprocess
import sys

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402

sys.path.insert(0, os.path.dirname(__file__))
import city as C  # noqa: E402

D = sys.argv[1] if len(sys.argv) > 1 else "/tmp/ville"
d = pickle.load(open(os.path.join(D, "data.pkl"), "rb"))
R = json.load(open(os.path.join(D, "resultats.json")))

BLUE, ORANGE, AQUA = "#257de0", "#f47230", "#00b894"
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"
plt.rcParams.update({
    "font.family": "DejaVu Sans", "font.size": 11, "text.color": INK,
    "axes.edgecolor": "#bbbbbb", "axes.labelcolor": INK2, "xtick.color": INK2,
    "ytick.color": INK2, "axes.spines.top": False, "axes.spines.right": False,
})

xy = d["xy"]
lo = xy.min(0) - 120
hi = xy.max(0) + 120


def fr(n):
    return f"{int(n):,}".replace(",", " ")


def when(h):
    day = int((h) // 24) + 1 if h >= 0 else 1
    day = int(h // 24) + 1
    hh = h % 24
    return f"Jour {day} — {int(hh):02d} h {int(round((hh % 1) * 60)) % 60:02d}"


def base_map(ax):
    ax.set_xlim(lo[0], hi[0])
    ax.set_ylim(lo[1], hi[1])
    ax.set_aspect("equal")
    ax.axis("off")
    xs = np.linspace(lo[0], hi[0], 400)
    ys = C.river_y(xs)
    ax.fill_between(xs, ys - C.RIVER_HALF, ys + C.RIVER_HALF, color="#bcd9f2", lw=0, zorder=0)
    for bx in C.BRIDGES:
        y = C.river_y(bx)
        ax.plot([bx, bx], [y - 40, y + 40], color="#9a9a9a", lw=2.2, zorder=1)
    x0, y0, x1, y1 = C.PARK
    ax.add_patch(plt.Rectangle((x0, y0), x1 - x0, y1 - y0, color="#dff0d8", lw=0, zorder=0))
    ax.text((x0 + x1) / 2, (y0 + y1) / 2, "parc", ha="center", va="center", color="#6b9a5e", fontsize=9)
    # échelle 500 m
    ax.plot([hi[0] - 650, hi[0] - 150], [lo[1] + 80] * 2, color=INK2, lw=2)
    ax.text(hi[0] - 400, lo[1] + 120, "500 m", ha="center", color=INK2, fontsize=9)


# ------------------------------------------------------------ animation
def animation():
    out = os.path.join(D, "frames")
    os.makedirs(out, exist_ok=True)
    for f in os.listdir(out):
        os.remove(os.path.join(out, f))
    phone = d["phone"]
    frames = [(h, a) for h, a in d["frames"] if h <= 9 + 3 * 24 + 0.01]
    total = (phone > 0).sum()
    curve = R["adoption"]
    for k, (h, idx) in enumerate(frames):
        fig = plt.figure(figsize=(8, 9), dpi=100)
        ax = fig.add_axes([0.02, 0.17, 0.96, 0.75])
        base_map(ax)
        ax.scatter(xy[:, 0], xy[:, 1], s=0.6, c="#d4d4d4", lw=0, zorder=2)
        if len(idx):
            ax.scatter(xy[idx, 0], xy[idx, 1], s=1.4, c=BLUE, lw=0, zorder=3)
        f0 = d["first"]
        ax.scatter([xy[f0, 0]], [xy[f0, 1]], s=90, facecolors="none", edgecolors=ORANGE, lw=2, zorder=4)
        night = not C.awake(h)
        fig.text(0.04, 0.955, when(h) + ("  (nuit)" if night else ""), fontsize=17, weight="bold")
        fig.text(0.96, 0.955, f"{fr(len(idx))} personnes ont FIWICHAT", fontsize=14, ha="right", color=BLUE)
        # petite courbe en bas
        cx = fig.add_axes([0.1, 0.04, 0.84, 0.11])
        hs = np.array([c[0] for c in curve])
        ks = np.array([c[1] for c in curve])
        m = hs <= 9 + 3 * 24
        cx.plot(hs[m], ks[m], color="#cccccc", lw=1.5)
        mm = hs <= h
        cx.plot(hs[mm], ks[mm], color=BLUE, lw=2)
        cx.set_xlim(9, 9 + 72)
        cx.set_ylim(0, total)
        cx.set_xticks([9 + 24 * i for i in range(4)], ["jour 1, 9 h", "jour 2", "jour 3", "jour 4"], fontsize=8)
        cx.set_yticks([0, total], ["0", fr(total)], fontsize=8)
        cx.grid(axis="y", color=GRID, lw=0.6)
        fig.text(0.04, 0.925, "Le cercle orange : la première personne. En bleu : ceux qui ont l'appli.", fontsize=10, color=INK2)
        fig.savefig(os.path.join(out, f"f{k:04d}.png"))
        plt.close(fig)
    n = len(frames)
    # quelques images de pause à la fin
    for j in range(18):
        os.link(os.path.join(out, f"f{n - 1:04d}.png"), os.path.join(out, f"f{n + j:04d}.png"))
    mp4 = os.path.join(D, "ville-bouche-a-oreille.mp4")
    gif = os.path.join(D, "ville-bouche-a-oreille.gif")
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-framerate", "10", "-i", os.path.join(out, "f%04d.png"),
                    "-vf", "scale=800:-2", "-pix_fmt", "yuv420p", "-c:v", "libx264", mp4], check=True)
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-framerate", "10", "-i", os.path.join(out, "f%04d.png"),
                    "-vf", "scale=560:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=64[p];[b][p]paletteuse",
                    gif], check=True)
    print("animation", n, "images")


# --------------------------------------------------------------- graphiques
def chart_adoption():
    fig, ax = plt.subplots(figsize=(9, 4.2), dpi=150)
    hs = np.array([c[0] for c in R["adoption"]])
    ks = np.array([c[1] for c in R["adoption"]])
    m = hs <= 9 + 4 * 24
    for i in range(5):
        ax.axvspan(9 + 24 * i - 9 + 22.5, 9 + 24 * i - 9 + 24 + 7.5, color="#f2f2f2", lw=0)
    ax.plot(hs[m], ks[m], color=BLUE, lw=2.2)
    sm = R["city"]["smartphones"]
    ax.axhline(sm, color="#aaaaaa", lw=1, ls=(0, (3, 3)))
    ax.text(10, sm * 1.02, f"{fr(sm)} habitants ont un smartphone", color=INK2, fontsize=9, va="bottom")
    for key, lab in (("adoption_25", "1/4"), ("adoption_50", "la moitié"), ("adoption_90", "90 %")):
        h = R[key]
        k = np.interp(h, hs, ks)
        ax.plot([h], [k], "o", color=BLUE, ms=6, mec="white", mew=1.5)
        ax.annotate(f"{lab}\n{when(h)}", (h, k), xytext=(-12, 8), textcoords="offset points", ha="right", fontsize=9, color=INK)
    ax.set_xlim(9, 9 + 4 * 24)
    ax.set_ylim(0, sm * 1.12)
    ax.set_xticks([9 + 24 * i for i in range(5)], ["jour 1\n9 h", "jour 2", "jour 3", "jour 4", "jour 5"])
    ax.yaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: fr(v)))
    ax.grid(axis="y", color=GRID, lw=0.6)
    ax.set_title("Bouche-à-oreille : nombre de personnes avec FIWICHAT (bandes grises = nuits)", loc="left", fontsize=12)
    fig.tight_layout()
    fig.savefig(os.path.join(D, "1-adoption.png"))
    plt.close(fig)


def chart_growth():
    g = R["growth"]
    us = [r["users"] for r in g]
    fig, ax = plt.subplots(figsize=(9, 4.2), dpi=150)
    a = [100 * r["today"]["overloaded"] for r in g]
    b = [100 * r["all"]["overloaded"] for r in g]
    ax.plot(us, a, "-o", color=ORANGE, lw=2, ms=6, mec="white", mew=1.5)
    ax.plot(us, b, "-o", color=BLUE, lw=2, ms=6, mec="white", mew=1.5)
    ax.text(us[-1], a[-1] + 3, "appli de départ", color=INK, ha="right", fontsize=10)
    ax.text(us[-1], b[-1] + 3, "avec toutes les corrections", color=INK, ha="right", fontsize=10)
    ax.set_ylim(0, 70)
    ax.set_xlim(0, us[-1] * 1.03)
    ax.xaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: fr(v)))
    ax.yaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{int(v)} %"))
    ax.grid(axis="y", color=GRID, lw=0.6)
    ax.set_xlabel("personnes avec FIWICHAT, toutes en ligne le soir")
    ax.set_title("Part des téléphones débordés (ils perdent des paquets)", loc="left", fontsize=12)
    fig.tight_layout()
    fig.savefig(os.path.join(D, "3-debordement.png"))
    plt.close(fig)


def chart_maps():
    fig, axs = plt.subplots(1, 2, figsize=(13, 6.6), dpi=130)
    cols = ["#f3d7c8", "#f4a06f", "#c4400a"]
    for ax, rho, nodes, title in ((axs[0], d["rho0"], d["net0_nodes"], "Appli de départ"),
                                  (axs[1], d.get("rho5", d["rho4"]), d.get("net5_nodes", d["net4_nodes"]), "Après les deux tours de corrections")):
        base_map(ax)
        ax.scatter(xy[:, 0], xy[:, 1], s=0.3, c="#e2e2e2", lw=0, zorder=2)
        p = xy[nodes]
        bins = [rho < 0.5, (rho >= 0.5) & (rho <= 1), rho > 1]
        for m, c in zip(bins, cols):
            ax.scatter(p[m, 0], p[m, 1], s=1.3, c=c, lw=0, zorder=3)
        ax.set_title(f"{title} : {round(100 * float((rho > 1).mean()))} % de téléphones débordés", fontsize=12, loc="left")
    from matplotlib.lines import Line2D
    h = [Line2D([], [], marker="o", ls="", color=c, ms=7) for c in cols]
    fig.legend(h, ["tranquille (moins de la moitié de sa capacité)", "chargé", "débordé (perd des paquets)"],
               loc="lower center", ncol=3, frameon=False, fontsize=10)
    fig.suptitle("Le soir où toute la ville est en ligne : charge de chaque téléphone (radio et calcul)", x=0.02, ha="left", fontsize=13)
    fig.tight_layout(rect=(0, 0.05, 1, 0.97))
    fig.savefig(os.path.join(D, "2-charge-carte.png"))
    plt.close(fig)


def chart_islands():
    fig, axs = plt.subplots(1, 2, figsize=(13, 6.6), dpi=130)
    for ax, comp, nodes, title, relays in (
        (axs[0], d["comp0"], d["net0_nodes"], "Sans rien faire", []),
        (axs[1], d.get("comp5", d["comp4"]), d.get("net5_nodes", d["net4_nodes"]),
         "Box partagées, relais sur les ponts et alerte « groupe coupé »", d["relays"]),
    ):
        base_map(ax)
        comp = comp[: len(nodes)]
        sizes = np.bincount(comp)
        order = np.argsort(-sizes)
        p = xy[nodes]
        ax.scatter(xy[:, 0], xy[:, 1], s=0.3, c="#e2e2e2", lw=0, zorder=2)
        colors = [BLUE, AQUA]
        for rank, c in enumerate(order[:2]):
            m = comp == c
            ax.scatter(p[m, 0], p[m, 1], s=1.1, c=colors[rank], lw=0, zorder=3)
        m = ~np.isin(comp, order[:2])
        ax.scatter(p[m, 0], p[m, 1], s=1.1, c="#8a8a8a", lw=0, zorder=3)
        if relays:
            r = np.array(relays)
            ax.scatter(r[:, 0], r[:, 1], s=26, marker="s", c=ORANGE, edgecolors="white", lw=0.8, zorder=5)
            isl = d.get("island_relays") or []
            if isl:
                r = np.array(isl)
                ax.scatter(r[:, 0], r[:, 1], s=10, marker="D", c=INK, edgecolors="white", lw=0.4, zorder=5)
        n1 = sizes[order[0]] / len(nodes)
        ax.set_title(f"{title}\nle plus grand réseau relie {round(100 * n1)} % des téléphones", fontsize=12, loc="left")
    from matplotlib.lines import Line2D
    h = [Line2D([], [], marker="o", ls="", color=c, ms=7) for c in (BLUE, AQUA, "#8a8a8a")] + [
        Line2D([], [], marker="s", ls="", color=ORANGE, ms=7), Line2D([], [], marker="D", ls="", color=INK, ms=5)]
    fig.legend(h, ["plus grand réseau", "2e réseau", "petits îlots coupés", "relais sur un pont",
                   "vieux téléphone posé après l'alerte"],
               loc="lower center", ncol=5, frameon=False, fontsize=9)
    fig.suptitle("Qui peut joindre qui, de proche en proche (couleur = même réseau)", x=0.02, ha="left", fontsize=13)
    fig.tight_layout(rect=(0, 0.05, 1, 0.97))
    fig.savefig(os.path.join(D, "4-ilots-ponts.png"))
    plt.close(fig)


def chart_delivery():
    sc = R["scenarios"]
    keys = [("today", "Appli de départ", "#c9c9c9"), ("all", "1re version des corrections", ORANGE),
            ("v5", "Après les deux tours", BLUE), ("v5_6h", "… livrés dans les 6 h", AQUA)]
    sc = dict(R.get("paired") or sc)  # mêmes 2 000 messages pour les trois versions
    v = sc["v5"]
    sc["v5_6h"] = {"dm_street": v["dm_street"], "dm_quarter": v["dm_quarter_6h"],
                   "dm_town": v["dm_town_6h"], "dm_far": v["dm_far_6h"]}
    cats = [("dm_street", "dans sa rue\n(< 150 m)"), ("dm_quarter", "dans le quartier\n(150-600 m)"),
            ("dm_town", "en ville\n(0,6-1,5 km)"), ("dm_far", "à l'autre bout\n(> 1,5 km)")]
    fig, ax = plt.subplots(figsize=(9, 4.4), dpi=150)
    w = 0.2
    for j, (k, lab, col) in enumerate(keys):
        vals = [sc[k][c] or 0 for c, _ in cats]
        xs = np.arange(len(cats)) + (j - 1.5) * w
        ax.bar(xs, vals, w - 0.03, color=col, label=lab)
        for x, v in zip(xs, vals):
            ax.text(x, v + 1.5, f"{int(v)} %", ha="center", fontsize=8, color=INK)
    ax.set_xticks(np.arange(len(cats)), [c for _, c in cats])
    ax.set_ylim(0, 105)
    ax.yaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{int(v)} %"))
    ax.grid(axis="y", color=GRID, lw=0.6)
    ax.legend(frameon=False, fontsize=8, loc="upper right", ncol=2)
    ax.set_title("Messages privés qui arrivent (les mêmes 2 000 messages), le soir où toute la ville est en ligne", loc="left", fontsize=11)
    fig.tight_layout()
    fig.savefig(os.path.join(D, "5-prives.png"))
    plt.close(fig)


if __name__ == "__main__":
    chart_delivery()
    chart_adoption()
    chart_growth()
    chart_maps()
    chart_islands()
    if "--no-anim" not in sys.argv:
        animation()
