require "querious-engine"
require "./geometry"
require "./geohash"

module Querious
  module Geo
    # Lightweight single-entry WKT parse cache so constant SQL geometry literals
    # (e.g. a geofence `POLYGON((...))`) are parsed once per RecordBatch.
    private struct WktCache
      @last_wkt : String?
      @last_geom : Geometry?
      @has_last : Bool

      def initialize
        @last_wkt = nil
        @last_geom = nil
        @has_last = false
      end

      def parse(wkt : String) : Geometry?
        if @has_last && @last_wkt == wkt
          return @last_geom
        end
        geom = begin
          Geometry.from_wkt(wkt)
        rescue ArgumentError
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
    private def self.read_string(arr : Columnar::ColumnArray, row : Int32) : String?
      if arr.is_a?(Columnar::ConstantArray)
        return read_string(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Columnar::Utf8ViewArray
        String.new(arr.raw_bytes(row))
      else
        raise TypeError.new("Expected Utf8ViewArray, got #{arr.data_type}")
      end
    end

    private def self.read_float64(arr : Columnar::ColumnArray, row : Int32) : Float64?
      if arr.is_a?(Columnar::ConstantArray)
        return read_float64(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Columnar::Float64Array then arr.raw_value(row)
      when Columnar::Float32Array then arr.raw_value(row).to_f64
      when Columnar::Int64Array   then arr.raw_value(row).to_f64
      when Columnar::Int32Array   then arr.raw_value(row).to_f64
      when Columnar::Int16Array   then arr.raw_value(row).to_f64
      when Columnar::Int8Array    then arr.raw_value(row).to_f64
      when Columnar::UInt64Array  then arr.raw_value(row).to_f64
      when Columnar::UInt32Array  then arr.raw_value(row).to_f64
      when Columnar::UInt16Array  then arr.raw_value(row).to_f64
      when Columnar::UInt8Array   then arr.raw_value(row).to_f64
      else
        raise TypeError.new("Expected numeric array, got #{arr.data_type}")
      end
    end

    private def self.read_int64(arr : Columnar::ColumnArray, row : Int32) : Int64?
      if arr.is_a?(Columnar::ConstantArray)
        return read_int64(arr.value, 0)
      end
      return nil if arr.null?(row)
      case arr
      when Columnar::Int64Array  then arr.raw_value(row)
      when Columnar::Int32Array  then arr.raw_value(row).to_i64
      when Columnar::Int16Array  then arr.raw_value(row).to_i64
      when Columnar::Int8Array   then arr.raw_value(row).to_i64
      when Columnar::UInt64Array then arr.raw_value(row).to_i64
      when Columnar::UInt32Array then arr.raw_value(row).to_i64
      when Columnar::UInt16Array then arr.raw_value(row).to_i64
      when Columnar::UInt8Array  then arr.raw_value(row).to_i64
      else
        raise TypeError.new("Expected integer array, got #{arr.data_type}")
      end
    end

    # Helper to construct a nullable `BooleanArray` with deterministic pool cleanup on error.
    private def self.build_boolean_array(
      len : Int32,
      pool : Columnar::MemoryPool,
      &block : Int32 -> Bool?
    ) : Columnar::BooleanArray
      words = Columnar::ValidityBitmap.words_for_bits(len)
      val_buf = Columnar::AlignedBuffer.allocate(words * 8, pool: pool, zero: true)
      val_ptr = val_buf.data_ptr
      vb = Columnar::ValidityBitmapBuilder.new(len, pool: pool)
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
        Columnar::BooleanArray.new(Columnar::ValidityBitmap.new(val_buf, 0, len), vb.finish, len)
      rescue ex
        val_buf.release
        vb.release
        raise ex
      end
    end

    # Registers all vectorized geospatial SQL `ST_*` scalar functions onto `session`.
    def self.register_all(session : Session) : Nil
      # st_point(x, y) -> WKT "POINT(x y)"
      session.register_udf("st_point", Columnar::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_point expects 2 arguments (x, y)") unless args.size == 2
        len = args[0].length
        builder = Columnar::Utf8ViewArrayBuilder.new(len, pool: pool)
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
      session.register_udf("st_x", Columnar::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_x expects 1 argument (wkt)") unless args.size == 1
        len = args[0].length
        builder = Columnar::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom.is_a?(Point)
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
      session.register_udf("st_y", Columnar::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_y expects 1 argument (wkt)") unless args.size == 1
        len = args[0].length
        builder = Columnar::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            if geom.is_a?(Point)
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
      session.register_udf("st_distance", Columnar::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_distance expects 2 arguments (wkt1, wkt2)") unless args.size == 2
        len = args[0].length
        builder = Columnar::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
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
              builder.append(Geo.distance(g1, g2))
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
      session.register_udf("st_distance_sphere", Columnar::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_distance_sphere expects 2 arguments (wkt1, wkt2)") unless args.size == 2
        len = args[0].length
        builder = Columnar::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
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
            if g1.is_a?(Point) && g2.is_a?(Point)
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

      # st_contains(poly_wkt, pt_wkt) -> Boolean
      session.register_udf("st_contains", Columnar::DataType.boolean) do |args, pool|
        raise ArgumentError.new("st_contains expects 2 arguments (poly_wkt, pt_wkt)") unless args.size == 2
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
          Geo.contains?(g1, g2)
        end
      end

      # st_within(pt_wkt, poly_wkt) -> Boolean
      session.register_udf("st_within", Columnar::DataType.boolean) do |args, pool|
        raise ArgumentError.new("st_within expects 2 arguments (pt_wkt, poly_wkt)") unless args.size == 2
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
          Geo.within?(g1, g2)
        end
      end

      # st_intersects(wkt1, wkt2) -> Boolean
      session.register_udf("st_intersects", Columnar::DataType.boolean) do |args, pool|
        raise ArgumentError.new("st_intersects expects 2 arguments (wkt1, wkt2)") unless args.size == 2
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
          Geo.intersects?(g1, g2)
        end
      end

      # st_area(poly_wkt) -> Float64
      session.register_udf("st_area", Columnar::DataType.float64) do |args, pool|
        raise ArgumentError.new("st_area expects 1 argument (poly_wkt)") unless args.size == 1
        len = args[0].length
        builder = Columnar::PrimitiveArrayBuilder(Float64).new(len, pool: pool)
        cache = WktCache.new
        begin
          len.times do |i|
            wkt = read_string(args[0], i)
            if wkt.nil?
              builder.append_null
              next
            end
            geom = cache.parse(wkt)
            case geom
            when Polygon
              builder.append(Geo.area(geom))
            when Point, LineString
              builder.append(0.0)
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
      session.register_udf("st_geohash", Columnar::DataType.utf8_view) do |args, pool|
        unless args.size == 2 || args.size == 3
          raise ArgumentError.new("st_geohash expects 2 or 3 arguments (lat, lon[, precision])")
        end
        len = args[0].length
        builder = Columnar::Utf8ViewArrayBuilder.new(len, pool: pool)
        begin
          len.times do |i|
            lat = read_float64(args[0], i)
            lon = read_float64(args[1], i)
            prec = args.size == 3 ? read_int64(args[2], i) : 9_i64
            if lat.nil? || lon.nil? || prec.nil? || prec < 1 || lat < -90.0 || lat > 90.0 || lon < -180.0 || lon > 180.0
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
      session.register_udf("st_as_geojson", Columnar::DataType.utf8_view) do |args, pool|
        raise ArgumentError.new("st_as_geojson expects 1 argument (wkt)") unless args.size == 1
        len = args[0].length
        builder = Columnar::Utf8ViewArrayBuilder.new(len, pool: pool)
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
