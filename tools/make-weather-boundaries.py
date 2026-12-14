#!/usr/bin/env python3
"""Build bundled map linework from Natural Earth's v5.1.2 1:50m GeoJSON."""
import argparse
import json
import math
from pathlib import Path
from urllib.request import urlopen


def simplify(points, tolerance=0.018):
    # Douglas-Peucker, in degrees at this regional map scale.
    keep = {0, len(points) - 1}
    pending = [(0, len(points) - 1)]
    while pending:
        start, end = pending.pop()
        x, y = points[start][:2]
        dx, dy = points[end][0] - x, points[end][1] - y
        length = dx * dx + dy * dy
        best, index = tolerance, None
        for i in range(start + 1, end):
            px, py = points[i][0] - x, points[i][1] - y
            t = min(1, max(0, (px * dx + py * dy) / length)) if length else 0
            distance = math.hypot(px - t * dx, py - t * dy)
            if distance > best:
                best, index = distance, i
        if index is not None:
            keep.add(index)
            pending.extend([(start, index), (index, end)])
    return [[round(n, 3) for n in points[i][:2]] for i in sorted(keep)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--sources', type=Path, help='directory of downloaded ne_50m_*.geojson files')
    args = parser.parse_args()
    def load(name):
        filename = f'ne_50m_{name}.geojson'
        if args.sources:
            return json.loads((args.sources / filename).read_bytes())
        else:
            url = 'https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/' + filename
            with urlopen(url, timeout=30) as response:
                return json.load(response)

    features = []
    for name in ('coastline', 'admin_0_boundary_lines_land'):
        source = load(name)
        lines = []
        for feature in source['features']:
            geometry = feature['geometry']
            parts = geometry['coordinates']
            for points in parts if geometry['type'] == 'MultiLineString' else [parts]:
                line = simplify(points)
                if len(line) >= 2 and (len(line) > 2 or line[0] != line[-1]):
                    lines.append(line)
        features.append(dict(type='Feature', id=name, properties={},
                             geometry=dict(type='MultiLineString', coordinates=lines)))
    target = Path(__file__).resolve().parents[1] / 'Sources/MenuCalendar/WeatherBoundaries.geojson'
    target.write_text(json.dumps(dict(type='FeatureCollection', features=features), separators=(',', ':')) + '\n')

    places = sorted(load('populated_places_simple')['features'],
                    key=lambda f: (f['properties']['scalerank'], -f['properties']['pop_max']))
    labels = [dict(name=f['properties']['name'], lat=round(f['geometry']['coordinates'][1], 3),
                   lon=round(f['geometry']['coordinates'][0], 3)) for f in places]
    target.with_name('GlobePlaces.json').write_text(json.dumps(labels, separators=(',', ':')) + '\n')


if __name__ == '__main__':
    main()
