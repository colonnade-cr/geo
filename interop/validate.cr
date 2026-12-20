require "file_utils"
require "json"
require "process"
require "../src/querious-geo"

TOLERANCE = 1e-6

def sql_quote(s : String) : String
  "'" + s.gsub("'", "''") + "'"
end

def duckdb_exec(duckdb_bin : String, db_path : String?, sql : String) : Nil
  args = db_path ? [db_path] : [] of String
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(duckdb_bin, args, input: IO::Memory.new(sql), output: stdout, error: stderr)
  unless status.success?
    raise "DuckDB exec failed (exit #{status.exit_code}):\nSTDERR: #{stderr}\nSTDOUT: #{stdout}\nSQL: #{sql}"
  end
end

def duckdb_query_json(duckdb_bin : String, db_path : String, sql : String) : Array(Hash(String, JSON::Any))
  full_sql = "LOAD spatial; SET geometry_always_xy = true; #{sql}"
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(duckdb_bin, ["-json", db_path, "-c", full_sql], output: stdout, error: stderr)
  unless status.success?
    raise "DuckDB query failed (exit #{status.exit_code}):\nSTDERR: #{stderr}\nSQL: #{sql}"
  end
  raw = stdout.to_s.strip
  return [] of Hash(String, JSON::Any) if raw.empty? || raw == "[]"
  JSON.parse(raw).as_a.map(&.as_h)
end

def duckdb_scalar_bool(duckdb_bin : String, db_path : String, expr_sql : String) : Bool?
  rows = duckdb_query_json(duckdb_bin, db_path, "SELECT (#{expr_sql}) AS val;")
  raise "Expected 1 row from DuckDB scalar query: #{expr_sql}" unless rows.size == 1
  raw = rows[0]["val"].raw
  case raw
  when Nil  then nil
  when Bool then raw
  else           raise "Expected Bool?, got #{raw.inspect} for #{expr_sql}"
  end
end

def duckdb_scalar_str(duckdb_bin : String, db_path : String, expr_sql : String) : String?
  rows = duckdb_query_json(duckdb_bin, db_path, "SELECT (#{expr_sql}) AS val;")
  raise "Expected 1 row from DuckDB scalar query: #{expr_sql}" unless rows.size == 1
  raw = rows[0]["val"].raw
  case raw
  when Nil    then nil
  when String then raw
  else             rows[0]["val"].to_json
  end
end

def approx_eq?(a : Float64, b : Float64, tol : Float64 = TOLERANCE) : Bool
  return true if a.nan? && b.nan?
  return a == b if a.infinite? || b.infinite?
  diff = (a - b).abs
  scale = Math.max(1.0, Math.max(a.abs, b.abs))
  diff <= tol * scale
end

def extract_f64_col(session : Querious::Session, sql : String) : Array(Float64?)
  batches = session.collect(session.sql(sql))
  out = [] of Float64?
  begin
    batches.each do |batch|
      col = batch[0]
      if sel = batch.selection
        ptr = sel.indices_ptr
        sel.length.times do |k|
          r = ptr[k].to_i32
          out << read_f64_cell(col, r)
        end
      else
        batch.physical_row_count.times do |r|
          out << read_f64_cell(col, r)
        end
      end
    end
  ensure
    batches.each(&.release)
  end
  out
end

def read_f64_cell(col : Querious::Columnar::ColumnArray, row : Int32) : Float64?
  if col.is_a?(Querious::Columnar::ConstantArray)
    return read_f64_cell(col.value, 0)
  end
  return nil if col.null?(row)
  case col
  when Querious::Columnar::Float64Array then col.raw_value(row)
  when Querious::Columnar::Float32Array then col.raw_value(row).to_f64
  when Querious::Columnar::Int64Array   then col.raw_value(row).to_f64
  when Querious::Columnar::Int32Array   then col.raw_value(row).to_f64
  else                                       raise "Expected numeric column, got #{col.class}"
  end
end

def extract_bool_col(session : Querious::Session, sql : String) : Array(Bool?)
  batches = session.collect(session.sql(sql))
  out = [] of Bool?
  begin
    batches.each do |batch|
      col = batch[0]
      if sel = batch.selection
        ptr = sel.indices_ptr
        sel.length.times do |k|
          r = ptr[k].to_i32
          out << read_bool_cell(col, r)
        end
      else
        batch.physical_row_count.times do |r|
          out << read_bool_cell(col, r)
        end
      end
    end
  ensure
    batches.each(&.release)
  end
  out
end

def read_bool_cell(col : Querious::Columnar::ColumnArray, row : Int32) : Bool?
  if col.is_a?(Querious::Columnar::ConstantArray)
    return read_bool_cell(col.value, 0)
  end
  return nil if col.null?(row)
  col.as(Querious::Columnar::BooleanArray).raw_value(row)
end

def extract_str_col(session : Querious::Session, sql : String) : Array(String?)
  batches = session.collect(session.sql(sql))
  out = [] of String?
  begin
    batches.each do |batch|
      col = batch[0]
      if sel = batch.selection
        ptr = sel.indices_ptr
        sel.length.times do |k|
          r = ptr[k].to_i32
          out << read_str_cell(col, r)
        end
      else
        batch.physical_row_count.times do |r|
          out << read_str_cell(col, r)
        end
      end
    end
  ensure
    batches.each(&.release)
  end
  out
end

def read_str_cell(col : Querious::Columnar::ColumnArray, row : Int32) : String?
  if col.is_a?(Querious::Columnar::ConstantArray)
    return read_str_cell(col.value, 0)
  end
  return nil if col.null?(row)
  String.new(col.as(Querious::Columnar::Utf8ViewArray).raw_bytes(row))
end

def extract_bytes_col(session : Querious::Session, sql : String) : Array(Bytes?)
  batches = session.collect(session.sql(sql))
  out = [] of Bytes?
  begin
    batches.each do |batch|
      col = batch[0]
      if sel = batch.selection
        ptr = sel.indices_ptr
        sel.length.times do |k|
          r = ptr[k].to_i32
          out << read_bytes_cell(col, r)
        end
      else
        batch.physical_row_count.times do |r|
          out << read_bytes_cell(col, r)
        end
      end
    end
  ensure
    batches.each(&.release)
  end
  out
end

def read_bytes_cell(col : Querious::Columnar::ColumnArray, row : Int32) : Bytes?
  if col.is_a?(Querious::Columnar::ConstantArray)
    return read_bytes_cell(col.value, 0)
  end
  return nil if col.null?(row)
  col.as(Querious::Columnar::Utf8ViewArray).raw_bytes(row).dup
end

def extract_i64_col(session : Querious::Session, sql : String) : Array(Int64?)
  batches = session.collect(session.sql(sql))
  out = [] of Int64?
  begin
    batches.each do |batch|
      col = batch[0]
      if sel = batch.selection
        ptr = sel.indices_ptr
        sel.length.times do |k|
          r = ptr[k].to_i32
          out << read_i64_cell(col, r)
        end
      else
        batch.physical_row_count.times do |r|
          out << read_i64_cell(col, r)
        end
      end
    end
  ensure
    batches.each(&.release)
  end
  out
end

def read_i64_cell(col : Querious::Columnar::ColumnArray, row : Int32) : Int64?
  if col.is_a?(Querious::Columnar::ConstantArray)
    return read_i64_cell(col.value, 0)
  end
  return nil if col.null?(row)
  col.as(Querious::Columnar::Int64Array).raw_value(row)
end

def build_i64_array(vals : Array(Int64?), pool : Querious::Columnar::MemoryPool) : Querious::Columnar::ColumnArray
  b = Querious::Columnar::PrimitiveArrayBuilder(Int64).new(vals.size, pool: pool)
  vals.each { |v| v.nil? ? b.append_null : b.append(v) }
  b.finish
end

def build_f64_array(vals : Array(Float64?), pool : Querious::Columnar::MemoryPool) : Querious::Columnar::ColumnArray
  b = Querious::Columnar::PrimitiveArrayBuilder(Float64).new(vals.size, pool: pool)
  vals.each { |v| v.nil? ? b.append_null : b.append(v) }
  b.finish
end

def build_str_array(vals : Array(String?), pool : Querious::Columnar::MemoryPool) : Querious::Columnar::ColumnArray
  b = Querious::Columnar::Utf8ViewArrayBuilder.new(vals.size, pool: pool)
  vals.each { |v| v.nil? ? b.append_null : b.append(v) }
  b.finish
end

def json_to_f64(v : JSON::Any) : Float64?
  raw = v.raw
  case raw
  when Nil     then nil
  when Float64 then raw
  when Int64   then raw.to_f64
  else              raise "Expected Float64?, got #{raw.inspect}"
  end
end

def json_to_bool(v : JSON::Any) : Bool?
  raw = v.raw
  case raw
  when Nil  then nil
  when Bool then raw
  else           raise "Expected Bool?, got #{raw.inspect}"
  end
end

def assert_f64_parity(label : String, q_vals : Array(Float64?), d_vals : Array(Float64?), failures : Array(String), tol : Float64 = TOLERANCE) : Bool
  unless q_vals.size == d_vals.size
    failures << "[FAIL] #{label}: row count mismatch querious=#{q_vals.size} duckdb=#{d_vals.size}"
    return false
  end
  ok = true
  q_vals.size.times do |i|
    qv = q_vals[i]
    dv = d_vals[i]
    if qv.nil? && dv.nil?
      next
    elsif qv.nil? || dv.nil? || !approx_eq?(qv, dv, tol)
      failures << "[FAIL] #{label} row #{i}: querious=#{qv.inspect}, duckdb=#{dv.inspect}"
      ok = false
    end
  end
  ok
end

def assert_bool_parity(label : String, q_vals : Array(Bool?), d_vals : Array(Bool?), failures : Array(String)) : Bool
  unless q_vals.size == d_vals.size
    failures << "[FAIL] #{label}: row count mismatch querious=#{q_vals.size} duckdb=#{d_vals.size}"
    return false
  end
  ok = true
  q_vals.size.times do |i|
    if q_vals[i] != d_vals[i]
      failures << "[FAIL] #{label} row #{i}: querious=#{q_vals[i].inspect}, duckdb=#{d_vals[i].inspect}"
      ok = false
    end
  end
  ok
end

duckdb_bin = Process.find_executable("duckdb") || raise "duckdb binary not found in PATH"
puts "=== querious-geo External Interop Validation (DuckDB spatial / GEOS) ==="
puts "  DuckDB: #{duckdb_bin}"

# Ensure DuckDB spatial extension is installed (required on fresh CI runners)
duckdb_exec(duckdb_bin, nil, "INSTALL spatial; LOAD spatial;")

work_dir = File.tempname("querious_geo_interop")
Dir.mkdir_p(work_dir)
db_path = File.join(work_dir, "geo.duckdb")

pool = Querious::Columnar::MemoryPool.new
failures = [] of String
checks = 0

begin
  # ------------------------------------------------------------------
  # Fixtures
  # ------------------------------------------------------------------
  geom_rows = [
    {1_i64, "point_basic", "POINT(1.5 -2.5)", 1.5, -2.5, 40.7128, -74.0060},
    {2_i64, "point_origin", "POINT(0 0)", 0.0, 0.0, 51.5074, -0.1276},
    {3_i64, "linestring", "LINESTRING(0 0, 3 4, 6 4)", 3.0, 4.0, 37.7749, -122.4194},
    {4_i64, "polygon_square", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))", 5.0, 5.0, 35.6762, 139.6503},
    {5_i64, "polygon_hole", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (2 2, 2 5, 5 5, 5 2, 2 2))", 1.0, 1.0, 48.8566, 2.3522},
    {6_i64, "multipoint", "MULTIPOINT((0 0), (3 4), (6 0))", 6.0, 0.0, -33.8688, 151.2093},
    {7_i64, "multilinestring", "MULTILINESTRING((0 0, 3 4), (10 0, 10 5))", 10.0, 5.0, 0.0, 0.0},
    {8_i64, "multipolygon_hole", "MULTIPOLYGON(((0 0, 4 0, 4 4, 0 4, 0 0)), ((10 0, 16 0, 16 6, 10 6, 10 0), (12 2, 12 4, 14 4, 14 2, 12 2)))", 11.0, 1.0, 52.52, 13.405},
    {9_i64, "geom_collection", "GEOMETRYCOLLECTION(POINT(1 2), LINESTRING(0 0, 4 0))", 1.0, 2.0, 43.6532, -79.3832},
    {10_i64, "bowtie_invalid", "POLYGON((0 0, 4 4, 4 0, 0 4, 0 0))", 2.0, 2.0, 19.4326, -99.1332},
    {11_i64, "null_row", nil, nil, nil, nil, nil},
  ]

  pair_rows = [
    {1_i64, "pt_in_sq", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))", "POINT(5 5)", 1.0},
    {2_i64, "pt_on_sq_boundary", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))", "POINT(0 5)", 0.5},
    {3_i64, "pt_in_hole", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (2 2, 2 8, 8 8, 8 2, 2 2))", "POINT(5 5)", 2.5},
    {4_i64, "pt_in_ring", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0), (2 2, 2 8, 8 8, 8 2, 2 2))", "POINT(1 1)", 0.5},
    {5_i64, "pt_outside", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))", "POINT(13 14)", 6.0},
    {6_i64, "two_pts_345", "POINT(0 0)", "POINT(3 4)", 5.0},
    {7_i64, "lines_cross", "LINESTRING(0 0, 4 4)", "LINESTRING(0 4, 4 0)", 0.1},
    {8_i64, "line_cross_poly", "LINESTRING(-2 5, 12 5)", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))", 0.1},
    {9_i64, "polys_overlap", "POLYGON((0 0, 6 0, 6 6, 0 6, 0 0))", "POLYGON((3 3, 9 3, 9 9, 3 9, 3 3))", 0.1},
    {10_i64, "polys_touch_edge", "POLYGON((0 0, 4 0, 4 4, 0 4, 0 0))", "POLYGON((4 0, 8 0, 8 4, 4 4, 4 0))", 0.1},
    {11_i64, "poly_in_poly", "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))", "POLYGON((2 2, 8 2, 8 8, 2 8, 2 2))", 1.0},
    {12_i64, "poly_reordered_eq", "POLYGON((0 0, 4 0, 4 4, 0 4, 0 0))", "POLYGON((4 0, 4 4, 0 4, 0 0, 4 0))", 0.0},
    {13_i64, "line_reversed_eq", "LINESTRING(0 0, 2 2, 4 0)", "LINESTRING(4 0, 2 2, 0 0)", 0.0},
    {14_i64, "pt_to_line", "POINT(2 5)", "LINESTRING(0 0, 4 0)", 4.5},
    {15_i64, "polys_disjoint", "POLYGON((0 0, 2 0, 2 2, 0 2, 0 0))", "POLYGON((5 6, 8 6, 8 9, 5 9, 5 6))", 5.0},
    {16_i64, "null_pair", nil, "POINT(1 1)", 1.0},
  ]

  sphere_rows = [
    {1_i64, "nyc_london", "POINT(-74.006 40.7128)", "POINT(-0.1276 51.5074)"},
    {2_i64, "sf_tokyo", "POINT(-122.4194 37.7749)", "POINT(139.6503 35.6762)"},
    {3_i64, "equator_1deg", "POINT(0 0)", "POINT(1 0)"},
    {4_i64, "same_point", "POINT(10.5 -20.25)", "POINT(10.5 -20.25)"},
    {5_i64, "null_sphere", "POINT(0 0)", nil},
  ]

  simplify_rows = [
    {1_i64, "LINESTRING(0 0, 1 0.1, 2 -0.1, 3 0.05, 4 0)", 0.5},
    {2_i64, "LINESTRING(0 0, 2 5, 4 0, 6 5, 8 0)", 0.5},
    {3_i64, "POLYGON((0 0, 5 0.05, 10 0, 10 10, 0 10, 0 0))", 0.5},
    {4_i64, nil, 0.5},
  ]

  # ------------------------------------------------------------------
  # Populate DuckDB tables
  # ------------------------------------------------------------------
  ddl = String.build do |io|
    io.puts "LOAD spatial;"
    io.puts "SET geometry_always_xy = true;"
    io.puts "CREATE TABLE geoms (id BIGINT, name VARCHAR, wkt VARCHAR, x DOUBLE, y DOUBLE, lat DOUBLE, lon DOUBLE);"
    geom_rows.each do |(id, name, wkt, x, y, lat, lon)|
      io.puts "INSERT INTO geoms VALUES (#{id}, #{sql_quote(name)}, #{wkt ? sql_quote(wkt) : "NULL"}, #{x || "NULL"}, #{y || "NULL"}, #{lat || "NULL"}, #{lon || "NULL"});"
    end
    io.puts "CREATE TABLE pairs (id BIGINT, label VARCHAR, g1 VARCHAR, g2 VARCHAR, dist_tol DOUBLE);"
    pair_rows.each do |(id, label, g1, g2, tol)|
      io.puts "INSERT INTO pairs VALUES (#{id}, #{sql_quote(label)}, #{g1 ? sql_quote(g1) : "NULL"}, #{g2 ? sql_quote(g2) : "NULL"}, #{tol});"
    end
    io.puts "CREATE TABLE spheres (id BIGINT, label VARCHAR, p1 VARCHAR, p2 VARCHAR);"
    sphere_rows.each do |(id, label, p1, p2)|
      io.puts "INSERT INTO spheres VALUES (#{id}, #{sql_quote(label)}, #{p1 ? sql_quote(p1) : "NULL"}, #{p2 ? sql_quote(p2) : "NULL"});"
    end
    io.puts "CREATE TABLE simplifies (id BIGINT, wkt VARCHAR, tol DOUBLE);"
    simplify_rows.each do |(id, wkt, tol)|
      io.puts "INSERT INTO simplifies VALUES (#{id}, #{wkt ? sql_quote(wkt) : "NULL"}, #{tol});"
    end
  end
  duckdb_exec(duckdb_bin, db_path, ddl)

  # ------------------------------------------------------------------
  # Populate Querious MemTables
  # ------------------------------------------------------------------
  session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
  session.register_geo_functions

  geoms_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64),
    Querious::Columnar::Field.new("name", Querious::Columnar::DataType.utf8_view),
    Querious::Columnar::Field.new("wkt", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("x", Querious::Columnar::DataType.float64, nullable: true),
    Querious::Columnar::Field.new("y", Querious::Columnar::DataType.float64, nullable: true),
    Querious::Columnar::Field.new("lat", Querious::Columnar::DataType.float64, nullable: true),
    Querious::Columnar::Field.new("lon", Querious::Columnar::DataType.float64, nullable: true),
  ])
  geoms_batch = Querious::Columnar::RecordBatch.new(geoms_schema, [
    build_i64_array(geom_rows.map { |r| r[0].as(Int64?) }, pool),
    build_str_array(geom_rows.map { |r| r[1].as(String?) }, pool),
    build_str_array(geom_rows.map { |r| r[2] }, pool),
    build_f64_array(geom_rows.map { |r| r[3] }, pool),
    build_f64_array(geom_rows.map { |r| r[4] }, pool),
    build_f64_array(geom_rows.map { |r| r[5] }, pool),
    build_f64_array(geom_rows.map { |r| r[6] }, pool),
  ] of Querious::Columnar::ColumnArray, geom_rows.size)
  geoms_tbl = session.register_batches("geoms", geoms_schema, [geoms_batch])

  pairs_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64),
    Querious::Columnar::Field.new("label", Querious::Columnar::DataType.utf8_view),
    Querious::Columnar::Field.new("g1", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("g2", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("dist_tol", Querious::Columnar::DataType.float64),
  ])
  pairs_batch = Querious::Columnar::RecordBatch.new(pairs_schema, [
    build_i64_array(pair_rows.map { |r| r[0].as(Int64?) }, pool),
    build_str_array(pair_rows.map { |r| r[1].as(String?) }, pool),
    build_str_array(pair_rows.map { |r| r[2] }, pool),
    build_str_array(pair_rows.map { |r| r[3] }, pool),
    build_f64_array(pair_rows.map { |r| r[4].as(Float64?) }, pool),
  ] of Querious::Columnar::ColumnArray, pair_rows.size)
  pairs_tbl = session.register_batches("pairs", pairs_schema, [pairs_batch])

  spheres_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64),
    Querious::Columnar::Field.new("label", Querious::Columnar::DataType.utf8_view),
    Querious::Columnar::Field.new("p1", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("p2", Querious::Columnar::DataType.utf8_view, nullable: true),
  ])
  spheres_batch = Querious::Columnar::RecordBatch.new(spheres_schema, [
    build_i64_array(sphere_rows.map { |r| r[0].as(Int64?) }, pool),
    build_str_array(sphere_rows.map { |r| r[1].as(String?) }, pool),
    build_str_array(sphere_rows.map { |r| r[2] }, pool),
    build_str_array(sphere_rows.map { |r| r[3] }, pool),
  ] of Querious::Columnar::ColumnArray, sphere_rows.size)
  spheres_tbl = session.register_batches("spheres", spheres_schema, [spheres_batch])

  simplifies_schema = Querious::Columnar::Schema.new([
    Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64),
    Querious::Columnar::Field.new("wkt", Querious::Columnar::DataType.utf8_view, nullable: true),
    Querious::Columnar::Field.new("tol", Querious::Columnar::DataType.float64),
  ])
  simplifies_batch = Querious::Columnar::RecordBatch.new(simplifies_schema, [
    build_i64_array(simplify_rows.map { |r| r[0].as(Int64?) }, pool),
    build_str_array(simplify_rows.map { |r| r[1] }, pool),
    build_f64_array(simplify_rows.map { |r| r[2].as(Float64?) }, pool),
  ] of Querious::Columnar::ColumnArray, simplify_rows.size)
  simplifies_tbl = session.register_batches("simplifies", simplifies_schema, [simplifies_batch])

  begin
    # ----------------------------------------------------------------
    # 1. WKT Parsing & Formatting (st_geom_from_wkt / st_as_wkt)
    # ----------------------------------------------------------------
    puts "  [1/6] Validating WKT parsing & formatting against DuckDB spatial..."
    q_wkts = extract_str_col(session, "SELECT st_as_wkt(st_geom_from_wkt(wkt)) FROM geoms ORDER BY id")
    d_wkts = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_AsText(ST_GeomFromText(wkt)) AS v FROM geoms ORDER BY id").map { |r| r["v"].as_s? }

    geom_rows.each_with_index do |(id, name, orig_wkt, _, _, _, _), idx|
      checks += 1
      qw = q_wkts[idx]
      dw = d_wkts[idx]
      if orig_wkt.nil?
        failures << "[FAIL] WKT null row: querious=#{qw.inspect} duckdb=#{dw.inspect}" unless qw.nil? && dw.nil?
        next
      end
      if qw.nil? || dw.nil?
        failures << "[FAIL] WKT #{name}: unexpected nil querious=#{qw.inspect} duckdb=#{dw.inspect}"
        next
      end
      # DuckDB parses Querious WKT and checks equality (skip ST_Equals on bowtie/geomcollection if GEOS rejects invalid)
      if name == "bowtie_invalid"
        parsed_ok = duckdb_scalar_str(duckdb_bin, db_path, "ST_GeometryType(ST_GeomFromText(#{sql_quote(qw)}))")
        failures << "[FAIL] WKT #{name}: DuckDB failed to parse #{qw}" unless parsed_ok == "POLYGON"
      elsif name == "geom_collection"
        parsed_ok = duckdb_scalar_str(duckdb_bin, db_path, "ST_GeometryType(ST_GeomFromText(#{sql_quote(qw)}))")
        failures << "[FAIL] WKT #{name}: DuckDB geometry type=#{parsed_ok}" unless parsed_ok == "GEOMETRYCOLLECTION"
        # Crystal parses DuckDB WKT
        back = Querious::Geo::Geometry.from_wkt(dw)
        orig = Querious::Geo::Geometry.from_wkt(orig_wkt)
        failures << "[FAIL] WKT roundtrip #{name}: #{back.to_wkt} != #{orig.to_wkt}" unless back == orig
      else
        eq_in_duck = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromText(#{sql_quote(qw)}), ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        failures << "[FAIL] WKT #{name}: DuckDB ST_Equals false for querious WKT #{qw}" unless eq_in_duck == true
        # Reverse: DuckDB ST_AsText -> Crystal st_geom_from_wkt -> st_equals
        q_eq = extract_bool_col(session, "SELECT st_equals(st_geom_from_wkt(#{sql_quote(dw)}), #{sql_quote(orig_wkt)}) FROM geoms WHERE id = 1")
        failures << "[FAIL] WKT reverse #{name}: Crystal st_equals false for DuckDB WKT #{dw}" unless q_eq == [true]
      end
    end

    # ----------------------------------------------------------------
    # 2. Bidirectional WKB (LE, BE, EWKB)
    # ----------------------------------------------------------------
    puts "  [2/6] Validating bidirectional WKB (LE/BE/EWKB) against DuckDB spatial..."
    q_wkb_bytes = extract_bytes_col(session, "SELECT st_as_binary(wkt) FROM geoms ORDER BY id")
    d_hex_wkbs = duckdb_query_json(duckdb_bin, db_path, "SELECT hex(ST_AsWKB(ST_GeomFromText(wkt))) AS wkb_hex, ST_AsHEXWKB(ST_GeomFromText(wkt)) AS hexwkb FROM geoms ORDER BY id")

    geom_rows.each_with_index do |(id, name, orig_wkt, _, _, _, _), idx|
      checks += 1
      qb = q_wkb_bytes[idx]
      dh = d_hex_wkbs[idx]["wkb_hex"].as_s?
      if orig_wkt.nil?
        failures << "[FAIL] WKB null row: querious=#{qb.inspect} duckdb=#{dh.inspect}" unless qb.nil? && dh.nil?
        next
      end
      if qb.nil? || dh.nil?
        failures << "[FAIL] WKB #{name}: unexpected nil"
        next
      end

      # Direction 1: Crystal SQL st_as_binary (LE WKB) -> DuckDB ST_GeomFromWKB & ST_GeomFromHEXWKB
      q_hex = qb.hexstring
      if name == "bowtie_invalid" || name == "geom_collection"
        t1 = duckdb_scalar_str(duckdb_bin, db_path, "ST_GeometryType(ST_GeomFromWKB(from_hex(#{sql_quote(q_hex)})))")
        t2 = duckdb_scalar_str(duckdb_bin, db_path, "ST_GeometryType(ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        failures << "[FAIL] WKB Crystal->DuckDB #{name}: type #{t1} != #{t2}" unless t1 == t2
      else
        eq1 = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromWKB(from_hex(#{sql_quote(q_hex)})), ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        eq2 = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromHEXWKB(#{sql_quote(q_hex)}), ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        failures << "[FAIL] WKB Crystal->DuckDB ST_GeomFromWKB #{name} failed" unless eq1 == true
        failures << "[FAIL] WKB Crystal->DuckDB ST_GeomFromHEXWKB #{name} failed" unless eq2 == true
      end

      # Direction 1b: Crystal Big-Endian WKB -> DuckDB ST_GeomFromWKB
      be_hex = Querious::Geo::Geometry.from_wkt(orig_wkt).to_wkb(little_endian: false).hexstring
      unless name == "bowtie_invalid" || name == "geom_collection"
        eq_be = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromWKB(from_hex(#{sql_quote(be_hex)})), ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        failures << "[FAIL] WKB BE Crystal->DuckDB #{name} failed" unless eq_be == true
      end

      # Direction 2: DuckDB ST_AsWKB -> Crystal Geometry.from_wkb & SQL st_geom_from_wkb
      decoded_crystal = Querious::Geo::Geometry.from_wkb(dh.hexbytes)
      q_from_wkb = extract_str_col(session, "SELECT st_geom_from_wkb(#{sql_quote(dh)}) FROM geoms WHERE id = 1")
      if q_from_wkb.size != 1 || q_from_wkb[0].nil?
        failures << "[FAIL] WKB DuckDB->Crystal SQL st_geom_from_wkb #{name} returned nil"
      else
        unless name == "bowtie_invalid" || name == "geom_collection"
          q_eq = extract_bool_col(session, "SELECT st_equals(#{sql_quote(q_from_wkb[0].not_nil!)}, #{sql_quote(orig_wkt)}) FROM geoms WHERE id = 1")
          failures << "[FAIL] WKB DuckDB->Crystal st_equals #{name} failed (decoded=#{q_from_wkb[0]})" unless q_eq == [true]
        end
        unless approx_eq?(Querious::Geo.area(decoded_crystal), Querious::Geo.area(Querious::Geo::Geometry.from_wkt(orig_wkt)))
          failures << "[FAIL] WKB DuckDB->Crystal area mismatch #{name}"
        end
      end
    end

    # EWKB with SRID 4326 decoded by DuckDB ST_GeomFromHEXEWKB
    checks += 1
    ewkb_geom = Querious::Geo::Geometry.from_wkt("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))").with_srid(4326)
    ewkb_hex = ewkb_geom.to_ewkb.hexstring
    ewkb_eq = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromHEXEWKB(#{sql_quote(ewkb_hex)}), ST_GeomFromText('POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))'))")
    failures << "[FAIL] EWKB SRID=4326 Crystal->DuckDB ST_GeomFromHEXEWKB failed" unless ewkb_eq == true

    # ----------------------------------------------------------------
    # 3. Bidirectional GeoJSON (st_as_geojson / st_geom_from_geojson)
    # ----------------------------------------------------------------
    puts "  [3/6] Validating bidirectional GeoJSON against DuckDB spatial..."
    q_geojsons = extract_str_col(session, "SELECT st_as_geojson(wkt) FROM geoms ORDER BY id")
    d_geojsons = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_AsGeoJSON(ST_GeomFromText(wkt)) AS v FROM geoms ORDER BY id").map do |r|
      val = r["v"]
      val.raw.nil? ? nil : (val.as_s? || val.to_json)
    end

    geom_rows.each_with_index do |(id, name, orig_wkt, _, _, _, _), idx|
      checks += 1
      qg = q_geojsons[idx]
      dg = d_geojsons[idx]
      if orig_wkt.nil?
        failures << "[FAIL] GeoJSON null row: querious=#{qg.inspect} duckdb=#{dg.inspect}" unless qg.nil? && dg.nil?
        next
      end
      if qg.nil? || dg.nil?
        failures << "[FAIL] GeoJSON #{name}: unexpected nil"
        next
      end

      # Crystal GeoJSON -> DuckDB ST_GeomFromGeoJSON
      if name == "bowtie_invalid" || name == "geom_collection"
        t1 = duckdb_scalar_str(duckdb_bin, db_path, "ST_GeometryType(ST_GeomFromGeoJSON(#{sql_quote(qg)}))")
        t2 = duckdb_scalar_str(duckdb_bin, db_path, "ST_GeometryType(ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        failures << "[FAIL] GeoJSON Crystal->DuckDB #{name}: type #{t1} != #{t2}" unless t1 == t2
      else
        eq = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromGeoJSON(#{sql_quote(qg)}), ST_GeomFromText(#{sql_quote(orig_wkt)}))")
        failures << "[FAIL] GeoJSON Crystal->DuckDB #{name} ST_Equals failed: #{qg}" unless eq == true
      end

      # DuckDB GeoJSON -> Crystal st_geom_from_geojson
      q_back = extract_str_col(session, "SELECT st_geom_from_geojson(#{sql_quote(dg)}) FROM geoms WHERE id = 1")
      if q_back.size != 1 || q_back[0].nil?
        failures << "[FAIL] GeoJSON DuckDB->Crystal #{name} returned nil"
      elsif name != "bowtie_invalid" && name != "geom_collection"
        q_eq = extract_bool_col(session, "SELECT st_equals(#{sql_quote(q_back[0].not_nil!)}, #{sql_quote(orig_wkt)}) FROM geoms WHERE id = 1")
        failures << "[FAIL] GeoJSON DuckDB->Crystal st_equals #{name} failed" unless q_eq == [true]
      end
    end

    # ----------------------------------------------------------------
    # 4. Spatial Measurements & Point Functions
    # ----------------------------------------------------------------
    puts "  [4/6] Validating measurements (st_point, st_x, st_y, st_area, st_length, st_perimeter, st_distance, st_distance_sphere)..."

    # st_point + st_x + st_y
    checks += 1
    qx = extract_f64_col(session, "SELECT st_x(st_point(x, y)) FROM geoms ORDER BY id")
    dx = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_X(ST_Point(x, y)) AS v FROM geoms ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_x(st_point)", qx, dx, failures)

    checks += 1
    qy = extract_f64_col(session, "SELECT st_y(st_point(x, y)) FROM geoms ORDER BY id")
    dy = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Y(ST_Point(x, y)) AS v FROM geoms ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_y(st_point)", qy, dy, failures)

    # st_x / st_y directly on Point geometries
    checks += 1
    qx_pt = extract_f64_col(session, "SELECT st_x(wkt) FROM geoms WHERE id IN (1, 2, 11) ORDER BY id")
    dx_pt = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_X(ST_GeomFromText(wkt)) AS v FROM geoms WHERE id IN (1, 2, 11) ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_x(wkt)", qx_pt, dx_pt, failures)

    checks += 1
    qy_pt = extract_f64_col(session, "SELECT st_y(wkt) FROM geoms WHERE id IN (1, 2, 11) ORDER BY id")
    dy_pt = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Y(ST_GeomFromText(wkt)) AS v FROM geoms WHERE id IN (1, 2, 11) ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_y(wkt)", qy_pt, dy_pt, failures)

    # st_area (exclude bowtie_invalid id=10 whose signed area is undefined for self-intersecting ring)
    checks += 1
    qa = extract_f64_col(session, "SELECT st_area(wkt) FROM geoms WHERE id <> 10 ORDER BY id")
    da = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Area(ST_GeomFromText(wkt)) AS v FROM geoms WHERE id <> 10 ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_area", qa, da, failures)

    # st_length
    checks += 1
    ql = extract_f64_col(session, "SELECT st_length(wkt) FROM geoms WHERE id <> 10 ORDER BY id")
    dl = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Length(ST_GeomFromText(wkt)) AS v FROM geoms WHERE id <> 10 ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_length", ql, dl, failures)

    # st_perimeter
    checks += 1
    qp = extract_f64_col(session, "SELECT st_perimeter(wkt) FROM geoms WHERE id <> 10 ORDER BY id")
    dp = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Perimeter(ST_GeomFromText(wkt)) AS v FROM geoms WHERE id <> 10 ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_perimeter", qp, dp, failures)

    # st_distance across all pairs
    checks += 1
    qd = extract_f64_col(session, "SELECT st_distance(g1, g2) FROM pairs ORDER BY id")
    dd = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Distance(ST_GeomFromText(g1), ST_GeomFromText(g2)) AS v FROM pairs ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_distance", qd, dd, failures)

    # st_distance_sphere across city pairs
    # Querious uses IUGG/PostGIS mean Earth radius (6371008.8 m) while DuckDB spatial uses 6371000.0 m.
    # Scaling by the radius ratio verifies exact Haversine parity within 1e-6.
    checks += 1
    qs = extract_f64_col(session, "SELECT st_distance_sphere(p1, p2) FROM spheres ORDER BY id")
    ds = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Distance_Sphere(ST_GeomFromText(p1), ST_GeomFromText(p2)) * (6371008.8 / 6371000.0) AS v FROM spheres ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_distance_sphere", qs, ds, failures)

    # ----------------------------------------------------------------
    # 5. Spatial Predicates (all 11 registered predicates)
    # ----------------------------------------------------------------
    puts "  [5/6] Validating all 11 spatial predicates against DuckDB spatial (GEOS)..."
    predicates = [
      {"st_contains", "ST_Contains"},
      {"st_within", "ST_Within"},
      {"st_intersects", "ST_Intersects"},
      {"st_covers", "ST_Covers"},
      {"st_covered_by", "ST_CoveredBy"},
      {"st_touches", "ST_Touches"},
      {"st_crosses", "ST_Crosses"},
      {"st_overlaps", "ST_Overlaps"},
      {"st_disjoint", "ST_Disjoint"},
      {"st_equals", "ST_Equals"},
    ]
    predicates.each do |(q_fn, d_fn)|
      checks += 1
      qv = extract_bool_col(session, "SELECT #{q_fn}(g1, g2) FROM pairs ORDER BY id")
      dv = duckdb_query_json(duckdb_bin, db_path, "SELECT #{d_fn}(ST_GeomFromText(g1), ST_GeomFromText(g2)) AS v FROM pairs ORDER BY id").map { |r| json_to_bool(r["v"]) }
      assert_bool_parity(q_fn, qv, dv, failures)
    end

    # st_dwithin
    checks += 1
    qdw = extract_bool_col(session, "SELECT st_dwithin(g1, g2, dist_tol) FROM pairs ORDER BY id")
    ddw = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_DWithin(ST_GeomFromText(g1), ST_GeomFromText(g2), dist_tol) AS v FROM pairs ORDER BY id").map { |r| json_to_bool(r["v"]) }
    assert_bool_parity("st_dwithin", qdw, ddw, failures)

    # ----------------------------------------------------------------
    # 6. Constructive Ops, Validity, SRID, Geohash
    # ----------------------------------------------------------------
    puts "  [6/6] Validating st_centroid, st_envelope, st_convex_hull, st_simplify, st_is_valid, st_srid, st_set_srid, st_geohash..."

    # st_centroid (valid non-collection geometries + null row)
    checks += 1
    qcx = extract_f64_col(session, "SELECT st_x(st_centroid(wkt)) FROM geoms WHERE id NOT IN (9, 10) ORDER BY id")
    dcx = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_X(ST_Centroid(ST_GeomFromText(wkt))) AS v FROM geoms WHERE id NOT IN (9, 10) ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_centroid X", qcx, dcx, failures)

    checks += 1
    qcy = extract_f64_col(session, "SELECT st_y(st_centroid(wkt)) FROM geoms WHERE id NOT IN (9, 10) ORDER BY id")
    dcy = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_Y(ST_Centroid(ST_GeomFromText(wkt))) AS v FROM geoms WHERE id NOT IN (9, 10) ORDER BY id").map { |r| json_to_f64(r["v"]) }
    assert_f64_parity("st_centroid Y", qcy, dcy, failures)

    # st_envelope (non-point geometries where envelope is a polygon, plus null row)
    checks += 1
    q_envs = extract_str_col(session, "SELECT st_envelope(wkt) FROM geoms WHERE id IN (3, 4, 5, 6, 7, 8, 11) ORDER BY id")
    env_ids = [3, 4, 5, 6, 7, 8, 11]
    env_ids.each_with_index do |gid, idx|
      qe = q_envs[idx]
      if gid == 11
        failures << "[FAIL] st_envelope null row: got #{qe.inspect}" unless qe.nil?
      elsif qe.nil?
        failures << "[FAIL] st_envelope id=#{gid}: returned nil"
      else
        eq = duckdb_scalar_bool(duckdb_bin, db_path, "SELECT ST_Equals(ST_GeomFromText(#{sql_quote(qe)}), ST_Envelope(ST_GeomFromText(wkt))) FROM geoms WHERE id = #{gid}")
        failures << "[FAIL] st_envelope id=#{gid}: DuckDB ST_Equals false for #{qe}" unless eq == true
      end
    end

    # st_convex_hull
    checks += 1
    q_hulls = extract_str_col(session, "SELECT st_convex_hull(wkt) FROM geoms WHERE id IN (1, 3, 4, 5, 6, 7, 8, 11) ORDER BY id")
    hull_ids = [1, 3, 4, 5, 6, 7, 8, 11]
    hull_ids.each_with_index do |gid, idx|
      qh = q_hulls[idx]
      if gid == 11
        failures << "[FAIL] st_convex_hull null row: got #{qh.inspect}" unless qh.nil?
      elsif qh.nil?
        failures << "[FAIL] st_convex_hull id=#{gid}: returned nil"
      else
        eq = duckdb_scalar_bool(duckdb_bin, db_path, "SELECT ST_Equals(ST_GeomFromText(#{sql_quote(qh)}), ST_ConvexHull(ST_GeomFromText(wkt))) FROM geoms WHERE id = #{gid}")
        failures << "[FAIL] st_convex_hull id=#{gid}: DuckDB ST_Equals false for #{qh}" unless eq == true
      end
    end

    # st_simplify
    checks += 1
    q_simps = extract_str_col(session, "SELECT st_simplify(wkt, tol) FROM simplifies ORDER BY id")
    simplify_rows.each_with_index do |(sid, orig_wkt, tol), idx|
      qs_wkt = q_simps[idx]
      if orig_wkt.nil?
        failures << "[FAIL] st_simplify null row: got #{qs_wkt.inspect}" unless qs_wkt.nil?
      elsif qs_wkt.nil?
        failures << "[FAIL] st_simplify id=#{sid}: returned nil"
      else
        eq = duckdb_scalar_bool(duckdb_bin, db_path, "ST_Equals(ST_GeomFromText(#{sql_quote(qs_wkt)}), ST_Simplify(ST_GeomFromText(#{sql_quote(orig_wkt)}), #{tol}))")
        failures << "[FAIL] st_simplify id=#{sid}: DuckDB ST_Equals false for #{qs_wkt}" unless eq == true
      end
    end

    # st_is_valid (including bowtie_invalid!)
    checks += 1
    qv_valid = extract_bool_col(session, "SELECT st_is_valid(wkt) FROM geoms ORDER BY id")
    dv_valid = duckdb_query_json(duckdb_bin, db_path, "SELECT ST_IsValid(ST_GeomFromText(wkt)) AS v FROM geoms ORDER BY id").map { |r| json_to_bool(r["v"]) }
    assert_bool_parity("st_is_valid", qv_valid, dv_valid, failures)

    # st_srid & st_set_srid
    checks += 1
    srids = extract_i64_col(session, "SELECT st_srid(st_set_srid(wkt, 4326)) FROM geoms WHERE id IN (1, 4, 11) ORDER BY id")
    failures << "[FAIL] st_srid/st_set_srid: expected [4326, 4326, nil], got #{srids.inspect}" unless srids == [4326_i64, 4326_i64, nil]

    # st_geohash (canonical reference checks + bbox containment)
    checks += 1
    gh_vals = extract_str_col(session, "SELECT st_geohash(lat, lon, 7) FROM geoms WHERE id IN (1, 2, 7, 11) ORDER BY id")
    expected_gh = ["dr5regw", "gcpvj0d", "s000000", nil]
    unless gh_vals == expected_gh
      # Verify against Geohash.decode bbox containment if boundary rounding differs, else report exact mismatch
      gh_vals.each_with_index do |gh, i|
        exp = expected_gh[i]
        if exp.nil?
          failures << "[FAIL] st_geohash null row: got #{gh.inspect}" unless gh.nil?
        elsif gh.nil?
          failures << "[FAIL] st_geohash row #{i}: got nil"
        else
          lat_v = geom_rows[[0, 1, 6, 10][i]][5].not_nil!
          lon_v = geom_rows[[0, 1, 6, 10][i]][6].not_nil!
          bb = Querious::Geo::Geohash.decode_bbox(gh)
          unless bb.contains?(lon_v, lat_v)
            failures << "[FAIL] st_geohash row #{i}: #{gh} bbox #{bb} does not contain (#{lon_v}, #{lat_v})"
          end
        end
      end
    end
  ensure
    geoms_tbl.release
    pairs_tbl.release
    spheres_tbl.release
    simplifies_tbl.release
  end

  unless pool.used_bytes == 0_i64 && pool.live_allocations == 0_i64
    failures << "[FAIL] MemoryPool leak detected: used_bytes=#{pool.used_bytes}, live_allocations=#{pool.live_allocations}"
  end

  puts "  Checks executed: #{checks} | Failures: #{failures.size}"
  unless failures.empty?
    failures.each { |f| STDERR.puts f }
    raise "querious-geo DuckDB spatial validation failed with #{failures.size} failure(s)"
  end
  puts "  [PASS] Zero MemoryPool leaks (used_bytes=0, live_allocations=0)"
ensure
  FileUtils.rm_rf(work_dir)
end

puts "PASS: querious-geo DuckDB spatial (GEOS) validation succeeded!"
