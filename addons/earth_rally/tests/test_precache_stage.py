import io
import json
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import precache_stage as ps  # noqa: E402

HEADER = struct.Struct("<I")


def _send_frame(conn, msg):
    data = json.dumps(msg, separators=(",", ":")).encode("utf-8")
    conn.sendall(HEADER.pack(len(data)) + data)


def _recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def _recv_frame(conn):
    head = _recv_exact(conn, HEADER.size)
    if head is None:
        return None
    size = HEADER.unpack(head)[0]
    payload = _recv_exact(conn, size)
    if payload is None:
        return None
    return json.loads(payload.decode("utf-8"))


class MockEarthServer:
    """In-process mock of earthd's TCP framing and route/area protocol."""

    def __init__(self, initial_areas=None, plan_error=None, route_error=None, final_state="done", final_msg=""):
        self.received = []
        self.areas = list(initial_areas or [])
        self.plan_error = plan_error
        self.route_error = route_error
        self.final_state = final_state
        self.final_msg = final_msg
        self._next_area = len(self.areas) + 1
        self._route_ver = 0
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.bind(("127.0.0.1", 0))
        self.port = self._sock.getsockname()[1]
        self._sock.listen(4)
        self._sock.settimeout(0.2)
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_exc):
        self._stop.set()
        self._sock.close()
        self._thread.join(timeout=2.0)

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except OSError:
                continue
            threading.Thread(target=self._handle_conn, args=(conn,), daemon=True).start()

    def _handle_conn(self, conn):
        with conn:
            while not self._stop.is_set():
                try:
                    msg = _recv_frame(conn)
                except OSError:
                    break
                if msg is None:
                    break
                self.received.append(msg)
                kind = msg.get("type")
                if kind == "route":
                    self._route_ver += 1
                    if self.route_error:
                        _send_frame(conn, {"type": "route_result", "id": msg["id"], "points": [],
                                           "dist": 0.0, "dur": 0.0, "error": self.route_error})
                    else:
                        pts = [[msg["lat0"], msg["lon0"]], [msg["lat1"], msg["lon1"]]]
                        _send_frame(conn, {"type": "route_result", "id": msg["id"], "points": pts,
                                           "dist": 12400.0, "dur": 900.0})
                elif kind == "area_plan":
                    if self.plan_error:
                        _send_frame(conn, {"type": "area_plan_result", "id": msg["id"], "ok": False,
                                           "routeVer": self._route_ver, "error": self.plan_error})
                    else:
                        _send_frame(conn, {
                            "type": "area_plan_result", "id": msg["id"], "ok": True,
                            "routeVer": self._route_ver, "km": 12.4, "km2": 14.2,
                            "items": 100, "missing": 40, "downloadBytes": 25_000_000,
                            "diskBytes": 60_000_000, "seconds": 90, "days": 0.05,
                            "worldTiles": 18, "worldMissing": 18, "excluded": ["bing"],
                        })
                elif kind == "area_add":
                    aid = f"a{self._next_area}"
                    self._next_area += 1
                    area = {
                        "id": aid, "name": msg["name"], "mode": msg["mode"],
                        "state": "queued", "done": 0, "total": 100, "msg": "",
                    }
                    self.areas.append(area)
                    _send_frame(conn, {"type": "areas", "areas": list(self.areas),
                                       "result": {"id": msg["id"], "ok": True, "area": aid}})
                    # Push progress updates
                    area["state"], area["done"] = "running", 50
                    _send_frame(conn, {"type": "areas", "areas": list(self.areas)})
                    area["state"] = self.final_state
                    area["done"] = 100 if self.final_state == "done" else 50
                    area["msg"] = self.final_msg
                    _send_frame(conn, {"type": "areas", "areas": list(self.areas)})
                elif kind == "area_cmd":
                    aid = msg.get("area")
                    op = msg.get("op")
                    found = next((a for a in self.areas if a["id"] == aid), None)
                    ok = found is not None and op in ("pause", "resume", "delete", "fast", "slow")
                    if ok and op in ("fast", "resume"):
                        found["state"] = "queued"
                    _send_frame(conn, {"type": "areas", "areas": list(self.areas),
                                       "result": {"id": msg["id"], "ok": ok}})
                    if ok and op in ("fast", "resume"):
                        found["state"] = self.final_state
                        found["done"] = found.get("total", 100)
                        found["msg"] = self.final_msg
                        _send_frame(conn, {"type": "areas", "areas": list(self.areas)})


SAMPLE_STAGES = {
    "stages": [
        {
            "name": "Short Stage",
            "start": {"lat": 34.22, "lon": -118.18},
            "checkpoints": [
                {"name": "Finish", "lat": 34.27, "lon": -118.15, "radius": 20},
            ],
        },
        {
            "name": "Multi CP",
            "start": {"lat": 39.06, "lon": -106.49},
            "checkpoints": [
                {"name": "CP 1", "lat": 39.07, "lon": -106.53, "radius": 20},
                {"name": "CP 2", "lat": 39.10, "lon": -106.54, "radius": 20},
                {"name": "Finish", "lat": 39.11, "lon": -106.56, "radius": 20},
            ],
        },
    ]
}


class PrecacheStageTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.stages_path = Path(self._tmp.name) / "stages.json"
        self.stages_path.write_text(json.dumps(SAMPLE_STAGES), encoding="utf-8")

    def tearDown(self):
        self._tmp.cleanup()

    def _run_main(self, argv):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = ps.main(argv)
        return code, out.getvalue(), err.getvalue()

    def test_stage_route_message_maps_via_and_finish(self):
        single = ps.stage_route_message(SAMPLE_STAGES["stages"][0], 1)
        self.assertEqual(single["lat0"], 34.22)
        self.assertEqual(single["lon0"], -118.18)
        self.assertEqual(single["lat1"], 34.27)
        self.assertEqual(single["lon1"], -118.15)
        self.assertEqual(single["download"], "off")
        self.assertNotIn("via", single)

        multi = ps.stage_route_message(SAMPLE_STAGES["stages"][1], 2)
        self.assertEqual(multi["via"], [[39.07, -106.53], [39.10, -106.54]])
        self.assertEqual(multi["lat1"], 39.11)
        self.assertEqual(multi["lon1"], -106.56)

    def test_bundled_stages_json_loads_and_lists(self):
        code, out, err = self._run_main(["--list"])
        self.assertEqual(code, 0, err)
        self.assertIn("Angeles Crest", out)
        self.assertIn("Independence Pass", out)

    def test_unknown_stage_returns_error(self):
        code, _out, err = self._run_main(["--stages", str(self.stages_path), "--stage", "No Such Stage"])
        self.assertEqual(code, 2)
        self.assertIn("Unknown stage", err)

    def test_plan_only_does_not_add_area(self):
        with MockEarthServer() as srv:
            code, out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--stage", "multi cp",
                "--port", str(srv.port),
                "--plan-only",
            ])
        self.assertEqual(code, 0, err)
        self.assertIn("Multi CP (world, +/-500 m)", out)
        self.assertIn("18 road geotiles", out)
        self.assertIn("bing", out)
        kinds = [m["type"] for m in srv.received]
        self.assertEqual(kinds, ["route", "area_plan"])

    def test_full_world_fast_flow_and_settings_sync(self):
        with MockEarthServer() as srv:
            code, out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--stage", "Short Stage",
                "--port", str(srv.port),
                "--half", "750",
                "--road-wear", "full",
                "--german-junctions", "off",
                "--gas-stations", "on",
                "--town-signs", "off",
            ])
        self.assertEqual(code, 0, err)
        self.assertIn("Queued Short Stage as a1 (mode=world, fast=on)", out)
        self.assertIn("[running] 50/100", out)
        self.assertIn("[done] 100/100", out)
        self.assertIn("Done Short Stage.", out)

        by_type = {m["type"]: m for m in srv.received}
        self.assertEqual(by_type["road_wear"]["value"], "full")
        self.assertIs(by_type["german_junctions"]["on"], False)
        self.assertIs(by_type["gas_stations"]["on"], True)
        self.assertIs(by_type["town_signs"]["on"], False)
        add_msg = by_type["area_add"]
        self.assertEqual(add_msg["route"], "current")
        self.assertEqual(add_msg["half"], 750.0)
        self.assertEqual(add_msg["mode"], "world")
        self.assertIs(add_msg["fast"], True)
        self.assertEqual(add_msg["routeVer"], 1)

    def test_waiting_state_exits_nonzero(self):
        with MockEarthServer(final_state="waiting", final_msg="offline: waiting") as srv:
            code, _out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--stage", "Short Stage",
                "--port", str(srv.port),
            ])
        self.assertEqual(code, 1)
        self.assertIn("offline: waiting", err)

    def test_duplicate_done_stage_skipped_unless_forced(self):
        existing = [{"id": "a1", "name": "Short Stage", "mode": "world",
                     "state": "done", "done": 100, "total": 100, "msg": ""}]
        with MockEarthServer(initial_areas=existing) as srv:
            code, out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--stage", "Short Stage",
                "--port", str(srv.port),
            ])
        self.assertEqual(code, 0, err)
        self.assertIn("already cached", out)
        self.assertNotIn("area_add", [m["type"] for m in srv.received])

        with MockEarthServer(initial_areas=list(existing)) as srv:
            code, _out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--stage", "Short Stage",
                "--port", str(srv.port),
                "--force",
            ])
        self.assertEqual(code, 0, err)
        self.assertIn("area_add", [m["type"] for m in srv.received])

    def test_existing_paused_stage_reused_with_fast(self):
        existing = [{"id": "a7", "name": "Short Stage", "mode": "world",
                     "state": "paused", "done": 20, "total": 100, "msg": ""}]
        with MockEarthServer(initial_areas=existing) as srv:
            code, out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--stage", "Short Stage",
                "--port", str(srv.port),
            ])
        self.assertEqual(code, 0, err)
        self.assertIn("reusing existing area a7", out)
        cmds = [m for m in srv.received if m["type"] == "area_cmd"]
        self.assertTrue(any(c["area"] == "a7" and c["op"] == "fast" for c in cmds))
        self.assertNotIn("area_add", [m["type"] for m in srv.received])

    def test_all_stages_with_zero_delay(self):
        with MockEarthServer() as srv:
            code, out, err = self._run_main([
                "--stages", str(self.stages_path),
                "--all",
                "--route-delay", "0",
                "--port", str(srv.port),
            ])
        self.assertEqual(code, 0, err)
        self.assertIn("Done Short Stage.", out)
        self.assertIn("Done Multi CP.", out)
        self.assertEqual(sum(1 for m in srv.received if m["type"] == "area_add"), 2)

    def test_cli_subprocess_list(self):
        result = subprocess.run(
            [sys.executable, str(ROOT / "precache_stage.py"), "--stages", str(self.stages_path), "--list"],
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Short Stage", result.stdout)
        self.assertIn("Multi CP", result.stdout)


if __name__ == "__main__":
    unittest.main()
