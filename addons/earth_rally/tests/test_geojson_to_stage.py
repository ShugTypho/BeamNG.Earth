import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from geojson_to_stage import make_stage


class GeoJSONStageTests(unittest.TestCase):
    def test_feature_reduces_by_distance_and_keeps_endpoints(self):
        data = {"type": "Feature", "geometry": {"type": "LineString", "coordinates": [
            [-106, 39], [-105.9999, 39], [-105.9998, 39], [-105.99, 39]
        ]}}
        stage = make_stage(data, "Test", 1)
        self.assertEqual(stage["start"], {"lat": 39, "lon": -106})
        self.assertAlmostEqual(stage["checkpoints"][0]["lon"], -105.995)
        self.assertEqual(stage["checkpoints"][-1], {"name": "Finish", "lat": 39, "lon": -105.99, "radius": 20})

    def test_zero_and_maximum_intermediate_checkpoints(self):
        route = {"type": "LineString", "coordinates": [[0, 0], [1, 0]]}
        self.assertEqual(len(make_stage(route, "Test", 0)["checkpoints"]), 1)
        self.assertEqual(len(make_stage(route, "Test", 10)["checkpoints"]), 11)
        with self.assertRaises(ValueError):
            make_stage(route, "Test", 11)

    def test_collection_repeated_points_and_antimeridian(self):
        route = {"type": "FeatureCollection", "features": [{"type": "Feature", "geometry": {
            "type": "LineString", "coordinates": [[179, 0], [179, 0], [-179, 0]]
        }}]}
        midpoint = make_stage(route, "Test", 1)["checkpoints"][0]
        self.assertAlmostEqual(abs(midpoint["lon"]), 180)

    def test_invalid_or_ambiguous_routes_are_rejected(self):
        for document in (
            {"type": "FeatureCollection", "features": []},
            {"type": "LineString", "coordinates": [[0, 0], [0, 0]]},
            {"type": "LineString", "coordinates": [[0, 0], [181, 0]]},
            {"type": "LineString", "coordinates": [[0, 0], [True, 1]]},
            {"type": "MultiLineString", "coordinates": []},
        ):
            with self.subTest(document=document), self.assertRaises(ValueError):
                make_stage(document, "Test", 1)

    def test_cli_outputs_json_and_reports_invalid_count(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "route.geojson"
            path.write_text(json.dumps({"type": "LineString", "coordinates": [[-106, 39], [-105, 39]]}),
                            encoding="utf-8")
            command = [sys.executable, str(ROOT / "geojson_to_stage.py"), str(path), "--name", "Test"]
            result = subprocess.run(command + ["--checkpoints", "0"], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(json.loads(result.stdout)["checkpoints"]), 1)
            result = subprocess.run(command + ["--checkpoints", "11"], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("between 0 and 10", result.stderr)


if __name__ == "__main__":
    unittest.main()
