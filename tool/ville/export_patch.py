"""Exporte un quartier (200 téléphones) du réseau de la ville, pour le faire
tourner avec le VRAI code de l'appli (test/ville/quartier_test.dart)."""
import json, sys, random, numpy as np
sys.path.insert(0, '.')
import city as C
N = int(sys.argv[1]) if len(sys.argv) > 1 else 200
c = C.make_city()
t = C.spread(c).t_adopt
net = C.build_net(c, np.isfinite(t))
comp = C.components(net)
big = np.bincount(comp).argmax()
rng = random.Random(4)
start = rng.choice([i for i in range(len(net.adj)) if comp[i] == big])
# boule autour d'un téléphone (les plus proches en nombre de liaisons)
seen = [start]; S = {start}; i = 0
while len(seen) < N:
    for b in net.adj[seen[i]]:
        if b not in S and len(seen) < N:
            S.add(b); seen.append(b)
    i += 1
loc = {g: k for k, g in enumerate(seen)}
links = []
for a in seen:
    for b in net.adj[a]:
        if b in S and a < b:
            links.append([loc[a], loc[b], 'wifi' if net.kind[(a, b)] == 'wifi' else 'proche'])
srcs = rng.sample(range(N), 12)
adj = [[] for _ in range(N)]
for a, b, k in links:
    adj[a].append(b); adj[b].append(a)
sub = C.Net(np.arange(N), [sorted(x) for x in adj], {}, {}, 0)
pred = []
for s in srcs:
    tot = 0
    for rep in range(20):
        f = C.flood(sub, s, ttl=16, rng=random.Random(rep))
        tot += len(f.sends)
    pred.append({'src': s, 'sends': tot / 20, 'reach': len(f.hop) - 1})
json.dump({'n': N, 'links': links, 'sources': srcs, 'python': pred}, open(sys.argv[2] if len(sys.argv) > 2 else '/tmp/quartier.json', 'w'))
print(N, 'téléphones', len(links), 'liaisons', 'wifi', sum(l[2]=='wifi' for l in links))
print(pred)
