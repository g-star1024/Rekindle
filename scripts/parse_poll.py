#!/usr/bin/env python3
import re, sys

path = sys.argv[1] if len(sys.argv) > 1 else '/tmp/fps_battle.txt'
snaps = []  # list of (snap_id, [timestamps])
cur_id, cur_ts = None, []
with open(path) as f:
    for line in f:
        line = line.strip()
        m = re.match(r'--- snap (\d+) ---', line)
        if m:
            if cur_id is not None:
                snaps.append((cur_id, cur_ts))
            cur_id, cur_ts = int(m.group(1)), []
            continue
        parts = line.split('\t')
        if len(parts) == 3 and parts[1].isdigit() and int(parts[1]) > 0:
            cur_ts.append(int(parts[1]))
if cur_id is not None:
    snaps.append((cur_id, cur_ts))

print(f"total snaps: {len(snaps)}")
prev_set = None
rates = []
for sid, ts in snaps:
    s = set(ts)
    if prev_set is not None:
        new = len(s - prev_set)
        rates.append((sid, new, new / 2.0))
    prev_set = s

for sid, new, fps in rates:
    bar = '#' * int(fps * 2)
    print(f"snap {sid:2d} (+{(sid-1)*2}-{sid*2}s): new={new:3d} fps={fps:5.1f} {bar}")

if rates:
    vals = [r[2] for r in rates if r[1] > 0]
    if vals:
        print(f"\nactive windows: {len(vals)}/{len(rates)}, avg={sum(vals)/len(vals):.1f} fps, max={max(vals):.1f}, min={min(vals):.1f}")
