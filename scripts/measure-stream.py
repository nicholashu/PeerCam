#!/usr/bin/env python3
"""Passive estimate for PeerCam TLS 1.2 PSK receiver ACK cadence (30 bytes per ACK)."""
import argparse, csv, io, statistics, subprocess, sys
p = argparse.ArgumentParser()
p.add_argument('--pid', required=True, type=int)
p.add_argument('--seconds', default=6, type=int)
p.add_argument('--minimum-fps', default=12, type=float)
a = p.parse_args()
r = subprocess.run(['nettop','-n','-x','-d','-L',str(a.seconds+1),'-s','1','-p',str(a.pid),'-P','-J','bytes_in,bytes_out'], text=True, capture_output=True, check=True)
rows = [row for row in csv.reader(io.StringIO(r.stdout)) if row and row[0].startswith('PeerCam.')]
if len(rows)<3:
    print('FAIL: no live PeerCam connection samples'); sys.exit(2)
# The initial sample is lifetime totals. Each subsequent sample is one second.
fps = [float(row[2])/30 for row in rows[1:] if len(row)>2]
median = statistics.median(fps)
print('Estimated delivered frames/s from encrypted one-byte ACKs:', ', '.join(f'{v:.1f}' for v in fps))
print(f'{"PASS" if median >= a.minimum_fps else "FAIL"}: median {median:.1f} fps; minimum {a.minimum_fps:g}')
sys.exit(0 if median >= a.minimum_fps else 1)
