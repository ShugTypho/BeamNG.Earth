"""Convert one GeoJSON LineString to an Earth Rally stage."""

import argparse
import json
import math
import sys
from pathlib import Path


def route_coordinates(document):
    if not isinstance(document, dict):
        raise ValueError("GeoJSON must be an object")
    kind = document.get("type")
    if kind == "FeatureCollection":
        features = document.get("features")
        if not isinstance(features, list) or len(features) != 1:
            raise ValueError("FeatureCollection must contain exactly one route feature")
        return route_coordinates(features[0])
    if kind == "Feature":
        return route_coordinates(document.get("geometry"))
    if kind != "LineString":
        raise ValueError("Route geometry must be a LineString")
    coordinates = document.get("coordinates")
    if not isinstance(coordinates, list) or len(coordinates) < 2:
        raise ValueError("LineString must contain at least two coordinates")
    points = []
    for coord in coordinates:
        if not isinstance(coord, list) or len(coord) < 2:
            raise ValueError("Each coordinate must contain longitude and latitude")
        lon, lat = coord[:2]
        if (isinstance(lon, bool) or isinstance(lat, bool)
                or not isinstance(lon, (int, float)) or not isinstance(lat, (int, float))
                or not -180 <= lon <= 180 or not -90 <= lat <= 90
                or not math.isfinite(lon) or not math.isfinite(lat)):
            raise ValueError("Coordinates must be valid finite longitude/latitude pairs")
        points.append((lon, lat))
    return points


def distance(a, b):
    lon1, lat1 = a
    lon2, lat2 = b
    dlat = math.radians(lat2 - lat1)
    dlon = math.radians((lon2 - lon1 + 180) % 360 - 180)
    h = (math.sin(dlat / 2) ** 2
         + math.cos(math.radians(lat1)) * math.cos(math.radians(lat2)) * math.sin(dlon / 2) ** 2)
    return 2 * 6371000 * math.asin(math.sqrt(min(1, max(0, h))))


def make_stage(document, name, intermediate):
    if not isinstance(name, str) or not name.strip():
        raise ValueError("Stage name must not be empty")
    if isinstance(intermediate, bool) or not isinstance(intermediate, int) or not 0 <= intermediate <= 10:
        raise ValueError("Intermediate checkpoints must be between 0 and 10")
    points = route_coordinates(document)
    lengths = [distance(a, b) for a, b in zip(points, points[1:])]
    total = sum(lengths)
    if total == 0:
        raise ValueError("Route must have a nonzero length")

    selected = []
    segment, travelled = 0, 0.0
    for i in range(1, intermediate + 1):
        target = total * i / (intermediate + 1)
        while segment < len(lengths) - 1 and travelled + lengths[segment] < target:
            travelled += lengths[segment]
            segment += 1
        if lengths[segment] == 0:
            raise ValueError("Cannot place a checkpoint on a zero-length segment")
        fraction = (target - travelled) / lengths[segment]
        a, b = points[segment], points[segment + 1]
        dlon = (b[0] - a[0] + 180) % 360 - 180
        lon = (a[0] + fraction * dlon + 180) % 360 - 180
        selected.append((lon, a[1] + fraction * (b[1] - a[1])))
    selected.append(points[-1])

    checkpoints = [
        {"name": "Finish" if i == len(selected) else f"Checkpoint {i}",
         "lat": lat, "lon": lon, "radius": 20}
        for i, (lon, lat) in enumerate(selected, 1)
    ]
    return {"name": name.strip(), "start": {"lat": points[0][1], "lon": points[0][0]},
            "checkpoints": checkpoints}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("geojson", type=Path, help="GeoJSON file containing one LineString")
    parser.add_argument("--name", required=True, help="Stage name")
    parser.add_argument("--checkpoints", type=int, default=4, metavar="N",
                        help="Number of intermediate checkpoints, 0-10 (default: 4); finish is separate")
    args = parser.parse_args()
    try:
        with args.geojson.open(encoding="utf-8-sig") as file:
            stage = make_stage(json.load(file), args.name, args.checkpoints)
    except (OSError, UnicodeError, ValueError) as error:
        parser.error(str(error))
    positions = [stage["start"], *stage["checkpoints"]]
    for a, b in zip(positions, positions[1:]):
        if distance((a["lon"], a["lat"]), (b["lon"], b["lat"])) <= 40:
            print("Warning: consecutive stage points are within 40 m; the GPS may consume a waypoint early.",
                  file=sys.stderr)
            break
    print(json.dumps(stage, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
