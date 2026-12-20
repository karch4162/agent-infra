"""Parity check for prune-deleted-notes.mjs against real graphify (INNOV-504).

Runs graphify's own build / --update code paths (the calls the skill's runbook
makes) on a synthetic wiki whose per-note extractions are fixed, so no LLM runs:
  1. full build of 6 notes, manifest saved, graph committed
  2. delete 2 notes, modify 3
  3. PRUNE (optional) then the --update runbook: detect_incremental, build_merge
     with this run's 3 re-extracted notes, to_json without force
  4. a full build of the surviving corpus, for comparison

argv: <prune-deleted-notes.mjs> <mode>  where mode is "prune" or "noprune".
Prints one JSON line. Needs graphify importable; the node test skips otherwise.
"""
import json, os, subprocess, sys, tempfile
from pathlib import Path

from graphify.build import build_from_json, build_merge
from graphify.cluster import cluster
from graphify.detect import detect_incremental, save_manifest
from graphify.export import to_json

script, mode = sys.argv[1], sys.argv[2]
root = Path(tempfile.mkdtemp(prefix="brain-prune-parity-"))
os.chdir(root)
git = lambda *a: subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", *a],
                                check=True, capture_output=True)
git("init", "-q")
(root / "wiki" / "_drafts").mkdir(parents=True)
(root / "graphify-out").mkdir()

NOTES = ["a.md", "b.md", "c.md", "d.md", "_drafts/e.md", "_drafts/f.md"]


def chunk(rel, version):
    """What a semantic subagent returns for one note: 3 nodes, a link to a.md's hub."""
    stem = rel.replace("/", "_").replace(".md", "")
    ids = [f"{stem}_{i}_v{version}" for i in range(3)]
    nodes = [{"id": i, "label": i, "file_type": "concept", "source_file": rel} for i in ids]
    edges = [{"source": ids[0], "target": ids[1], "relation": "rel", "confidence": "EXTRACTED",
              "source_file": rel},
             {"source": ids[0], "target": "a_0_v0", "relation": "cites", "confidence": "EXTRACTED",
              "source_file": rel}]
    hyper = [{"id": f"h_{stem}", "label": "h", "nodes": ids, "relation": "form", "source_file": rel}]
    if rel == "a.md":  # owned by a surviving note, one member in a deleted one
        hyper.append({"id": "h_span", "label": "h", "nodes": [ids[0], "_drafts_f_0_v0"], "relation": "form",
                      "source_file": rel})
    return {"nodes": nodes, "edges": edges, "hyperedges": hyper}


def merge(chunks):
    return {k: [x for c in chunks for x in c[k]] for k in ("nodes", "edges", "hyperedges")}


def full_build(notes, version_of):
    G = build_from_json(merge([chunk(n, version_of(n)) for n in notes]), root="wiki", directed=False)
    return G


for n in NOTES:
    (root / "wiki" / n).write_text(f"# {n}\n", encoding="utf-8")
G = full_build(NOTES, lambda n: 0)
assert to_json(G, cluster(G), "graphify-out/graph.json")
corpus = {"document": [str((root / "wiki" / n).resolve()) for n in NOTES]}
save_manifest(corpus, root=Path("wiki"))
git("add", "-A")
git("commit", "-qm", "built")

DELETED = ["_drafts/e.md", "_drafts/f.md"]
MODIFIED = ["b.md", "c.md", "d.md"]
for n in DELETED:
    (root / "wiki" / n).unlink()
for n in MODIFIED:
    (root / "wiki" / n).write_text(f"# {n}\nedited\n", encoding="utf-8")

prune = None
if mode == "prune":
    p = subprocess.run(["node", script], capture_output=True, text=True,
                       env={**os.environ, "BRAIN_ROOT": str(root), "CLAUDE_PROJECT_DIR": ""})
    prune = p.stdout.strip()
    assert p.returncode == 0, prune + p.stderr

inc = detect_incremental(Path("wiki"))
deleted = list(inc.get("deleted_files", []))
new = merge([chunk(n, 1) for n in MODIFIED])
G = build_merge([new], graph_path="graphify-out/graph.json", prune_sources=deleted or None,
                root="wiki", directed=False)
wrote = to_json(G, cluster(G), "graphify-out/graph.json")

survivors = [n for n in NOTES if n not in DELETED]
F = full_build(survivors, lambda n: 1 if n in MODIFIED else 0)
graph = json.loads(Path("graphify-out/graph.json").read_text(encoding="utf-8"))
sf = lambda items: sorted({i.get("source_file") for i in items})
print(json.dumps({
    "prune": prune,
    "update_deleted_files": len(deleted),
    "wrote": wrote,
    "nodes": sorted(n["id"] for n in graph["nodes"]),
    "full_nodes": sorted(F.nodes),
    "node_sf": sf(graph["nodes"]),
    "full_node_sf": sf(d for _, d in F.nodes(data=True)),
    "edge_sf": sf(graph["links"]),
    "full_edge_sf": sf(d for _, _, d in F.edges(data=True)),
    "hyper": sorted([h["id"], sorted(h["nodes"])] for h in graph.get("hyperedges", [])),
    "full_hyper": sorted([h["id"], sorted(h["nodes"])] for h in F.graph.get("hyperedges", [])),
}))
