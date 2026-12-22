#!/usr/bin/env python3
"""Reusable analyzer for BeamNG.Earth Rally AI test runs (earthRally-ai-runs.json).

Usage examples:
  python addons/earth_rally/tests/analyze_runs.py                # last 2 runs + comparison vs best stock
  python addons/earth_rally/tests/analyze_runs.py --last 5       # summary of last 5 runs
  python addons/earth_rally/tests/analyze_runs.py --compare 3 21 # sector-by-sector compare of run #3 vs #21
  python addons/earth_rally/tests/analyze_runs.py --incidents 21 # detailed incidents for run #21
"""
import argparse
import json
import os
import sys

DEFAULT_PATH = os.path.expandvars(
    r'%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\settings\earthRally-ai-runs.json'
)


def fmt_time(sec):
    if sec is None:
        return '-'
    m = int(sec // 60)
    s = sec - m * 60
    return f'{m}:{s:05.2f} ({sec:.2f}s)'


def time_at_s(run, target_s):
    samples = run.get('samples') or []
    for a, b in zip(samples, samples[1:]):
        if a['s'] <= target_s <= b['s'] and b['s'] > a['s']:
            frac = (target_s - a['s']) / (b['s'] - a['s'])
            return a['t'] + frac * (b['t'] - a['t'])
    return None


def mode_label(cfg):
    if not cfg:
        return '?'
    ctrl = 'Custom' if cfg.get('customDriver') else 'Stock'
    rl = 'RL:On' if cfg.get('racingLine') else 'RL:Off'
    agg = cfg.get('aggression', '?')
    fric = cfg.get('staticFrictionCoefMult', '?')
    pa = 'PA' if cfg.get('pedalAssist') else 'noPA'
    return f'{ctrl} {rl} agg={agg} fric={fric} {pa}'


def is_finished(run):
    total = run.get('totalM') or 0
    reached = run.get('reachedM') or 0
    return total > 0 and reached >= total - 50 and (run.get('finishTime') or 0) > 20


def summarize_run(idx, run):
    samples = run.get('samples') or []
    speeds = [x.get('spd', 0) for x in samples]
    # Filter obvious single-frame crash physics spikes (>70 m/s) for driving max speed
    drive_max = max((v for v in speeds if v < 65), default=0.0)
    avg_spd = run.get('avgSpeed') or (sum(speeds) / len(speeds) if speeds else 0.0)
    fin = is_finished(run)
    status = fmt_time(run.get('finishTime')) if fin else f"DNF @{run.get('reachedM', 0):.0f}m ({run.get('finishTime', 0):.1f}s)"
    print(
        f"#{idx:2d} | {run.get('timestamp', '?'):20s} | {run.get('stage', '?')} | {status:22s} | "
        f"avg={avg_spd*3.6:5.1f} max={drive_max*3.6:5.1f} km/h | "
        f"cr={run.get('crashes', 0)} off={run.get('offRoadS', 0):.2f}s rep={run.get('replans', 0):2d} | "
        f"{mode_label(run.get('config'))}"
    )


def find_incidents(run):
    samples = run.get('samples') or []
    events = []
    for prev, cur in zip(samples, samples[1:]):
        if cur['t'] < 4.0:
            continue
        tags = []
        if cur['s'] < prev['s'] - 3.0:
            tags.append('RESPAWN')
        if cur.get('roadD', 0) > 5.0:
            tags.append(f"roadD={cur['roadD']:.1f}m")
        if abs(cur.get('vLat', 0)) > 3.5:
            tags.append(f"vLat={cur['vLat']:+.2f}")
        if cur.get('spd', 0) < 12.0 and prev.get('spd', 0) >= 12.0:
            tags.append('SLOW<12')
        if cur.get('spd', 0) - prev.get('spd', 0) < -8.0:
            tags.append(f"dV={cur['spd']-prev['spd']:+.1f}")
        if tags:
            events.append((cur['t'], cur['s'], cur['spd'], cur.get('roadD', 0), cur.get('vLat', 0), ', '.join(tags)))
    return events


def compare_runs(idx_a, run_a, idx_b, run_b, step=500):
    print(f"\n=== Sector comparison: #{idx_a} ({mode_label(run_a.get('config'))}) vs #{idx_b} ({mode_label(run_b.get('config'))}) ===")
    print(f"{'Dist':>6s} | {'#'+str(idx_a)+' time':>9s} | {'#'+str(idx_b)+' time':>9s} | {'Cum dT':>8s} | {'Sec dT':>8s}")
    print('-' * 52)
    max_s = int(min(run_a.get('reachedM') or 0, run_b.get('reachedM') or 0))
    prev = 0.0
    for s in range(step, max_s + 1, step):
        ta, tb = time_at_s(run_a, s), time_at_s(run_b, s)
        if ta is not None and tb is not None:
            d = tb - ta
            print(f"{s:5d}m | {ta:8.2f}s | {tb:8.2f}s | {d:+7.2f}s | {d - prev:+7.2f}s")
            prev = d
    if is_finished(run_a) and is_finished(run_b):
        fa, fb = run_a['finishTime'], run_b['finishTime']
        d = fb - fa
        print('-' * 52)
        print(f"{'FINISH':>6s} | {fa:8.2f}s | {fb:8.2f}s | {d:+7.2f}s | {d - prev:+7.2f}s")


def main():
    ap = argparse.ArgumentParser(description='Analyze BeamNG.Earth Rally AI test runs.')
    ap.add_argument('--file', default=DEFAULT_PATH, help='Path to earthRally-ai-runs.json')
    ap.add_argument('--last', type=int, default=2, help='Number of recent runs to summarize (default: 2)')
    ap.add_argument('--all', action='store_true', help='List all runs')
    ap.add_argument('--compare', type=int, nargs=2, metavar=('A', 'B'), help='Compare 1-based run indices A and B')
    ap.add_argument('--incidents', type=int, nargs='*', help='Show detected incidents for 1-based run indices')
    ap.add_argument('--step', type=int, default=500, help='Sector step in meters (default: 500)')
    args = ap.parse_args()

    with open(args.file, encoding='utf-8-sig') as f:
        runs = json.load(f).get('runs', [])
    if not runs:
        print('No runs found.')
        return

    print(f'Total runs: {len(runs)}')
    start = 0 if args.all else max(0, len(runs) - args.last)
    for i in range(start, len(runs)):
        summarize_run(i + 1, runs[i])

    if args.compare:
        a, b = args.compare
        compare_runs(a, runs[a - 1], b, runs[b - 1], step=args.step)
    elif len(runs) >= 2 and not args.all:
        compare_runs(len(runs) - 1, runs[-2], len(runs), runs[-1], step=args.step)

    # Also compare the latest finished run against the best finished Stock AI run on the same stage
    latest = runs[-1]
    if is_finished(latest) and not args.compare:
        stage = latest.get('stage')
        stock_runs = [
            (i + 1, r) for i, r in enumerate(runs)
            if r.get('stage') == stage and is_finished(r) and not (r.get('config') or {}).get('customDriver')
        ]
        if stock_runs:
            best_i, best_r = min(stock_runs, key=lambda x: x[1]['finishTime'])
            compare_runs(best_i, best_r, len(runs), latest, step=args.step)

    inc_indices = args.incidents if args.incidents is not None else ([len(runs) - 1, len(runs)] if len(runs) >= 2 else [len(runs)])
    for idx in inc_indices:
        if 1 <= idx <= len(runs):
            ev = find_incidents(runs[idx - 1])
            print(f'\n=== Incidents for #{idx} ({len(ev)} flagged samples) ===')
            for t, s, spd, rd, vl, tags in ev[:20]:
                print(f'  t={t:6.2f}s s={s:6.1f}m spd={spd:5.2f}m/s roadD={rd:4.1f}m vLat={vl:+5.2f} | {tags}')
            if len(ev) > 20:
                print(f'  ... (+{len(ev) - 20} more)')


if __name__ == '__main__':
    main()
