#!/usr/bin/env python3
"""MoTeC / RaceStudio-style interactive telemetry viewer for BeamNG.Earth Rally.

Zero external Python dependencies (stdlib only). Serves a dark-theme HTML/JS/CSS
single-page app with synced Plotly.js distance-aligned charts, an interactive
HTML5 Canvas 2D track / OSM-corridor / racing-line map (with optional OSM and
Esri Satellite tile backdrops), KPI & config diffing, and auto corner/incident
tables.

Usage:
  python addons/earth_rally/tools/telemetry_viewer.py
  python addons/earth_rally/tools/telemetry_viewer.py --port 8765 --no-browser
  python addons/earth_rally/tools/telemetry_viewer.py --dir <path-to-runs>
"""

import argparse
import glob
import json
import os
import sys
import threading
import urllib.parse
import webbrowser
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_RUNS_DIR = os.path.expandvars(
    r"%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\settings\earthRally-runs"
)
DEFAULT_LEGACY_FILE = os.path.expandvars(
    r"%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\settings\earthRally-ai-runs.json"
)


class RunStore:
    """Loads and caches telemetry runs from disk with on-demand reload."""

    def __init__(self, runs_dir: str, legacy_file: str):
        self.runs_dir = runs_dir
        self.legacy_file = legacy_file
        self._lock = threading.Lock()
        self._file_cache = {}  # path -> (mtime, size, data)
        self._legacy_cache = None  # (mtime, size, runs_list)

    def _read_json_file(self, path: str):
        st = os.stat(path)
        key = (st.st_mtime, st.st_size)
        cached = self._file_cache.get(path)
        if cached and cached[0] == key:
            return cached[1]
        with open(path, "r", encoding="utf-8-sig") as fh:
            data = json.load(fh)
        self._file_cache[path] = (key, data)
        return data

    def _read_legacy_runs(self):
        if not self.legacy_file or not os.path.isfile(self.legacy_file):
            return []
        st = os.stat(self.legacy_file)
        key = (st.st_mtime, st.st_size)
        if self._legacy_cache and self._legacy_cache[0] == key:
            return self._legacy_cache[1]
        with open(self.legacy_file, "r", encoding="utf-8-sig") as fh:
            raw = json.load(fh)
        runs = raw.get("runs", []) if isinstance(raw, dict) else (raw if isinstance(raw, list) else [])
        self._legacy_cache = (key, runs)
        return runs

    @staticmethod
    def _vehicle_label(veh) -> str:
        if isinstance(veh, dict):
            model = veh.get("model") or ""
            cfg = veh.get("config") or ""
            if cfg:
                base = os.path.splitext(os.path.basename(str(cfg).replace("\\", "/")))[0]
                return f"{model} / {base}" if model else base
            return model or "unknown"
        return str(veh) if veh else "unknown"

    @staticmethod
    def _is_finished(run: dict) -> bool:
        total = run.get("totalM") or 0
        reached = run.get("reachedM") or 0
        ft = run.get("finishTime") or 0
        if run.get("reason") == "finished":
            return True
        return total > 0 and reached >= total - 50 and ft > 20

    @classmethod
    def _summarize(cls, run_id: str, run: dict, source: str, filename: str) -> dict:
        samples = run.get("samples") or []
        speeds = [s.get("spd", 0) for s in samples if isinstance(s.get("spd"), (int, float))]
        drive_max = max((v for v in speeds if v < 65), default=0.0)
        raw_max = run.get("maxSpeed")
        if isinstance(raw_max, (int, float)) and raw_max < 65:
            max_ms = max(raw_max, drive_max)
        else:
            max_ms = drive_max if drive_max > 0 else (raw_max or 0.0)
        avg_ms = run.get("avgSpeed")
        if not isinstance(avg_ms, (int, float)):
            avg_ms = (sum(speeds) / len(speeds)) if speeds else 0.0
        mu_val = None
        for s in samples:
            if s.get("mu") is not None:
                mu_val = s.get("mu")
                break
        has_geo = any((s.get("lat") is not None and s.get("lon") is not None) for s in samples[:10])
        route_id = run.get("routeId") or run.get("stage") or "unknown"
        return {
            "id": run_id,
            "file": filename,
            "source": source,
            "routeId": route_id,
            "stage": run.get("stage") or route_id,
            "timestamp": run.get("timestamp") or "",
            "vehicle": run.get("vehicle"),
            "vehicleLabel": cls._vehicle_label(run.get("vehicle")),
            "config": run.get("config") or {},
            "finishTime": run.get("finishTime"),
            "reachedM": run.get("reachedM") or 0.0,
            "totalM": run.get("totalM") or 0.0,
            "finished": cls._is_finished(run),
            "reason": run.get("reason") or "",
            "avgSpeedKmh": round(avg_ms * 3.6, 2),
            "maxSpeedKmh": round(max_ms * 3.6, 2),
            "crashes": run.get("crashes") or 0,
            "maxDamage": run.get("maxDamage"),
            "offRoadS": run.get("offRoadS") or 0.0,
            "mu": mu_val,
            "replans": run.get("replans") or 0,
            "sampleCount": len(samples),
            "replanTraceCount": len(run.get("replansTrace") or []),
            "hasGeo": has_geo,
        }

    def list_runs(self, include_legacy: bool = False):
        summaries = []
        with self._lock:
            if self.runs_dir and os.path.isdir(self.runs_dir):
                for fp in sorted(glob.glob(os.path.join(self.runs_dir, "*.json"))):
                    fname = os.path.basename(fp)
                    try:
                        data = self._read_json_file(fp)
                        if isinstance(data, dict) and "samples" in data:
                            summaries.append(
                                self._summarize(f"file:{fname}", data, "runs", fname)
                            )
                    except Exception:
                        continue
            elif self.runs_dir and os.path.isfile(self.runs_dir):
                fname = os.path.basename(self.runs_dir)
                try:
                    data = self._read_json_file(self.runs_dir)
                    if isinstance(data, dict) and "samples" in data:
                        summaries.append(
                            self._summarize(f"file:{fname}", data, "runs", fname)
                        )
                    elif isinstance(data, dict) and "runs" in data:
                        for i, r in enumerate(data["runs"]):
                            if isinstance(r, dict) and "samples" in r:
                                summaries.append(
                                    self._summarize(f"fileidx:{i}", r, "runs", f"{fname}#{i+1}")
                                )
                except Exception:
                    pass

            if include_legacy:
                try:
                    lruns = self._read_legacy_runs()
                    for i, r in enumerate(lruns):
                        if isinstance(r, dict) and "samples" in r:
                            summaries.append(
                                self._summarize(f"legacy:{i}", r, "legacy", f"legacy#{i+1}")
                            )
                except Exception:
                    pass

        summaries.sort(key=lambda x: str(x.get("timestamp") or ""))

        # Auto-select the last 2 runs on the same routeId (newest pair)
        sel_a, sel_b = None, None
        if len(summaries) >= 2:
            by_route = {}
            for s in summaries:
                by_route.setdefault(s["routeId"], []).append(s)
            # Prefer the routeId of the most recent run if it has >= 2 runs
            latest_route = summaries[-1]["routeId"]
            if len(by_route.get(latest_route, [])) >= 2:
                pair = by_route[latest_route][-2:]
                sel_a, sel_b = pair[0]["id"], pair[1]["id"]
            else:
                # Otherwise pick the route with the most recent 2nd-latest run
                candidates = [v[-2:] for v in by_route.values() if len(v) >= 2]
                if candidates:
                    candidates.sort(key=lambda p: p[1]["timestamp"])
                    sel_a, sel_b = candidates[-1][0]["id"], candidates[-1][1]["id"]
                else:
                    sel_a, sel_b = summaries[-2]["id"], summaries[-1]["id"]
        elif len(summaries) == 1:
            sel_a = summaries[0]["id"]

        return {
            "runsDir": self.runs_dir,
            "legacyAvailable": bool(self.legacy_file and os.path.isfile(self.legacy_file)),
            "count": len(summaries),
            "defaultSelection": {"a": sel_a, "b": sel_b},
            "runs": summaries,
        }

    def get_run(self, run_id: str):
        with self._lock:
            if run_id.startswith("file:"):
                fname = run_id[5:]
                if os.path.basename(fname) != fname:
                    return None
                if os.path.isdir(self.runs_dir):
                    fp = os.path.join(self.runs_dir, fname)
                else:
                    fp = self.runs_dir
                if not os.path.isfile(fp):
                    return None
                data = self._read_json_file(fp)
                return {
                    "meta": self._summarize(run_id, data, "runs", fname),
                    "run": data,
                }
            if run_id.startswith("fileidx:") and os.path.isfile(self.runs_dir):
                idx = int(run_id[8:])
                raw = self._read_json_file(self.runs_dir)
                runs = raw.get("runs", []) if isinstance(raw, dict) else []
                if 0 <= idx < len(runs):
                    r = runs[idx]
                    return {
                        "meta": self._summarize(run_id, r, "runs", f"#{idx+1}"),
                        "run": r,
                    }
            if run_id.startswith("legacy:"):
                idx = int(run_id[7:])
                lruns = self._read_legacy_runs()
                if 0 <= idx < len(lruns):
                    r = lruns[idx]
                    return {
                        "meta": self._summarize(run_id, r, "legacy", f"legacy#{idx+1}"),
                        "run": r,
                    }
        return None


HTML_PAGE = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Earth Rally Telemetry Studio</title>
<script src="https://cdn.plot.ly/plotly-2.35.2.min.js" charset="utf-8"></script>
<style>
  :root {
    --bg: #0b0e14;
    --panel: #121722;
    --panel-2: #171e2d;
    --panel-3: #1d2638;
    --border: #253147;
    --border-hi: #344564;
    --text: #e6edf7;
    --muted: #8b9bb4;
    --dim: #5d6c85;
    --run-a: #38bdf8;
    --run-a-bg: rgba(56, 189, 248, 0.14);
    --run-b: #fb923c;
    --run-b-bg: rgba(251, 146, 60, 0.14);
    --good: #22c55e;
    --bad: #ef4444;
    --warn: #eab308;
    --mono: ui-monospace, 'Cascadia Mono', 'JetBrains Mono', Consolas, monospace;
    --sans: Inter, 'Segoe UI', system-ui, -apple-system, sans-serif;
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0; height: 100%; overflow: hidden;
    background: var(--bg); color: var(--text); font-family: var(--sans);
    font-size: 12px;
  }
  #app { display: flex; height: 100vh; width: 100vw; overflow: hidden; }

  /* Sidebar */
  #sidebar {
    width: 300px; min-width: 260px; max-width: 360px;
    background: var(--panel); border-right: 1px solid var(--border);
    display: flex; flex-direction: column; flex-shrink: 0;
  }
  .sb-header {
    padding: 10px 12px; border-bottom: 1px solid var(--border);
    background: var(--panel-2);
  }
  .sb-title-row { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
  .sb-title {
    font-weight: 700; font-size: 13px; letter-spacing: 0.4px;
    display: flex; align-items: center; gap: 6px;
  }
  .sb-dot { width: 8px; height: 8px; border-radius: 50%; background: var(--run-a); box-shadow: 0 0 8px var(--run-a); }
  .sb-controls {
    margin-top: 8px; display: flex; flex-wrap: wrap; gap: 6px; align-items: center;
  }
  .btn {
    background: var(--panel-3); color: var(--text); border: 1px solid var(--border-hi);
    border-radius: 5px; padding: 4px 8px; font-size: 11px; cursor: pointer;
    font-family: var(--sans); transition: background 0.12s, border-color 0.12s;
  }
  .btn:hover { background: #26334a; border-color: #4b6188; }
  .btn.active { background: #243b5e; border-color: var(--run-a); color: #fff; }
  .btn-sm { padding: 2px 6px; font-size: 10.5px; }
  .chk-label { display: inline-flex; align-items: center; gap: 4px; color: var(--muted); font-size: 11px; cursor: pointer; user-select: none; }
  .sb-search {
    width: 100%; margin-top: 7px; padding: 5px 8px; border-radius: 5px;
    background: var(--bg); border: 1px solid var(--border); color: var(--text);
    font-size: 11.5px; outline: none;
  }
  .sb-search:focus { border-color: var(--run-a); }
  #run-list {
    flex: 1; overflow-y: auto; padding: 8px;
  }
  .route-group { margin-bottom: 10px; }
  .route-hdr {
    display: flex; justify-content: space-between; align-items: center;
    padding: 4px 6px; background: var(--panel-2); border: 1px solid var(--border);
    border-radius: 5px; font-weight: 600; font-size: 11px; color: #cbd5e1;
    cursor: pointer; user-select: none; margin-bottom: 5px;
  }
  .route-hdr small { color: var(--muted); font-family: var(--mono); font-weight: 400; font-size: 10px; }
  .run-card {
    background: var(--panel-2); border: 1px solid var(--border); border-radius: 6px;
    padding: 7px 8px; margin-bottom: 5px; transition: border-color 0.12s, background 0.12s;
  }
  .run-card:hover { border-color: var(--border-hi); }
  .run-card.sel-a { border-color: var(--run-a); box-shadow: inset 3px 0 0 var(--run-a); }
  .run-card.sel-b { border-color: var(--run-b); box-shadow: inset 3px 0 0 var(--run-b); }
  .run-card.sel-a.sel-b { border-color: #a855f7; box-shadow: inset 3px 0 0 var(--run-a), inset -3px 0 0 var(--run-b); }
  .rc-top { display: flex; justify-content: space-between; align-items: center; gap: 4px; }
  .rc-time { font-family: var(--mono); font-weight: 700; font-size: 13px; color: #f8fafc; }
  .rc-time.dnf { color: var(--warn); font-size: 11.5px; }
  .rc-pickers { display: flex; gap: 3px; }
  .pick-btn {
    width: 22px; height: 20px; border-radius: 4px; border: 1px solid var(--border-hi);
    background: var(--bg); color: var(--muted); font-weight: 700; font-size: 10.5px;
    cursor: pointer; font-family: var(--mono);
  }
  .pick-btn:hover { color: #fff; border-color: #64748b; }
  .pick-btn.a.active { background: var(--run-a); color: #05131c; border-color: var(--run-a); }
  .pick-btn.b.active { background: var(--run-b); color: #1c0c04; border-color: var(--run-b); }
  .rc-sub { display: flex; justify-content: space-between; color: var(--muted); font-size: 10.5px; margin-top: 2px; font-family: var(--mono); }
  .rc-badges { display: flex; flex-wrap: wrap; gap: 3px; margin-top: 5px; }
  .badge {
    padding: 1px 5px; border-radius: 3px; font-size: 9.8px; font-family: var(--mono);
    background: var(--bg); border: 1px solid var(--border); color: #b8c7dc;
  }
  .badge.custom { border-color: #1d4ed8; color: #93c5fd; background: rgba(29, 78, 216, 0.18); }
  .badge.stock { border-color: #475569; color: #cbd5e1; }
  .badge.warn { border-color: #92400e; color: #fcd34d; background: rgba(234, 179, 8, 0.12); }
  .badge.bad { border-color: #991b1b; color: #fca5a5; background: rgba(239, 68, 68, 0.14); }
  .badge.good { border-color: #166534; color: #86efac; background: rgba(34, 197, 94, 0.12); }

  /* Main Area */
  #main { flex: 1; display: flex; flex-direction: column; min-width: 0; overflow: hidden; }

  /* Top KPI & Config Diff Bar */
  #kpi-bar {
    background: var(--panel); border-bottom: 1px solid var(--border);
    padding: 8px 12px; flex-shrink: 0;
  }
  .kpi-row { display: flex; flex-wrap: wrap; gap: 8px; align-items: stretch; }
  .kpi-card {
    background: var(--panel-2); border: 1px solid var(--border); border-radius: 6px;
    padding: 5px 9px; min-width: 112px; flex: 1 1 112px;
  }
  .kpi-lbl { font-size: 10px; color: var(--muted); text-transform: uppercase; letter-spacing: 0.4px; }
  .kpi-vals { display: flex; align-items: baseline; gap: 7px; margin-top: 2px; font-family: var(--mono); }
  .kpi-a { color: var(--run-a); font-weight: 700; font-size: 13px; }
  .kpi-b { color: var(--run-b); font-weight: 700; font-size: 13px; }
  .kpi-d { font-size: 11px; font-weight: 700; padding: 1px 4px; border-radius: 3px; }
  .kpi-d.good { color: var(--good); background: rgba(34, 197, 94, 0.14); }
  .kpi-d.bad { color: var(--bad); background: rgba(239, 68, 68, 0.14); }
  .kpi-d.flat { color: var(--muted); background: rgba(148, 163, 184, 0.12); }
  .config-diff-row {
    margin-top: 6px; display: flex; align-items: center; flex-wrap: wrap; gap: 5px;
    font-size: 11px; color: var(--muted);
  }
  .cfg-chip {
    font-family: var(--mono); font-size: 10.5px; padding: 1px 6px; border-radius: 4px;
    background: rgba(251, 146, 60, 0.12); border: 1px solid rgba(251, 146, 60, 0.35);
    color: #fed7aa;
  }
  .cfg-same { color: var(--dim); font-style: italic; font-size: 10.5px; }

  /* Workspace split */
  #workspace { flex: 1; display: flex; min-height: 0; overflow: hidden; }

  /* Left Charts Column */
  #charts-col {
    flex: 1.45; min-width: 0; display: flex; flex-direction: column;
    border-right: 1px solid var(--border); overflow: hidden;
  }
  .toolbar {
    display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap;
    gap: 6px; padding: 6px 10px; background: var(--panel-2); border-bottom: 1px solid var(--border);
    flex-shrink: 0;
  }
  .toolbar-group { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
  select.sel {
    background: var(--bg); color: var(--text); border: 1px solid var(--border-hi);
    border-radius: 4px; padding: 3px 6px; font-size: 11px; outline: none;
  }
  #charts-scroll {
    flex: 1; overflow-y: auto; padding: 6px 8px; display: flex; flex-direction: column; gap: 6px;
  }
  .chart-box {
    background: var(--panel); border: 1px solid var(--border); border-radius: 6px;
    position: relative; flex-shrink: 0;
  }
  .chart-plot { width: 100%; height: 175px; }
  .chart-plot.tall { height: 205px; }

  /* Right Map + Table Column */
  #right-col {
    flex: 1; min-width: 340px; max-width: 48%; display: flex; flex-direction: column; overflow: hidden;
  }
  #map-pane {
    flex: 1.2; min-height: 240px; display: flex; flex-direction: column;
    border-bottom: 1px solid var(--border); position: relative; overflow: hidden;
  }
  #map-wrap { flex: 1; position: relative; background: #090c11; overflow: hidden; }
  #track-canvas { width: 100%; height: 100%; display: block; cursor: grab; }
  #track-canvas:active { cursor: grabbing; }
  #map-hud {
    position: absolute; left: 8px; bottom: 8px; pointer-events: none;
    background: rgba(11, 14, 20, 0.86); border: 1px solid var(--border-hi);
    border-radius: 5px; padding: 5px 8px; font-family: var(--mono); font-size: 10.5px;
    color: #dbeafe; line-height: 1.45; backdrop-filter: blur(4px);
  }
  #map-legend {
    position: absolute; right: 8px; top: 8px; pointer-events: none;
    background: rgba(11, 14, 20, 0.82); border: 1px solid var(--border);
    border-radius: 5px; padding: 4px 7px; font-size: 10px; color: var(--muted);
    display: flex; flex-direction: column; gap: 2px;
  }
  .leg-item { display: flex; align-items: center; gap: 5px; }
  .leg-sw { width: 12px; height: 3px; border-radius: 2px; display: inline-block; }

  /* Bottom Table Pane */
  #table-pane { flex: 1; min-height: 180px; display: flex; flex-direction: column; overflow: hidden; background: var(--panel); }
  .tabs { display: flex; gap: 2px; padding: 5px 8px 0 8px; background: var(--panel-2); border-bottom: 1px solid var(--border); }
  .tab-btn {
    padding: 5px 10px; border: 1px solid transparent; border-bottom: none;
    border-radius: 5px 5px 0 0; background: transparent; color: var(--muted);
    cursor: pointer; font-size: 11px; font-weight: 600;
  }
  .tab-btn.active { background: var(--panel); color: var(--text); border-color: var(--border); }
  .table-scroll { flex: 1; overflow: auto; }
  table.dt { width: 100%; border-collapse: collapse; font-family: var(--mono); font-size: 10.8px; }
  table.dt th {
    position: sticky; top: 0; background: var(--panel-2); color: var(--muted);
    text-align: right; padding: 5px 6px; border-bottom: 1px solid var(--border);
    font-weight: 600; white-space: nowrap; z-index: 2;
  }
  table.dt th:first-child, table.dt td:first-child { text-align: left; }
  table.dt td { padding: 4px 6px; border-bottom: 1px solid #1a2232; text-align: right; white-space: nowrap; }
  table.dt tbody tr { cursor: pointer; transition: background 0.1s; }
  table.dt tbody tr:hover { background: #1e293b; }
  table.dt tbody tr.active-row { background: rgba(56, 189, 248, 0.16); }
  .pos { color: var(--bad); }
  .neg { color: var(--good); }
  .tag-a { color: var(--run-a); font-weight: 700; }
  .tag-b { color: var(--run-b); font-weight: 700; }

  /* Scrollbars */
  ::-webkit-scrollbar { width: 7px; height: 7px; }
  ::-webkit-scrollbar-track { background: var(--bg); }
  ::-webkit-scrollbar-thumb { background: #2a364d; border-radius: 4px; }
  ::-webkit-scrollbar-thumb:hover { background: #3b4d6e; }

  #status-pill {
    font-family: var(--mono); font-size: 10.5px; color: var(--muted);
  }
</style>
</head>
<body>
<div id="app">
  <!-- LEFT SIDEBAR -->
  <aside id="sidebar">
    <div class="sb-header">
      <div class="sb-title-row">
        <div class="sb-title"><span class="sb-dot"></span>Earth Rally Telemetry</div>
        <span id="status-pill">Loading...</span>
      </div>
      <div class="sb-controls">
        <button class="btn" id="btn-reload" title="Rescan runs folder">↻ Reload runs</button>
        <button class="btn" id="btn-swap" title="Swap Run A and Run B">⇄ Swap A/B</button>
        <label class="chk-label" id="lbl-legacy">
          <input type="checkbox" id="chk-legacy" /> Legacy
        </label>
      </div>
      <input type="text" class="sb-search" id="run-filter" placeholder="Filter route, car, timestamp..." />
    </div>
    <div id="run-list"></div>
  </aside>

  <!-- MAIN WORKSPACE -->
  <div id="main">
    <header id="kpi-bar">
      <div class="kpi-row" id="kpi-cards"></div>
      <div class="config-diff-row" id="config-diff"></div>
    </header>

    <div id="workspace">
      <!-- CHARTS COLUMN -->
      <section id="charts-col">
        <div class="toolbar">
          <div class="toolbar-group">
            <button class="btn btn-sm" id="btn-reset-zoom">Fit Distance</button>
            <label class="chk-label">Sector:
              <select class="sel" id="sel-sector">
                <option value="100">100 m</option>
                <option value="250" selected>250 m</option>
                <option value="500">500 m</option>
              </select>
            </label>
            <label class="chk-label"><input type="checkbox" id="chk-vtgt" checked /> vTgt</label>
            <label class="chk-label"><input type="checkbox" id="chk-incidents" checked /> Incidents</label>
            <label class="chk-label"><input type="checkbox" id="chk-sectors" checked /> Sector bars</label>
          </div>
          <div class="toolbar-group" id="hover-readout" style="font-family:var(--mono);font-size:10.8px;color:var(--muted);">
            Hover any chart to sync crosshair &amp; 2D car dots
          </div>
        </div>
        <div id="charts-scroll">
          <div class="chart-box"><div id="chart-delta" class="chart-plot"></div></div>
          <div class="chart-box"><div id="chart-speed" class="chart-plot tall"></div></div>
          <div class="chart-box"><div id="chart-inputs" class="chart-plot"></div></div>
          <div class="chart-box"><div id="chart-track" class="chart-plot"></div></div>
          <div class="chart-box"><div id="chart-road" class="chart-plot"></div></div>
        </div>
      </section>

      <!-- RIGHT COLUMN: 2D MAP + CORNER/INCIDENT TABLE -->
      <section id="right-col">
        <div id="map-pane">
          <div class="toolbar">
            <div class="toolbar-group">
              <button class="btn btn-sm" id="btn-map-fit">Fit Route</button>
              <button class="btn btn-sm" id="btn-map-sel">Zoom to Charts</button>
              <select class="sel" id="sel-backdrop" title="Map tile backdrop">
                <option value="none" selected>Dark Grid</option>
                <option value="osm">OSM Map</option>
                <option value="esri">Esri Satellite</option>
              </select>
            </div>
            <div class="toolbar-group">
              <label class="chk-label"><input type="checkbox" id="chk-corridor" checked /> Corridor</label>
              <label class="chk-label"><input type="checkbox" id="chk-raceline" checked /> Line</label>
              <label class="chk-label"><input type="checkbox" id="chk-corners" checked /> Corners</label>
            </div>
          </div>
          <div id="map-wrap">
            <canvas id="track-canvas"></canvas>
            <div id="map-legend">
              <div class="leg-item"><span class="leg-sw" style="background:#38bdf8;"></span> Run A (Baseline)</div>
              <div class="leg-item"><span class="leg-sw" style="background:#fb923c;"></span> Run B (Compare)</div>
              <div class="leg-item"><span class="leg-sw" style="background:#4ade80;border-bottom:1px dashed #4ade80;"></span> Racing Line</div>
              <div class="leg-item"><span class="leg-sw" style="background:#334155;height:6px;"></span> OSM Corridor</div>
            </div>
            <div id="map-hud">Drag to pan · Scroll to zoom · Click track to inspect</div>
          </div>
        </div>

        <div id="table-pane">
          <div class="tabs">
            <button class="tab-btn active" data-tab="corners" id="tab-corners">Corners (0)</button>
            <button class="tab-btn" data-tab="incidents" id="tab-incidents">Incidents (0)</button>
          </div>
          <div class="table-scroll" id="table-container"></div>
        </div>
      </section>
    </div>
  </div>
</div>

<script>
const INITIAL_INCLUDE_LEGACY = __INITIAL_INCLUDE_LEGACY__;

const state = {
  runsIndex: [],
  runAId: null,
  runBId: null,
  runA: null,
  runB: null,
  runCache: new Map(),
  includeLegacy: INITIAL_INCLUDE_LEGACY,
  filterText: '',
  sectorM: 250,
  showVTgt: true,
  showIncidents: true,
  showSectors: true,
  showCorridor: true,
  showRaceline: true,
  showCornerLabels: true,
  backdrop: 'none',
  activeTab: 'corners',
  xRange: null, // [sMin, sMax]
  hoverS: null,
  corners: [],
  incidentsA: [],
  incidentsB: [],
  activeRowIdx: null,
  isRelayouting: false,
  isSyncingHover: false,
  // 2D map projection & camera
  proj: null, // {lat0, lon0, cosLat}
  cam: { cx: 0, cy: 0, scale: 1 }, // world meters -> screen px
  mapDrag: null,
  tileCache: new Map(),
  geomCache: null,
};

const CHART_IDS = ['chart-delta', 'chart-speed', 'chart-inputs', 'chart-track', 'chart-road'];
const RAD2DEG = 180 / Math.PI;
const EARTH_R = 6378137;

function fmtTime(sec) {
  if (sec == null || !isFinite(sec)) return '—';
  const sign = sec < 0 ? '-' : '';
  const a = Math.abs(sec);
  const m = Math.floor(a / 60);
  const s = a - m * 60;
  return `${sign}${m}:${s.toFixed(2).padStart(5, '0')}`;
}

function fmtDelta(sec) {
  if (sec == null || !isFinite(sec)) return '—';
  return `${sec >= 0 ? '+' : ''}${sec.toFixed(2)}s`;
}

function fmtTs(ts) {
  if (!ts) return '';
  return String(ts).replace('T', ' ').replace('Z', '');
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

// ---------- Data Loading ----------
async function loadRunsList(keepSelection = false) {
  const pill = document.getElementById('status-pill');
  pill.textContent = 'Scanning...';
  const url = `/api/runs?include_legacy=${state.includeLegacy ? 1 : 0}`;
  const res = await fetch(url);
  const data = await res.json();
  state.runsIndex = data.runs || [];
  document.getElementById('lbl-legacy').style.opacity = data.legacyAvailable ? '1' : '0.45';
  pill.textContent = `${state.runsIndex.length} runs`;

  const ids = new Set(state.runsIndex.map(r => r.id));
  if (!keepSelection || !ids.has(state.runAId) || (state.runBId && !ids.has(state.runBId))) {
    state.runAId = data.defaultSelection?.a || null;
    state.runBId = data.defaultSelection?.b || null;
  }
  renderSidebar();
  await loadSelectedRuns();
}

async function fetchRun(id) {
  if (!id) return null;
  if (state.runCache.has(id)) return state.runCache.get(id);
  const res = await fetch(`/api/run?id=${encodeURIComponent(id)}`);
  if (!res.ok) return null;
  const data = await res.json();
  state.runCache.set(id, data);
  return data;
}

async function loadSelectedRuns() {
  const [a, b] = await Promise.all([fetchRun(state.runAId), fetchRun(state.runBId)]);
  state.runA = a;
  state.runB = b;
  state.xRange = null;
  state.hoverS = null;
  state.activeRowIdx = null;
  analyzeRuns();
  renderKPIBar();
  renderSidebar();
  renderCharts();
  buildMapGeometry();
  fitMapToRoute();
  renderTable();
}

// ---------- Sidebar ----------
function renderSidebar() {
  const box = document.getElementById('run-list');
  const q = state.filterText.trim().toLowerCase();
  const filtered = state.runsIndex.filter(r => {
    if (!q) return true;
    return (
      (r.routeId || '').toLowerCase().includes(q) ||
      (r.stage || '').toLowerCase().includes(q) ||
      (r.vehicleLabel || '').toLowerCase().includes(q) ||
      (r.timestamp || '').toLowerCase().includes(q)
    );
  });

  // Group by routeId, newest group first, newest run first inside each group
  const groups = new Map();
  for (const r of filtered) {
    if (!groups.has(r.routeId)) groups.set(r.routeId, []);
    groups.get(r.routeId).push(r);
  }
  const orderedGroups = [...groups.entries()].map(([rid, list]) => {
    const rev = [...list].reverse();
    return { rid, stage: rev[0].stage || rid, latestTs: rev[0].timestamp || '', runs: rev };
  }).sort((a, b) => b.latestTs.localeCompare(a.latestTs));

  if (!orderedGroups.length) {
    box.innerHTML = `<div style="padding:16px;color:var(--muted);text-align:center;">No runs found.</div>`;
    return;
  }

  let html = '';
  for (const g of orderedGroups) {
    html += `<div class="route-group">
      <div class="route-hdr">
        <span title="${esc(g.rid)}">${esc(g.stage)}</span>
        <small>${g.runs.length} run${g.runs.length > 1 ? 's' : ''}</small>
      </div>`;
    for (const r of g.runs) {
      const isA = r.id === state.runAId;
      const isB = r.id === state.runBId;
      const cls = `run-card${isA ? ' sel-a' : ''}${isB ? ' sel-b' : ''}`;
      const cfg = r.config || {};
      const ctrl = cfg.customDriver ? 'Custom' : 'Stock';
      const timeHtml = r.finished
        ? `<span class="rc-time">${fmtTime(r.finishTime)}</span>`
        : `<span class="rc-time dnf">DNF @${Math.round(r.reachedM)}m</span>`;
      const badges = [
        `<span class="badge ${cfg.customDriver ? 'custom' : 'stock'}">${ctrl}</span>`,
        cfg.aggression != null ? `<span class="badge">agg:${cfg.aggression}</span>` : '',
        cfg.lineMargin != null ? `<span class="badge">m:${cfg.lineMargin}</span>` : '',
        cfg.pedalAssist != null ? `<span class="badge">${cfg.pedalAssist ? 'PA' : 'noPA'}</span>` : '',
        r.crashes > 0 ? `<span class="badge bad">cr:${r.crashes}</span>` : `<span class="badge good">cr:0</span>`,
        r.maxDamage != null ? `<span class="badge ${r.maxDamage > 50 ? 'bad' : ''}">dmg:${Math.round(r.maxDamage)}</span>` : '',
        r.mu != null ? `<span class="badge">μ:${Number(r.mu).toFixed(2)}</span>` : '',
        r.source === 'legacy' ? `<span class="badge warn">legacy</span>` : '',
      ].filter(Boolean).join('');

      html += `<div class="${cls}" data-id="${esc(r.id)}">
        <div class="rc-top">
          ${timeHtml}
          <div class="rc-pickers">
            <button class="pick-btn a ${isA ? 'active' : ''}" data-pick="a" data-id="${esc(r.id)}" title="Set as Run A (Baseline)">A</button>
            <button class="pick-btn b ${isB ? 'active' : ''}" data-pick="b" data-id="${esc(r.id)}" title="Set as Run B (Compare)">B</button>
          </div>
        </div>
        <div class="rc-sub">
          <span>${esc(r.vehicleLabel)}</span>
          <span>${esc(fmtTs(r.timestamp).slice(5, 19))}</span>
        </div>
        <div class="rc-badges">${badges}</div>
      </div>`;
    }
    html += `</div>`;
  }
  box.innerHTML = html;

  box.querySelectorAll('.pick-btn').forEach(btn => {
    btn.addEventListener('click', async e => {
      e.stopPropagation();
      const id = btn.dataset.id;
      if (btn.dataset.pick === 'a') {
        state.runAId = id;
      } else {
        state.runBId = (state.runBId === id) ? null : id;
      }
      await loadSelectedRuns();
    });
  });
}

// ---------- Telemetry Analysis ----------
function interpAtS(samples, targetS, field) {
  if (!samples || samples.length < 2) return null;
  let lo = 0, hi = samples.length - 1;
  if (targetS < samples[0].s || targetS > samples[hi].s) return null;
  // Binary search (monotone s mostly; fallback linear scan if respawn)
  while (lo + 1 < hi) {
    const mid = (lo + hi) >> 1;
    if (samples[mid].s <= targetS) lo = mid; else hi = mid;
  }
  const a = samples[lo], b = samples[hi];
  if (a.s <= targetS && targetS <= b.s && b.s > a.s) {
    const f = (targetS - a.s) / (b.s - a.s);
    const va = a[field], vb = b[field];
    if (va == null || vb == null) return null;
    return va + f * (vb - va);
  }
  for (let i = 0; i < samples.length - 1; i++) {
    const p = samples[i], q = samples[i + 1];
    if (p.s <= targetS && targetS <= q.s && q.s > p.s) {
      const f = (targetS - p.s) / (q.s - p.s);
      if (p[field] == null || q[field] == null) return null;
      return p[field] + f * (q[field] - p[field]);
    }
  }
  return null;
}

function detectIncidents(runObj, tag) {
  const samples = runObj?.run?.samples || [];
  const out = [];
  for (let i = 1; i < samples.length; i++) {
    const prev = samples[i - 1], cur = samples[i];
    if ((cur.t ?? 0) < 4.0) continue;
    const tags = [];
    if (cur.s < prev.s - 3.0) tags.push('RESPAWN');
    if (cur.dmg != null && prev.dmg != null && cur.dmg - prev.dmg > 50) {
      tags.push(`+dmg:${Math.round(cur.dmg - prev.dmg)}`);
    }
    if ((cur.roadD ?? 0) > 5.0) tags.push(`roadD:${cur.roadD.toFixed(1)}m`);
    if (cur.avoidCap != null) tags.push(`avoidCap:${Number(cur.avoidCap).toFixed(1)}`);
    if (tags.length) {
      // Collapse consecutive identical-tag samples within 15m
      const last = out[out.length - 1];
      if (last && Math.abs(cur.s - last.s) < 15 && last.tagsKey === tags.join('|')) continue;
      out.push({
        runTag: tag,
        s: cur.s,
        t: cur.t,
        spdKmh: (cur.spd ?? 0) * 3.6,
        roadD: cur.roadD ?? 0,
        dmg: cur.dmg ?? 0,
        lat: cur.lat,
        lon: cur.lon,
        tags,
        tagsKey: tags.join('|'),
      });
    }
  }
  return out;
}

function detectCorners(samplesA, samplesB) {
  const base = (samplesA && samplesA.length) ? samplesA : (samplesB || []);
  if (!base.length) return [];
  const raw = [];
  let cur = null;
  for (let i = 0; i < base.length; i++) {
    const p = base[i];
    const k = p.k ?? 0;
    if (Math.abs(k) > 0.015) {
      if (!cur || (p.s - cur.sEnd > 35) || (Math.sign(k) !== Math.sign(cur.peakK) && p.s - cur.sEnd > 10)) {
        cur = {
          sStart: p.s, sEnd: p.s, sPeak: p.s,
          peakK: k, zStart: p.z, zEnd: p.z,
          lat: p.lat, lon: p.lon,
        };
        raw.push(cur);
      } else {
        cur.sEnd = p.s;
        cur.zEnd = p.z;
        if (Math.abs(k) > Math.abs(cur.peakK)) {
          cur.peakK = k;
          cur.sPeak = p.s;
          cur.lat = p.lat;
          cur.lon = p.lon;
        }
      }
    }
  }

  return raw.map((c, idx) => {
    const winLo = Math.max(0, c.sStart - 25);
    const winHi = c.sEnd + 25;
    const stats = (samples) => {
      if (!samples || !samples.length) return null;
      let minSpd = Infinity, maxEy = 0, dmg0 = null, dmg1 = null;
      for (const p of samples) {
        if (p.s >= winLo && p.s <= winHi) {
          if (p.spd != null && p.spd < minSpd) minSpd = p.spd;
          if (p.eY != null && Math.abs(p.eY) > maxEy) maxEy = Math.abs(p.eY);
          if (p.dmg != null) {
            if (dmg0 == null) dmg0 = p.dmg;
            dmg1 = p.dmg;
          }
        }
      }
      const t0 = interpAtS(samples, winLo, 't');
      const t1 = interpAtS(samples, winHi, 't');
      return {
        minSpdKmh: isFinite(minSpd) ? minSpd * 3.6 : null,
        maxEy,
        dt: (t0 != null && t1 != null) ? (t1 - t0) : null,
        dDmg: (dmg0 != null && dmg1 != null) ? (dmg1 - dmg0) : 0,
      };
    };
    const stA = stats(samplesA);
    const stB = stats(samplesB);
    const ds = Math.max(10, c.sEnd - c.sStart);
    const grade = (c.zStart != null && c.zEnd != null) ? ((c.zEnd - c.zStart) / ds) * 100 : null;
    const radius = 1 / Math.abs(c.peakK);
    return {
      idx: idx + 1,
      sStart: c.sStart,
      sEnd: c.sEnd,
      sPeak: c.sPeak,
      dir: c.peakK > 0 ? 'L' : 'R',
      radius,
      grade,
      lat: c.lat,
      lon: c.lon,
      minSpdA: stA?.minSpdKmh ?? null,
      minSpdB: stB?.minSpdKmh ?? null,
      dtDelta: (stA?.dt != null && stB?.dt != null) ? (stB.dt - stA.dt) : null,
      maxEyA: stA?.maxEy ?? null,
      maxEyB: stB?.maxEy ?? null,
      dmgDelta: (stB?.dDmg ?? 0) - (stA?.dDmg ?? 0),
    };
  });
}

function analyzeRuns() {
  const sA = state.runA?.run?.samples || [];
  const sB = state.runB?.run?.samples || [];
  state.incidentsA = detectIncidents(state.runA, 'A');
  state.incidentsB = detectIncidents(state.runB, 'B');
  state.corners = detectCorners(sA, sB);
}

// ---------- KPI & Config Diff Bar ----------
function renderKPIBar() {
  const mA = state.runA?.meta;
  const mB = state.runB?.meta;
  const cards = document.getElementById('kpi-cards');
  const diffEl = document.getElementById('config-diff');

  if (!mA && !mB) {
    cards.innerHTML = `<div class="kpi-card"><div class="kpi-lbl">Status</div><div class="kpi-vals">Select a run in the sidebar</div></div>`;
    diffEl.innerHTML = '';
    return;
  }

  const card = (label, vA, vB, deltaStr, deltaCls) => `
    <div class="kpi-card">
      <div class="kpi-lbl">${label}</div>
      <div class="kpi-vals">
        <span class="kpi-a" title="Run A">${vA}</span>
        ${mB ? `<span class="kpi-b" title="Run B">${vB}</span>` : ''}
        ${deltaStr ? `<span class="kpi-d ${deltaCls}">${deltaStr}</span>` : ''}
      </div>
    </div>`;

  const ftA = mA ? (mA.finished ? fmtTime(mA.finishTime) : `DNF ${Math.round(mA.reachedM)}m`) : '—';
  const ftB = mB ? (mB.finished ? fmtTime(mB.finishTime) : `DNF ${Math.round(mB.reachedM)}m`) : '—';
  let ftDelta = '', ftCls = 'flat';
  if (mA?.finished && mB?.finished) {
    const d = mB.finishTime - mA.finishTime;
    ftDelta = fmtDelta(d);
    ftCls = d < -0.02 ? 'good' : (d > 0.02 ? 'bad' : 'flat');
  }

  const avgDelta = (mA && mB) ? `${(mB.avgSpeedKmh - mA.avgSpeedKmh >= 0 ? '+' : '')}${(mB.avgSpeedKmh - mA.avgSpeedKmh).toFixed(1)}` : '';
  const avgCls = (mA && mB) ? (mB.avgSpeedKmh > mA.avgSpeedKmh + 0.1 ? 'good' : (mB.avgSpeedKmh < mA.avgSpeedKmh - 0.1 ? 'bad' : 'flat')) : 'flat';

  const maxDelta = (mA && mB) ? `${(mB.maxSpeedKmh - mA.maxSpeedKmh >= 0 ? '+' : '')}${(mB.maxSpeedKmh - mA.maxSpeedKmh).toFixed(1)}` : '';
  const maxCls = (mA && mB) ? (mB.maxSpeedKmh > mA.maxSpeedKmh + 0.2 ? 'good' : (mB.maxSpeedKmh < mA.maxSpeedKmh - 0.2 ? 'bad' : 'flat')) : 'flat';

  const crDelta = (mA && mB) ? `${(mB.crashes - mA.crashes >= 0 ? '+' : '')}${mB.crashes - mA.crashes}` : '';
  const crCls = (mA && mB) ? (mB.crashes < mA.crashes ? 'good' : (mB.crashes > mA.crashes ? 'bad' : 'flat')) : 'flat';

  const dA = mA?.maxDamage ?? 0, dB = mB?.maxDamage ?? 0;
  const dmgDelta = (mA && mB) ? `${(dB - dA >= 0 ? '+' : '')}${Math.round(dB - dA)}` : '';
  const dmgCls = (mA && mB) ? (dB < dA - 1 ? 'good' : (dB > dA + 1 ? 'bad' : 'flat')) : 'flat';

  const oA = mA?.offRoadS ?? 0, oB = mB?.offRoadS ?? 0;
  const offDelta = (mA && mB) ? `${(oB - oA >= 0 ? '+' : '')}${(oB - oA).toFixed(2)}s` : '';
  const offCls = (mA && mB) ? (oB < oA - 0.05 ? 'good' : (oB > oA + 0.05 ? 'bad' : 'flat')) : 'flat';

  cards.innerHTML = [
    card('Finish Time', ftA, ftB, ftDelta, ftCls),
    card('Avg Speed (km/h)', mA ? mA.avgSpeedKmh.toFixed(1) : '—', mB ? mB.avgSpeedKmh.toFixed(1) : '—', avgDelta, avgCls),
    card('Max Speed (km/h)', mA ? mA.maxSpeedKmh.toFixed(1) : '—', mB ? mB.maxSpeedKmh.toFixed(1) : '—', maxDelta, maxCls),
    card('Crashes', mA ? mA.crashes : '—', mB ? mB.crashes : '—', crDelta, crCls),
    card('Max Damage', mA ? Math.round(dA) : '—', mB ? Math.round(dB) : '—', dmgDelta, dmgCls),
    card('Off-Road (s)', mA ? oA.toFixed(2) : '—', mB ? oB.toFixed(2) : '—', offDelta, offCls),
  ].join('');

  // Config diff
  if (mA && mB) {
    const cA = mA.config || {}, cB = mB.config || {};
    const keys = [...new Set([...Object.keys(cA), ...Object.keys(cB)])].sort();
    const diffs = [];
    if (mA.vehicleLabel !== mB.vehicleLabel) {
      diffs.push(`vehicle: ${mA.vehicleLabel} → ${mB.vehicleLabel}`);
    }
    for (const k of keys) {
      if (JSON.stringify(cA[k]) !== JSON.stringify(cB[k])) {
        diffs.push(`${k}: ${cA[k]} → ${cB[k]}`);
      }
    }
    if (diffs.length) {
      diffEl.innerHTML = `<span>Config diff (A → B):</span>` + diffs.map(d => `<span class="cfg-chip">${esc(d)}</span>`).join('');
    } else {
      diffEl.innerHTML = `<span class="cfg-same">Config diff (A → B): identical config &amp; vehicle</span>`;
    }
  } else if (mA) {
    diffEl.innerHTML = `<span class="cfg-same">Baseline A: ${esc(mA.stage)} · ${esc(mA.vehicleLabel)} · Select Run B to compare</span>`;
  }
}

// ---------- Plotly Synced Charts ----------
function baseLayout(title, yTitle, opts = {}) {
  return {
    paper_bgcolor: '#121722',
    plot_bgcolor: '#0e131d',
    margin: { l: 52, r: opts.hasY2 ? 48 : 16, t: 24, b: opts.showXTitle ? 32 : 22 },
    font: { family: 'ui-monospace, Consolas, monospace', size: 10.5, color: '#9fb0c8' },
    title: { text: title, x: 0.01, y: 0.96, xanchor: 'left', font: { size: 11.5, color: '#dbeafe' } },
    hovermode: 'x unified',
    hoverlabel: { bgcolor: '#0b0e14', bordercolor: '#344564', font: { size: 10.5, color: '#e2e8f0' } },
    legend: { orientation: 'h', x: 1, y: 1.02, xanchor: 'right', yanchor: 'bottom', font: { size: 9.8 }, bgcolor: 'rgba(0,0,0,0)' },
    xaxis: {
      title: opts.showXTitle ? { text: 'Distance s (m)', font: { size: 10.5 } } : undefined,
      gridcolor: '#1b2435', zerolinecolor: '#28354d',
      range: state.xRange || undefined,
      showspikes: true, spikemode: 'across', spikesnap: 'cursor',
      spikecolor: '#64748b', spikethickness: 1, spikedash: 'dot',
    },
    yaxis: {
      title: { text: yTitle, font: { size: 10 } },
      gridcolor: '#1b2435', zerolinecolor: '#2c3b55',
      ...(opts.yaxis || {}),
    },
    ...(opts.hasY2 ? {
      yaxis2: {
        title: { text: opts.y2Title || '', font: { size: 10 } },
        overlaying: 'y', side: 'right', showgrid: false, zeroline: false,
        ...(opts.yaxis2 || {}),
      }
    } : {}),
    shapes: opts.shapes || [],
    annotations: opts.annotations || [],
  };
}

function buildIncidentShapes(includeAnnotations) {
  if (!state.showIncidents) return { shapes: [], annotations: [] };
  const shapes = [];
  const annotations = [];
  const add = (list, color) => {
    for (const inc of list) {
      shapes.push({
        type: 'line', xref: 'x', yref: 'paper',
        x0: inc.s, x1: inc.s, y0: 0, y1: 1,
        line: { color, width: 1.2, dash: 'dot' },
        opacity: 0.7,
      });
      if (includeAnnotations) {
        annotations.push({
          x: inc.s, y: 1, xref: 'x', yref: 'paper',
          text: `${inc.runTag}:${inc.tags[0]}`,
          showarrow: false, yanchor: 'top',
          font: { size: 9, color },
          bgcolor: 'rgba(11,14,20,0.75)',
        });
      }
    }
  };
  add(state.incidentsA, '#38bdf8');
  add(state.incidentsB, '#fb923c');
  return { shapes, annotations };
}

function renderCharts() {
  const sA = state.runA?.run?.samples || [];
  const sB = state.runB?.run?.samples || [];
  const plotCfg = { responsive: true, displaylogo: false, modeBarButtonsToRemove: ['lasso2d', 'select2d', 'autoScale2d'] };

  const xA = sA.map(p => p.s);
  const xB = sB.map(p => p.s);
  const incAnnot = buildIncidentShapes(true);
  const incPlain = buildIncidentShapes(false);

  // 1. Time Delta Δt(s) + Sector Bars
  const deltaTraces = [];
  if (sA.length >= 2 && sB.length >= 2) {
    const maxS = Math.min(sA[sA.length - 1].s, sB[sB.length - 1].s);
    const step = 10;
    const dsArr = [], dtArr = [];
    for (let s = 0; s <= maxS; s += step) {
      const ta = interpAtS(sA, s, 't');
      const tb = interpAtS(sB, s, 't');
      if (ta != null && tb != null) {
        dsArr.push(s);
        dtArr.push(+(tb - ta).toFixed(3));
      }
    }
    deltaTraces.push({
      x: dsArr, y: dtArr, name: 'Cum Δt (B−A)', mode: 'lines',
      line: { color: '#f8fafc', width: 2 },
      fill: 'tozeroy', fillcolor: 'rgba(148,163,184,0.12)',
      hovertemplate: 'Δt: %{y:+.2f}s<extra></extra>',
    });
    if (state.showSectors) {
      const secX = [], secY = [], secColors = [];
      let prevD = 0;
      for (let s = state.sectorM; s <= maxS; s += state.sectorM) {
        const ta = interpAtS(sA, s, 't');
        const tb = interpAtS(sB, s, 't');
        if (ta != null && tb != null) {
          const d = tb - ta;
          const sd = d - prevD;
          prevD = d;
          secX.push(s - state.sectorM * 0.5);
          secY.push(+sd.toFixed(3));
          secColors.push(sd <= 0 ? 'rgba(34,197,94,0.45)' : 'rgba(239,68,68,0.45)');
        }
      }
      deltaTraces.push({
        x: secX, y: secY, type: 'bar', name: `${state.sectorM}m Sector Δt`,
        width: state.sectorM * 0.72,
        marker: { color: secColors },
        yaxis: 'y2',
        hovertemplate: 'Sector Δt: %{y:+.2f}s<extra></extra>',
      });
    }
  }
  Plotly.react('chart-delta', deltaTraces, baseLayout(
    '1. Time Delta Δt(s)  [negative = Run B faster]', 'Cum Δt (s)',
    { hasY2: state.showSectors, y2Title: 'Sector Δt (s)', shapes: incAnnot.shapes, annotations: incAnnot.annotations }
  ), plotCfg);

  // 2. Speed & Target Speed
  const spdTraces = [];
  if (sA.length) {
    spdTraces.push({ x: xA, y: sA.map(p => +(p.spd * 3.6).toFixed(1)), name: 'A spd', mode: 'lines', line: { color: '#38bdf8', width: 2 } });
    if (state.showVTgt) {
      spdTraces.push({ x: xA, y: sA.map(p => p.vTgt != null ? +(p.vTgt * 3.6).toFixed(1) : null), name: 'A vTgt', mode: 'lines', line: { color: '#38bdf8', width: 1.2, dash: 'dash' }, opacity: 0.65 });
    }
  }
  if (sB.length) {
    spdTraces.push({ x: xB, y: sB.map(p => +(p.spd * 3.6).toFixed(1)), name: 'B spd', mode: 'lines', line: { color: '#fb923c', width: 2 } });
    if (state.showVTgt) {
      spdTraces.push({ x: xB, y: sB.map(p => p.vTgt != null ? +(p.vTgt * 3.6).toFixed(1) : null), name: 'B vTgt', mode: 'lines', line: { color: '#fb923c', width: 1.2, dash: 'dash' }, opacity: 0.65 });
    }
  }
  Plotly.react('chart-speed', spdTraces, baseLayout('2. Speed & Target Speed (km/h)', 'km/h', { shapes: incPlain.shapes }), plotCfg);

  // 3. Driver Inputs (thr, brk, str)
  const inpTraces = [];
  if (sA.length) {
    inpTraces.push({ x: xA, y: sA.map(p => p.thr ?? null), name: 'A thr', mode: 'lines', line: { color: '#22c55e', width: 1.5 } });
    inpTraces.push({ x: xA, y: sA.map(p => p.brk != null ? -p.brk : null), name: 'A -brk', mode: 'lines', line: { color: '#ef4444', width: 1.5 } });
    inpTraces.push({ x: xA, y: sA.map(p => p.str ?? null), name: 'A str', mode: 'lines', line: { color: '#38bdf8', width: 1.3 } });
  }
  if (sB.length) {
    inpTraces.push({ x: xB, y: sB.map(p => p.thr ?? null), name: 'B thr', mode: 'lines', line: { color: '#86efac', width: 1.4, dash: 'dot' } });
    inpTraces.push({ x: xB, y: sB.map(p => p.brk != null ? -p.brk : null), name: 'B -brk', mode: 'lines', line: { color: '#fca5a5', width: 1.4, dash: 'dot' } });
    inpTraces.push({ x: xB, y: sB.map(p => p.str ?? null), name: 'B str', mode: 'lines', line: { color: '#fb923c', width: 1.3, dash: 'dot' } });
  }
  Plotly.react('chart-inputs', inpTraces, baseLayout('3. Driver Inputs  [thr +, brk −, str ±1]', 'Input', { yaxis: { range: [-1.1, 1.1] }, shapes: incPlain.shapes }), plotCfg);

  // 4. Tracking & Stability (eY, psiE deg, vLat, roadD)
  const trkTraces = [];
  if (sA.length) {
    trkTraces.push({ x: xA, y: sA.map(p => p.eY ?? null), name: 'A eY (m)', mode: 'lines', line: { color: '#38bdf8', width: 1.6 } });
    trkTraces.push({ x: xA, y: sA.map(p => p.vLat ?? null), name: 'A vLat', mode: 'lines', line: { color: '#a78bfa', width: 1.2 }, visible: 'legendonly' });
    trkTraces.push({ x: xA, y: sA.map(p => p.roadD ?? null), name: 'A roadD', mode: 'lines', line: { color: '#facc15', width: 1.2 } });
    trkTraces.push({ x: xA, y: sA.map(p => p.psiE != null ? +(p.psiE * RAD2DEG).toFixed(2) : null), name: 'A psiE°', mode: 'lines', line: { color: '#38bdf8', width: 1.1, dash: 'dot' }, yaxis: 'y2' });
  }
  if (sB.length) {
    trkTraces.push({ x: xB, y: sB.map(p => p.eY ?? null), name: 'B eY (m)', mode: 'lines', line: { color: '#fb923c', width: 1.6 } });
    trkTraces.push({ x: xB, y: sB.map(p => p.vLat ?? null), name: 'B vLat', mode: 'lines', line: { color: '#f472b6', width: 1.2 }, visible: 'legendonly' });
    trkTraces.push({ x: xB, y: sB.map(p => p.roadD ?? null), name: 'B roadD', mode: 'lines', line: { color: '#fde047', width: 1.2, dash: 'dot' } });
    trkTraces.push({ x: xB, y: sB.map(p => p.psiE != null ? +(p.psiE * RAD2DEG).toFixed(2) : null), name: 'B psiE°', mode: 'lines', line: { color: '#fb923c', width: 1.1, dash: 'dot' }, yaxis: 'y2' });
  }
  Plotly.react('chart-track', trkTraces, baseLayout('4. Tracking & Stability  [eY, roadD, vLat | psiE deg]', 'm / m/s', { hasY2: true, y2Title: 'psiE (deg)', shapes: incPlain.shapes }), plotCfg);

  // 5. 3D Road Context (z, k, rL/rR, dmg)
  const rdTraces = [];
  const refS = sA.length ? sA : sB;
  const refX = sA.length ? xA : xB;
  if (refS.length) {
    rdTraces.push({ x: refX, y: refS.map(p => p.z ?? null), name: 'Alt z (m)', mode: 'lines', line: { color: '#94a3b8', width: 1.5 }, fill: 'tozeroy', fillcolor: 'rgba(148,163,184,0.08)' });
    rdTraces.push({ x: refX, y: refS.map(p => p.k != null ? +(p.k * 1000).toFixed(2) : null), name: 'k (×1e-3)', mode: 'lines', line: { color: '#c084fc', width: 1.2 }, yaxis: 'y2' });
    rdTraces.push({ x: refX, y: refS.map(p => p.rL ?? null), name: 'rL (m)', mode: 'lines', line: { color: '#2dd4bf', width: 1, dash: 'dot' }, yaxis: 'y2', visible: 'legendonly' });
    rdTraces.push({ x: refX, y: refS.map(p => p.rR != null ? -p.rR : null), name: '-rR (m)', mode: 'lines', line: { color: '#2dd4bf', width: 1, dash: 'dot' }, yaxis: 'y2', visible: 'legendonly' });
  }
  if (sA.length && sA.some(p => (p.dmg ?? 0) > 0)) {
    rdTraces.push({ x: xA, y: sA.map(p => p.dmg ?? 0), name: 'A dmg', mode: 'lines', line: { color: '#38bdf8', width: 1.6 }, yaxis: 'y2' });
  }
  if (sB.length && sB.some(p => (p.dmg ?? 0) > 0)) {
    rdTraces.push({ x: xB, y: sB.map(p => p.dmg ?? 0), name: 'B dmg', mode: 'lines', line: { color: '#ef4444', width: 1.6 }, yaxis: 'y2' });
  }
  Plotly.react('chart-road', rdTraces, baseLayout('5. 3D Road Context  [Alt z, Curvature k, rL/rR, Damage]', 'Alt z (m)', { hasY2: true, y2Title: 'k·1e3 / dmg', showXTitle: true, shapes: incPlain.shapes }), plotCfg);

  wireChartEvents();
}

function wireChartEvents() {
  for (const id of CHART_IDS) {
    const el = document.getElementById(id);
    if (el._wired) continue;
    el._wired = true;

    el.on('plotly_relayout', ev => {
      if (state.isRelayouting) return;
      let range = null;
      if (ev['xaxis.range[0]'] != null && ev['xaxis.range[1]'] != null) {
        range = [ev['xaxis.range[0]'], ev['xaxis.range[1]']];
      } else if (ev['xaxis.autorange']) {
        range = null;
      } else {
        return;
      }
      state.xRange = range;
      state.isRelayouting = true;
      const upd = range ? { 'xaxis.range': range, 'xaxis.autorange': false } : { 'xaxis.autorange': true };
      Promise.all(CHART_IDS.filter(o => o !== id).map(o => Plotly.relayout(o, upd)))
        .finally(() => { state.isRelayouting = false; });
    });

    el.on('plotly_hover', ev => {
      if (state.isSyncingHover) return;
      const pt = ev.points && ev.points[0];
      if (!pt || pt.x == null) return;
      setHoverS(pt.x, id);
    });

    el.on('plotly_unhover', () => {
      if (state.isSyncingHover) return;
      setHoverS(null, id);
    });
  }
}

function setHoverS(sVal, sourceChartId) {
  state.hoverS = sVal;
  // Sync vertical crosshair across all other Plotly charts
  if (typeof Plotly !== 'undefined' && Plotly.Fx) {
    state.isSyncingHover = true;
    try {
      for (const cid of CHART_IDS) {
        if (cid === sourceChartId) continue;
        const el = document.getElementById(cid);
        if (!el || !el._fullData || !el._fullData.length) continue;
        if (sVal == null) {
          Plotly.Fx.unhover(el);
        } else {
          Plotly.Fx.hover(el, { xval: sVal });
        }
      }
    } catch (_) {
      // ignore if chart has no matching xval
    } finally {
      state.isSyncingHover = false;
    }
  }
  // Sync hover readout
  const ro = document.getElementById('hover-readout');
  if (sVal == null) {
    ro.textContent = 'Hover any chart to sync crosshair & 2D car dots';
  } else {
    const sA = state.runA?.run?.samples || [];
    const sB = state.runB?.run?.samples || [];
    const vA = interpAtS(sA, sVal, 'spd');
    const vB = interpAtS(sB, sVal, 'spd');
    const tA = interpAtS(sA, sVal, 't');
    const tB = interpAtS(sB, sVal, 't');
    const dt = (tA != null && tB != null) ? fmtDelta(tB - tA) : '—';
    ro.innerHTML = `s=<b>${sVal.toFixed(0)}m</b> · <span class="tag-a">A:${vA != null ? (vA*3.6).toFixed(1) : '—'}</span> · <span class="tag-b">B:${vB != null ? (vB*3.6).toFixed(1) : '—'}</span> km/h · Δt:<b>${dt}</b>`;
  }
  drawMap();
}

function zoomChartsToRange(s0, s1) {
  state.xRange = (s0 == null || s1 == null) ? null : [Math.max(0, s0), s1];
  state.isRelayouting = true;
  const upd = state.xRange ? { 'xaxis.range': state.xRange, 'xaxis.autorange': false } : { 'xaxis.autorange': true };
  Promise.all(CHART_IDS.map(id => Plotly.relayout(id, upd)))
    .finally(() => { state.isRelayouting = false; });
}

// ---------- 2D Track / Corridor / Racing-Line Canvas Map ----------
function geoToXY(lat, lon) {
  const p = state.proj;
  if (!p) return { x: 0, y: 0 };
  const x = (lon - p.lon0) * (Math.PI / 180) * EARTH_R * p.cosLat;
  const y = (lat - p.lat0) * (Math.PI / 180) * EARTH_R;
  return { x, y };
}

function xyToGeo(x, y) {
  const p = state.proj;
  const lat = p.lat0 + (y / EARTH_R) * RAD2DEG;
  const lon = p.lon0 + (x / (EARTH_R * p.cosLat)) * RAD2DEG;
  return { lat, lon };
}

function buildRibbon(nodes, extraWidth = 0) {
  if (!nodes || nodes.length < 2) return null;
  const pts = nodes.filter(n => n.lat != null && n.lon != null).map(n => ({ ...geoToXY(n.lat, n.lon), r: (n.r ?? 3.0) + extraWidth }));
  if (pts.length < 2) return null;
  const left = [], right = [];
  for (let i = 0; i < pts.length; i++) {
    const prev = pts[Math.max(0, i - 1)];
    const next = pts[Math.min(pts.length - 1, i + 1)];
    let dx = next.x - prev.x, dy = next.y - prev.y;
    const len = Math.hypot(dx, dy) || 1;
    dx /= len; dy /= len;
    const nx = -dy, ny = dx;
    left.push({ x: pts[i].x + nx * pts[i].r, y: pts[i].y + ny * pts[i].r });
    right.push({ x: pts[i].x - nx * pts[i].r, y: pts[i].y - ny * pts[i].r });
  }
  return { left, right, center: pts };
}

function buildMapGeometry() {
  const sA = state.runA?.run?.samples || [];
  const sB = state.runB?.run?.samples || [];
  const geoPts = [];
  for (const p of sA) if (p.lat != null && p.lon != null) geoPts.push(p);
  for (const p of sB) if (p.lat != null && p.lon != null) geoPts.push(p);
  if (!geoPts.length) {
    state.proj = null;
    state.geomCache = null;
    drawMap();
    return;
  }
  let latSum = 0, lonSum = 0;
  for (const p of geoPts) { latSum += p.lat; lonSum += p.lon; }
  const lat0 = latSum / geoPts.length;
  const lon0 = lonSum / geoPts.length;
  state.proj = { lat0, lon0, cosLat: Math.cos(lat0 * Math.PI / 180) };

  const mapSamples = (arr) => arr.filter(p => p.lat != null && p.lon != null).map(p => ({ ...geoToXY(p.lat, p.lon), s: p.s, spd: p.spd, eY: p.eY }));
  const trajA = mapSamples(sA);
  const trajB = mapSamples(sB);

  // Corridor & racing line from replansTrace (prefer Run A, fallback Run B)
  const rtSrc = (state.runA?.run?.replansTrace?.length ? state.runA.run.replansTrace : state.runB?.run?.replansTrace) || [];
  const corridorsOuter = [];
  const corridorsInner = [];
  const racelines = [];
  for (let idx = 0; idx < rtSrc.length; idx++) {
    const rt = rtSrc[idx];
    if (rt.nodes && rt.nodes.length >= 2) {
      const ro = buildRibbon(rt.nodes, 0.75);
      const ri = buildRibbon(rt.nodes, 0);
      if (ro) corridorsOuter.push(ro);
      if (ri) corridorsInner.push(ri);
    }
    if (rt.line && rt.line.length >= 2) {
      const nextRt = idx + 1 < rtSrc.length ? rtSrc[idx + 1] : null;
      const spanLimit = (nextRt && rt.s != null && nextRt.s != null && nextRt.s > rt.s)
        ? (nextRt.s - rt.s) : Infinity;
      const pts = rt.line.filter(p => p.lat != null && p.lon != null).map(p => geoToXY(p.lat, p.lon));
      if (pts.length >= 2) {
        if (isFinite(spanLimit)) {
          const trimmed = [pts[0]];
          let cum = 0;
          for (let i = 1; i < pts.length; i++) {
            cum += Math.hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y);
            trimmed.push(pts[i]);
            if (cum >= spanLimit) break;
          }
          if (trimmed.length >= 2) racelines.push(trimmed);
        } else {
          racelines.push(pts);
        }
      }
    }
  }

  const cornersXY = state.corners
    .filter(c => c.lat != null && c.lon != null)
    .map(c => ({ ...c, ...geoToXY(c.lat, c.lon) }));

  const incsXY = [...state.incidentsA, ...state.incidentsB]
    .filter(inc => inc.lat != null && inc.lon != null)
    .map(inc => ({ ...inc, ...geoToXY(inc.lat, inc.lon) }));

  state.geomCache = { trajA, trajB, corridorsOuter, corridorsInner, racelines, cornersXY, incsXY };
}

function fitMapToPoints(pts, padFrac = 0.12) {
  const canvas = document.getElementById('track-canvas');
  const w = canvas.clientWidth || 400, h = canvas.clientHeight || 300;
  if (!pts || !pts.length) return;
  let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
  for (const p of pts) {
    if (p.x < minX) minX = p.x;
    if (p.x > maxX) maxX = p.x;
    if (p.y < minY) minY = p.y;
    if (p.y > maxY) maxY = p.y;
  }
  const spanX = Math.max(25, maxX - minX);
  const spanY = Math.max(25, maxY - minY);
  const scale = Math.min((w * (1 - padFrac * 2)) / spanX, (h * (1 - padFrac * 2)) / spanY);
  state.cam = { cx: (minX + maxX) / 2, cy: (minY + maxY) / 2, scale };
  drawMap();
}

function fitMapToRoute() {
  if (!state.geomCache) return;
  const pts = [...state.geomCache.trajA, ...state.geomCache.trajB];
  fitMapToPoints(pts, 0.08);
}

function zoomMapToSRange(s0, s1) {
  if (!state.geomCache) return;
  const pts = [...state.geomCache.trajA, ...state.geomCache.trajB].filter(p => p.s >= s0 && p.s <= s1);
  if (pts.length) fitMapToPoints(pts, 0.16);
}

function worldToScreen(x, y, w, h) {
  return {
    sx: w * 0.5 + (x - state.cam.cx) * state.cam.scale,
    sy: h * 0.5 - (y - state.cam.cy) * state.cam.scale,
  };
}

function screenToWorld(sx, sy, w, h) {
  return {
    x: state.cam.cx + (sx - w * 0.5) / state.cam.scale,
    y: state.cam.cy - (sy - h * 0.5) / state.cam.scale,
  };
}

// Slippy tile backdrop renderer (OSM / Esri Satellite)
function latLonToTileF(lat, lon, z) {
  const n = Math.pow(2, z);
  const latRad = lat * Math.PI / 180;
  const tx = ((lon + 180) / 360) * n;
  const ty = (1 - Math.log(Math.tan(latRad) + 1 / Math.cos(latRad)) / Math.PI) / 2 * n;
  return { tx, ty };
}

function tileToLatLon(tx, ty, z) {
  const n = Math.pow(2, z);
  const lon = (tx / n) * 360 - 180;
  const latRad = Math.atan(Math.sinh(Math.PI * (1 - (2 * ty) / n)));
  return { lat: latRad * RAD2DEG, lon };
}

function drawTileBackdrop(ctx, w, h) {
  if (state.backdrop === 'none' || !state.proj) return;
  const mpp = 1 / state.cam.scale; // meters per pixel
  const zFloat = Math.log2((156543.03392 * state.proj.cosLat) / Math.max(0.05, mpp));
  const z = Math.max(10, Math.min(18, Math.round(zFloat)));
  const tlW = screenToWorld(0, 0, w, h);
  const brW = screenToWorld(w, h, w, h);
  const tlG = xyToGeo(tlW.x, tlW.y);
  const brG = xyToGeo(brW.x, brW.y);
  const t0 = latLonToTileF(tlG.lat, tlG.lon, z);
  const t1 = latLonToTileF(brG.lat, brG.lon, z);
  const xMin = Math.floor(Math.min(t0.tx, t1.tx));
  const xMax = Math.floor(Math.max(t0.tx, t1.tx));
  const yMin = Math.floor(Math.min(t0.ty, t1.ty));
  const yMax = Math.floor(Math.max(t0.ty, t1.ty));
  if ((xMax - xMin + 1) * (yMax - yMin + 1) > 48) return;

  ctx.save();
  ctx.globalAlpha = state.backdrop === 'esri' ? 0.65 : 0.45;
  for (let tx = xMin; tx <= xMax; tx++) {
    for (let ty = yMin; ty <= yMax; ty++) {
      const key = `${state.backdrop}/${z}/${tx}/${ty}`;
      let img = state.tileCache.get(key);
      if (!img) {
        img = new Image();
        img.crossOrigin = 'anonymous';
        img.onload = () => drawMap();
        img.src = state.backdrop === 'osm'
          ? `https://tile.openstreetmap.org/${z}/${tx}/${ty}.png`
          : `https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/${z}/${ty}/${tx}`;
        state.tileCache.set(key, img);
      }
      if (img.complete && img.naturalWidth > 0) {
        const gNW = tileToLatLon(tx, ty, z);
        const gSE = tileToLatLon(tx + 1, ty + 1, z);
        const pNW = geoToXY(gNW.lat, gNW.lon);
        const pSE = geoToXY(gSE.lat, gSE.lon);
        const sNW = worldToScreen(pNW.x, pNW.y, w, h);
        const sSE = worldToScreen(pSE.x, pSE.y, w, h);
        ctx.drawImage(img, sNW.sx, sNW.sy, sSE.sx - sNW.sx + 0.6, sSE.sy - sNW.sy + 0.6);
      }
    }
  }
  ctx.restore();
}

function interpXYAtS(traj, sVal) {
  if (!traj || traj.length < 2 || sVal == null) return null;
  for (let i = 0; i < traj.length - 1; i++) {
    const a = traj[i], b = traj[i + 1];
    if (a.s <= sVal && sVal <= b.s && b.s > a.s) {
      const f = (sVal - a.s) / (b.s - a.s);
      return { x: a.x + f * (b.x - a.x), y: a.y + f * (b.y - a.y) };
    }
  }
  return null;
}

function drawMap() {
  const canvas = document.getElementById('track-canvas');
  const dpr = window.devicePixelRatio || 1;
  const w = canvas.clientWidth, h = canvas.clientHeight;
  if (!w || !h) return;
  if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
    canvas.width = Math.round(w * dpr);
    canvas.height = Math.round(h * dpr);
  }
  const ctx = canvas.getContext('2d');
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

  // Background
  ctx.fillStyle = '#090c11';
  ctx.fillRect(0, 0, w, h);

  if (!state.geomCache || !state.proj) {
    ctx.fillStyle = '#64748b';
    ctx.font = '12px ui-monospace, monospace';
    ctx.textAlign = 'center';
    ctx.fillText('No GPS (lat/lon) telemetry in selected runs', w / 2, h / 2);
    return;
  }

  // Tile backdrop or dark metric grid
  if (state.backdrop !== 'none') {
    drawTileBackdrop(ctx, w, h);
  } else {
    const stepM = Math.pow(10, Math.floor(Math.log10(90 / state.cam.scale)));
    const tl = screenToWorld(0, 0, w, h);
    const br = screenToWorld(w, h, w, h);
    ctx.strokeStyle = '#131b29';
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let x = Math.floor(tl.x / stepM) * stepM; x <= br.x; x += stepM) {
      const s = worldToScreen(x, 0, w, h).sx;
      ctx.moveTo(s, 0); ctx.lineTo(s, h);
    }
    for (let y = Math.floor(br.y / stepM) * stepM; y <= tl.y; y += stepM) {
      const s = worldToScreen(0, y, w, h).sy;
      ctx.moveTo(0, s); ctx.lineTo(w, s);
    }
    ctx.stroke();
  }

  const g = state.geomCache;

  const drawRibbonPoly = (rib, fill) => {
    ctx.fillStyle = fill;
    ctx.beginPath();
    for (let i = 0; i < rib.left.length; i++) {
      const p = worldToScreen(rib.left[i].x, rib.left[i].y, w, h);
      if (i === 0) ctx.moveTo(p.sx, p.sy); else ctx.lineTo(p.sx, p.sy);
    }
    for (let i = rib.right.length - 1; i >= 0; i--) {
      const p = worldToScreen(rib.right[i].x, rib.right[i].y, w, h);
      ctx.lineTo(p.sx, p.sy);
    }
    ctx.closePath();
    ctx.fill();
  };

  // 2-pass seamless OSM road corridor
  if (state.showCorridor && g.corridorsInner.length) {
    for (const r of g.corridorsOuter) drawRibbonPoly(r, '#3d4f6b');
    for (const r of g.corridorsInner) drawRibbonPoly(r, '#222b3a');
  }

  // Solved racing line
  if (state.showRaceline && g.racelines.length) {
    ctx.save();
    ctx.strokeStyle = 'rgba(74, 222, 128, 0.55)';
    ctx.lineWidth = 1.4;
    ctx.setLineDash([4, 4]);
    for (const ln of g.racelines) {
      ctx.beginPath();
      for (let i = 0; i < ln.length; i++) {
        const p = worldToScreen(ln[i].x, ln[i].y, w, h);
        if (i === 0) ctx.moveTo(p.sx, p.sy); else ctx.lineTo(p.sx, p.sy);
      }
      ctx.stroke();
    }
    ctx.restore();
  }

  const drawTraj = (traj, color, width) => {
    if (!traj || traj.length < 2) return;
    ctx.strokeStyle = color;
    ctx.lineWidth = width;
    ctx.lineJoin = 'round';
    ctx.beginPath();
    for (let i = 0; i < traj.length; i++) {
      const p = worldToScreen(traj[i].x, traj[i].y, w, h);
      if (i === 0) ctx.moveTo(p.sx, p.sy); else ctx.lineTo(p.sx, p.sy);
    }
    ctx.stroke();
  };

  drawTraj(g.trajA, '#38bdf8', 2.2);
  drawTraj(g.trajB, '#fb923c', 2.2);

  // Start / Finish markers
  const refTraj = g.trajA.length ? g.trajA : g.trajB;
  if (refTraj.length >= 2) {
    const sPt = worldToScreen(refTraj[0].x, refTraj[0].y, w, h);
    const ePt = worldToScreen(refTraj[refTraj.length - 1].x, refTraj[refTraj.length - 1].y, w, h);
    ctx.fillStyle = '#22c55e';
    ctx.beginPath(); ctx.arc(sPt.sx, sPt.sy, 5, 0, Math.PI * 2); ctx.fill();
    ctx.fillStyle = '#f8fafc';
    ctx.beginPath(); ctx.arc(ePt.sx, ePt.sy, 5, 0, Math.PI * 2); ctx.fill();
    ctx.strokeStyle = '#0b0e14'; ctx.lineWidth = 1.5; ctx.stroke();
  }

  // Incident markers
  if (state.showIncidents) {
    for (const inc of g.incsXY) {
      const p = worldToScreen(inc.x, inc.y, w, h);
      ctx.save();
      ctx.translate(p.sx, p.sy);
      ctx.rotate(Math.PI / 4);
      ctx.fillStyle = inc.runTag === 'A' ? '#38bdf8' : '#ef4444';
      ctx.strokeStyle = '#0b0e14';
      ctx.lineWidth = 1.2;
      ctx.fillRect(-4, -4, 8, 8);
      ctx.strokeRect(-4, -4, 8, 8);
      ctx.restore();
    }
  }

  // Corner labels
  if (state.showCornerLabels && state.cam.scale > 0.25) {
    ctx.font = '600 9.5px ui-monospace, monospace';
    ctx.textAlign = 'center';
    for (const c of g.cornersXY) {
      const p = worldToScreen(c.x, c.y, w, h);
      if (p.sx < -20 || p.sx > w + 20 || p.sy < -20 || p.sy > h + 20) continue;
      ctx.fillStyle = 'rgba(11,14,20,0.78)';
      ctx.fillRect(p.sx - 12, p.sy - 15, 24, 12);
      ctx.fillStyle = '#cbd5e1';
      ctx.fillText(`C${c.idx}`, p.sx, p.sy - 6);
    }
  }

  // Live synced hover car dots
  if (state.hoverS != null) {
    const drawDot = (pt, color, label) => {
      if (!pt) return;
      const p = worldToScreen(pt.x, pt.y, w, h);
      ctx.save();
      ctx.shadowColor = color;
      ctx.shadowBlur = 12;
      ctx.fillStyle = color;
      ctx.beginPath(); ctx.arc(p.sx, p.sy, 6.5, 0, Math.PI * 2); ctx.fill();
      ctx.strokeStyle = '#0b0e14'; ctx.lineWidth = 2; ctx.stroke();
      ctx.shadowBlur = 0;
      ctx.fillStyle = '#ffffff';
      ctx.font = '700 9.5px ui-monospace, monospace';
      ctx.textAlign = 'center';
      ctx.fillText(label, p.sx, p.sy - 10);
      ctx.restore();
    };
    drawDot(interpXYAtS(g.trajA, state.hoverS), '#38bdf8', 'A');
    drawDot(interpXYAtS(g.trajB, state.hoverS), '#fb923c', 'B');
  }

  // Scale bar
  const barMeters = Math.pow(10, Math.floor(Math.log10(80 / state.cam.scale)));
  const barPx = barMeters * state.cam.scale;
  ctx.strokeStyle = '#94a3b8'; ctx.lineWidth = 2;
  ctx.beginPath(); ctx.moveTo(w - 14 - barPx, h - 14); ctx.lineTo(w - 14, h - 14); ctx.stroke();
  ctx.fillStyle = '#94a3b8'; ctx.font = '10px ui-monospace, monospace'; ctx.textAlign = 'right';
  ctx.fillText(barMeters >= 1000 ? `${barMeters/1000} km` : `${barMeters} m`, w - 14, h - 19);
}

// ---------- Corner & Incident Table ----------
function renderTable() {
  const container = document.getElementById('table-container');
  const allInc = [...state.incidentsA, ...state.incidentsB].sort((a, b) => a.s - b.s);
  document.getElementById('tab-corners').textContent = `Corners (${state.corners.length})`;
  document.getElementById('tab-incidents').textContent = `Incidents (${allInc.length})`;

  if (state.activeTab === 'corners') {
    if (!state.corners.length) {
      container.innerHTML = `<div style="padding:14px;color:var(--muted);">No corners detected (|k| &gt; 0.015).</div>`;
      return;
    }
    let html = `<table class="dt"><thead><tr>
      <th>#</th><th>s (m)</th><th>Dir</th><th>R (m)</th><th>Grd%</th>
      <th>Min A/B</th><th>Δt</th><th>|eY| A/B</th><th>ΔDmg</th>
    </tr></thead><tbody>`;
    state.corners.forEach((c, i) => {
      const dtCls = c.dtDelta == null ? '' : (c.dtDelta < -0.02 ? 'neg' : (c.dtDelta > 0.02 ? 'pos' : ''));
      const spdStr = `${c.minSpdA != null ? c.minSpdA.toFixed(0) : '—'}/${c.minSpdB != null ? c.minSpdB.toFixed(0) : '—'}`;
      const eyStr = `${c.maxEyA != null ? c.maxEyA.toFixed(2) : '—'}/${c.maxEyB != null ? c.maxEyB.toFixed(2) : '—'}`;
      html += `<tr data-type="corner" data-idx="${i}" class="${state.activeRowIdx === i ? 'active-row' : ''}">
        <td>C${c.idx}</td>
        <td>${Math.round(c.sPeak)}</td>
        <td>${c.dir}</td>
        <td>${Math.round(c.radius)}</td>
        <td>${c.grade != null ? c.grade.toFixed(1) : '—'}</td>
        <td>${spdStr}</td>
        <td class="${dtCls}">${c.dtDelta != null ? fmtDelta(c.dtDelta) : '—'}</td>
        <td>${eyStr}</td>
        <td class="${c.dmgDelta > 0 ? 'pos' : ''}">${c.dmgDelta ? Math.round(c.dmgDelta) : '0'}</td>
      </tr>`;
    });
    html += `</tbody></table>`;
    container.innerHTML = html;
  } else {
    if (!allInc.length) {
      container.innerHTML = `<div style="padding:14px;color:var(--good);">Clean run — zero incidents detected!</div>`;
      return;
    }
    let html = `<table class="dt"><thead><tr>
      <th>Run</th><th>s (m)</th><th>t (s)</th><th>km/h</th><th>roadD</th><th>Tags</th>
    </tr></thead><tbody>`;
    allInc.forEach((inc, i) => {
      html += `<tr data-type="inc" data-idx="${i}">
        <td class="${inc.runTag === 'A' ? 'tag-a' : 'tag-b'}">${inc.runTag}</td>
        <td>${inc.s.toFixed(0)}</td>
        <td>${inc.t.toFixed(1)}</td>
        <td>${inc.spdKmh.toFixed(0)}</td>
        <td>${inc.roadD.toFixed(1)}m</td>
        <td style="text-align:left;color:#fca5a5;">${esc(inc.tags.join(', '))}</td>
      </tr>`;
    });
    html += `</tbody></table>`;
    container.innerHTML = html;
  }

  container.querySelectorAll('tbody tr').forEach(tr => {
    tr.addEventListener('click', () => {
      const idx = Number(tr.dataset.idx);
      state.activeRowIdx = idx;
      container.querySelectorAll('tbody tr').forEach(r => r.classList.remove('active-row'));
      tr.classList.add('active-row');
      if (tr.dataset.type === 'corner') {
        const c = state.corners[idx];
        const s0 = Math.max(0, c.sStart - 70), s1 = c.sEnd + 70;
        zoomChartsToRange(s0, s1);
        zoomMapToSRange(s0, s1);
        setHoverS(c.sPeak, null);
      } else {
        const inc = allInc[idx];
        const s0 = Math.max(0, inc.s - 80), s1 = inc.s + 80;
        zoomChartsToRange(s0, s1);
        zoomMapToSRange(s0, s1);
        setHoverS(inc.s, null);
      }
    });
  });
}

// ---------- Map Mouse Interactions ----------
function setupMapInteractions() {
  const canvas = document.getElementById('track-canvas');
  canvas.addEventListener('wheel', e => {
    e.preventDefault();
    const rect = canvas.getBoundingClientRect();
    const sx = e.clientX - rect.left, sy = e.clientY - rect.top;
    const before = screenToWorld(sx, sy, rect.width, rect.height);
    const factor = e.deltaY < 0 ? 1.22 : (1 / 1.22);
    state.cam.scale = Math.max(0.02, Math.min(80, state.cam.scale * factor));
    const after = screenToWorld(sx, sy, rect.width, rect.height);
    state.cam.cx += before.x - after.x;
    state.cam.cy += before.y - after.y;
    drawMap();
  }, { passive: false });

  canvas.addEventListener('mousedown', e => {
    state.mapDrag = { x: e.clientX, y: e.clientY, cx: state.cam.cx, cy: state.cam.cy, moved: false };
  });
  window.addEventListener('mousemove', e => {
    if (!state.mapDrag) return;
    const dx = e.clientX - state.mapDrag.x;
    const dy = e.clientY - state.mapDrag.y;
    if (Math.hypot(dx, dy) > 3) state.mapDrag.moved = true;
    state.cam.cx = state.mapDrag.cx - dx / state.cam.scale;
    state.cam.cy = state.mapDrag.cy + dy / state.cam.scale;
    drawMap();
  });
  window.addEventListener('mouseup', e => {
    if (!state.mapDrag) return;
    const wasClick = !state.mapDrag.moved;
    state.mapDrag = null;
    if (wasClick && state.geomCache) {
      const rect = canvas.getBoundingClientRect();
      const wPt = screenToWorld(e.clientX - rect.left, e.clientY - rect.top, rect.width, rect.height);
      const ref = state.geomCache.trajA.length ? state.geomCache.trajA : state.geomCache.trajB;
      let best = null, bestD = Infinity;
      for (const p of ref) {
        const d = Math.hypot(p.x - wPt.x, p.y - wPt.y);
        if (d < bestD) { bestD = d; best = p; }
      }
      if (best && bestD * state.cam.scale < 35) {
        setHoverS(best.s, null);
      }
    }
  });
  window.addEventListener('resize', () => drawMap());
}

// ---------- Wire UI Controls ----------
function initUI() {
  document.getElementById('chk-legacy').checked = state.includeLegacy;
  document.getElementById('btn-reload').addEventListener('click', () => {
    state.runCache.clear();
    loadRunsList(true);
  });
  document.getElementById('btn-swap').addEventListener('click', () => {
    const tmp = state.runAId;
    state.runAId = state.runBId;
    state.runBId = tmp;
    loadSelectedRuns();
  });
  document.getElementById('chk-legacy').addEventListener('change', e => {
    state.includeLegacy = e.target.checked;
    loadRunsList(true);
  });
  document.getElementById('run-filter').addEventListener('input', e => {
    state.filterText = e.target.value;
    renderSidebar();
  });
  document.getElementById('btn-reset-zoom').addEventListener('click', () => zoomChartsToRange(null, null));
  document.getElementById('sel-sector').addEventListener('change', e => { state.sectorM = Number(e.target.value); renderCharts(); });
  document.getElementById('chk-vtgt').addEventListener('change', e => { state.showVTgt = e.target.checked; renderCharts(); });
  document.getElementById('chk-incidents').addEventListener('change', e => { state.showIncidents = e.target.checked; renderCharts(); drawMap(); });
  document.getElementById('chk-sectors').addEventListener('change', e => { state.showSectors = e.target.checked; renderCharts(); });

  document.getElementById('btn-map-fit').addEventListener('click', () => fitMapToRoute());
  document.getElementById('btn-map-sel').addEventListener('click', () => {
    if (state.xRange) zoomMapToSRange(state.xRange[0], state.xRange[1]);
    else fitMapToRoute();
  });
  document.getElementById('sel-backdrop').addEventListener('change', e => { state.backdrop = e.target.value; drawMap(); });
  document.getElementById('chk-corridor').addEventListener('change', e => { state.showCorridor = e.target.checked; drawMap(); });
  document.getElementById('chk-raceline').addEventListener('change', e => { state.showRaceline = e.target.checked; drawMap(); });
  document.getElementById('chk-corners').addEventListener('change', e => { state.showCornerLabels = e.target.checked; drawMap(); });

  document.querySelectorAll('.tab-btn').forEach(btn => {
    btn.addEventListener('click', () => {
      document.querySelectorAll('.tab-btn').forEach(b => b.classList.remove('active'));
      btn.classList.add('active');
      state.activeTab = btn.dataset.tab;
      renderTable();
    });
  });

  setupMapInteractions();
  loadRunsList(false);
}

window.addEventListener('DOMContentLoaded', initUI);
</script>
</body>
</html>
"""


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def make_handler(store: RunStore, initial_include_legacy: bool):
    html_bytes = HTML_PAGE.replace(
        "__INITIAL_INCLUDE_LEGACY__", "true" if initial_include_legacy else "false"
    ).encode("utf-8")

    class TelemetryHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            # Quiet standard request logging unless errors occur
            pass

        def _send(self, code: int, content_type: str, body: bytes):
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            if path in ("/", "/index.html"):
                self._send(HTTPStatus.OK, "text/html; charset=utf-8", html_bytes)
                return

            if path == "/api/runs":
                inc_legacy = qs.get("include_legacy", ["0"])[0] in ("1", "true", "yes")
                payload = store.list_runs(include_legacy=inc_legacy)
                body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
                self._send(HTTPStatus.OK, "application/json; charset=utf-8", body)
                return

            if path == "/api/run":
                run_id = qs.get("id", [""])[0]
                if not run_id:
                    self._send(HTTPStatus.BAD_REQUEST, "application/json", b'{"error":"missing id"}')
                    return
                payload = store.get_run(run_id)
                if payload is None:
                    self._send(HTTPStatus.NOT_FOUND, "application/json", b'{"error":"run not found"}')
                    return
                body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
                self._send(HTTPStatus.OK, "application/json; charset=utf-8", body)
                return

            self._send(HTTPStatus.NOT_FOUND, "text/plain; charset=utf-8", b"Not Found")

    return TelemetryHandler


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Interactive MoTeC/RaceStudio-style telemetry viewer for BeamNG.Earth Rally."
    )
    ap.add_argument("--port", type=int, default=8765, help="HTTP port (default: 8765)")
    ap.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    ap.add_argument(
        "--dir",
        default=DEFAULT_RUNS_DIR,
        help="Directory (or single JSON file) containing telemetry runs",
    )
    ap.add_argument(
        "--legacy-file",
        default=DEFAULT_LEGACY_FILE,
        help="Optional legacy earthRally-ai-runs.json path",
    )
    ap.add_argument(
        "--include-legacy",
        action="store_true",
        help="Include legacy earthRally-ai-runs.json by default",
    )
    ap.add_argument(
        "--no-browser",
        action="store_true",
        help="Do not automatically open the browser",
    )
    args = ap.parse_args(argv)

    store = RunStore(runs_dir=args.dir, legacy_file=args.legacy_file)
    handler_cls = make_handler(store, initial_include_legacy=args.include_legacy)
    server = ReusableThreadingHTTPServer((args.host, args.port), handler_cls)
    url = f"http://{args.host}:{args.port}/"
    print(f"Earth Rally Telemetry Studio running at {url}")
    print(f"Runs directory: {args.dir}")
    print("Press Ctrl+C to stop.")

    if not args.no_browser:
        threading.Timer(0.4, lambda: webbrowser.open(url)).start()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down...")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
