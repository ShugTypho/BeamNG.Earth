#!/usr/bin/env python3
"""Pre-download and pre-build BeamNG.Earth world cache for Earth Rally stages without starting the game.

Connects directly to a running BeamNG.Earth world server (run_server.bat / python start.py)
over its local TCP protocol (127.0.0.1:47613), plans each selected stage's GPS route from
stages.json, and triggers Pre-cache route (data or world mode, fast mode by default).

Examples:
    python addons/earth_rally/precache_stage.py --list
    python addons/earth_rally/precache_stage.py --stage "Angeles Crest" --plan-only
    python addons/earth_rally/precache_stage.py --stage "Angeles Crest"
    python addons/earth_rally/precache_stage.py --stage CA1 --stage Anaga --half 750
    python addons/earth_rally/precache_stage.py --all --mode world --fast
"""

import argparse
import json
import math
import socket
import struct
import sys
import time
from pathlib import Path

HEADER = struct.Struct("<I")
MAX_FRAME = 16 * 1024 * 1024
DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 47613
DEFAULT_HALF_M = 500.0
MIN_HALF_M = 200.0
MAX_HALF_M = 5000.0
DEFAULT_STAGES = Path(__file__).resolve().parent / "art" / "earthRally" / "stages.json"
ROUTE_GAP_S = 1.5
POLL_TIMEOUT_S = 1.0
REQUEST_TIMEOUT_S = 60.0


def _finite_number(value):
    return (not isinstance(value, bool)
            and isinstance(value, (int, float))
            and math.isfinite(value))


def _valid_point(point):
    return (isinstance(point, dict)
            and _finite_number(point.get("lat")) and abs(point["lat"]) <= 90.0
            and _finite_number(point.get("lon")) and abs(point["lon"]) <= 180.0)


def validate_stages(document):
    """Validate a stages.json document using the same rules as earthRally/stages.lua."""
    if not isinstance(document, dict) or not isinstance(document.get("stages"), list) or not document["stages"]:
        raise ValueError("Stage file must contain a non-empty 'stages' array.")
    stages = []
    for idx, stage in enumerate(document["stages"], start=1):
        if not isinstance(stage, dict) or not isinstance(stage.get("name"), str) or not stage["name"].strip():
            raise ValueError(f"Stage {idx} needs a non-empty name.")
        name = stage["name"].strip()
        if not _valid_point(stage.get("start")):
            raise ValueError(f"{name}: invalid start coordinates.")
        checkpoints = stage.get("checkpoints")
        if not isinstance(checkpoints, list) or not 1 <= len(checkpoints) <= 11:
            raise ValueError(f"{name}: provide 1 to 11 checkpoints, including the finish.")
        for cp_idx, cp in enumerate(checkpoints, start=1):
            if not _valid_point(cp):
                raise ValueError(f"{name}: invalid checkpoint {cp_idx}.")
        stages.append(stage)
    return stages


def load_stages(path):
    """Read and validate stages.json from path."""
    try:
        document = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise ValueError(f"Stage file not found: {path}") from exc
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"Could not read stage file {path}: {exc}") from exc
    return validate_stages(document)


def select_stages(stages, names=None, all_stages=False):
    """Select stages by --all or case-insensitive --stage names, preserving requested order."""
    if all_stages:
        return list(stages)
    if not names:
        raise ValueError("Specify --stage NAME (repeatable), --all, or --list.")
    by_lower = {s["name"].strip().lower(): s for s in stages}
    selected = []
    seen = set()
    for raw in names:
        key = raw.strip().lower()
        if key not in by_lower:
            avail = ", ".join(s["name"] for s in stages)
            raise ValueError(f"Unknown stage {raw!r}. Available stages: {avail}")
        if key not in seen:
            selected.append(by_lower[key])
            seen.add(key)
    return selected


def stage_route_message(stage, req_id):
    """Build the earthd 'route' message for a stage (start -> via checkpoints -> finish)."""
    start = stage["start"]
    checkpoints = stage["checkpoints"]
    finish = checkpoints[-1]
    msg = {
        "type": "route",
        "id": req_id,
        "lat0": float(start["lat"]),
        "lon0": float(start["lon"]),
        "lat1": float(finish["lat"]),
        "lon1": float(finish["lon"]),
        "download": "off",
    }
    if len(checkpoints) > 1:
        msg["via"] = [[float(cp["lat"]), float(cp["lon"])] for cp in checkpoints[:-1]]
    return msg


def format_bytes(num_bytes):
    value = float(max(0, num_bytes or 0))
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if value < 1000.0 or unit == "TB":
            return f"{value:.1f} {unit}" if unit != "B" else f"{int(value)} B"
        value /= 1000.0
    return f"{value:.1f} TB"


def format_duration(seconds):
    s = max(0, int(round(seconds or 0)))
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    if h:
        return f"{h}h {m:02d}m"
    if m:
        return f"{m}m {sec:02d}s"
    return f"{sec}s"


def format_plan(stage_name, plan, mode, half_m):
    parts = [
        f"{stage_name} ({mode}, +/-{int(round(half_m))} m):",
        f"  Route: {plan.get('km', 0):.1f} km, corridor {plan.get('km2', 0):.1f} km^2",
        f"  Items: {plan.get('items', 0)} total ({plan.get('missing', 0)} to download)",
        f"  Size:  ~{format_bytes(plan.get('downloadBytes', 0))} download, "
        f"~{format_bytes(plan.get('diskBytes', 0))} on disk",
    ]
    if mode == "world":
        parts.append(
            f"  World: {plan.get('worldTiles', 0)} road geotiles "
            f"({plan.get('worldMissing', 0)} to build)"
        )
    if plan.get("seconds"):
        parts.append(f"  Est.:  ~{format_duration(plan['seconds'])} (normal speed; faster with --fast)")
    if plan.get("days", 0) >= 1.0:
        parts.append(f"  Note:  host daily predownload cap may take ~{plan['days']:.1f} days")
    excluded = plan.get("excluded") or []
    if excluded:
        parts.append(f"  Excluded live-only imagery sources: {', '.join(excluded)}")
    return "\n".join(parts)


class ProtocolError(RuntimeError):
    pass


class EarthClient:
    """Minimal blocking TCP client for earthd's 4-byte LE length-prefixed JSON protocol."""

    def __init__(self, host=DEFAULT_HOST, port=DEFAULT_PORT, timeout=REQUEST_TIMEOUT_S):
        self.host = host
        self.port = int(port)
        self.timeout = float(timeout)
        self._sock = None
        self._next_id = 1

    def connect(self):
        try:
            self._sock = socket.create_connection((self.host, self.port), timeout=10.0)
            self._sock.settimeout(POLL_TIMEOUT_S)
        except OSError as exc:
            raise ConnectionError(
                f"Could not connect to BeamNG.Earth server at {self.host}:{self.port} ({exc}). "
                "Start the world server first (run_server.bat or python start.py)."
            ) from exc
        return self

    def close(self):
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None

    def __enter__(self):
        return self.connect()

    def __exit__(self, *_exc):
        self.close()

    def next_id(self):
        rid = self._next_id
        self._next_id += 1
        return rid

    def send(self, msg):
        payload = json.dumps(msg, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        if len(payload) > MAX_FRAME:
            raise ProtocolError(f"Outgoing frame too large: {len(payload)} bytes")
        self._sock.sendall(HEADER.pack(len(payload)) + payload)

    def _recv_exact(self, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = self._sock.recv(n - len(buf))
            if not chunk:
                if not buf:
                    return None
                raise ProtocolError("Server closed connection mid-frame")
            buf.extend(chunk)
        return bytes(buf)

    def recv(self, timeout=None):
        """Receive one JSON message, or raise TimeoutError / ProtocolError / EOFError."""
        deadline = None if timeout is None else time.monotonic() + timeout
        while True:
            try:
                head = self._recv_exact(HEADER.size)
            except socket.timeout:
                if deadline is not None and time.monotonic() >= deadline:
                    raise TimeoutError("Timed out waiting for server response") from None
                continue
            if head is None:
                raise EOFError("Server closed the connection")
            size = HEADER.unpack(head)[0]
            if size > MAX_FRAME:
                raise ProtocolError(f"Incoming frame too large: {size} bytes")
            # Read payload with a generous deadline so we never split mid-payload on poll timeout
            self._sock.settimeout(max(10.0, self.timeout))
            try:
                payload = self._recv_exact(size)
            finally:
                self._sock.settimeout(POLL_TIMEOUT_S)
            if payload is None:
                raise EOFError("Server closed the connection")
            try:
                msg = json.loads(payload.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                raise ProtocolError(f"Invalid JSON frame from server: {exc}") from exc
            if not isinstance(msg, dict):
                raise ProtocolError("Server frame is not a JSON object")
            return msg

    def request(self, msg, predicate, timeout=None):
        """Send msg and return the first incoming message matching predicate(m)."""
        self.send(msg)
        wait_s = self.timeout if timeout is None else timeout
        deadline = time.monotonic() + wait_s
        while True:
            rem = max(0.1, deadline - time.monotonic())
            reply = self.recv(timeout=rem)
            if predicate(reply):
                return reply
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Timed out waiting for response to {msg.get('type')!r}")

    def list_areas(self):
        """Query the server's current saved areas list without mutating anything."""
        rid = self.next_id()
        reply = self.request(
            {"type": "area_cmd", "id": rid, "area": "", "op": "pause"},
            lambda m: m.get("type") == "areas" and (m.get("result") or {}).get("id") == rid,
            timeout=15.0,
        )
        return reply.get("areas") or []

    def plan_stage_route(self, stage):
        rid = self.next_id()
        msg = stage_route_message(stage, rid)
        return self.request(
            msg,
            lambda m: m.get("type") == "route_result" and m.get("id") == rid,
            timeout=max(self.timeout, 90.0),
        )

    def area_plan(self, half_m, mode):
        rid = self.next_id()
        return self.request(
            {"type": "area_plan", "id": rid, "route": "current", "half": float(half_m), "mode": mode},
            lambda m: m.get("type") == "area_plan_result" and m.get("id") == rid,
            timeout=max(self.timeout, 90.0),
        )

    def area_add(self, name, half_m, mode, fast, route_ver=None):
        rid = self.next_id()
        msg = {
            "type": "area_add",
            "id": rid,
            "route": "current",
            "half": float(half_m),
            "name": name,
            "mode": mode,
            "fast": bool(fast),
        }
        if route_ver is not None:
            msg["routeVer"] = route_ver
        return self.request(
            msg,
            lambda m: m.get("type") == "areas" and (m.get("result") or {}).get("id") == rid,
            timeout=max(self.timeout, 90.0),
        )

    def area_cmd(self, area_id, op):
        rid = self.next_id()
        return self.request(
            {"type": "area_cmd", "id": rid, "area": area_id, "op": op},
            lambda m: m.get("type") == "areas" and (m.get("result") or {}).get("id") == rid,
            timeout=15.0,
        )


def _find_area(areas, area_id):
    for area in areas:
        if area.get("id") == area_id:
            return area
    return None


def _find_existing_by_name(areas, name, mode):
    target = name.strip().lower()
    for area in areas:
        if str(area.get("name", "")).strip().lower() == target and area.get("mode") == mode:
            return area
    return None


def _print_progress(area, last_line, stream):
    done = int(area.get("done") or 0)
    total = int(area.get("total") or 0)
    state = area.get("state") or ""
    msg = (area.get("msg") or "").strip()
    pct = (100.0 * done / total) if total > 0 else 0.0
    line = f"  [{state}] {done}/{total} ({pct:5.1f}%)" + (f" — {msg}" if msg else "")
    if line != last_line:
        print(line, file=stream, flush=True)
    return line


def wait_for_area(client, area_id, initial_areas=None, stream=None):
    """Stream 'areas' updates until area_id reaches 'done', 'waiting', 'paused', or disappears."""
    stream = sys.stdout if stream is None else stream
    last_line = None
    if initial_areas is not None:
        cur = _find_area(initial_areas, area_id)
        if cur is not None:
            last_line = _print_progress(cur, last_line, stream)
            if cur.get("state") in ("done", "waiting", "paused"):
                return cur

    while True:
        msg = client.recv(timeout=None)
        if msg.get("type") != "areas":
            continue
        cur = _find_area(msg.get("areas") or [], area_id)
        if cur is None:
            raise RuntimeError(f"Area {area_id} was removed while running.")
        last_line = _print_progress(cur, last_line, stream)
        if cur.get("state") in ("done", "waiting", "paused"):
            return cur


def apply_settings(client, args):
    """Send optional in-game setting overrides so world revisit keys match your game settings."""
    if args.road_wear is not None:
        client.send({"type": "road_wear", "value": args.road_wear})
    if args.german_junctions is not None:
        client.send({"type": "german_junctions", "on": args.german_junctions == "on"})
    if args.gas_stations is not None:
        client.send({"type": "gas_stations", "on": args.gas_stations == "on"})
    if args.town_signs is not None:
        client.send({"type": "town_signs", "on": args.town_signs == "on"})


def process_stage(client, stage, args, existing_areas, stream=None):
    """Run route -> area_plan -> area_add (-> wait) for one stage. Returns (ok, status_note)."""
    stream = sys.stdout if stream is None else stream
    name = stage["name"].strip()

    if not args.plan_only and not args.force:
        existing = _find_existing_by_name(existing_areas, name, args.mode)
        if existing is not None:
            aid = existing.get("id")
            state = existing.get("state")
            if state == "done":
                print(f"{name}: already cached ({aid}, mode={args.mode}); skipping (use --force to add again).",
                      file=stream, flush=True)
                return True, "skipped"
            print(f"{name}: reusing existing area {aid} (state={state}).", file=stream, flush=True)
            if args.fast:
                reply = client.area_cmd(aid, "fast")
                existing_areas[:] = reply.get("areas") or existing_areas
            elif state == "paused":
                reply = client.area_cmd(aid, "resume")
                existing_areas[:] = reply.get("areas") or existing_areas
            if args.no_wait:
                return True, "queued"
            final = wait_for_area(client, aid, existing_areas, stream=stream)
            return _finish_area(name, final, stream)

    print(f"Planning GPS route for {name}...", file=stream, flush=True)
    route_res = client.plan_stage_route(stage)
    if route_res.get("error") or not route_res.get("points"):
        err = route_res.get("error") or "routing returned no points"
        print(f"ERROR {name}: route failed: {err}", file=sys.stderr, flush=True)
        return False, err

    plan = client.area_plan(args.half, args.mode)
    if not plan.get("ok"):
        err = plan.get("error") or "area_plan failed"
        print(f"ERROR {name}: {err}", file=sys.stderr, flush=True)
        return False, err

    print(format_plan(name, plan, args.mode, args.half), file=stream, flush=True)
    if args.plan_only:
        return True, "planned"

    add_reply = client.area_add(name, args.half, args.mode, args.fast, route_ver=plan.get("routeVer"))
    existing_areas[:] = add_reply.get("areas") or existing_areas
    res = add_reply.get("result") or {}
    if not res.get("ok"):
        err = res.get("error") or "area_add failed"
        print(f"ERROR {name}: {err}", file=sys.stderr, flush=True)
        return False, err

    aid = res["area"]
    print(f"Queued {name} as {aid} (mode={args.mode}, fast={'on' if args.fast else 'off'}).",
          file=stream, flush=True)
    if args.no_wait:
        return True, "queued"

    final = wait_for_area(client, aid, existing_areas, stream=stream)
    return _finish_area(name, final, stream)


def _finish_area(name, final, stream):
    state = final.get("state")
    msg = (final.get("msg") or "").strip()
    if state == "done":
        if msg:
            print(f"Done {name} with note: {msg}", file=stream, flush=True)
        else:
            print(f"Done {name}.", file=stream, flush=True)
        return True, "done"
    print(f"Stopped {name} in state '{state}'" + (f": {msg}" if msg else "."),
          file=sys.stderr, flush=True)
    return False, state or "stopped"


def build_parser():
    ap = argparse.ArgumentParser(
        description="Pre-download and pre-build BeamNG.Earth world cache for Earth Rally stages.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    ap.add_argument("--stages", type=Path, default=DEFAULT_STAGES,
                    help=f"Path to stages.json (default: {DEFAULT_STAGES})")
    ap.add_argument("--stage", action="append", dest="stages_selected",
                    help="Stage name to pre-cache (repeatable, case-insensitive)")
    ap.add_argument("--all", action="store_true", dest="all_stages",
                    help="Pre-cache every stage in stages.json")
    ap.add_argument("--list", action="store_true", dest="list_stages",
                    help="List stages in stages.json and exit")
    ap.add_argument("--mode", choices=("data", "world"), default="world",
                    help="Pre-cache mode: 'data' (downloads only) or 'world' (downloads + road geotiles; default)")
    ap.add_argument("--half", type=float, default=DEFAULT_HALF_M,
                    help=f"Corridor half-width in metres ({int(MIN_HALF_M)}..{int(MAX_HALF_M)}, default: {int(DEFAULT_HALF_M)})")
    ap.add_argument("--fast", action=argparse.BooleanOptionalAction, default=True,
                    help="Use fast mode (all cores + 24 download threads; default: --fast)")
    ap.add_argument("--plan-only", action="store_true",
                    help="Estimate route size and tile counts without queueing downloads")
    ap.add_argument("--no-wait", action="store_true",
                    help="Queue the stage(s) and exit immediately (server keeps working in background)")
    ap.add_argument("--force", action="store_true",
                    help="Queue a new saved area even if one with the same name and mode already exists")
    ap.add_argument("--host", default=DEFAULT_HOST, help=f"World server host (default: {DEFAULT_HOST})")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"World server port (default: {DEFAULT_PORT})")
    ap.add_argument("--route-delay", type=float, default=ROUTE_GAP_S,
                    help=f"Seconds to pause between OSRM route requests when running multiple stages (default: {ROUTE_GAP_S})")
    ap.add_argument("--road-wear", choices=("off", "basic", "full"), default=None,
                    help="Optional: match in-game Road detail setting before building world tiles")
    ap.add_argument("--german-junctions", choices=("on", "off"), default=None,
                    help="Optional: match in-game German junctions setting before building world tiles")
    ap.add_argument("--gas-stations", choices=("on", "off"), default=None,
                    help="Optional: match in-game Gas stations setting before building world tiles")
    ap.add_argument("--town-signs", choices=("on", "off"), default=None,
                    help="Optional: match in-game Town signs setting before building world tiles")
    return ap


def main(argv=None):
    ap = build_parser()
    args = ap.parse_args(argv)

    if not math.isfinite(args.half) or not (MIN_HALF_M <= args.half <= MAX_HALF_M):
        ap.error(f"--half must be between {int(MIN_HALF_M)} and {int(MAX_HALF_M)} metres")

    try:
        stages = load_stages(args.stages)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    if args.list_stages:
        for stage in stages:
            cps = len(stage["checkpoints"])
            print(f"- {stage['name']} ({cps} checkpoint{'s' if cps != 1 else ''})")
        return 0

    try:
        selected = select_stages(stages, names=args.stages_selected, all_stages=args.all_stages)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    failures = 0
    try:
        with EarthClient(host=args.host, port=args.port) as client:
            apply_settings(client, args)
            existing_areas = [] if args.plan_only else client.list_areas()
            for idx, stage in enumerate(selected):
                if idx > 0 and args.route_delay > 0:
                    time.sleep(args.route_delay)
                ok, _ = process_stage(client, stage, args, existing_areas)
                if not ok:
                    failures += 1
    except KeyboardInterrupt:
        print("\nInterrupted. Any area already queued remains saved in the world server.", file=sys.stderr)
        return 130
    except (ConnectionError, EOFError, TimeoutError, ProtocolError, RuntimeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
