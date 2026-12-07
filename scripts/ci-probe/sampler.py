"""Temporary CI probe (not for merge): records scheduling jitter and the top CPU consumers while the tests run.

Writes JSON lines to <outdir>/sampler.jsonl. Jitter = how much later than requested a 50 ms sleep returned;
a VM-wide stall shows up here independent of the Swift runtime.
"""
import json
import os
import subprocess
import sys
import time

out = sys.argv[1]
os.makedirs(out, exist_ok=True)
log = open(os.path.join(out, "sampler.jsonl"), "a", buffering=1)
t0 = time.monotonic()
next_top = 0.0
while True:
    a = time.monotonic()
    time.sleep(0.05)
    jitter = time.monotonic() - a - 0.05
    rec = {"t": round(a - t0, 3), "jitter_ms": round(jitter * 1000, 1)}
    if a - t0 >= next_top:
        next_top = a - t0 + 3.0
        try:
            top = subprocess.run(["top", "-l", "1", "-n", "6", "-o", "cpu", "-stats", "pid,command,cpu,threads"],
                                 capture_output=True, text=True, timeout=10).stdout
            rec["top"] = [l for l in top.splitlines() if l.strip()][:14]
            rec["load"] = os.getloadavg()
        except Exception as error:  # the probe must never fail the job
            rec["top_error"] = str(error)
    log.write(json.dumps(rec) + "\n")
