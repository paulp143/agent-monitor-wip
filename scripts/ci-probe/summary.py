"""Temporary CI probe (not for merge): prints a compact summary of sampler.jsonl to stdout."""
import json
import sys

rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
jit = [r["jitter_ms"] for r in rows]
print(f"PROBE samples={len(rows)} duration={rows[-1]['t']:.0f}s max_jitter_ms={max(jit):.0f} "
      f">50ms={sum(j > 50 for j in jit)} >200ms={sum(j > 200 for j in jit)} >1000ms={sum(j > 1000 for j in jit)}")
for r in rows:
    if r["jitter_ms"] > 200:
        print(f"PROBE stall t={r['t']:.1f}s jitter={r['jitter_ms']:.0f}ms")
for r in rows:
    if "top" in r:
        header = [l for l in r["top"] if l.startswith(("CPU usage", "Load Avg", "PhysMem"))]
        procs = [" ".join(l.split()[:4]) for l in r["top"] if l[:1].isdigit()][:5]
        print(f"PROBE top t={r['t']:.0f}s load={r.get('load')} | {' | '.join(header)} | {' ; '.join(procs)}")
