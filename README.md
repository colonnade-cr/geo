# queryflow-geo

Pure-Crystal geospatial geometry types, WKT/WKB/GeoJSON codecs, Geohash, generic R-Tree spatial index, and vectorized SQL `ST_*` functions for [QueryFlow](https://github.com/queryflow-cr/queryflow)—playing the role of Rust's `geo` / `geozero` / `rstar` / SedonaDB extensions in the Apache DataFusion ecosystem.

## Features

- **OGC geometry primitives:** `Point`, `LineString`, `Polygon` (with interior holes), `MultiPoint`, `MultiLineString`, `MultiPolygon`, `GeometryCollection`, and `BBox` bounding boxes.
- **Interchange codecs:** Full Well-Known Text (`Geometry.from_wkt`), Well-Known Binary / EWKB (`WKB.encode` / `WKB.decode`), GeoJSON (`Geometry.from_geojson`), and `Geohash.encode` / `decode` / `decode_bbox`.
- **Spatial predicates & metrics:** Planar `Geo.distance`, spherical Haversine `Geo.distance_sphere`, OGC predicates (`contains?`, `within?`, `intersects?`, `covers?`, `covered_by?`, `touches?`, `crosses?`, `overlaps?`, `disjoint?`, `equals?`, `dwithin?`), measures (`area`, `length`, `perimeter`), constructive ops (`centroid`, `envelope`, `convex_hull`, `simplify`), and `is_valid?`.
- **Generic `RTree(T)` spatial index:** Supports `insert`, `delete`, bounding-box `query`, `query_point`, and k-nearest-neighbor queries over arbitrary values.
- **SQL `ST_*` UDF pack:** `Session#register_geo_functions` exposes 27 vectorized geospatial functions directly in QueryFlow SQL:
  - Constructors & accessors: `st_point`, `st_x`, `st_y`, `st_srid`, `st_set_srid`, `st_is_valid`
  - Codecs & geohash: `st_geom_from_wkt`, `st_geom_from_wkb`, `st_geom_from_geojson`, `st_as_wkt`, `st_as_binary`, `st_as_geojson`, `st_geohash`
  - Predicates: `st_contains`, `st_within`, `st_intersects`, `st_covers`, `st_covered_by`, `st_touches`, `st_crosses`, `st_overlaps`, `st_disjoint`, `st_equals`, `st_dwithin`
  - Measures & constructive ops: `st_distance`, `st_distance_sphere`, `st_area`, `st_length`, `st_perimeter`, `st_centroid`, `st_envelope`, `st_convex_hull`, `st_simplify`

## Architecture / Built On

`queryflow-geo` wraps the standalone [`algo-cr/geo`](https://github.com/algo-cr/geo) shard. All geometry types, WKT/WKB/GeoJSON codecs, Geohash, `RTree`, and spatial predicates/measures are re-exported under `QueryFlow::Geo`, while `queryflow-geo` adds the Arrow-vectorized SQL `ST_*` scalar UDF pack (`QueryFlow::Geo.register_all` and `QueryFlow::Session#register_geo_functions`) with per-batch WKT parse caching.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  queryflow-geo:
    github: queryflow-cr/geo
    branch: main
```

No external native libraries beyond `queryflow-engine` prerequisites are required.

## Quick Example

```crystal
require "queryflow-geo"

sf = QueryFlow::Geo::Geometry.from_wkt("POINT(-122.4194 37.7749)").as(QueryFlow::Geo::Point)
nyc = QueryFlow::Geo::Point.new(-74.0060, 40.7128)

meters = QueryFlow::Geo.distance_sphere(sf, nyc)
hash = QueryFlow::Geo::Geohash.encode(sf.y, sf.x, precision: 7)
puts "SF -> NYC: #{(meters / 1000.0).round(1)} km (geohash=#{hash})"

session = QueryFlow::Session.new
session.register_geo_functions

batches = session.collect(
  session.sql("SELECT st_distance_sphere(st_point(-122.4194, 37.7749), st_point(-74.0060, 40.7128)) AS meters")
)
batches.each(&.release)
```

## Testing & Benchmarking

```bash
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
```

## License

MIT
