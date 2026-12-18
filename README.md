# querious-geo

Pure-Crystal geospatial geometry types, WKT/WKB/GeoJSON codecs, Geohash, generic R-Tree spatial index, and vectorized SQL `ST_*` functions for Querious—playing the role of Rust's `geo` / `geozero` / `rstar` / SedonaDB extensions in the Apache DataFusion ecosystem.

## Features

- **OGC geometry primitives:** `Point`, `LineString`, `Polygon` (with interior holes), `MultiPoint`, `MultiLineString`, `MultiPolygon`, `GeometryCollection`, and `BBox` bounding boxes.
- **Interchange codecs:** Full Well-Known Text (`Geometry.from_wkt`), Well-Known Binary / EWKB (`WKB.encode` / `WKB.decode`), GeoJSON (`Geometry.from_geojson`), and `Geohash.encode` / `decode` / `decode_bbox`.
- **Spatial predicates & metrics:** Planar `Geo.distance`, spherical Haversine `Geo.distance_sphere`, ray-casting `Geo.contains?`, `Geo.covers?`, and `Geo.covered_by?`.
- **Generic `RTree(T)` spatial index:** Supports `insert`, `delete`, bounding-box `query`, `query_point`, and k-nearest-neighbor queries over arbitrary values.
- **SQL `ST_*` UDF pack:** `Session#register_geo_functions` exposes vectorized geospatial `ST_*` functions directly in Querious SQL.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  querious-geo:
    github: querious-cr/geo
    branch: main
```

No external native libraries beyond `querious-engine` prerequisites are required.

## Quick Example

```crystal
require "querious-geo"

sf = Querious::Geo::Geometry.from_wkt("POINT(-122.4194 37.7749)").as(Querious::Geo::Point)
nyc = Querious::Geo::Point.new(-74.0060, 40.7128)

meters = Querious::Geo.distance_sphere(sf, nyc)
hash = Querious::Geo::Geohash.encode(sf.y, sf.x, precision: 7)
puts "SF -> NYC: #{(meters / 1000.0).round(1)} km (geohash=#{hash})"

session = Querious::Session.new
session.register_geo_functions
```

## Testing & Benchmarking

```bash
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
```
