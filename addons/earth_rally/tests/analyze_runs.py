#!/usr/bin/env python3
"""Reusable analyzer for BeamNG.Earth Rally AI test runs (earthRally-ai-runs.json).

Usage examples:
  python addons/earth_rally/tests/analyze_runs.py                # last 2 runs + comparison vs best stock
  python addons/earth_rally/tests/analyze_runs.py --last 5       # summary of last 5 runs
  python addons/earth_rally/tests/analyze_runs.py --compare 3 21 # sector-by-sector compare of run #3 vs #21
  python addons/earth_rally/tests/analyze_runs.py --incidents 21 # detailed incidents for run #21
"""
import argparse
import glob
import json
import os
import sys

RUNS_DIR = os.path.expandvars(
    r'%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\settings\earthRally-runs'
)
LEGACY_PATH = os.path.expandvars(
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
    # Filter obvious single-frame crash physics spikes (>65 m/s) for driving max speed
    drive_max = max((v for v in speeds if v < 65), default=0.0)
    avg_spd = run.get('avgSpeed') or (sum(speeds) / len(speeds) if speeds else 0.0)
    fin = is_finished(run)
    status = fmt_time(run.get('finishTime')) if fin else f"DNF @{run.get('reachedM', 0):.0f}m ({run.get('finishTime', 0):.1f}s)"
    route = run.get('routeId') or run.get('stage', '?')
    dmg = run.get('maxDamage')
    dmg_s = f" dmg={dmg:.0f}" if dmg is not None else ''
    mu_vals = [x.get('mu') for x in samples if x.get('mu') is not None]
    mu_s = f" mu={mu_vals[0]:.2f}" if mu_vals else ''
    tr = run.get('replansTrace')
    tr_s = f" tr={len(tr)}" if tr else ''
    print(
        f"#{idx:2d} | {run.get('timestamp', '?'):20s} | {route} | {status:22s} | "
        f"avg={avg_spd*3.6:5.1f} max={drive_max*3.6:5.1f} km/h | "
        f"cr={run.get('crashes', 0)} off={run.get('offRoadS', 0):.2f}s{dmg_s}{mu_s} rep={run.get('replans', 0):2d}{tr_s} | "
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
        if cur.get('dmg') is not None and prev.get('dmg') is not None and cur['dmg'] - prev['dmg'] > 50:
            tags.append(f"+dmg={cur['dmg']-prev['dmg']:.0f}")
        if cur.get('avoidCap') is not None:
            tags.append(f"avoidCap={cur['avoidCap']:.1f}")
        if tags:
            events.append((cur, ', '.join(tags)))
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


def load_runs(path_arg, include_legacy=False):
    runs = []
    if path_arg:
        if os.path.isdir(path_arg):
            for fp in sorted(glob.glob(os.path.join(path_arg, '*.json'))):
                with open(fp, encoding='utf-8-sig') as f:
                    d = json.load(f)
                    if isinstance(d, dict) and 'samples' in d:
                        d['_file'] = os.path.basename(fp)
                        runs.append(d)
        else:
            with open(path_arg, encoding='utf-8-sig') as f:
                d = json.load(f)
                if isinstance(d, dict) and 'runs' in d:
                    runs.extend(d['runs'])
                elif isinstance(d, dict) and 'samples' in d:
                    runs.append(d)
        return runs

    if os.path.isdir(RUNS_DIR):
        for fp in sorted(glob.glob(os.path.join(RUNS_DIR, '*.json'))):
            with open(fp, encoding='utf-8-sig') as f:
                d = json.load(f)
                if isinstance(d, dict) and 'samples' in d:
                    d['_file'] = os.path.basename(fp)
                    runs.append(d)
    if (include_legacy or not runs) and os.path.isfile(LEGACY_PATH):
        with open(LEGACY_PATH, encoding='utf-8-sig') as f:
            legacy = json.load(f).get('runs', [])
        runs = legacy + runs
    runs.sort(key=lambda x: str(x.get('timestamp') or ''))
    return runs


def main():
    ap = argparse.ArgumentParser(description='Analyze BeamNG.Earth Rally AI test runs.')
    ap.add_argument('--file', default=None, help='Specific run JSON file or directory (default: earthRally-runs/)')
    ap.add_argument('--include-legacy', action='store_true', help='Also load older runs from earthRally-ai-runs.json')
    ap.add_argument('--last', type=int, default=2, help='Number of recent runs to summarize (default: 2)')
    ap.add_argument('--all', action='store_true', help='List all runs')
    ap.add_argument('--compare', type=int, nargs=2, metavar=('A', 'B'), help='Compare 1-based run indices A and B')
    ap.add_argument('--incidents', type=int, nargs='*', help='Show detected incidents for 1-based run indices')
    ap.add_argument('--step', type=int, default=500, help='Sector step in meters (default: 500)')
    args = ap.parse_args()

    runs = load_runs(args.file, include_legacy=args.include_legacy)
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

    # Also compare the latest finished run against the best finished Stock AI run on the same route/stage
    latest = runs[-1]
    if is_finished(latest) and not args.compare:
        rid, stage = latest.get('routeId'), latest.get('stage')
        stock_runs = [
            (i + 1, r) for i, r in enumerate(runs)
            if is_finished(r) and not (r.get('config') or {}).get('customDriver')
            and ((rid and r.get('routeId') == rid) or (not rid and r.get('stage') == stage) or (not r.get('routeId') and r.get('stage') == stage))
        ]
        if stock_runs:
            best_i, best_r = min(stock_runs, key=lambda x: x[1]['finishTime'])
            compare_runs(best_i, best_r, len(runs), latest, step=args.step)

    inc_indices = args.incidents if args.incidents is not None else ([len(runs) - 1, len(runs)] if len(runs) >= 2 else [len(runs)])
    for idx in inc_indices:
        if 1 <= idx <= len(runs):
            ev = find_incidents(runs[idx - 1])
            print(f'\n=== Incidents for #{idx} ({len(ev)} flagged samples) ===')
            for cur, tags in ev[:20]:
                extra = ''
                if cur.get('thr') is not None:
                    r_s = f" r={cur.get('rL',0):.1f}/{cur.get('rR',0):.1f}" if cur.get('rL') is not None else ''
                    extra = (
                        f" | thr={cur['thr']:.2f} brk={cur.get('brk',0):.2f} str={cur.get('str',0):+.2f}"
                        f" psiE={cur.get('psiE',0):+.2f} vTgt={cur.get('vTgt',0):.1f}"
                        f" pS={cur.get('pathS',0):.0f}/{cur.get('pathLen',0):.0f}{r_s}"
                    )
                if cur.get('dmg') is not None:
                    extra += f" dmg={cur['dmg']:.0f}"
                print(
                    f"  t={cur['t']:6.2f}s s={cur['s']:6.1f}m spd={cur['spd']:5.2f}m/s "
                    f"roadD={cur.get('roadD',0):4.1f}m vLat={cur.get('vLat',0):+5.2f}{extra} | {tags}"
                )
            if len(ev) > 20:
                print(f'  ... (+{len(ev) - 20} more)')


if __name__ == '__main__':
    main()
