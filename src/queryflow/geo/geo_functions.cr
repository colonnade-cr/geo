require "queryflow-engine"
require "./geometry"
require "./wkb"
require "./geohash"

module QueryFlow
  module Geo
    # Lightweight single-entry WKT/EWKT parse cache so constant SQL geometry literals
    # (e.g. a geofence `POLYGON((...))`) are parsed once per RecordBatch.
    private struct WktCache
      @last_wkt : String?
      @last_geom : Geometry?
      @has_last : Bool

      # Initializes an empty single-entry WKT/EWKT parse cache.
      def initialize
        @last_wkt = nil
        @last_geom = nil
        @has_last = false
      end

      # Parses `wkt` into a `Geometry`, returning the cached result when `wkt` matches the previous input,
      # or `nil` if parsing fails.
      def parse(wkt : String) : Geometry?
        if @has_last && @last_wkt == wkt
          return @last_geom
        end
        geom = begin
          Geometry.from_wkt(wkt)
        rescue ArgumentError | ::Geo::Error
          nil
        end
        @last_wkt = wkt
        @last_geom = geom
        @has_last = true
        geom
      end
    end

    # ------------------------------------------------------------------
    # Column Element Helpers (handles dense arrays and ConstantArray)
    # ------------------------------------------------------------------

    # Reads a nullable UTF-8 string from `arr` at `row`, unwrapping `Arrow::ConstantArray` if needed.
    private def self.read_string(arr : Arrow::ColumnArray, row : Int32) : String?
      if arr.is_a?(Arrow::ConstantArray)
        return read_string(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Arrow::Utf8ViewArray
        String.new(arr.raw_bytes(row))
      else
        raise TypeError.new("Expected Utf8ViewArray, got #{arr.data_type}")
      end
    end

    # Reads a nullable raw byte slice from a `Utf8ViewArray` at `row`, unwrapping `Arrow::ConstantArray`.
    private def self.read_raw_bytes(arr : Arrow::ColumnArray, row : Int32) : Bytes?
      if arr.is_a?(Arrow::ConstantArray)
        return read_raw_bytes(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Arrow::Utf8ViewArray
        arr.raw_bytes(row)
      else
        raise TypeError.new("Expected Utf8ViewArray, got #{arr.data_type}")
      end
    end

    # Reads a nullable numeric value as `Float64` from `arr` at `row`, unwrapping `Arrow::ConstantArray`.
    private def self.read_float64(arr : Arrow::ColumnArray, row : Int32) : Float64?
      if arr.is_a?(Arrow::ConstantArray)
        return read_float64(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Arrow::Float64Array then arr.raw_value(row)
      when Arrow::Float32Array then arr.raw_value(row).to_f64
      when Arrow::Int64Array   then arr.raw_value(row).to_f64
      when Arrow::Int32Array   then arr.raw_value(row).to_f64
      when Arrow::Int16Array   then arr.raw_value(row).to_f64
      when Arrow::Int8Array    then arr.raw_value(row).to_f64
      when Arrow::UInt64Array  then arr.raw_value(row).to_f64
      when Arrow::UInt32Array  then arr.raw_value(row).to_f64
      when Arrow::UInt16Array  then arr.raw_value(row).to_f64
      when Arrow::UInt8Array   then arr.raw_value(row).to_f64
      else
        raise TypeError.new("Expected numeric array, got #{arr.data_type}")
      end
    end

    # Reads a nullable integer value as `Int64` from `arr` at `row`, unwrapping `Arrow::ConstantArray`.
    private def self.read_int64(arr : Arrow::ColumnArray, row : Int32) : Int64?
      if arr.is_a?(Arrow::ConstantArray)
        return read_int64(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Arrow::Int64Array  then arr.raw_value(row)
      when Arrow::Int32Array  then arr.raw_value(row).to_i64
      when Arrow::Int16Array  then arr.raw_value(row).to_i64
      when Arrow::Int8Array   then arr.raw_value(row).to_i64
      when Arrow::UInt64Array then arr.raw_value(row).to_i64
      when Arrow::UInt32Array then arr.raw_value(row).to_i64
      when Arrow::UInt16Array then arr.raw_value(row).to_i64
      when Arrow::UInt8Array  then arr.raw_value(row).to_i64
      else
        raise TypeError.new("Expected integer array, got #{arr.data_type}")
      end
    end

    # Decodes WKB from either raw WKB bytes or a hex-encoded WKB string (`0101...` / `0x0101...`).
    private def self.decode_wkb_input(bytes : Bytes) : Geometry?
      return nil if bytes.empty?
      if bytes.size >= 5 && (bytes[0] == 0_u8 || bytes[0] == 1_u8)
        return Geometry.from_wkb(bytes)
      end
      str = String.new(bytes).strip
      if str.starts_with?("0x") || str.starts_with?("0X") || str.starts_with?("\\x")
        str = str[2..]
      end
      return nil if str.empty? || str.bytesize.odd?
      raw = str.hexbytes?
      return nil unless raw
      Geometry.from_wkb(raw)
    rescue ArgumentError | ::Geo::Error
      nil
    end

    # Helper to construct a nullable `BooleanArray` with deterministic pool cleanup on error.
    private def self.build_boolean_array(
      len : Int32,
      pool : Arrow::MemoryPool,
      &block : Int32 -> Bool?
    ) : Arrow::BooleanArray
      words = Arrow::ValidityBitmap.words_for_bits(len)
      val_buf = Arrow::AlignedBuffer.allocate(words * 8, pool: pool, zero: true)
      val_ptr = val_buf.data_ptr
      vb = Arrow::ValidityBitmapBuilder.new(len, pool: pool)
      begin
        len.times do |i|
          res = yield i
          if res.nil?
            vb.append(false)
          else
            val_ptr[i >> 3] |= (1_u8 << (i & 7)) if res
            vb.append(true)
          end
        end
        Arrow::BooleanArray.new(Arrow::ValidityBitmap.new(val_buf, 0, len), vb.finish, len)
      rescue ex
        val_buf.release
        vb.release
        raise ex
      end
    end

    # Registers a two-argument boolean spatial predicate UDF named `name` on `session`.
    private def self.register_binary_predicate(
      session : Session,
      name : String,
      &op : Geometry, Geometry -> Bool
    ) : Nil
      session.register_udf(name, Arrow::DataType.boolean) do |args, pool|
        raise ArgumentError.new("#{name} expects 2 arguments (geom1, geom2)") unless args.size == 2
        len = args[0].length
        cache1 = WktCache.new
        cache2 = WktCache.new
        build_boolean_array(len, pool) do |i|
          w1 = read_string(args[0], i)
          w2 = read_string(args[1], i)
          next nil if w1.nil? || w2.nil?
          g1 = cache1.parse(w1)
          g2 = cache2.parse(w2)
          next nil unless g1 && g2
          op.call(g1, g2)
        end
      end
    end

    # Registers a single-argument `Float64` spatial measure UDF named `name` on `session`.
    private def self.register_unary_measure(
      session : Session,
      name : String,
      &op : Geometry -> Float64
    ) : Nil
      session.register_udf(name, Arrow::DataType.float64) do |args, pool|
        raise ArgumentError.new("#{name} expects 1 argument (geom)") unless args.size == 1
        len = args[0].length
        builder = Arrow::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              val = op.call(geom)
              val.nan? ? builder.append_null : builder.append(val)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end
    end

    # Registers a single-argument constructive geometry UDF named `name` returning EWKT on `session`.
    private def self.register_unary_geom_op(
      session : Session,
      name : String,
      &op : Geometry -> Geometry
    ) : Nil
      session.register_udf(name, Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("#{name} expects 1 argument (geom)") unless args.size == 1
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              builder.append(op.call(geom).to_ewkt)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end
    end

    # Registers all 27 vectorized geospatial SQL `ST_*` scalar functions onto `session`:
    #
    # - **Constructors & accessors:** `st_point(x, y)`, `st_x(wkt)`, `st_y(wkt)`,
    #   `st_srid(geom)`, `st_set_srid(geom, srid)`, `st_is_valid(geom)`
    # - **Codecs & Geohash:** `st_geom_from_wkt(wkt[, srid])`,
    #   `st_geom_from_wkb(wkb[, srid])`, `st_geom_from_geojson(geojson)`,
    #   `st_as_wkt(geom)`, `st_as_binary(geom)`, `st_as_geojson(geom)`,
    #   `st_geohash(lat, lon[, precision])`
    # - **Spatial predicates:** `st_contains`, `st_within`, `st_intersects`,
    #   `st_covers`, `st_covered_by`, `st_touches`, `st_crosses`, `st_overlaps`,
    #   `st_disjoint`, `st_equals`, `st_dwithin(g1, g2, dist)`
    # - **Measures & constructive ops:** `st_distance`, `st_distance_sphere`,
    #   `st_area`, `st_length`, `st_perimeter`, `st_centroid`, `st_envelope`,
    #   `st_convex_hull`, `st_simplify(geom, tolerance)`
    #
    # ```
    # session = QueryFlow::Session.new
    # QueryFlow::Geo.register_all(session)
    # batches = session.collect(
    #   session.sql("SELECT st_contains('POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))', st_point(5, 5))")
    # )
    # batches.each(&.release)
    # ```
    def self.register_all(session : Session) : Nil
      # st_point(x, y) -> WKT "POINT(x y)"
      session.register_udf("st_point", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_point expects 2 arguments (x, y)") unless args.size == 2
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        begin
          len.times do |i|
            x = read_float64(args[0], i)
            y = read_float64(args[1], i)
            if x.nil? || y.nil?
              builder.append_null
            else
              builder.append(Point.new(x, y).to_wkt)
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_x(wkt) -> Float64
      session.register_udf("st_x", Arrow::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_x expects 1 argument (wkt)") unless args.size == 1
        len = args[0].length
        builder = Arrow::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom.is_a?(Point) && !geom.empty?
              builder.append(geom.x)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_y(wkt) -> Float64
      session.register_udf("st_y", Arrow::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_y expects 1 argument (wkt)") unless args.size == 1
        len = args[0].length
        builder = Arrow::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom.is_a?(Point) && !geom.empty?
              builder.append(geom.y)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_distance(wkt1, wkt2) -> Float64 (planar Euclidean)
      session.register_udf("st_distance", Arrow::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_distance expects 2 arguments (wkt1, wkt2)") unless args.size == 2
        len = args[0].length
        builder = Arrow::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache1 = WktCache.new
        cache2 = WktCache.new
        begin
          len.times do |i|
            w1 = read_string(args[0], i)
            w2 = read_string(args[1], i)
            if w1.nil? || w2.nil?
              builder.append_null
              next
            end
            g1 = cache1.parse(w1)
            g2 = cache2.parse(w2)
            if g1 && g2
              d = Geo.distance(g1, g2)
              d.nan? ? builder.append_null : builder.append(d)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_distance_sphere(wkt1, wkt2) -> Float64 (Haversine meters)
      session.register_udf("st_distance_sphere", Arrow::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_distance_sphere expects 2 arguments (wkt1, wkt2)") unless args.size == 2
        len = args[0].length
        builder = Arrow::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache1 = WktCache.new
        cache2 = WktCache.new
        begin
          len.times do |i|
            w1 = read_string(args[0], i)
            w2 = read_string(args[1], i)
            if w1.nil? || w2.nil?
              builder.append_null
              next
            end
            g1 = cache1.parse(w1)
            g2 = cache2.parse(w2)
            if g1.is_a?(Point) && g2.is_a?(Point) && !g1.empty? && !g2.empty?
              builder.append(Geo.distance_sphere(g1, g2))
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # Binary OGC spatial predicates
      register_binary_predicate(session, "st_contains") { |g1, g2| Geo.contains?(g1, g2) }
      register_binary_predicate(session, "st_within") { |g1, g2| Geo.within?(g1, g2) }
      register_binary_predicate(session, "st_intersects") { |g1, g2| Geo.intersects?(g1, g2) }
      register_binary_predicate(session, "st_covers") { |g1, g2| Geo.covers?(g1, g2) }
      register_binary_predicate(session, "st_covered_by") { |g1, g2| Geo.covered_by?(g1, g2) }
      register_binary_predicate(session, "st_touches") { |g1, g2| Geo.touches?(g1, g2) }
      register_binary_predicate(session, "st_crosses") { |g1, g2| Geo.crosses?(g1, g2) }
      register_binary_predicate(session, "st_overlaps") { |g1, g2| Geo.overlaps?(g1, g2) }
      register_binary_predicate(session, "st_disjoint") { |g1, g2| Geo.disjoint?(g1, g2) }
      register_binary_predicate(session, "st_equals") { |g1, g2| Geo.equals?(g1, g2) }

      # st_dwithin(geom1, geom2, dist) -> Boolean
      session.register_udf("st_dwithin", Arrow::DataType.boolean) do |args, pool|
        raise ArgumentError.new("st_dwithin expects 3 arguments (geom1, geom2, dist)") unless args.size == 3
        len = args[0].length
        cache1 = WktCache.new
        cache2 = WktCache.new
        build_boolean_array(len, pool) do |i|
          w1 = read_string(args[0], i)
          w2 = read_string(args[1], i)
          d = read_float64(args[2], i)
          next nil if w1.nil? || w2.nil? || d.nil?
          g1 = cache1.parse(w1)
          g2 = cache2.parse(w2)
          next nil unless g1 && g2
          Geo.dwithin?(g1, g2, d)
        end
      end

      # Unary measures
      register_unary_measure(session, "st_area") { |g| Geo.area(g) }
      register_unary_measure(session, "st_length") { |g| Geo.length(g) }
      register_unary_measure(session, "st_perimeter") { |g| Geo.perimeter(g) }

      # Constructive ops
      register_unary_geom_op(session, "st_centroid") { |g| Geo.centroid(g) }
      register_unary_geom_op(session, "st_envelope") { |g| Geo.envelope(g) }
      register_unary_geom_op(session, "st_convex_hull") { |g| Geo.convex_hull(g) }

      # st_simplify(geom, tolerance) -> Utf8View (WKT/EWKT)
      session.register_udf("st_simplify", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_simplify expects 2 arguments (geom, tolerance)") unless args.size == 2
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            tol = read_float64(args[1], i)
            if wkt.nil? || tol.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              builder.append(Geo.simplify(geom, tol).to_ewkt)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_is_valid(geom) -> Boolean
      session.register_udf("st_is_valid", Arrow::DataType.boolean) do |args, pool|
        raise ArgumentError.new("st_is_valid expects 1 argument (geom)") unless args.size == 1
        len = args[0].length
        cache = WktCache.new
        build_boolean_array(len, pool) do |i|
          wkt = read_string(args[0], i)
          next nil if wkt.nil?
          geom = cache.parse(wkt)
          next nil unless geom
          Geo.is_valid?(geom)
        end
      end

      # st_srid(geom) -> Int64
      session.register_udf("st_srid", Arrow::DataType.int64) do |args, pool|
        raise ArgumentError.new("st_srid expects 1 argument (geom)") unless args.size == 1
        len = args[0].length
        builder = Arrow::PrimitiveArrayBuilder(Int64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              builder.append(geom.srid.to_i64)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_set_srid(geom, srid) -> Utf8View (EWKT)
      session.register_udf("st_set_srid", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_set_srid expects 2 arguments (geom, srid)") unless args.size == 2
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            srid = read_int64(args[1], i)
            if wkt.nil? || srid.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              # Copy SRID without mutating cached geometry
              srid_i32 = srid.to_i32
              ewkt_str = srid_i32 != 0 ? "SRID=#{srid_i32};#{geom.to_wkt}" : geom.to_wkt
              builder.append(ewkt_str)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_geom_from_wkt(wkt[, srid]) -> Utf8View (canonical WKT/EWKT)
      session.register_udf("st_geom_from_wkt", Arrow::DataType.utf8_view) do |args, pool|
        unless args.size == 1 || args.size == 2
          raise ArgumentError.new("st_geom_from_wkt expects 1 or 2 arguments (wkt[, srid])")
        end
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            unless geom
              builder.append_null
              next
            end
            if args.size == 2
              srid = read_int64(args[1], i)
              if srid.nil?
                builder.append_null
              else
                srid_i32 = srid.to_i32
                builder.append(srid_i32 != 0 ? "SRID=#{srid_i32};#{geom.to_wkt}" : geom.to_wkt)
              end
            else
              builder.append(geom.to_ewkt)
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_geom_from_wkb(wkb_bytes_or_hex[, srid]) -> Utf8View (canonical WKT/EWKT)
      session.register_udf("st_geom_from_wkb", Arrow::DataType.utf8_view) do |args, pool|
        unless args.size == 1 || args.size == 2
          raise ArgumentError.new("st_geom_from_wkb expects 1 or 2 arguments (wkb[, srid])")
        end
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        begin
          len.times do |i|
            raw = read_raw_bytes(args[0], i)
            if raw.nil?
              builder.append_null
              next
            end
            geom = decode_wkb_input(raw)
            unless geom
              builder.append_null
              next
            end
            if args.size == 2
              srid = read_int64(args[1], i)
              if srid.nil?
                builder.append_null
              else
                geom.srid = srid.to_i32
                builder.append(geom.to_ewkt)
              end
            else
              builder.append(geom.to_ewkt)
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_geom_from_geojson(geojson) -> Utf8View (canonical WKT)
      session.register_udf("st_geom_from_geojson", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_geom_from_geojson expects 1 argument (geojson)") unless args.size == 1
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        begin
          len.times do |i|
            gj = read_string(args[0], i)
            if gj.nil?
              builder.append_null
              next
            end
            geom = begin
              Geometry.from_geojson(gj)
            rescue ArgumentError | ::Geo::Error
              nil
            end
            if geom
              builder.append(geom.to_wkt)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_as_wkt(geom) -> Utf8View (canonical OGC WKT without SRID prefix)
      session.register_udf("st_as_wkt", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_as_wkt expects 1 argument (geom)") unless args.size == 1
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              builder.append(geom.to_wkt)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_as_binary(geom) -> Utf8View (raw OGC WKB bytes)
      session.register_udf("st_as_binary", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_as_binary expects 1 argument (geom)") unless args.size == 1
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              builder.append_bytes(geom.to_wkb)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_geohash(lat, lon[, precision]) -> Utf8View
      session.register_udf("st_geohash", Arrow::DataType.utf8_view) do |args, pool|
        unless args.size == 2 || args.size == 3
          raise ArgumentError.new("st_geohash expects 2 or 3 arguments (lat, lon[, precision])")
        end
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        begin
          len.times do |i|
            lat = read_float64(args[0], i)
            lon = read_float64(args[1], i)
            prec = args.size == 3 ? read_int64(args[2], i) : 9_i64
            if lat.nil? || lon.nil? || prec.nil? || prec < 1 || lat.nan? || lon.nan? || lat < -90.0 || lat > 90.0 || lon < -180.0 || lon > 180.0
              builder.append_null
            else
              builder.append(Geohash.encode(lat, lon, prec.to_i32))
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end

      # st_as_geojson(wkt) -> Utf8View
      session.register_udf("st_as_geojson", Arrow::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_as_geojson expects 1 argument (wkt)") unless args.size == 1
        len = args[0].length
        builder = Arrow::Utf8ViewArrayBuilder.new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom
              builder.append(geom.to_geojson)
            else
              builder.append_null
            end
          end
          builder.finish
        rescue ex
          builder.release
          raise ex
        end
      end
    end
  end
end
