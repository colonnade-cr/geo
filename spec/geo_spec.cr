require "./spec_helper"

include Colonnade
include Arrow
include Colonnade::Geo

describe "Colonnade::Geo" do
  describe BBox do
    it "computes intersection, containment, expansion, and area" do
      a = BBox.new(0.0, 0.0, 10.0, 5.0)
      b = BBox.new(5.0, 2.0, 15.0, 8.0)
      c = BBox.new(20.0, 20.0, 25.0, 25.0)

      a.area.should be_close(50.0, 1e-9)
      a.intersects?(b).should be_true
      b.intersects?(a).should be_true
      a.intersects?(c).should be_false
      a.contains?(0.0, 0.0).should be_true
      a.contains?(5.0, 2.5).should be_true
      a.contains?(10.1, 2.5).should be_false

      merged = a.expand(b)
      merged.should eq(BBox.new(0.0, 0.0, 15.0, 8.0))
      merged.area.should be_close(120.0, 1e-9)
    end
  end

  describe "WKT and GeoJSON codecs" do
    it "round-trips Point, LineString, and Polygon (with holes) via WKT and GeoJSON" do
      pt = Geometry.from_wkt("POINT(1 2)")
      pt.should eq(Point.new(1.0, 2.0))
      pt.to_wkt.should eq("POINT(1 2)")
      Geometry.from_wkt(pt.to_wkt).should eq(pt)
      Geometry.from_geojson(pt.to_geojson).should eq(pt)

      line = Geometry.from_wkt("LINESTRING(0 0, 1.5 -2.5, 4 3)")
      line.should eq(LineString.new([Point.new(0.0, 0.0), Point.new(1.5, -2.5), Point.new(4.0, 3.0)]))
      Geometry.from_wkt(line.to_wkt).should eq(line)
      Geometry.from_geojson(line.to_geojson).should eq(line)

      poly_wkt = "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (2 2, 4 2, 4 4, 2 4, 2 2))"
      poly = Geometry.from_wkt(poly_wkt).as(Polygon)
      poly.exterior.size.should eq(5)
      poly.holes.size.should eq(1)
      poly.to_wkt.should eq(poly_wkt)
      Geometry.from_wkt(poly.to_wkt).should eq(poly)
      Geometry.from_geojson(poly.to_geojson).should eq(poly)
    end

    it "handles case-insensitive WKT, extra whitespace, scientific notation, and rejects malformed inputs" do
      pt = Geometry.from_wkt("  point ( -7.4006e1   4.07128e1 ) ").as(Point)
      pt.x.should be_close(-74.006, 1e-9)
      pt.y.should be_close(40.7128, 1e-9)

      expect_raises(WKTError) { Geometry.from_wkt("POINT(1)") }
      expect_raises(WKTError) { Geometry.from_wkt("POINT(1 2) extra") }
      expect_raises(WKTError) { Geometry.from_wkt("INVALIDGEOM((1 2))") }
      expect_raises(GeoJSONError) { Geometry.from_geojson("not json") }
      expect_raises(GeoJSONError) { Geometry.from_geojson(%({"type":"Unknown","coordinates":[1,2]})) }
    end
  end

  describe "Spatial predicates and measures" do
    it "computes Haversine distance_sphere accurately (NYC to London ~5570 km)" do
      nyc = Point.new(-74.0060, 40.7128)
      london = Point.new(-0.1276, 51.5074)

      dist_m = Geo.distance_sphere(nyc, london)
      (dist_m / 1000.0).should be_close(5570.22, 1.0)
      Geo.distance_sphere(nyc, nyc).should be_close(0.0, 1e-9)

      # 1 degree along the equator is ~111.195 km
      eq1 = Point.new(0.0, 0.0)
      eq2 = Point.new(1.0, 0.0)
      (Geo.distance_sphere(eq1, eq2) / 1000.0).should be_close(111.195, 0.05)
    end

    it "evaluates polygon containment with holes and boundary points" do
      donut = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (3 3, 7 3, 7 7, 3 7, 3 3))"
      ).as(Polygon)

      # Inside exterior, outside hole
      Geo.contains?(donut, Point.new(1.0, 1.0)).should be_true
      Geo.within?(Point.new(8.5, 5.0), donut).should be_true

      # On exterior boundary & corner: OGC ST_Covers is true, ST_Contains is false!
      Geo.covers?(donut, Point.new(0.0, 5.0)).should be_true
      Geo.covers?(donut, Point.new(10.0, 10.0)).should be_true
      Geo.covered_by?(Point.new(0.0, 5.0), donut).should be_true
      Geo.contains?(donut, Point.new(0.0, 5.0)).should be_false
      Geo.contains?(donut, Point.new(10.0, 10.0)).should be_false
      Geo.within?(Point.new(0.0, 5.0), donut).should be_false

      # On hole boundary: ST_Covers is true, ST_Contains is false!
      Geo.covers?(donut, Point.new(3.0, 5.0)).should be_true
      Geo.contains?(donut, Point.new(3.0, 5.0)).should be_false

      # Strictly inside hole
      Geo.contains?(donut, Point.new(5.0, 5.0)).should be_false
      Geo.within?(Point.new(5.0, 5.0), donut).should be_false

      # Completely outside
      Geo.contains?(donut, Point.new(-1.0, 5.0)).should be_false
      Geo.contains?(donut, Point.new(12.0, 12.0)).should be_false

      # Area = 10*10 - 4*4 = 84
      Geo.area(donut).should be_close(84.0, 1e-9)
    end

    it "evaluates exact segment, linestring, and polygon intersections and planar distances" do
      # Crossing segments
      l1 = Geometry.from_wkt("LINESTRING(0 0, 10 10)")
      l2 = Geometry.from_wkt("LINESTRING(0 10, 10 0)")
      Geo.intersects?(l1, l2).should be_true
      Geo.distance(l1, l2).should be_close(0.0, 1e-9)

      # Parallel disjoint segments
      p1 = Geometry.from_wkt("LINESTRING(0 0, 10 0)")
      p2 = Geometry.from_wkt("LINESTRING(0 3, 10 3)")
      Geo.intersects?(p1, p2).should be_false
      Geo.distance(p1, p2).should be_close(3.0, 1e-9)

      # Collinear overlapping and collinear disjoint segments
      c1 = Geometry.from_wkt("LINESTRING(0 0, 5 0)")
      c2 = Geometry.from_wkt("LINESTRING(3 0, 8 0)")
      c3 = Geometry.from_wkt("LINESTRING(6 0, 9 0)")
      Geo.intersects?(c1, c2).should be_true
      Geo.intersects?(c1, c3).should be_false
      Geo.distance(c1, c3).should be_close(1.0, 1e-9)

      # Endpoint touching
      t1 = Geometry.from_wkt("LINESTRING(0 0, 2 2)")
      t2 = Geometry.from_wkt("LINESTRING(2 2, 4 0)")
      Geo.intersects?(t1, t2).should be_true

      # Polygon vs LineString and Polygon inside hole
      donut = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (2 2, 8 2, 8 8, 2 8, 2 2))"
      ).as(Polygon)
      inner_in_hole = Geometry.from_wkt("POLYGON((4 4, 6 4, 6 6, 4 6, 4 4))").as(Polygon)
      crossing_line = Geometry.from_wkt("LINESTRING(-1 5, 11 5)")
      hole_line = Geometry.from_wkt("LINESTRING(4 4, 6 6)")

      Geo.intersects?(donut, inner_in_hole).should be_false
      Geo.intersects?(donut, hole_line).should be_false
      Geo.intersects?(donut, crossing_line).should be_true
      Geo.distance(Point.new(0.0, 0.0), Point.new(3.0, 4.0)).should be_close(5.0, 1e-9)
    end
  end

  describe Colonnade::Geo::Geohash do
    it "matches canonical geohash test vectors and decodes within bounding box accuracy" do
      Colonnade::Geo::Geohash.encode(42.6, -5.6, 5).should eq("ezs42")
      Colonnade::Geo::Geohash.encode(57.64911, 10.40744, 11).should eq("u4pruydqqvj")
      Colonnade::Geo::Geohash.encode(40.7128, -74.0060, 7).should eq("dr5regw")

      coords = [
        {40.7128, -74.0060},
        {51.5074, -0.1276},
        {-33.8688, 151.2093},
        {35.6762, 139.6503},
        {0.0, 0.0},
        {-89.9, 179.9},
      ]

      coords.each do |lat, lon|
        hash = Colonnade::Geo::Geohash.encode(lat, lon, 9)
        hash.size.should eq(9)
        bbox = Colonnade::Geo::Geohash.decode_bbox(hash)
        bbox.contains?(lon, lat).should be_true

        dlat, dlon = Colonnade::Geo::Geohash.decode(hash)
        (dlat - lat).abs.should be < 1e-4
        (dlon - lon).abs.should be < 1e-4
      end

      expect_raises(GeohashError) { Colonnade::Geo::Geohash.encode(95.0, 0.0) }
      expect_raises(GeohashError) { Colonnade::Geo::Geohash.encode(0.0, 181.0) }
      expect_raises(GeohashError) { Colonnade::Geo::Geohash.encode(0.0, 0.0, 0) }
      expect_raises(GeohashError) { Colonnade::Geo::Geohash.decode("") }
      expect_raises(GeohashError) { Colonnade::Geo::Geohash.decode("invalid!") }
    end
  end

  describe RTree do
    it "matches brute-force bounding-box queries and k-nearest neighbors on 500 geometries" do
      rng = Random.new(42)
      tree = RTree(Int32).new(max_entries: 16)
      items = Array({Int32, BBox}).new(500)

      500.times do |i|
        cx = rng.rand * 200.0 - 100.0
        cy = rng.rand * 200.0 - 100.0
        # Mix of point geometries and rectangular geometries
        bb = if i.even?
               BBox.from_point(cx, cy)
             else
               hw = rng.rand * 3.0
               hh = rng.rand * 3.0
               BBox.new(cx - hw, cy - hh, cx + hw, cy + hh)
             end
        tree.insert(bb, i)
        items << {i, bb}
      end

      tree.size.should eq(500)

      # Verify 30 random bounding-box queries against brute force
      30.times do
        qx1 = rng.rand * 180.0 - 90.0
        qy1 = rng.rand * 180.0 - 90.0
        qw = rng.rand * 40.0
        qh = rng.rand * 40.0
        qbox = BBox.new(qx1, qy1, qx1 + qw, qy1 + qh)

        expected = items.compact_map { |id, bb| bb.intersects?(qbox) ? id : nil }.sort
        actual = tree.query(qbox).sort
        actual.should eq(expected)
      end

      # Verify point queries against brute force
      15.times do
        px = rng.rand * 180.0 - 90.0
        py = rng.rand * 180.0 - 90.0
        expected = items.compact_map { |id, bb| bb.contains?(px, py) ? id : nil }.sort
        tree.query_point(px, py).sort.should eq(expected)
      end

      # Verify k-NN queries against brute force
      [1, 5, 10, 25].each do |k|
        5.times do
          px = rng.rand * 200.0 - 100.0
          py = rng.rand * 200.0 - 100.0

          brute = items.map { |id, bb| {id, bb.min_dist(px, py)} }
            .sort_by { |_, d| d }
            .first(k)
          actual = tree.nearest(px, py, k)

          actual.size.should eq(k)
          k.times do |idx|
            actual[idx][1].should be_close(brute[idx][1], 1e-9)
          end
          # When kth distance is strictly separated from (k+1)th, ID sets must match identically
          actual_ids = actual.map(&.[0]).sort
          kth_dist = brute.last[1]
          all_within = items.select { |_, bb| bb.min_dist(px, py) <= kth_dist + 1e-12 }.map(&.[0])
          actual_ids.each { |id| all_within.should contain(id) }
        end
      end

      # Edge cases
      empty = RTree(Int32).new
      empty.size.should eq(0)
      empty.query(BBox.new(0.0, 0.0, 1.0, 1.0)).should be_empty
      empty.nearest(0.0, 0.0, 5).should be_empty
      tree.nearest(0.0, 0.0, 0).should be_empty
      tree.nearest(0.0, 0.0, 600).size.should eq(500)
    end

    it "handles deep multi-level internal splits accurately (max_entries: 4)" do
      rng = Random.new(1337)
      tree = RTree(Int32).new(max_entries: 4)
      items = Array({Int32, BBox}).new(200)

      200.times do |i|
        x = rng.rand * 100.0
        y = rng.rand * 100.0
        bb = BBox.new(x, y, x + rng.rand * 5.0, y + rng.rand * 5.0)
        tree.insert(bb, i)
        items << {i, bb}
      end

      tree.size.should eq(200)

      10.times do
        qbox = BBox.new(rng.rand * 80.0, rng.rand * 80.0, 100.0, 100.0)
        expected = items.compact_map { |id, bb| bb.intersects?(qbox) ? id : nil }.sort
        tree.query(qbox).sort.should eq(expected)
      end

      nn = tree.nearest(50.0, 50.0, 10)
      brute = items.map { |id, bb| {id, bb.min_dist(50.0, 50.0)} }.sort_by { |_, d| d }.first(10)
      nn.size.should eq(10)
      10.times { |i| nn[i][1].should be_close(brute[i][1], 1e-9) }
    end
  end

  describe "Vectorized SQL ST_* UDFs" do
    it "handles malformed WKT, non-point st_x/st_y, 2-arg st_geohash, and st_area on non-polygons without leaks" do
      with_checked_pool do |pool|
        session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
        session.register_geo_functions

        schema = Schema.new([
          Field.new("wkt", DataType.utf8_view, nullable: true),
          Field.new("lat", DataType.float64, nullable: true),
          Field.new("lon", DataType.float64, nullable: true),
        ])

        wkts = Utf8ViewArray.from_nullable([
          "POINT(1 2)",
          "LINESTRING(0 0, 3 4)",
          "NOT_VALID_WKT",
          nil,
        ], pool: pool)
        lats = Float64Array.from_nullable([40.7128, 95.0, 0.0, nil], pool: pool)
        lons = Float64Array.from_nullable([-74.006, 0.0, 0.0, nil], pool: pool)
        batch = RecordBatch.new(schema, [wkts.as(ColumnArray), lats.as(ColumnArray), lons.as(ColumnArray)])

        begin
          session.register_batches("edge_geo", schema, [batch])

          sql = <<-SQL
            SELECT
              st_x(wkt) AS gx,
              st_y(wkt) AS gy,
              st_area(wkt) AS ga,
              st_distance_sphere(wkt, 'POINT(0 0)') AS gds,
              st_as_geojson(wkt) AS ggj,
              st_geohash(lat, lon) AS ggh
            FROM edge_geo
          SQL

          results = session.collect(session.sql(sql))
          begin
            r = results[0]
            r["gx"].as(Float64Array).to_a.should eq([1.0, nil, nil, nil])
            r["gy"].as(Float64Array).to_a.should eq([2.0, nil, nil, nil])
            r["ga"].as(Float64Array).to_a.should eq([0.0, 0.0, nil, nil])
            r["gds"].as(Float64Array)[0].not_nil!.should be > 200_000.0
            r["gds"].as(Float64Array)[1].should be_nil
            r["gds"].as(Float64Array)[2].should be_nil
            r["gds"].as(Float64Array)[3].should be_nil
            r["ggj"].as(Utf8ViewArray)[2].should be_nil
            r["ggj"].as(Utf8ViewArray)[3].should be_nil
            r["ggh"].as(Utf8ViewArray)[0].should eq(Geohash.encode(40.7128, -74.006, 9))
            r["ggh"].as(Utf8ViewArray)[1].should be_nil # lat out of range
            r["ggh"].as(Utf8ViewArray)[3].should be_nil
          ensure
            results.each(&.release)
          end
        ensure
          batch.release
        end
      end
    end
    it "executes all ST_* functions via SQL including NULLs with zero memory leaks" do
      with_checked_pool do |pool|
        session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
        session.register_geo_functions

        schema = Schema.new([
          Field.new("id", DataType.int64, nullable: false),
          Field.new("lon", DataType.float64, nullable: true),
          Field.new("lat", DataType.float64, nullable: true),
          Field.new("poly", DataType.utf8_view, nullable: true),
        ])

        ids = Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool)
        lons = Float64Array.from_nullable([2.0, 5.0, nil], pool: pool)
        lats = Float64Array.from_nullable([3.0, 5.0, nil], pool: pool)
        polys = Utf8ViewArray.from_nullable([
          "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))",
          "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (4 4, 6 4, 6 6, 4 6, 4 4))",
          nil,
        ], pool: pool)

        batch = RecordBatch.new(schema, [
          ids.as(ColumnArray),
          lons.as(ColumnArray),
          lats.as(ColumnArray),
          polys.as(ColumnArray),
        ])

        begin
          session.register_batches("geo_rows", schema, [batch])

          sql = <<-SQL
            SELECT
              st_point(lon, lat) AS pt,
              st_x(st_point(lon, lat)) AS px,
              st_y(st_point(lon, lat)) AS py,
              st_distance(st_point(lon, lat), 'POINT(2 7)') AS dist,
              st_contains(poly, st_point(lon, lat)) AS has_pt,
              st_within(st_point(lon, lat), poly) AS in_poly,
              st_intersects(st_point(lon, lat), poly) AS touches,
              st_area(poly) AS poly_area,
              st_geohash(lat, lon, 6) AS gh,
              st_as_geojson(st_point(lon, lat)) AS gj
            FROM geo_rows
          SQL

          results = session.collect(session.sql(sql))
          begin
            results.size.should eq(1)
            r = results[0]
            r["pt"].as(Utf8ViewArray).to_a.should eq(["POINT(2 3)", "POINT(5 5)", nil])
            r["px"].as(Float64Array).to_a.should eq([2.0, 5.0, nil])
            r["py"].as(Float64Array).to_a.should eq([3.0, 5.0, nil])
            r["dist"].as(Float64Array)[0].not_nil!.should be_close(4.0, 1e-9)
            r["dist"].as(Float64Array)[1].not_nil!.should be_close(Math.hypot(3.0, -2.0), 1e-9)
            r["dist"].as(Float64Array)[2].should be_nil
            r["has_pt"].as(BooleanArray).to_a.should eq([true, false, nil])
            r["in_poly"].as(BooleanArray).to_a.should eq([true, false, nil])
            r["touches"].as(BooleanArray).to_a.should eq([true, false, nil])
            r["poly_area"].as(Float64Array).to_a.should eq([100.0, 96.0, nil])
            r["gh"].as(Utf8ViewArray)[0].should eq(Geohash.encode(3.0, 2.0, 6))
            r["gh"].as(Utf8ViewArray)[1].should eq(Geohash.encode(5.0, 5.0, 6))
            r["gh"].as(Utf8ViewArray)[2].should be_nil
            r["gj"].as(Utf8ViewArray)[0].should eq(%({"type":"Point","coordinates":[2.0,3.0]}))
            r["gj"].as(Utf8ViewArray)[2].should be_nil
          ensure
            results.each(&.release)
          end
        ensure
          batch.release
        end
      end
    end

    it "executes a streaming SQL geofencing query with st_point, st_within, st_distance_sphere, st_geohash, and st_as_geojson with zero leaks" do
      with_checked_pool do |pool|
        ctx = Fiber::ExecutionContext::Parallel.new("geo-stream-spec", maximum: 2)
        session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool, execution_context: ctx))
        session.register_geo_functions

        schema = Schema.new([
          Field.new("vehicle_id", DataType.utf8_view, nullable: false),
          Field.new("lon", DataType.float64, nullable: false),
          Field.new("lat", DataType.float64, nullable: false),
        ])

        ch = Channel(StreamMessage).new(4)
        session.register_stream("gps_stream", schema, ch)

        # Producer emits two live GPS telemetry batches (Manhattan geofence vs outside points)
        ctx.spawn do
          # Batch 1: Times Square (inside), Empire State (inside), London (outside)
          b1 = RecordBatch.new(schema, [
            Utf8ViewArray.from_values(["v-nyc-1", "v-nyc-2", "v-ldn-1"], pool: pool).as(ColumnArray),
            Float64Array.from_values([-73.9855, -73.9857, -0.1276], pool: pool).as(ColumnArray),
            Float64Array.from_values([40.7580, 40.7484, 51.5074], pool: pool).as(ColumnArray),
          ])
          # Batch 2: Central Park (inside), Brooklyn far east (outside)
          b2 = RecordBatch.new(schema, [
            Utf8ViewArray.from_values(["v-nyc-3", "v-out-1"], pool: pool).as(ColumnArray),
            Float64Array.from_values([-73.9654, -73.8000], pool: pool).as(ColumnArray),
            Float64Array.from_values([40.7829, 40.6500], pool: pool).as(ColumnArray),
          ])
          ch.send(b1)
          ch.send(b2)
          ch.send(EndOfStream.new)
        end

        # Geofence box around Manhattan; compute spherical distance to City Hall (-74.006, 40.7128)
        sql = <<-SQL
          SELECT
            vehicle_id,
            st_distance_sphere(st_point(lon, lat), 'POINT(-74.006 40.7128)') AS dist_m,
            st_geohash(lat, lon, 7) AS cell,
            st_as_geojson(st_point(lon, lat)) AS geojson
          FROM gps_stream
          WHERE st_within(
            st_point(lon, lat),
            'POLYGON((-74.03 40.70, -73.93 40.70, -73.93 40.82, -74.03 40.82, -74.03 40.70))'
          )
        SQL

        matched_ids = [] of String
        matched_dists = [] of Float64
        matched_cells = [] of String
        matched_geojsons = [] of String

        stream = session.execute_stream(session.sql(sql))
        stream.each_message do |msg|
          if msg.is_a?(RecordBatch)
            begin
              matched_ids.concat(msg["vehicle_id"].as(Utf8ViewArray).to_a.compact)
              matched_dists.concat(msg["dist_m"].as(Float64Array).to_a.compact)
              matched_cells.concat(msg["cell"].as(Utf8ViewArray).to_a.compact)
              matched_geojsons.concat(msg["geojson"].as(Utf8ViewArray).to_a.compact)
            ensure
              msg.release
            end
          end
        end

        matched_ids.should eq(["v-nyc-1", "v-nyc-2", "v-nyc-3"])
        matched_dists.size.should eq(3)
        # Times Square to City Hall is ~5.3 km
        matched_dists[0].should be_close(5315.0, 100.0)
        # Empire State to City Hall is ~4.3 km
        matched_dists[1].should be_close(4310.0, 100.0)
        # Central Park to City Hall is ~8.5 km
        matched_dists[2].should be_close(8515.0, 100.0)

        matched_cells[0].should eq(Geohash.encode(40.7580, -73.9855, 7))
        matched_cells[1].should eq(Geohash.encode(40.7484, -73.9857, 7))
        matched_cells[2].should eq(Geohash.encode(40.7829, -73.9654, 7))

        Geometry.from_geojson(matched_geojsons[0]).should eq(Point.new(-73.9855, 40.7580))
      end
    end
  end

  describe "OGC Multi-geometries, EMPTY, WKB/EWKB, validation, and predicates" do
    it "round-trips MultiPoint, MultiLineString, MultiPolygon, GeometryCollection, and EMPTY via WKT, GeoJSON, and WKB/EWKB" do
      geoms = [
        Geometry.from_wkt("POINT EMPTY"),
        Geometry.from_wkt("LINESTRING EMPTY"),
        Geometry.from_wkt("POLYGON EMPTY"),
        Geometry.from_wkt("MULTIPOINT EMPTY"),
        Geometry.from_wkt("MULTILINESTRING EMPTY"),
        Geometry.from_wkt("MULTIPOLYGON EMPTY"),
        Geometry.from_wkt("GEOMETRYCOLLECTION EMPTY"),
        Geometry.from_wkt("MULTIPOINT((1 2), (3 4))"),
        Geometry.from_wkt("MULTIPOINT(1 2, 3 4)"),
        Geometry.from_wkt("MULTILINESTRING((0 0, 1 1), (2 2, 4 2))"),
        Geometry.from_wkt("MULTIPOLYGON(((0 0, 4 0, 4 4, 0 4, 0 0)), ((10 0, 14 0, 14 4, 10 4, 10 0), (11 1, 13 1, 13 3, 11 3, 11 1)))"),
        Geometry.from_wkt("GEOMETRYCOLLECTION(POINT(1 2), LINESTRING(0 0, 3 4), POLYGON((0 0, 2 0, 2 2, 0 2, 0 0)))"),
      ]

      geoms.each do |g|
        # WKT round-trip
        Geometry.from_wkt(g.to_wkt).should eq(g)
        # GeoJSON round-trip
        Geometry.from_geojson(g.to_geojson).should eq(g)
        # Little-endian WKB round-trip
        Geometry.from_wkb(g.to_wkb(little_endian: true)).should eq(g)
        # Big-endian XDR WKB round-trip
        Geometry.from_wkb(g.to_wkb(little_endian: false)).should eq(g)
      end

      # EWKB & EWKT SRID round-trip
      pt_srid = Geometry.from_wkt("SRID=4326;POINT(-74.006 40.7128)")
      pt_srid.srid.should eq(4326)
      pt_srid.to_ewkt.should eq("SRID=4326;POINT(-74.006 40.7128)")
      ewkb = pt_srid.to_ewkb
      decoded_ewkb = Geometry.from_wkb(ewkb)
      decoded_ewkb.should eq(pt_srid)
      decoded_ewkb.srid.should eq(4326)

      # Truncated / corrupt WKB rejected cleanly without OOM
      expect_raises(WKBError) { Geometry.from_wkb(Bytes[1_u8, 1_u8, 0_u8]) }
      expect_raises(WKBError) { Geometry.from_wkb(Bytes[9_u8, 1_u8, 0_u8, 0_u8, 0_u8]) }
      # Huge element count exceeding remaining bytes rejected
      bad_count = IO::Memory.new
      bad_count.write_byte(1_u8)
      bad_count.write_bytes(2_u32, IO::ByteFormat::LittleEndian) # LineString
      bad_count.write_bytes(100_000_000_u32, IO::ByteFormat::LittleEndian)
      expect_raises(WKBError) { Geometry.from_wkb(bad_count.to_slice) }
    end

    it "evaluates concave polygon and hole containment accurately (no false positives)" do
      # U-shaped concave polygon: outer [0..10]x[0..10] with a notch [3..7]x[4..10]
      u_poly = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 7 10, 7 4, 3 4, 3 10, 0 10, 0 0))"
      ).as(Polygon)

      # Line bridging across the U notch: both endpoints (1,8) and (9,8) are inside,
      # AND even if we pick endpoints so midpoint (5,8) is outside, or asymmetric crossing!
      bridge_line = Geometry.from_wkt("LINESTRING(1 8, 9 8)")
      Geo.contains?(u_poly, bridge_line).should be_false
      Geo.covers?(u_poly, bridge_line).should be_false
      Geo.crosses?(bridge_line, u_poly).should be_true

      # Asymmetric line whose midpoint (2.5, 8) IS inside the left arm,
      # while part of the segment crosses the notch [3..7] to (7.5, 8)!
      # Wait: midpoint of (0.5, 8) to (7.5, 8) is (4.0, 8) outside;
      # midpoint of (0.1, 8) to (9.5, 2) or concave notch at [4..6]:
      notch_poly = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 6 10, 6 4, 4 4, 4 10, 0 10, 0 0))"
      ).as(Polygon)
      # Segment from (0.5, 8) to (6.5, 8): midpoint is (3.5, 8) which IS inside left arm,
      # yet [4..6] is OUTSIDE the notch! Naive endpoint+midpoint check would falsely return true!
      tricky_line = Geometry.from_wkt("LINESTRING(0.5 8, 6.5 8)")
      Geo.contains?(notch_poly, tricky_line).should be_false
      Geo.covers?(notch_poly, tricky_line).should be_false

      # Line completely inside the bottom bar of the U
      inside_line = Geometry.from_wkt("LINESTRING(1 2, 9 2)")
      Geo.contains?(u_poly, inside_line).should be_true
      Geo.covers?(u_poly, inside_line).should be_true

      # Line strictly along the exterior boundary: covers=true, contains=false
      bdy_line = Geometry.from_wkt("LINESTRING(0 0, 10 0)")
      Geo.covers?(u_poly, bdy_line).should be_true
      Geo.contains?(u_poly, bdy_line).should be_false
      Geo.touches?(bdy_line, u_poly).should be_true

      # Polygon-in-polygon with hole: outer donut [0..10] minus hole [4..6]
      donut = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (4 4, 6 4, 6 6, 4 6, 4 4))"
      ).as(Polygon)
      # Inner polygon [2..8]x[2..8] has all vertices & edges in donut,
      # yet encloses the hole [4..6] — must NOT be contained or covered!
      encloses_hole = Geometry.from_wkt("POLYGON((2 2, 8 2, 8 8, 2 8, 2 2))")
      Geo.contains?(donut, encloses_hole).should be_false
      Geo.covers?(donut, encloses_hole).should be_false

      # Inner polygon [2..8]x[2..8] WITH the same hole [4..6] IS contained!
      matching_donut = Geometry.from_wkt(
        "POLYGON((2 2, 8 2, 8 8, 2 8, 2 2), (4 4, 6 4, 6 6, 4 6, 4 4))"
      )
      Geo.contains?(donut, matching_donut).should be_true
      Geo.covers?(donut, matching_donut).should be_true

      # Inner polygon strictly in the solid band [1..3]x[1..9] IS contained!
      band_poly = Geometry.from_wkt("POLYGON((1 1, 3 1, 3 9, 1 9, 1 1))")
      Geo.contains?(donut, band_poly).should be_true
      Geo.covers?(donut, band_poly).should be_true
    end

    it "validates polygons accurately with is_valid?" do
      valid_poly = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (1 1, 3 1, 3 3, 1 3, 1 1), (6 6, 8 6, 8 8, 6 8, 6 6))"
      )
      Geo.is_valid?(valid_poly).should be_true
      valid_poly.valid?.should be_true

      # Self-intersecting bowtie polygon
      bowtie = Geometry.from_wkt("POLYGON((0 0, 10 10, 10 0, 0 10, 0 0))")
      Geo.is_valid?(bowtie).should be_false

      # Hole outside exterior
      bad_hole_out = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (12 12, 15 12, 15 15, 12 15, 12 12))"
      )
      Geo.is_valid?(bad_hole_out).should be_false

      # Overlapping holes
      bad_overlap_holes = Geometry.from_wkt(
        "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (2 2, 6 2, 6 6, 2 6, 2 2), (4 4, 8 4, 8 8, 4 8, 4 4))"
      )
      Geo.is_valid?(bad_overlap_holes).should be_false

      # Degenerate collapsed collinear ring (zero area)
      collapsed = Geometry.from_wkt("POLYGON((0 0, 5 0, 10 0, 0 0))")
      Geo.is_valid?(collapsed).should be_false
    end

    it "evaluates OGC predicates (touches, crosses, overlaps, disjoint, equals, dwithin) and constructive ops" do
      sq1 = Geometry.from_wkt("POLYGON((0 0, 4 0, 4 4, 0 4, 0 0))")
      sq2 = Geometry.from_wkt("POLYGON((4 0, 8 0, 8 4, 4 4, 4 0))")           # shares edge x=4
      sq3 = Geometry.from_wkt("POLYGON((2 2, 6 2, 6 6, 2 6, 2 2))")           # overlaps sq1
      sq4 = Geometry.from_wkt("POLYGON((10 10, 12 10, 12 12, 10 12, 10 10))") # disjoint
      sq1_rev = Geometry.from_wkt("POLYGON((4 4, 4 0, 0 0, 0 4, 4 4))")

      Geo.touches?(sq1, sq2).should be_true
      Geo.overlaps?(sq1, sq2).should be_false
      Geo.overlaps?(sq1, sq3).should be_true
      Geo.touches?(sq1, sq3).should be_false
      Geo.disjoint?(sq1, sq4).should be_true
      Geo.equals?(sq1, sq1_rev).should be_true
      Geo.dwithin?(Point.new(0.0, 0.0), Point.new(3.0, 4.0), 5.0).should be_true
      Geo.dwithin?(Point.new(0.0, 0.0), Point.new(3.0, 4.0), 4.9).should be_false

      # Line crosses line & line overlaps line
      l1 = Geometry.from_wkt("LINESTRING(0 0, 4 4)")
      l2 = Geometry.from_wkt("LINESTRING(0 4, 4 0)")
      Geo.crosses?(l1, l2).should be_true
      Geo.overlaps?(l1, l2).should be_false

      l3 = Geometry.from_wkt("LINESTRING(0 0, 4 0)")
      l4 = Geometry.from_wkt("LINESTRING(2 0, 6 0)")
      Geo.overlaps?(l3, l4).should be_true
      Geo.crosses?(l3, l4).should be_false

      # Length, perimeter, centroid, envelope, convex_hull, simplify
      Geo.length(Geometry.from_wkt("LINESTRING(0 0, 3 4, 3 10)")).should be_close(11.0, 1e-9)
      Geo.perimeter(sq1).should be_close(16.0, 1e-9)
      Geo.centroid(sq1).should eq(Point.new(2.0, 2.0))
      Geo.equals?(Geo.envelope(Geometry.from_wkt("MULTIPOINT((1 2), (5 7))")), Geometry.from_wkt("POLYGON((1 2, 5 2, 5 7, 1 7, 1 2))")).should be_true

      hull = Geo.convex_hull(Geometry.from_wkt("MULTIPOINT((0 0), (4 0), (2 1), (4 4), (0 4), (2 2))"))
      Geo.equals?(hull, sq1).should be_true

      zigzag = Geometry.from_wkt("LINESTRING(0 0, 1 0.1, 2 -0.1, 3 0.05, 4 0)")
      simplified = Geo.simplify(zigzag, 0.5).as(LineString)
      simplified.points.size.should eq(2)
      simplified.points.first.should eq(Point.new(0.0, 0.0))
      simplified.points.last.should eq(Point.new(4.0, 0.0))
    end

    it "supports RTree#delete and RTree.bulk_load (STR) matching brute-force results" do
      rng = Random.new(2026)
      entries = Array({BBox, Int32}).new(400) do |i|
        cx = rng.rand * 200.0 - 100.0
        cy = rng.rand * 200.0 - 100.0
        bb = BBox.new(cx, cy, cx + rng.rand * 4.0, cy + rng.rand * 4.0)
        {bb, i}
      end

      tree = RTree(Int32).bulk_load(entries, max_entries: 8)
      tree.size.should eq(400)

      # Verify STR bulk_load against brute force
      15.times do
        qx = rng.rand * 160.0 - 80.0
        qy = rng.rand * 160.0 - 80.0
        qb = BBox.new(qx, qy, qx + 25.0, qy + 25.0)
        expected = entries.compact_map { |bb, id| bb.intersects?(qb) ? id : nil }.sort
        tree.query(qb).sort.should eq(expected)
      end

      nn = tree.nearest(0.0, 0.0, 10)
      brute = entries.map { |bb, id| {id, bb.min_dist(0.0, 0.0)} }.sort_by(&.[1]).first(10)
      nn.size.should eq(10)
      10.times { |i| nn[i][1].should be_close(brute[i][1], 1e-9) }

      # Delete half the items (triggering underflows and CondenseTree reinsertions)
      remaining = entries.dup
      200.times do |i|
        bb, id = entries[i * 2]
        tree.delete(bb, id).should be_true
        tree.delete(bb, id).should be_false
      end
      remaining.reject! { |_, id| id.even? }
      tree.size.should eq(200)

      10.times do
        qx = rng.rand * 160.0 - 80.0
        qy = rng.rand * 160.0 - 80.0
        qb = BBox.new(qx, qy, qx + 35.0, qy + 35.0)
        expected = remaining.compact_map { |bb, id| bb.intersects?(qb) ? id : nil }.sort
        tree.query(qb).sort.should eq(expected)
      end

      # Delete remaining entries down to 0
      remaining.each { |bb, id| tree.delete(bb, id).should be_true }
      tree.size.should eq(0)
      tree.query(BBox.new(-200.0, -200.0, 200.0, 200.0)).should be_empty
    end

    it "executes all new OGC/Sedona SQL UDFs with zero memory leaks" do
      with_checked_pool do |pool|
        session = Session.new(runtime_env: RuntimeEnv.new(memory_pool: pool))
        session.register_geo_functions

        schema = Schema.new([
          Field.new("g1", DataType.utf8_view, nullable: true),
          Field.new("g2", DataType.utf8_view, nullable: true),
        ])
        c1 = Utf8ViewArray.from_nullable([
          "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))",
          "LINESTRING(0 0, 3 4)",
          nil,
        ], pool: pool)
        c2 = Utf8ViewArray.from_nullable([
          "POINT(0 5)",
          "LINESTRING(0 4, 3 0)",
          nil,
        ], pool: pool)
        batch = RecordBatch.new(schema, [c1.as(ColumnArray), c2.as(ColumnArray)])
        begin
          session.register_batches("ogc_t", schema, [batch])
          sql = <<-SQL
            SELECT
              st_covers(g1, g2) AS cov,
              st_covered_by(g2, g1) AS cov_by,
              st_contains(g1, g2) AS cont,
              st_touches(g1, g2) AS tch,
              st_crosses(g1, g2) AS crs,
              st_overlaps(g1, g2) AS ovl,
              st_disjoint(g1, g2) AS disj,
              st_equals(g1, g1) AS eq_self,
              st_dwithin(g1, g2, 1.0) AS dw,
              st_length(g1) AS len,
              st_perimeter(g1) AS perim,
              st_centroid(g1) AS cent,
              st_envelope(g1) AS env,
              st_convex_hull(g1) AS hull,
              st_simplify(g1, 0.1) AS simp,
              st_is_valid(g1) AS valid,
              st_srid(st_set_srid(g1, 4326)) AS srid4326,
              st_as_wkt(st_geom_from_wkb(st_as_binary(g1))) AS wkb_rt,
              st_as_wkt(st_geom_from_geojson(st_as_geojson(g1))) AS gj_rt,
              st_as_wkt(st_geom_from_wkt(g1)) AS wkt_rt
            FROM ogc_t
          SQL
          res = session.collect(session.sql(sql))
          begin
            r = res[0]
            # Row 0: polygon vs boundary point (0 5)
            r["cov"].as(BooleanArray).to_a.should eq([true, false, nil])
            r["cov_by"].as(BooleanArray).to_a.should eq([true, false, nil])
            r["cont"].as(BooleanArray).to_a.should eq([false, false, nil])
            r["tch"].as(BooleanArray).to_a.should eq([true, false, nil])
            r["crs"].as(BooleanArray).to_a.should eq([false, true, nil])
            r["ovl"].as(BooleanArray).to_a.should eq([false, false, nil])
            r["disj"].as(BooleanArray).to_a.should eq([false, false, nil])
            r["eq_self"].as(BooleanArray).to_a.should eq([true, true, nil])
            r["dw"].as(BooleanArray).to_a.should eq([true, true, nil])
            r["len"].as(Float64Array).to_a.should eq([0.0, 5.0, nil])
            r["perim"].as(Float64Array).to_a.should eq([40.0, 0.0, nil])
            r["cent"].as(Utf8ViewArray)[0].should eq("POINT(5 5)")
            r["env"].as(Utf8ViewArray)[0].should eq("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
            r["hull"].as(Utf8ViewArray)[0].should eq("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
            r["simp"].as(Utf8ViewArray)[1].should eq("LINESTRING(0 0, 3 4)")
            r["valid"].as(BooleanArray).to_a.should eq([true, true, nil])
            r["srid4326"].as(Int64Array).to_a.should eq([4326_i64, 4326_i64, nil])
            r["wkb_rt"].as(Utf8ViewArray)[0].should eq("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
            r["wkb_rt"].as(Utf8ViewArray)[1].should eq("LINESTRING(0 0, 3 4)")
            r["gj_rt"].as(Utf8ViewArray)[0].should eq("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
            r["wkt_rt"].as(Utf8ViewArray)[0].should eq("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
          ensure
            res.each(&.release)
          end
        ensure
          batch.release
        end
      end
    end
  end
end
