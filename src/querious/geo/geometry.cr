require "json"

module Querious
  module Geo
    # Mean Earth radius in meters (IUGG / PostGIS ST_DistanceSphere).
    EARTH_RADIUS_METERS = 6_371_008.8
    private TWO_EARTH_R         = 2.0 * EARTH_RADIUS_METERS
    private EPS                 = 1e-12
    private EPS_SQ              = EPS * EPS
    private DEG_TO_RAD          = Math::PI / 180.0
    private HALF_DEG_TO_RAD     = Math::PI / 360.0

    # Axis-aligned 2D bounding box (`x` = longitude / easting, `y` = latitude / northing).
    struct BBox
      getter min_x : Float64
      getter min_y : Float64
      getter max_x : Float64
      getter max_y : Float64

      def initialize(
        @min_x : Float64,
        @min_y : Float64,
        @max_x : Float64,
        @max_y : Float64,
      )
      end

      def self.empty : BBox
        new(Float64::INFINITY, Float64::INFINITY, -Float64::INFINITY, -Float64::INFINITY)
      end

      def self.from_point(x : Float64, y : Float64) : BBox
        new(x, y, x, y)
      end

      @[AlwaysInline]
      def empty? : Bool
        @min_x > @max_x || @min_y > @max_y
      end

      @[AlwaysInline]
      def intersects?(other : BBox) : Bool
        return false if empty? || other.empty?
        !(other.max_x < @min_x || other.min_x > @max_x ||
          other.max_y < @min_y || other.min_y > @max_y)
      end

      @[AlwaysInline]
      def contains?(x : Float64, y : Float64) : Bool
        x >= @min_x && x <= @max_x && y >= @min_y && y <= @max_y
      end

      @[AlwaysInline]
      def contains_bbox?(other : BBox, eps : Float64 = 0.0) : Bool
        return false if empty? || other.empty?
        other.min_x >= @min_x - eps && other.max_x <= @max_x + eps &&
          other.min_y >= @min_y - eps && other.max_y <= @max_y + eps
      end

      @[AlwaysInline]
      def expand(other : BBox) : BBox
        return other if empty?
        return self if other.empty?
        BBox.new(
          @min_x < other.min_x ? @min_x : other.min_x,
          @min_y < other.min_y ? @min_y : other.min_y,
          @max_x > other.max_x ? @max_x : other.max_x,
          @max_y > other.max_y ? @max_y : other.max_y
        )
      end

      @[AlwaysInline]
      def area : Float64
        dx = @max_x - @min_x
        dy = @max_y - @min_y
        (dx <= 0.0 || dy <= 0.0) ? 0.0 : dx * dy
      end

      @[AlwaysInline]
      def enlargement(other : BBox) : Float64
        expand(other).area - area
      end

      @[AlwaysInline]
      def min_dist_sq(x : Float64, y : Float64) : Float64
        return Float64::INFINITY if empty?
        dx1 = @min_x - x
        dx2 = x - @max_x
        dx = dx1 > 0.0 ? dx1 : (dx2 > 0.0 ? dx2 : 0.0)
        dy1 = @min_y - y
        dy2 = y - @max_y
        dy = dy1 > 0.0 ? dy1 : (dy2 > 0.0 ? dy2 : 0.0)
        dx * dx + dy * dy
      end

      @[AlwaysInline]
      def min_dist(x : Float64, y : Float64) : Float64
        Math.sqrt(min_dist_sq(x, y))
      end
    end

    # Base class for 2D planar/geographic OGC Simple Feature geometries.
    abstract class Geometry
      property srid : Int32 = 0

      abstract def bbox : BBox
      abstract def empty? : Bool
      abstract def dimension : Int32
      abstract def to_wkt : String
      abstract def to_geojson : String
      abstract def ==(other : Geometry) : Bool

      def valid? : Bool
        Geo.is_valid?(self)
      end

      def with_srid(srid : Int32) : self
        @srid = srid
        self
      end

      def to_ewkt : String
        @srid != 0 ? "SRID=#{@srid};#{to_wkt}" : to_wkt
      end

      def to_s(io : IO) : Nil
        io << to_wkt
      end

      # Parses a WKT or EWKT string (`POINT`, `LINESTRING`, `POLYGON`,
      # `MULTIPOINT`, `MULTILINESTRING`, `MULTIPOLYGON`, `GEOMETRYCOLLECTION`,
      # including `EMPTY` and optional `SRID=...;` prefix).
      def self.from_wkt(wkt : String) : Geometry
        WktParser.new(wkt).parse
      end

      # Parses a GeoJSON geometry object (`Point`, `LineString`, `Polygon`,
      # `MultiPoint`, `MultiLineString`, `MultiPolygon`, `GeometryCollection`).
      def self.from_geojson(json_str : String) : Geometry
        any = JSON.parse(json_str)
        parse_geojson_any(any)
      rescue ex : JSON::ParseException
        raise ArgumentError.new("Invalid GeoJSON: #{ex.message}")
      end

      protected def self.parse_geojson_any(any : JSON::Any) : Geometry
        obj = any.as_h? || raise ArgumentError.new("GeoJSON geometry must be a JSON object")
        type_val = obj["type"]?.try(&.as_s?) || raise ArgumentError.new("GeoJSON missing string 'type'")

        if type_val == "GeometryCollection"
          geoms_raw = obj["geometries"]?.try(&.as_a?) || raise ArgumentError.new("GeoJSON GeometryCollection missing array 'geometries'")
          geoms = geoms_raw.map { |g| parse_geojson_any(g) }
          return GeometryCollection.new(geoms)
        end

        coords = obj["coordinates"]? || raise ArgumentError.new("GeoJSON missing 'coordinates'")

        case type_val
        when "Point"
          arr = coords.as_a? || raise ArgumentError.new("GeoJSON Point 'coordinates' must be an array")
          return Point.empty if arr.empty?
          parse_geojson_point(coords)
        when "LineString"
          pts = parse_geojson_point_array(coords)
          pts.empty? ? LineString.empty : LineString.new(pts)
        when "Polygon"
          parse_geojson_polygon_coords(coords)
        when "MultiPoint"
          pts = parse_geojson_point_array(coords)
          MultiPoint.new(pts)
        when "MultiLineString"
          lines_raw = coords.as_a? || raise ArgumentError.new("GeoJSON MultiLineString 'coordinates' must be an array")
          lines = lines_raw.map do |line_any|
            pts = parse_geojson_point_array(line_any)
            pts.empty? ? LineString.empty : LineString.new(pts)
          end
          MultiLineString.new(lines)
        when "MultiPolygon"
          polys_raw = coords.as_a? || raise ArgumentError.new("GeoJSON MultiPolygon 'coordinates' must be an array")
          polys = polys_raw.map { |poly_any| parse_geojson_polygon_coords(poly_any) }
          MultiPolygon.new(polys)
        else
          raise ArgumentError.new("Unsupported GeoJSON geometry type: #{type_val.inspect}")
        end
      end

      private def self.parse_geojson_polygon_coords(coords : JSON::Any) : Polygon
        rings_raw = coords.as_a? || raise ArgumentError.new("GeoJSON Polygon 'coordinates' must be an array of rings")
        return Polygon.empty if rings_raw.empty?
        exterior = parse_geojson_point_array(rings_raw[0])
        return Polygon.empty if exterior.empty?
        holes = [] of Array(Point)
        (1...rings_raw.size).each do |i|
          holes << parse_geojson_point_array(rings_raw[i])
        end
        Polygon.new(exterior, holes)
      end

      private def self.parse_geojson_number(any : JSON::Any) : Float64
        raw = any.raw
        case raw
        when Float64 then raw
        when Int64   then raw.to_f64
        else
          raise ArgumentError.new("Expected numeric GeoJSON coordinate, got #{raw.class}")
        end
      end

      private def self.parse_geojson_point(any : JSON::Any) : Point
        arr = any.as_a? || raise ArgumentError.new("GeoJSON position must be an array")
        raise ArgumentError.new("GeoJSON position must have at least 2 coordinates") if arr.size < 2
        Point.new(parse_geojson_number(arr[0]), parse_geojson_number(arr[1]))
      end

      private def self.parse_geojson_point_array(any : JSON::Any) : Array(Point)
        arr = any.as_a? || raise ArgumentError.new("Expected array of GeoJSON positions")
        arr.map { |elem| parse_geojson_point(elem) }
      end

      protected def self.write_coord(io : IO, value : Float64) : Nil
        v = value == 0.0 ? 0.0 : value
        if v.finite? && v == v.trunc && v.abs < 1e15
          io << v.to_i64
        else
          io << v
        end
      end

      protected def self.write_json_coord(json : JSON::Builder, value : Float64) : Nil
        v = value == 0.0 ? 0.0 : value
        json.number(v)
      end

      protected def self.write_wkt_ring(io : IO, ring : Array(Point)) : Nil
        io << '('
        ring.each_with_index do |pt, i|
          io << ", " if i > 0
          write_coord(io, pt.x)
          io << ' '
          write_coord(io, pt.y)
        end
        if !ring.empty? && ring.first != ring.last
          io << ", "
          write_coord(io, ring.first.x)
          io << ' '
          write_coord(io, ring.first.y)
        end
        io << ')'
      end

      protected def self.write_geojson_ring(json : JSON::Builder, ring : Array(Point)) : Nil
        json.array do
          ring.each do |pt|
            json.array do
              write_json_coord(json, pt.x)
              write_json_coord(json, pt.y)
            end
          end
          if !ring.empty? && ring.first != ring.last
            json.array do
              write_json_coord(json, ring.first.x)
              write_json_coord(json, ring.first.y)
            end
          end
        end
      end

      protected def self.write_geojson_object(json : JSON::Builder, geom : Geometry) : Nil
        case geom
        when Point
          json.object do
            json.field "type", "Point"
            json.field "coordinates" do
              json.array do
                unless geom.empty?
                  write_json_coord(json, geom.x)
                  write_json_coord(json, geom.y)
                end
              end
            end
          end
        when LineString
          json.object do
            json.field "type", "LineString"
            json.field "coordinates" do
              json.array do
                geom.points.each do |pt|
                  json.array do
                    write_json_coord(json, pt.x)
                    write_json_coord(json, pt.y)
                  end
                end
              end
            end
          end
        when Polygon
          json.object do
            json.field "type", "Polygon"
            json.field "coordinates" do
              json.array do
                unless geom.empty?
                  write_geojson_ring(json, geom.exterior)
                  geom.holes.each { |hole| write_geojson_ring(json, hole) }
                end
              end
            end
          end
        when MultiPoint
          json.object do
            json.field "type", "MultiPoint"
            json.field "coordinates" do
              json.array do
                geom.points.each do |pt|
                  next if pt.empty?
                  json.array do
                    write_json_coord(json, pt.x)
                    write_json_coord(json, pt.y)
                  end
                end
              end
            end
          end
        when MultiLineString
          json.object do
            json.field "type", "MultiLineString"
            json.field "coordinates" do
              json.array do
                geom.lines.each do |line|
                  next if line.empty?
                  json.array do
                    line.points.each do |pt|
                      json.array do
                        write_json_coord(json, pt.x)
                        write_json_coord(json, pt.y)
                      end
                    end
                  end
                end
              end
            end
          end
        when MultiPolygon
          json.object do
            json.field "type", "MultiPolygon"
            json.field "coordinates" do
              json.array do
                geom.polygons.each do |poly|
                  next if poly.empty?
                  json.array do
                    write_geojson_ring(json, poly.exterior)
                    poly.holes.each { |hole| write_geojson_ring(json, hole) }
                  end
                end
              end
            end
          end
        when GeometryCollection
          json.object do
            json.field "type", "GeometryCollection"
            json.field "geometries" do
              json.array do
                geom.geometries.each { |g| write_geojson_object(json, g) }
              end
            end
          end
        end
      end
    end

    # 2D Point (`x` = lon, `y` = lat).
    class Point < Geometry
      getter x : Float64
      getter y : Float64
      @empty : Bool

      def initialize(@x : Float64, @y : Float64, @srid : Int32 = 0, @empty : Bool = false)
      end

      def self.empty(srid : Int32 = 0) : Point
        new(Float64::NAN, Float64::NAN, srid: srid, empty: true)
      end

      def empty? : Bool
        @empty
      end

      def dimension : Int32
        0
      end

      def bbox : BBox
        @empty ? BBox.empty : BBox.new(@x, @y, @x, @y)
      end

      def to_wkt : String
        return "POINT EMPTY" if @empty
        String.build do |io|
          io << "POINT("
          Geometry.write_coord(io, @x)
          io << ' '
          Geometry.write_coord(io, @y)
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        return false unless other.is_a?(Point)
        return true if @empty && other.empty?
        return false if @empty || other.empty?
        @x == other.x && @y == other.y
      end
    end

    # 2D Polyline consisting of zero (EMPTY) or two or more vertices.
    class LineString < Geometry
      getter points : Array(Point)
      getter bbox : BBox

      def initialize(@points : Array(Point), @srid : Int32 = 0)
        raise ArgumentError.new("LineString requires 0 or at least 2 points") if @points.size == 1
        @bbox = @points.empty? ? BBox.empty : compute_bbox(@points)
      end

      def self.empty(srid : Int32 = 0) : LineString
        new([] of Point, srid: srid)
      end

      def empty? : Bool
        @points.empty?
      end

      def dimension : Int32
        1
      end

      def closed? : Bool
        @points.size >= 3 && (@points.first.x - @points.last.x).abs <= EPS && (@points.first.y - @points.last.y).abs <= EPS
      end

      private def compute_bbox(pts : Array(Point)) : BBox
        min_x = pts[0].x
        max_x = min_x
        min_y = pts[0].y
        max_y = min_y
        (1...pts.size).each do |i|
          p = pts[i]
          min_x = p.x if p.x < min_x
          max_x = p.x if p.x > max_x
          min_y = p.y if p.y < min_y
          max_y = p.y if p.y > max_y
        end
        BBox.new(min_x, min_y, max_x, max_y)
      end

      def to_wkt : String
        return "LINESTRING EMPTY" if @points.empty?
        String.build do |io|
          io << "LINESTRING("
          @points.each_with_index do |pt, i|
            io << ", " if i > 0
            Geometry.write_coord(io, pt.x)
            io << ' '
            Geometry.write_coord(io, pt.y)
          end
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        other.is_a?(LineString) && @points == other.points
      end
    end

    # 2D Polygon with an exterior linear ring and zero or more interior hole rings.
    class Polygon < Geometry
      getter exterior : Array(Point)
      getter holes : Array(Array(Point))
      getter bbox : BBox
      protected getter hole_bboxes : Array(BBox)
      protected getter ext_coords : Array(Float64)
      protected getter hole_coords : Array(Array(Float64))

      def initialize(@exterior : Array(Point), @holes : Array(Array(Point)) = [] of Array(Point), @srid : Int32 = 0)
        if @exterior.empty?
          raise ArgumentError.new("Empty Polygon cannot have holes") unless @holes.empty?
          @ext_coords = [] of Float64
          @hole_bboxes = [] of BBox
          @hole_coords = [] of Array(Float64)
          @bbox = BBox.empty
          return
        end

        raise ArgumentError.new("Polygon exterior ring requires at least 3 points") if @exterior.size < 3
        @ext_coords = pack_ring_coords(@exterior)
        @hole_bboxes = Array(BBox).new(@holes.size)
        @hole_coords = Array(Array(Float64)).new(@holes.size)
        @holes.each do |hole|
          raise ArgumentError.new("Polygon hole ring requires at least 3 points") if hole.size < 3
          @hole_bboxes << compute_bbox(hole)
          @hole_coords << pack_ring_coords(hole)
        end
        @bbox = compute_bbox(@exterior)
      end

      def self.empty(srid : Int32 = 0) : Polygon
        new([] of Point, srid: srid)
      end

      def empty? : Bool
        @exterior.empty?
      end

      def dimension : Int32
        2
      end

      private def pack_ring_coords(ring : Array(Point)) : Array(Float64)
        n = ring.size
        needs_close = ring[0].x != ring[n - 1].x || ring[0].y != ring[n - 1].y
        total_pts = needs_close ? n + 1 : n
        coords = Array(Float64).new(total_pts * 2)
        ring.each do |pt|
          coords << pt.x
          coords << pt.y
        end
        if needs_close
          coords << ring[0].x
          coords << ring[0].y
        end
        coords
      end

      private def compute_bbox(pts : Array(Point)) : BBox
        min_x = pts[0].x
        max_x = min_x
        min_y = pts[0].y
        max_y = min_y
        (1...pts.size).each do |i|
          p = pts[i]
          min_x = p.x if p.x < min_x
          max_x = p.x if p.x > max_x
          min_y = p.y if p.y < min_y
          max_y = p.y if p.y > max_y
        end
        BBox.new(min_x, min_y, max_x, max_y)
      end

      def to_wkt : String
        return "POLYGON EMPTY" if @exterior.empty?
        String.build do |io|
          io << "POLYGON("
          Geometry.write_wkt_ring(io, @exterior)
          @holes.each do |hole|
            io << ", "
            Geometry.write_wkt_ring(io, hole)
          end
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        other.is_a?(Polygon) && @exterior == other.exterior && @holes == other.holes
      end
    end

    # Collection of 0 or more 2D Points.
    class MultiPoint < Geometry
      getter points : Array(Point)
      getter bbox : BBox

      def initialize(@points : Array(Point), @srid : Int32 = 0)
        bb = BBox.empty
        @points.each do |pt|
          bb = bb.expand(pt.bbox) unless pt.empty?
        end
        @bbox = bb
      end

      def self.empty(srid : Int32 = 0) : MultiPoint
        new([] of Point, srid: srid)
      end

      def empty? : Bool
        @points.all?(&.empty?)
      end

      def dimension : Int32
        0
      end

      def to_wkt : String
        return "MULTIPOINT EMPTY" if empty?
        String.build do |io|
          io << "MULTIPOINT("
          first = true
          @points.each do |pt|
            next if pt.empty?
            io << ", " unless first
            first = false
            io << '('
            Geometry.write_coord(io, pt.x)
            io << ' '
            Geometry.write_coord(io, pt.y)
            io << ')'
          end
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        other.is_a?(MultiPoint) && @points == other.points
      end
    end

    # Collection of 0 or more 2D LineStrings.
    class MultiLineString < Geometry
      getter lines : Array(LineString)
      getter bbox : BBox

      def initialize(@lines : Array(LineString), @srid : Int32 = 0)
        bb = BBox.empty
        @lines.each do |l|
          bb = bb.expand(l.bbox) unless l.empty?
        end
        @bbox = bb
      end

      def self.empty(srid : Int32 = 0) : MultiLineString
        new([] of LineString, srid: srid)
      end

      def empty? : Bool
        @lines.all?(&.empty?)
      end

      def dimension : Int32
        1
      end

      def to_wkt : String
        return "MULTILINESTRING EMPTY" if empty?
        String.build do |io|
          io << "MULTILINESTRING("
          first = true
          @lines.each do |line|
            next if line.empty?
            io << ", " unless first
            first = false
            io << '('
            line.points.each_with_index do |pt, i|
              io << ", " if i > 0
              Geometry.write_coord(io, pt.x)
              io << ' '
              Geometry.write_coord(io, pt.y)
            end
            io << ')'
          end
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        other.is_a?(MultiLineString) && @lines == other.lines
      end
    end

    # Collection of 0 or more 2D Polygons.
    class MultiPolygon < Geometry
      getter polygons : Array(Polygon)
      getter bbox : BBox

      def initialize(@polygons : Array(Polygon), @srid : Int32 = 0)
        bb = BBox.empty
        @polygons.each do |p|
          bb = bb.expand(p.bbox) unless p.empty?
        end
        @bbox = bb
      end

      def self.empty(srid : Int32 = 0) : MultiPolygon
        new([] of Polygon, srid: srid)
      end

      def empty? : Bool
        @polygons.all?(&.empty?)
      end

      def dimension : Int32
        2
      end

      def to_wkt : String
        return "MULTIPOLYGON EMPTY" if empty?
        String.build do |io|
          io << "MULTIPOLYGON("
          first = true
          @polygons.each do |poly|
            next if poly.empty?
            io << ", " unless first
            first = false
            io << '('
            Geometry.write_wkt_ring(io, poly.exterior)
            poly.holes.each do |hole|
              io << ", "
              Geometry.write_wkt_ring(io, hole)
            end
            io << ')'
          end
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        other.is_a?(MultiPolygon) && @polygons == other.polygons
      end
    end

    # Heterogeneous collection of 0 or more Geometries.
    class GeometryCollection < Geometry
      getter geometries : Array(Geometry)
      getter bbox : BBox

      def initialize(@geometries : Array(Geometry), @srid : Int32 = 0)
        bb = BBox.empty
        @geometries.each do |g|
          bb = bb.expand(g.bbox) unless g.empty?
        end
        @bbox = bb
      end

      def self.empty(srid : Int32 = 0) : GeometryCollection
        new([] of Geometry, srid: srid)
      end

      def empty? : Bool
        @geometries.all?(&.empty?)
      end

      def dimension : Int32
        max_dim = -1
        @geometries.each do |g|
          next if g.empty?
          d = g.dimension
          max_dim = d if d > max_dim
        end
        max_dim
      end

      def to_wkt : String
        return "GEOMETRYCOLLECTION EMPTY" if @geometries.empty?
        String.build do |io|
          io << "GEOMETRYCOLLECTION("
          @geometries.each_with_index do |g, i|
            io << ", " if i > 0
            io << g.to_wkt
          end
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build { |json| Geometry.write_geojson_object(json, self) }
      end

      def ==(other : Geometry) : Bool
        other.is_a?(GeometryCollection) && @geometries == other.geometries
      end
    end

    # ------------------------------------------------------------------
    # Recursive-Descent WKT / EWKT Parser
    # ------------------------------------------------------------------
    private struct WktParser
      def initialize(@src : String)
        @pos = 0
        @len = @src.bytesize
      end

      def parse : Geometry
        skip_ws
        srid = 0
        # Optional PostGIS EWKT SRID prefix: "SRID=4326;POINT(1 2)"
        if @pos + 5 <= @len
          prefix = @src.byte_slice(@pos, 5).upcase
          if prefix == "SRID="
            @pos += 5
            srid_start = @pos
            if @pos < @len && (@src.byte_at(@pos) == '+'.ord.to_u8 || @src.byte_at(@pos) == '-'.ord.to_u8)
              @pos += 1
            end
            while @pos < @len && @src.byte_at(@pos) >= '0'.ord.to_u8 && @src.byte_at(@pos) <= '9'.ord.to_u8
              @pos += 1
            end
            srid_str = @src.byte_slice(srid_start, @pos - srid_start)
            srid = srid_str.to_i32? || raise ArgumentError.new("Invalid SRID in EWKT: #{srid_str.inspect}")
            expect(';')
          end
        end

        geom = parse_geometry
        geom.srid = srid if srid != 0
        skip_ws
        unless @pos == @len
          raise ArgumentError.new("Unexpected trailing characters in WKT at byte #{@pos}: #{@src[@pos..].inspect}")
        end
        geom
      end

      private def parse_geometry : Geometry
        skip_ws
        kw = read_word.upcase
        case kw
        when "POINT"
          parse_point
        when "LINESTRING"
          parse_linestring
        when "POLYGON"
          parse_polygon
        when "MULTIPOINT"
          parse_multipoint
        when "MULTILINESTRING"
          parse_multilinestring
        when "MULTIPOLYGON"
          parse_multipolygon
        when "GEOMETRYCOLLECTION"
          parse_geometry_collection
        else
          raise ArgumentError.new("Unsupported or invalid WKT geometry type: #{kw.inspect}")
        end
      end

      private def consume_empty? : Bool
        skip_ws
        saved = @pos
        if @pos < @len
          b = @src.byte_at(@pos)
          if (b >= 'A'.ord.to_u8 && b <= 'Z'.ord.to_u8) || (b >= 'a'.ord.to_u8 && b <= 'z'.ord.to_u8)
            w = read_word.upcase
            return true if w == "EMPTY"
            @pos = saved
          end
        end
        false
      end

      private def parse_point : Point
        return Point.empty if consume_empty?
        expect('(')
        pt = parse_coord_pair
        expect(')')
        pt
      end

      private def parse_linestring : LineString
        return LineString.empty if consume_empty?
        pts = parse_point_list
        LineString.new(pts)
      end

      private def parse_polygon : Polygon
        return Polygon.empty if consume_empty?
        parse_polygon_body
      end

      private def parse_polygon_body : Polygon
        expect('(')
        rings = [] of Array(Point)
        rings << parse_point_list
        while consume_if(',')
          rings << parse_point_list
        end
        expect(')')
        exterior = rings[0]
        holes = rings.size > 1 ? rings[1..] : [] of Array(Point)
        Polygon.new(exterior, holes)
      end

      private def parse_multipoint : MultiPoint
        return MultiPoint.empty if consume_empty?
        expect('(')
        pts = [] of Point
        loop do
          skip_ws
          if consume_empty?
            pts << Point.empty
          elsif consume_if('(')
            pts << parse_coord_pair
            expect(')')
          else
            pts << parse_coord_pair
          end
          break unless consume_if(',')
        end
        expect(')')
        MultiPoint.new(pts)
      end

      private def parse_multilinestring : MultiLineString
        return MultiLineString.empty if consume_empty?
        expect('(')
        lines = [] of LineString
        loop do
          if consume_empty?
            lines << LineString.empty
          else
            lines << LineString.new(parse_point_list)
          end
          break unless consume_if(',')
        end
        expect(')')
        MultiLineString.new(lines)
      end

      private def parse_multipolygon : MultiPolygon
        return MultiPolygon.empty if consume_empty?
        expect('(')
        polys = [] of Polygon
        loop do
          if consume_empty?
            polys << Polygon.empty
          else
            polys << parse_polygon_body
          end
          break unless consume_if(',')
        end
        expect(')')
        MultiPolygon.new(polys)
      end

      private def parse_geometry_collection : GeometryCollection
        return GeometryCollection.empty if consume_empty?
        expect('(')
        geoms = [] of Geometry
        geoms << parse_geometry
        while consume_if(',')
          geoms << parse_geometry
        end
        expect(')')
        GeometryCollection.new(geoms)
      end

      private def parse_point_list : Array(Point)
        expect('(')
        pts = [] of Point
        pts << parse_coord_pair
        while consume_if(',')
          pts << parse_coord_pair
        end
        expect(')')
        pts
      end

      private def parse_coord_pair : Point
        x = read_number
        y = read_number
        Point.new(x, y)
      end

      private def skip_ws : Nil
        while @pos < @len
          b = @src.byte_at(@pos)
          break unless b == ' '.ord.to_u8 || b == '\t'.ord.to_u8 || b == '\n'.ord.to_u8 || b == '\r'.ord.to_u8
          @pos += 1
        end
      end

      private def expect(ch : Char) : Nil
        skip_ws
        if @pos >= @len || @src.byte_at(@pos) != ch.ord.to_u8
          found = @pos < @len ? @src.byte_at(@pos).chr.inspect : "EOF"
          raise ArgumentError.new("Expected #{ch.inspect} in WKT at byte #{@pos}, got #{found}")
        end
        @pos += 1
      end

      private def consume_if(ch : Char) : Bool
        skip_ws
        if @pos < @len && @src.byte_at(@pos) == ch.ord.to_u8
          @pos += 1
          true
        else
          false
        end
      end

      private def read_word : String
        skip_ws
        start = @pos
        while @pos < @len
          b = @src.byte_at(@pos)
          break unless (b >= 'A'.ord.to_u8 && b <= 'Z'.ord.to_u8) || (b >= 'a'.ord.to_u8 && b <= 'z'.ord.to_u8)
          @pos += 1
        end
        raise ArgumentError.new("Expected geometry keyword in WKT at byte #{@pos}") if @pos == start
        @src.byte_slice(start, @pos - start)
      end

      private def read_number : Float64
        skip_ws
        start = @pos
        if @pos < @len && (@src.byte_at(@pos) == '+'.ord.to_u8 || @src.byte_at(@pos) == '-'.ord.to_u8)
          @pos += 1
        end
        has_digits = false
        while @pos < @len && @src.byte_at(@pos) >= '0'.ord.to_u8 && @src.byte_at(@pos) <= '9'.ord.to_u8
          has_digits = true
          @pos += 1
        end
        if @pos < @len && @src.byte_at(@pos) == '.'.ord.to_u8
          @pos += 1
          while @pos < @len && @src.byte_at(@pos) >= '0'.ord.to_u8 && @src.byte_at(@pos) <= '9'.ord.to_u8
            has_digits = true
            @pos += 1
          end
        end
        raise ArgumentError.new("Expected number in WKT at byte #{start}") unless has_digits
        if @pos < @len && (@src.byte_at(@pos) == 'e'.ord.to_u8 || @src.byte_at(@pos) == 'E'.ord.to_u8)
          @pos += 1
          if @pos < @len && (@src.byte_at(@pos) == '+'.ord.to_u8 || @src.byte_at(@pos) == '-'.ord.to_u8)
            @pos += 1
          end
          exp_start = @pos
          while @pos < @len && @src.byte_at(@pos) >= '0'.ord.to_u8 && @src.byte_at(@pos) <= '9'.ord.to_u8
            @pos += 1
          end
          raise ArgumentError.new("Invalid exponent in WKT at byte #{start}") if @pos == exp_start
        end
        slice = @src.byte_slice(start, @pos - start)
        slice.to_f64? || raise ArgumentError.new("Invalid number #{slice.inspect} in WKT")
      end
    end

    # ------------------------------------------------------------------
    # Spatial Predicates & Measures
    # ------------------------------------------------------------------

    # Computes planar Euclidean distance between two geometries.
    # Returns `Float64::NAN` if either geometry is empty.
    def self.distance(a : Geometry, b : Geometry) : Float64
      return Float64::NAN if a.empty? || b.empty?
      case {a, b}
      when {Point, Point}
        Math.hypot(a.x - b.x, a.y - b.y)
      when {Point, LineString}
        point_to_linestring_distance(a, b)
      when {LineString, Point}
        point_to_linestring_distance(b, a)
      when {Point, Polygon}
        point_to_polygon_distance(a, b)
      when {Polygon, Point}
        point_to_polygon_distance(b, a)
      when {LineString, LineString}
        linestring_to_linestring_distance(a, b)
      when {LineString, Polygon}
        linestring_to_polygon_distance(a, b)
      when {Polygon, LineString}
        linestring_to_polygon_distance(b, a)
      when {Polygon, Polygon}
        polygon_to_polygon_distance(a, b)
      else
        prims_a = flatten_primitives(a)
        prims_b = flatten_primitives(b)
        return Float64::NAN if prims_a.empty? || prims_b.empty?
        best = Float64::INFINITY
        prims_a.each do |pa|
          prims_b.each do |pb|
            d = distance(pa, pb)
            return 0.0 if d == 0.0
            best = d if d < best
          end
        end
        best
      end
    end

    # Computes great-circle distance in meters using the Haversine formula
    # (`Point#x` = longitude in degrees, `Point#y` = latitude in degrees, `R = 6_371_008.8`).
    @[AlwaysInline]
    def self.distance_sphere(p1 : Point, p2 : Point) : Float64
      return Float64::NAN if p1.empty? || p2.empty?
      y1 = p1.y
      y2 = p2.y
      sin_dlat = Math.sin((y2 - y1) * HALF_DEG_TO_RAD)
      sin_dlon = Math.sin((p2.x - p1.x) * HALF_DEG_TO_RAD)
      a = sin_dlat * sin_dlat + Math.cos(y1 * DEG_TO_RAD) * Math.cos(y2 * DEG_TO_RAD) * sin_dlon * sin_dlon
      a = 0.0 if a < 0.0
      a = 1.0 if a > 1.0
      TWO_EARTH_R * Math.asin(Math.sqrt(a))
    end

    # Returns `true` if `pt` lies inside OR on the boundary (exterior or hole ring) of `poly`.
    # Matches OGC/PostGIS `ST_Covers(Polygon, Point)`.
    def self.covers?(poly : Polygon, pt : Point) : Bool
      return false if poly.empty? || pt.empty?
      px = pt.x
      py = pt.y
      bb = poly.bbox
      return false if px < bb.min_x - EPS || px > bb.max_x + EPS ||
                      py < bb.min_y - EPS || py > bb.max_y + EPS

      inside_ext, on_ext = ring_coords_point_status(poly.ext_coords, px, py)
      return false unless inside_ext || on_ext
      return true if on_ext

      h_coords = poly.hole_coords
      h_count = h_coords.size
      if h_count > 0
        hb = poly.hole_bboxes
        i = 0
        while i < h_count
          hbb = hb.unsafe_fetch(i)
          if px >= hbb.min_x - EPS && px <= hbb.max_x + EPS &&
             py >= hbb.min_y - EPS && py <= hbb.max_y + EPS
            inside_hole, on_hole = ring_coords_point_status(h_coords.unsafe_fetch(i), px, py)
            return false if inside_hole && !on_hole
          end
          i += 1
        end
      end

      true
    end

    # Returns `true` if `pt` lies in the STRICT interior of `poly` (false on exterior
    # or hole boundaries). Matches OGC/PostGIS `ST_Contains(Polygon, Point)`.
    def self.contains?(poly : Polygon, pt : Point) : Bool
      return false if poly.empty? || pt.empty?
      px = pt.x
      py = pt.y
      bb = poly.bbox
      return false if px < bb.min_x - EPS || px > bb.max_x + EPS ||
                      py < bb.min_y - EPS || py > bb.max_y + EPS

      inside_ext, on_ext = ring_coords_point_status(poly.ext_coords, px, py)
      return false if on_ext || !inside_ext

      h_coords = poly.hole_coords
      h_count = h_coords.size
      if h_count > 0
        hb = poly.hole_bboxes
        i = 0
        while i < h_count
          hbb = hb.unsafe_fetch(i)
          if px >= hbb.min_x - EPS && px <= hbb.max_x + EPS &&
             py >= hbb.min_y - EPS && py <= hbb.max_y + EPS
            inside_hole, on_hole = ring_coords_point_status(h_coords.unsafe_fetch(i), px, py)
            return false if inside_hole || on_hole
          end
          i += 1
        end
      end

      true
    end

    # General OGC `ST_Covers(g1, g2)`: no point of `g2` lies in the exterior of `g1`.
    def self.covers?(g1 : Geometry, g2 : Geometry) : Bool
      return false if g1.empty? || g2.empty?
      return false unless g1.bbox.contains_bbox?(g2.bbox, EPS)

      case {g1, g2}
      when {Polygon, Point}
        covers?(g1, g2)
      when {Point, Point}
        points_equal?(g1, g2)
      when {LineString, Point}
        point_on_linestring?(g2, g1)
      when {LineString, LineString}
        linestring_covers_linestring?(g1, g2)
      when {Polygon, LineString}
        polygon_covers_linestring?(g1, g2)
      when {Polygon, Polygon}
        polygon_covers_polygon?(g1, g2)
      else
        if g2.is_a?(MultiPoint) || g2.is_a?(MultiLineString) || g2.is_a?(MultiPolygon) || g2.is_a?(GeometryCollection)
          prims2 = flatten_primitives(g2)
          return false if prims2.empty?
          return prims2.all? { |p2| covers?(g1, p2) }
        end

        # g2 is a single primitive, g1 is a multi-geometry or collection
        prims1 = flatten_primitives(g1)
        return false if prims1.empty?
        case g2
        when Point
          prims1.any? { |p1| covers?(p1, g2) }
        when LineString
          return true if prims1.any? { |p1| covers?(p1, g2) }
          # Handle line spanning adjacent polygons/linestrings in g1
          each_linestring_segment(g2) do |a, b|
            return false unless segment_covered_by_primitives?(a, b, prims1)
          end
          true
        when Polygon
          return true if prims1.any? { |p1| covers?(p1, g2) }
          false
        else
          false
        end
      end
    end

    # OGC `ST_CoveredBy(g1, g2)` (`g1` is covered by `g2` iff `g2` covers `g1`).
    def self.covered_by?(g1 : Geometry, g2 : Geometry) : Bool
      covers?(g2, g1)
    end

    # General OGC `ST_Contains(g1, g2)`: `g1` covers `g2` AND at least one interior
    # point of `g2` lies in the strict interior of `g1`.
    def self.contains?(g1 : Geometry, g2 : Geometry) : Bool
      return false if g1.empty? || g2.empty?
      return false unless g1.bbox.contains_bbox?(g2.bbox, EPS)

      case {g1, g2}
      when {Polygon, Point}
        contains?(g1, g2)
      when {Point, Point}
        points_equal?(g1, g2)
      when {LineString, Point}
        linestring_contains_point?(g1, g2)
      when {LineString, LineString}
        linestring_covers_linestring?(g1, g2) && linestring_has_interior_in_linestring?(g1, g2)
      when {Polygon, LineString}
        covered, has_int = polygon_covers_linestring_detail(g1, g2)
        covered && has_int
      when {Polygon, Polygon}
        polygon_covers_polygon?(g1, g2) && polygon_has_interior_in_polygon?(g1, g2)
      else
        return false unless covers?(g1, g2)
        prims1 = flatten_primitives(g1)
        prims2 = flatten_primitives(g2)
        prims2.any? { |p2| prims1.any? { |p1| primitive_interior_intersects?(p1, p2) } }
      end
    end

    # Returns `true` if `pt` is strictly within `poly` (converse of `contains?`).
    def self.within?(pt : Point, poly : Polygon) : Bool
      contains?(poly, pt)
    end

    # General `within?` dispatch (`g1` is within `g2` iff `g2` contains `g1`).
    def self.within?(g1 : Geometry, g2 : Geometry) : Bool
      contains?(g2, g1)
    end

    # Returns `true` if `g1` and `g2` share at least one point
    # (bounding-box prune followed by exact segment/polygon/point intersection).
    def self.intersects?(g1 : Geometry, g2 : Geometry) : Bool
      return false if g1.empty? || g2.empty?
      b1 = g1.bbox
      b2 = g2.bbox
      return false if b2.max_x < b1.min_x - EPS || b2.min_x > b1.max_x + EPS ||
                      b2.max_y < b1.min_y - EPS || b2.min_y > b1.max_y + EPS

      case {g1, g2}
      when {Point, Point}
        points_equal?(g1, g2)
      when {Point, LineString}
        point_on_linestring?(g1, g2)
      when {LineString, Point}
        point_on_linestring?(g2, g1)
      when {Point, Polygon}
        covers?(g2, g1)
      when {Polygon, Point}
        covers?(g1, g2)
      when {LineString, LineString}
        each_linestring_segment(g1) do |a1, a2|
          each_linestring_segment(g2) do |b1s, b2s|
            return true if segments_intersect?(a1, a2, b1s, b2s)
          end
        end
        false
      when {LineString, Polygon}
        linestring_intersects_polygon?(g1, g2)
      when {Polygon, LineString}
        linestring_intersects_polygon?(g2, g1)
      when {Polygon, Polygon}
        polygon_intersects_polygon?(g1, g2)
      else
        prims1 = flatten_primitives(g1)
        prims2 = flatten_primitives(g2)
        prims1.any? { |p1| prims2.any? { |p2| intersects?(p1, p2) } }
      end
    end

    # OGC `ST_Disjoint(g1, g2)`: true iff `g1` and `g2` have no points in common.
    def self.disjoint?(g1 : Geometry, g2 : Geometry) : Bool
      !intersects?(g1, g2)
    end

    # OGC `ST_Touches(g1, g2)`: `g1` and `g2` intersect, and their interiors do NOT intersect.
    def self.touches?(g1 : Geometry, g2 : Geometry) : Bool
      return false if g1.empty? || g2.empty?
      # Points / MultiPoints have empty boundaries, so 0D vs 0D can never touch.
      return false if g1.dimension == 0 && g2.dimension == 0
      return false unless intersects?(g1, g2)
      !interiors_intersect?(g1, g2)
    end

    # OGC `ST_Crosses(g1, g2)`: interiors intersect in a geometry of dimension strictly
    # less than max(dim(g1), dim(g2)), and neither covers the other (for same-dim 1D/1D,
    # interiors intersect in 0D points only without 1D overlap).
    def self.crosses?(g1 : Geometry, g2 : Geometry) : Bool
      return false if g1.empty? || g2.empty?
      d1 = g1.dimension
      d2 = g2.dimension
      return false if d1 < 0 || d2 < 0
      return false if d1 == 0 && d2 == 0
      return false if d1 == 2 && d2 == 2
      return false unless intersects?(g1, g2)

      if d1 == 1 && d2 == 1
        # 1D vs 1D: interiors intersect, and no 1D collinear overlap exists
        return interiors_intersect?(g1, g2) && !lines_have_1d_overlap?(g1, g2)
      end

      # Asymmetric dimensions (0D/1D, 0D/2D, 1D/2D):
      # Lower-dim geometry must have at least one point in the interior of higher-dim
      # AND at least one point in the exterior of higher-dim.
      low, high = d1 < d2 ? {g1, g2} : {g2, g1}
      interiors_intersect?(low, high) && !covers?(high, low)
    end

    # OGC `ST_Overlaps(g1, g2)`: same dimension, interiors intersect in the same dimension,
    # and neither covers the other.
    def self.overlaps?(g1 : Geometry, g2 : Geometry) : Bool
      return false if g1.empty? || g2.empty?
      d1 = g1.dimension
      d2 = g2.dimension
      return false unless d1 == d2 && d1 >= 0
      return false unless intersects?(g1, g2)
      return false if covers?(g1, g2) || covers?(g2, g1)

      case d1
      when 0
        # MultiPoint vs MultiPoint (a single Point can never overlap without being covered)
        true
      when 1
        # LineString/MultiLineString must share a 1D collinear overlapping segment
        lines_have_1d_overlap?(g1, g2)
      when 2
        # Polygon/MultiPolygon must share a 2D interior area
        interiors_intersect?(g1, g2)
      else
        false
      end
    end

    # OGC `ST_Equals(g1, g2)`: spatial equality (same point set).
    def self.equals?(g1 : Geometry, g2 : Geometry) : Bool
      return true if g1.empty? && g2.empty?
      return false if g1.empty? || g2.empty?
      return false unless g1.dimension == g2.dimension
      covers?(g1, g2) && covers?(g2, g1)
    end

    # OGC `ST_DWithin(g1, g2, dist)`: true iff distance(g1, g2) <= dist.
    def self.dwithin?(g1 : Geometry, g2 : Geometry, dist : Float64) : Bool
      return false if g1.empty? || g2.empty? || dist < 0.0 || !dist.finite?
      b1 = g1.bbox
      b2 = g2.bbox
      return false if b2.max_x < b1.min_x - dist - EPS || b2.min_x > b1.max_x + dist + EPS ||
                      b2.max_y < b1.min_y - dist - EPS || b2.min_y > b1.max_y + dist + EPS
      distance(g1, g2) <= dist + EPS
    end

    # Computes planar area of `poly` via the shoelace formula minus interior holes.
    def self.area(poly : Polygon) : Float64
      return 0.0 if poly.empty?
      total = ring_area(poly.exterior)
      poly.holes.each do |hole|
        total -= ring_area(hole)
      end
      total < 0.0 ? 0.0 : total
    end

    # Computes planar area of any `Geometry`.
    def self.area(geom : Geometry) : Float64
      case geom
      when Polygon
        area(geom)
      when MultiPolygon
        sum = 0.0
        geom.polygons.each { |p| sum += area(p) }
        sum
      when GeometryCollection
        sum = 0.0
        geom.geometries.each { |g| sum += area(g) }
        sum
      else
        0.0
      end
    end

    # Computes planar Euclidean length of linear geometries (0.0 for points/polygons).
    def self.length(geom : Geometry) : Float64
      case geom
      when LineString
        return 0.0 if geom.empty?
        sum = 0.0
        each_linestring_segment(geom) { |a, b| sum += Math.hypot(b.x - a.x, b.y - a.y) }
        sum
      when MultiLineString
        sum = 0.0
        geom.lines.each { |l| sum += length(l) }
        sum
      when GeometryCollection
        sum = 0.0
        geom.geometries.each { |g| sum += length(g) }
        sum
      else
        0.0
      end
    end

    # Computes planar boundary perimeter of areal geometries (exterior + holes; 0.0 for non-polygons).
    def self.perimeter(geom : Geometry) : Float64
      case geom
      when Polygon
        return 0.0 if geom.empty?
        sum = 0.0
        each_polygon_segment(geom) { |a, b| sum += Math.hypot(b.x - a.x, b.y - a.y) }
        sum
      when MultiPolygon
        sum = 0.0
        geom.polygons.each { |p| sum += perimeter(p) }
        sum
      when GeometryCollection
        sum = 0.0
        geom.geometries.each { |g| sum += perimeter(g) }
        sum
      else
        0.0
      end
    end

    # Computes the geometric centroid of `geom` (returns `Point.empty` for empty geometries).
    def self.centroid(geom : Geometry) : Point
      return Point.empty(geom.srid) if geom.empty?
      case geom
      when Point
        Point.new(geom.x, geom.y, srid: geom.srid)
      when MultiPoint
        sx = 0.0
        sy = 0.0
        cnt = 0
        geom.points.each do |pt|
          next if pt.empty?
          sx += pt.x
          sy += pt.y
          cnt += 1
        end
        cnt == 0 ? Point.empty(geom.srid) : Point.new(sx / cnt, sy / cnt, srid: geom.srid)
      when LineString
        sx, sy, total_len = linestring_centroid_accum(geom)
        if total_len > EPS
          Point.new(sx / total_len, sy / total_len, srid: geom.srid)
        else
          Point.new(geom.points[0].x, geom.points[0].y, srid: geom.srid)
        end
      when MultiLineString
        sx = 0.0
        sy = 0.0
        total_len = 0.0
        geom.lines.each do |l|
          next if l.empty?
          lx, ly, ll = linestring_centroid_accum(l)
          sx += lx
          sy += ly
          total_len += ll
        end
        if total_len > EPS
          Point.new(sx / total_len, sy / total_len, srid: geom.srid)
        else
          first_pt = geom.lines.find { |l| !l.empty? }.try(&.points.first?)
          first_pt ? Point.new(first_pt.x, first_pt.y, srid: geom.srid) : Point.empty(geom.srid)
        end
      when Polygon
        cx, cy, area_sum = polygon_centroid_accum(geom)
        if area_sum.abs > EPS
          Point.new(cx / area_sum, cy / area_sum, srid: geom.srid)
        else
          # Degenerate zero-area polygon fallback to ring centroid
          sx = 0.0
          sy = 0.0
          geom.exterior.each { |p| sx += p.x; sy += p.y }
          Point.new(sx / geom.exterior.size, sy / geom.exterior.size, srid: geom.srid)
        end
      when MultiPolygon
        cx = 0.0
        cy = 0.0
        area_sum = 0.0
        geom.polygons.each do |p|
          next if p.empty?
          px, py, pa = polygon_centroid_accum(p)
          cx += px
          cy += py
          area_sum += pa
        end
        if area_sum.abs > EPS
          Point.new(cx / area_sum, cy / area_sum, srid: geom.srid)
        else
          Point.empty(geom.srid)
        end
      when GeometryCollection
        prims = flatten_primitives(geom)
        return Point.empty(geom.srid) if prims.empty?
        max_dim = prims.max_of(&.dimension)
        top = prims.select { |p| p.dimension == max_dim }
        case max_dim
        when 2
          centroid(MultiPolygon.new(top.map(&.as(Polygon)), srid: geom.srid))
        when 1
          centroid(MultiLineString.new(top.map(&.as(LineString)), srid: geom.srid))
        else
          centroid(MultiPoint.new(top.map(&.as(Point)), srid: geom.srid))
        end
      else
        Point.empty(geom.srid)
      end
    end

    # Computes the minimum axis-aligned bounding box geometry (OGC `ST_Envelope`).
    def self.envelope(geom : Geometry) : Geometry
      return Polygon.empty(geom.srid) if geom.empty?
      bb = geom.bbox
      return Polygon.empty(geom.srid) if bb.empty?
      if (bb.max_x - bb.min_x).abs <= EPS && (bb.max_y - bb.min_y).abs <= EPS
        Point.new(bb.min_x, bb.min_y, srid: geom.srid)
      elsif (bb.max_x - bb.min_x).abs <= EPS || (bb.max_y - bb.min_y).abs <= EPS
        LineString.new([Point.new(bb.min_x, bb.min_y), Point.new(bb.max_x, bb.max_y)], srid: geom.srid)
      else
        Polygon.new([
          Point.new(bb.min_x, bb.min_y),
          Point.new(bb.max_x, bb.min_y),
          Point.new(bb.max_x, bb.max_y),
          Point.new(bb.min_x, bb.max_y),
          Point.new(bb.min_x, bb.min_y),
        ], srid: geom.srid)
      end
    end

    # Computes the 2D convex hull of `geom` using Andrew's monotone chain algorithm.
    def self.convex_hull(geom : Geometry) : Geometry
      return Point.empty(geom.srid) if geom.empty?
      pts = [] of Point
      collect_all_points(geom, pts)
      return Point.empty(geom.srid) if pts.empty?

      pts.sort! do |a, b|
        cmp = a.x <=> b.x
        cmp != 0 ? cmp : (a.y <=> b.y)
      end

      # Deduplicate consecutive equal points
      unique = Array(Point).new(pts.size)
      pts.each do |pt|
        if unique.empty? || !points_equal?(unique.last, pt)
          unique << pt
        end
      end

      return Point.new(unique[0].x, unique[0].y, srid: geom.srid) if unique.size == 1
      return LineString.new([unique[0], unique[1]], srid: geom.srid) if unique.size == 2

      lower = [] of Point
      unique.each do |pt|
        while lower.size >= 2 && cross_2d(lower[-2], lower[-1], pt) <= EPS
          lower.pop
        end
        lower << pt
      end

      upper = [] of Point
      (unique.size - 1).downto(0) do |i|
        pt = unique[i]
        while upper.size >= 2 && cross_2d(upper[-2], upper[-1], pt) <= EPS
          upper.pop
        end
        upper << pt
      end

      lower.pop
      upper.pop
      hull = lower + upper

      if hull.size < 3
        return LineString.new([unique.first, unique.last], srid: geom.srid)
      end

      hull << hull.first
      Polygon.new(hull, srid: geom.srid)
    end

    # Simplifies `geom` using the Ramer-Douglas-Peucker algorithm with `tolerance`.
    def self.simplify(geom : Geometry, tolerance : Float64) : Geometry
      return geom if geom.empty? || tolerance <= 0.0
      case geom
      when Point
        Point.new(geom.x, geom.y, srid: geom.srid)
      when LineString
        LineString.new(rdp_simplify(geom.points, tolerance), srid: geom.srid)
      when Polygon
        ext = simplify_ring(geom.exterior, tolerance)
        holes = geom.holes.compact_map do |h|
          sh = simplify_ring(h, tolerance)
          sh.size >= 4 && ring_area(sh) > EPS ? sh : nil
        end
        Polygon.new(ext, holes, srid: geom.srid)
      when MultiPoint
        MultiPoint.new(geom.points.dup, srid: geom.srid)
      when MultiLineString
        MultiLineString.new(geom.lines.map { |l| simplify(l, tolerance).as(LineString) }, srid: geom.srid)
      when MultiPolygon
        MultiPolygon.new(geom.polygons.map { |p| simplify(p, tolerance).as(Polygon) }, srid: geom.srid)
      when GeometryCollection
        GeometryCollection.new(geom.geometries.map { |g| simplify(g, tolerance) }, srid: geom.srid)
      else
        geom
      end
    end

    # Validates OGC Simple Features topological validity of `geom`:
    # - Coordinates must be finite
    # - LineString: empty or >= 2 points (not collapsed to a single point)
    # - Polygon: >= 4 points when closed, non-zero area, no self-intersections,
    #   holes inside exterior, non-overlapping holes
    # - MultiPolygon: all members valid and pairwise interiors disjoint
    def self.is_valid?(geom : Geometry) : Bool
      return true if geom.empty?
      case geom
      when Point
        geom.x.finite? && geom.y.finite?
      when LineString
        return false unless geom.points.all? { |p| p.x.finite? && p.y.finite? }
        return false if geom.points.size < 2
        # Check not all identical points
        first = geom.points[0]
        geom.points.any? { |p| !points_equal?(p, first) }
      when Polygon
        polygon_valid?(geom)
      when MultiPoint
        geom.points.all? { |p| is_valid?(p) }
      when MultiLineString
        geom.lines.all? { |l| is_valid?(l) }
      when MultiPolygon
        polys = geom.polygons.reject(&.empty?)
        return false unless polys.all? { |p| polygon_valid?(p) }
        n = polys.size
        (0...n).each do |i|
          ((i + 1)...n).each do |j|
            return false if polygon_interiors_intersect?(polys[i], polys[j])
          end
        end
        true
      when GeometryCollection
        geom.geometries.all? { |g| is_valid?(g) }
      else
        false
      end
    end

    # ------------------------------------------------------------------
    # Internal Geometric Primitives
    # ------------------------------------------------------------------

    @[AlwaysInline]
    private def self.points_equal?(a : Point, b : Point) : Bool
      (a.x - b.x).abs <= EPS && (a.y - b.y).abs <= EPS
    end

    @[AlwaysInline]
    private def self.cross_2d(o : Point, a : Point, b : Point) : Float64
      (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
    end

    private def self.flatten_primitives(geom : Geometry) : Array(Geometry)
      acc = [] of Geometry
      collect_primitives(geom, acc)
      acc
    end

    private def self.collect_primitives(geom : Geometry, acc : Array(Geometry)) : Nil
      return if geom.empty?
      case geom
      when Point, LineString, Polygon
        acc << geom
      when MultiPoint
        geom.points.each { |p| acc << p unless p.empty? }
      when MultiLineString
        geom.lines.each { |l| acc << l unless l.empty? }
      when MultiPolygon
        geom.polygons.each { |p| acc << p unless p.empty? }
      when GeometryCollection
        geom.geometries.each { |g| collect_primitives(g, acc) }
      end
    end

    private def self.collect_all_points(geom : Geometry, acc : Array(Point)) : Nil
      return if geom.empty?
      case geom
      when Point
        acc << geom
      when LineString
        acc.concat(geom.points)
      when Polygon
        acc.concat(geom.exterior)
        geom.holes.each { |h| acc.concat(h) }
      when MultiPoint
        geom.points.each { |p| acc << p unless p.empty? }
      when MultiLineString
        geom.lines.each { |l| acc.concat(l.points) unless l.empty? }
      when MultiPolygon
        geom.polygons.each { |p| collect_all_points(p, acc) }
      when GeometryCollection
        geom.geometries.each { |g| collect_all_points(g, acc) }
      end
    end

    private def self.ring_area(ring : Array(Point)) : Float64
      n = ring.size
      return 0.0 if n < 3
      sum = 0.0
      n.times do |i|
        a = ring[i]
        b = ring[(i + 1) % n]
        sum += a.x * b.y - b.x * a.y
      end
      (sum * 0.5).abs
    end

    private def self.signed_ring_area_and_centroid(ring : Array(Point)) : {Float64, Float64, Float64}
      n = ring.size
      return {0.0, 0.0, 0.0} if n < 3
      area2 = 0.0
      cx = 0.0
      cy = 0.0
      n.times do |i|
        a = ring[i]
        b = ring[(i + 1) % n]
        cross = a.x * b.y - b.x * a.y
        area2 += cross
        cx += (a.x + b.x) * cross
        cy += (a.y + b.y) * cross
      end
      area = area2 * 0.5
      if area2.abs <= EPS
        return {0.0, 0.0, 0.0}
      end
      # Return {area_abs * centroid_x, area_abs * centroid_y, area_abs}
      sign = area < 0.0 ? -1.0 : 1.0
      # cx / (3 * area2) * |area| = cx / 6.0 * sign
      {cx / 6.0 * sign, cy / 6.0 * sign, area.abs}
    end

    private def self.polygon_centroid_accum(poly : Polygon) : {Float64, Float64, Float64}
      cx, cy, a = signed_ring_area_and_centroid(poly.exterior)
      poly.holes.each do |hole|
        hx, hy, ha = signed_ring_area_and_centroid(hole)
        cx -= hx
        cy -= hy
        a -= ha
      end
      {cx, cy, a}
    end

    private def self.linestring_centroid_accum(line : LineString) : {Float64, Float64, Float64}
      sx = 0.0
      sy = 0.0
      total_len = 0.0
      each_linestring_segment(line) do |a, b|
        seg_len = Math.hypot(b.x - a.x, b.y - a.y)
        sx += (a.x + b.x) * 0.5 * seg_len
        sy += (a.y + b.y) * 0.5 * seg_len
        total_len += seg_len
      end
      {sx, sy, total_len}
    end

    private def self.each_ring_segment(ring : Array(Point), &block : Point, Point ->) : Nil
      n = ring.size
      return if n < 2
      (n - 1).times do |i|
        yield ring[i], ring[i + 1]
      end
      if ring[0] != ring[n - 1]
        yield ring[n - 1], ring[0]
      end
    end

    private def self.each_linestring_segment(line : LineString, &block : Point, Point ->) : Nil
      pts = line.points
      (pts.size - 1).times do |i|
        yield pts[i], pts[i + 1]
      end
    end

    private def self.each_polygon_segment(poly : Polygon, &block : Point, Point ->) : Nil
      each_ring_segment(poly.exterior) { |a, b| yield a, b }
      poly.holes.each do |hole|
        each_ring_segment(hole) { |a, b| yield a, b }
      end
    end

    @[AlwaysInline]
    private def self.point_on_segment_coords?(px : Float64, py : Float64, ax : Float64, ay : Float64, bx : Float64, by : Float64) : Bool
      min_x = ax < bx ? ax : bx
      max_x = ax > bx ? ax : bx
      return false if px < min_x - EPS || px > max_x + EPS
      min_y = ay < by ? ay : by
      max_y = ay > by ? ay : by
      return false if py < min_y - EPS || py > max_y + EPS

      dx = bx - ax
      dy = by - ay
      len_sq = dx * dx + dy * dy
      if len_sq <= EPS_SQ
        ddx = px - ax
        ddy = py - ay
        return (ddx * ddx + ddy * ddy) <= EPS_SQ
      end
      cross = dx * (py - ay) - dy * (px - ax)
      (cross * cross) <= EPS_SQ * len_sq
    end

    private def self.point_on_segment?(pt : Point, a : Point, b : Point) : Bool
      point_on_segment_coords?(pt.x, pt.y, a.x, a.y, b.x, b.y)
    end

    private def self.point_on_linestring?(pt : Point, line : LineString) : Bool
      return false if pt.empty? || line.empty?
      each_linestring_segment(line) do |a, b|
        return true if point_on_segment?(pt, a, b)
      end
      false
    end

    private def self.linestring_contains_point?(line : LineString, pt : Point) : Bool
      return false unless point_on_linestring?(pt, line)
      return true if line.closed?
      !points_equal?(pt, line.points.first) && !points_equal?(pt, line.points.last)
    end

    # Returns `{strictly_inside_by_ray_cast, on_boundary}` for a pre-closed flat `[x0, y0, x1, y1, ...]` ring.
    private def self.ring_coords_point_status(coords : Array(Float64), px : Float64, py : Float64) : {Bool, Bool}
      len = coords.size
      return {false, false} if len < 4
      ptr = coords.to_unsafe
      inside = false

      ax = ptr[0]
      ay = ptr[1]
      i = 2
      while i < len
        bx = ptr[i]
        by = ptr[i + 1]
        min_y = ay < by ? ay : by
        max_y = ay > by ? ay : by
        if py >= min_y - EPS && py <= max_y + EPS
          min_x = ax < bx ? ax : bx
          max_x = ax > bx ? ax : bx
          if px >= min_x - EPS && px <= max_x + EPS
            dx = bx - ax
            dy = by - ay
            len_sq = dx * dx + dy * dy
            if len_sq <= EPS_SQ
              ddx = px - ax
              ddy = py - ay
              return {false, true} if (ddx * ddx + ddy * ddy) <= EPS_SQ
            else
              cross = dx * (py - ay) - dy * (px - ax)
              return {false, true} if (cross * cross) <= EPS_SQ * len_sq
            end
          end
          if (ay > py) != (by > py)
            x_intersect = (bx - ax) * (py - ay) / (by - ay) + ax
            inside = !inside if px < x_intersect
          end
        end
        ax = bx
        ay = by
        i += 2
      end

      {inside, false}
    end

    private def self.orientation(p : Point, q : Point, r : Point) : Int32
      val = (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
      scale = (q.x - p.x).abs + (q.y - p.y).abs + (r.x - p.x).abs + (r.y - p.y).abs
      tol = EPS * (scale > 1.0 ? scale : 1.0)
      if val > tol
        1
      elsif val < -tol
        -1
      else
        0
      end
    end

    private def self.segments_intersect?(a1 : Point, a2 : Point, b1 : Point, b2 : Point) : Bool
      a_min_x = a1.x < a2.x ? a1.x : a2.x
      a_max_x = a1.x > a2.x ? a1.x : a2.x
      b_min_x = b1.x < b2.x ? b1.x : b2.x
      b_max_x = b1.x > b2.x ? b1.x : b2.x
      return false if b_max_x < a_min_x - EPS || b_min_x > a_max_x + EPS

      a_min_y = a1.y < a2.y ? a1.y : a2.y
      a_max_y = a1.y > a2.y ? a1.y : a2.y
      b_min_y = b1.y < b2.y ? b1.y : b2.y
      b_max_y = b1.y > b2.y ? b1.y : b2.y
      return false if b_max_y < a_min_y - EPS || b_min_y > a_max_y + EPS

      o1 = orientation(a1, a2, b1)
      o2 = orientation(a1, a2, b2)
      o3 = orientation(b1, b2, a1)
      o4 = orientation(b1, b2, a2)

      return true if o1 != o2 && o3 != o4
      return true if o1 == 0 && point_on_segment?(b1, a1, a2)
      return true if o2 == 0 && point_on_segment?(b2, a1, a2)
      return true if o3 == 0 && point_on_segment?(a1, b1, b2)
      return true if o4 == 0 && point_on_segment?(a2, b1, b2)
      false
    end

    # Returns true iff segments strictly cross in their open interiors (excluding shared endpoints).
    private def self.segments_properly_cross?(a1 : Point, a2 : Point, b1 : Point, b2 : Point) : Bool
      o1 = orientation(a1, a2, b1)
      o2 = orientation(a1, a2, b2)
      o3 = orientation(b1, b2, a1)
      o4 = orientation(b1, b2, a2)
      (o1 * o2 < 0) && (o3 * o4 < 0)
    end

    # Collects intersection parameter `t` in `[0.0, 1.0]` along segment `(a, b)` where it meets `(c, d)`.
    private def self.collect_segment_split_params(a : Point, b : Point, c : Point, d : Point, acc : Array(Float64)) : Nil
      return unless segments_intersect?(a, b, c, d)
      rx = b.x - a.x
      ry = b.y - a.y
      sx = d.x - c.x
      sy = d.y - c.y
      r_len_sq = rx * rx + ry * ry
      return if r_len_sq <= EPS_SQ

      denom = rx * sy - ry * sx
      if denom.abs > EPS * (rx.abs + ry.abs + sx.abs + sy.abs + 1.0)
        qpx = c.x - a.x
        qpy = c.y - a.y
        t = (qpx * sy - qpy * sx) / denom
        if t >= -EPS && t <= 1.0 + EPS
          acc << t.clamp(0.0, 1.0)
        end
      else
        # Collinear overlap: project endpoints of (c, d) onto (a, b)
        tc = ((c.x - a.x) * rx + (c.y - a.y) * ry) / r_len_sq
        td = ((d.x - a.x) * rx + (d.y - a.y) * ry) / r_len_sq
        acc << tc.clamp(0.0, 1.0) if tc >= -EPS && tc <= 1.0 + EPS
        acc << td.clamp(0.0, 1.0) if td >= -EPS && td <= 1.0 + EPS
      end
    end

    # Exact segment-in-polygon check: splits `(a, b)` at every intersection with every
    # exterior and hole edge of `poly`, and verifies every split sub-segment midpoint.
    # Returns `{covered, has_strict_interior_point}`.
    private def self.segment_in_polygon_status(poly : Polygon, a : Point, b : Point) : {Bool, Bool}
      return {false, false} unless covers?(poly, a) && covers?(poly, b)
      if points_equal?(a, b)
        return {true, contains?(poly, a)}
      end

      ts = [0.0, 1.0]
      each_polygon_segment(poly) do |c, d|
        collect_segment_split_params(a, b, c, d, ts)
      end
      ts.sort!

      has_int = false
      dx = b.x - a.x
      dy = b.y - a.y
      i = 0
      while i + 1 < ts.size
        t0 = ts[i]
        t1 = ts[i + 1]
        i += 1
        next if t1 - t0 <= EPS
        tm = (t0 + t1) * 0.5
        mid = Point.new(a.x + dx * tm, a.y + dy * tm)
        return {false, false} unless covers?(poly, mid)
        has_int = true if !has_int && contains?(poly, mid)
      end

      {true, has_int}
    end

    private def self.polygon_covers_linestring_detail(poly : Polygon, line : LineString) : {Bool, Bool}
      return {false, false} if poly.empty? || line.empty?
      return {false, false} unless poly.bbox.contains_bbox?(line.bbox, EPS)
      has_int = false
      pts = line.points
      (pts.size - 1).times do |i|
        cov, seg_int = segment_in_polygon_status(poly, pts[i], pts[i + 1])
        return {false, false} unless cov
        has_int = true if seg_int
        if !has_int && i > 0
          has_int = true if contains?(poly, pts[i])
        end
      end
      {true, has_int}
    end

    private def self.polygon_covers_linestring?(poly : Polygon, line : LineString) : Bool
      polygon_covers_linestring_detail(poly, line)[0]
    end

    # Guaranteed strictly-interior sample point for any valid simple polygon ring
    # via scanline midpoint between consecutive distinct vertex Y coordinates.
    private def self.ring_interior_point(ring : Array(Point)) : Point?
      return nil if ring.size < 3
      ys = ring.map(&.y).sort!
      # Deduplicate Y values within EPS
      uniq_y = Array(Float64).new(ys.size)
      ys.each do |y|
        uniq_y << y if uniq_y.empty? || (y - uniq_y.last).abs > EPS
      end
      return nil if uniq_y.size < 2

      # Pick the widest Y interval to maximize numerical stability
      best_idx = 0
      best_gap = -1.0
      (0...(uniq_y.size - 1)).each do |i|
        gap = uniq_y[i + 1] - uniq_y[i]
        if gap > best_gap
          best_gap = gap
          best_idx = i
        end
      end
      ym = (uniq_y[best_idx] + uniq_y[best_idx + 1]) * 0.5

      xs = [] of Float64
      each_ring_segment(ring) do |a, b|
        if (a.y > ym) != (b.y > ym)
          x = a.x + (b.x - a.x) * (ym - a.y) / (b.y - a.y)
          xs << x
        end
      end
      xs.sort!
      return nil if xs.size < 2
      Point.new((xs[0] + xs[1]) * 0.5, ym)
    end

    # Exact `covers?(p1, p2)` handling concave polygons and arbitrary holes in both `p1` and `p2`.
    private def self.polygon_covers_polygon?(p1 : Polygon, p2 : Polygon) : Bool
      return false if p1.empty? || p2.empty?
      return false unless p1.bbox.contains_bbox?(p2.bbox, EPS)

      # 1. Every boundary edge of p2's exterior ring must be completely covered by p1.
      each_ring_segment(p2.exterior) do |a, b|
        cov, _ = segment_in_polygon_status(p1, a, b)
        return false unless cov
      end

      # 2. Every boundary edge of p2's hole rings must also be covered by p1?
      #    Not strictly required (p2's hole can be inside p1's hole!), so we check p1's holes instead:
      #    No point in the interior of any hole of p1 may lie in the interior of p2!
      p1.holes.each do |hole1|
        hole_poly = Polygon.new(hole1)
        next unless hole_poly.bbox.intersects?(p2.bbox)
        return false if polygon_interiors_intersect?(hole_poly, p2)
      end

      # 3. Also ensure p2's interior actually lies inside p1 (catches case where p2's exterior
      #    coincides with a hole of p1 or wraps around an outside cavity).
      if sample = polygon_interior_point(p2)
        return false unless covers?(p1, sample)
      end

      true
    end

    # Finds a point strictly inside `poly` (outside all holes).
    private def self.polygon_interior_point(poly : Polygon) : Point?
      return nil if poly.empty?
      ys = [] of Float64
      poly.exterior.each { |p| ys << p.y }
      poly.holes.each { |h| h.each { |p| ys << p.y } }
      ys.sort!
      uniq_y = Array(Float64).new(ys.size)
      ys.each { |y| uniq_y << y if uniq_y.empty? || (y - uniq_y.last).abs > EPS }
      return nil if uniq_y.size < 2

      (0...(uniq_y.size - 1)).each do |i|
        ym = (uniq_y[i] + uniq_y[i + 1]) * 0.5
        xs = [] of Float64
        each_polygon_segment(poly) do |a, b|
          if (a.y > ym) != (b.y > ym)
            xs << a.x + (b.x - a.x) * (ym - a.y) / (b.y - a.y)
          end
        end
        xs.sort!
        k = 0
        while k + 1 < xs.size
          xm = (xs[k] + xs[k + 1]) * 0.5
          cand = Point.new(xm, ym)
          return cand if contains?(poly, cand)
          k += 1
        end
      end
      nil
    end

    private def self.polygon_has_interior_in_polygon?(p1 : Polygon, p2 : Polygon) : Bool
      if sample = polygon_interior_point(p2)
        return true if contains?(p1, sample)
      end
      area(p2) > EPS
    end

    private def self.linestring_covers_linestring?(l1 : LineString, l2 : LineString) : Bool
      return false if l1.empty? || l2.empty?
      return false unless l1.bbox.contains_bbox?(l2.bbox, EPS)
      each_linestring_segment(l2) do |a, b|
        return false unless point_on_linestring?(a, l1) && point_on_linestring?(b, l1)
        next if points_equal?(a, b)
        ts = [0.0, 1.0]
        each_linestring_segment(l1) do |c, d|
          collect_segment_split_params(a, b, c, d, ts)
        end
        ts.sort!
        dx = b.x - a.x
        dy = b.y - a.y
        i = 0
        while i + 1 < ts.size
          t0 = ts[i]
          t1 = ts[i + 1]
          i += 1
          next if t1 - t0 <= EPS
          tm = (t0 + t1) * 0.5
          mid = Point.new(a.x + dx * tm, a.y + dy * tm)
          return false unless point_on_linestring?(mid, l1)
        end
      end
      true
    end

    private def self.linestring_has_interior_in_linestring?(l1 : LineString, l2 : LineString) : Bool
      each_linestring_segment(l2) do |a, b|
        next if points_equal?(a, b)
        mid = Point.new((a.x + b.x) * 0.5, (a.y + b.y) * 0.5)
        return true if linestring_contains_point?(l1, mid)
      end
      false
    end

    private def self.segment_covered_by_primitives?(a : Point, b : Point, prims : Array(Geometry)) : Bool
      return false unless prims.any? { |p| covers?(p, a) } && prims.any? { |p| covers?(p, b) }
      return true if points_equal?(a, b)
      ts = [0.0, 1.0]
      prims.each do |p|
        case p
        when LineString
          each_linestring_segment(p) { |c, d| collect_segment_split_params(a, b, c, d, ts) }
        when Polygon
          each_polygon_segment(p) { |c, d| collect_segment_split_params(a, b, c, d, ts) }
        end
      end
      ts.sort!
      dx = b.x - a.x
      dy = b.y - a.y
      i = 0
      while i + 1 < ts.size
        t0 = ts[i]
        t1 = ts[i + 1]
        i += 1
        next if t1 - t0 <= EPS
        tm = (t0 + t1) * 0.5
        mid = Point.new(a.x + dx * tm, a.y + dy * tm)
        return false unless prims.any? { |p| covers?(p, mid) }
      end
      true
    end

    private def self.interiors_intersect?(g1 : Geometry, g2 : Geometry) : Bool
      prims1 = flatten_primitives(g1)
      prims2 = flatten_primitives(g2)
      prims1.any? { |p1| prims2.any? { |p2| primitive_interior_intersects?(p1, p2) } }
    end

    private def self.primitive_interior_intersects?(g1 : Geometry, g2 : Geometry) : Bool
      return false unless g1.bbox.intersects?(g2.bbox)
      case {g1, g2}
      when {Point, Point}
        points_equal?(g1, g2)
      when {Point, LineString}
        linestring_contains_point?(g2, g1)
      when {LineString, Point}
        linestring_contains_point?(g1, g2)
      when {Point, Polygon}
        contains?(g2, g1)
      when {Polygon, Point}
        contains?(g1, g2)
      when {LineString, LineString}
        linestring_interiors_intersect?(g1, g2)
      when {LineString, Polygon}
        linestring_interior_intersects_polygon?(g1, g2)
      when {Polygon, LineString}
        linestring_interior_intersects_polygon?(g2, g1)
      when {Polygon, Polygon}
        polygon_interiors_intersect?(g1, g2)
      else
        false
      end
    end

    private def self.linestring_interiors_intersect?(l1 : LineString, l2 : LineString) : Bool
      # Interior of l1 intersects interior of l2 if:
      # 1. Any two segments properly cross, OR
      # 2. Any two segments have 1D collinear overlap, OR
      # 3. Any interior point of l1 lies in the interior of l2 (or vice versa)
      each_linestring_segment(l1) do |a1, a2|
        each_linestring_segment(l2) do |b1, b2|
          return true if segments_properly_cross?(a1, a2, b1, b2)
          return true if segments_have_1d_overlap?(a1, a2, b1, b2)
        end
      end
      l1.points.each_with_index do |pt, idx|
        is_int = l1.closed? || (idx > 0 && idx < l1.points.size - 1)
        return true if is_int && linestring_contains_point?(l2, pt)
      end
      l2.points.each_with_index do |pt, idx|
        is_int = l2.closed? || (idx > 0 && idx < l2.points.size - 1)
        return true if is_int && linestring_contains_point?(l1, pt)
      end
      false
    end

    private def self.segments_have_1d_overlap?(a1 : Point, a2 : Point, b1 : Point, b2 : Point) : Bool
      rx = a2.x - a1.x
      ry = a2.y - a1.y
      r_len_sq = rx * rx + ry * ry
      return false if r_len_sq <= EPS_SQ
      sx = b2.x - b1.x
      sy = b2.y - b1.y
      return false if sx * sx + sy * sy <= EPS_SQ

      # Must be collinear
      return false unless orientation(a1, a2, b1) == 0 && orientation(a1, a2, b2) == 0

      t1 = ((b1.x - a1.x) * rx + (b1.y - a1.y) * ry) / r_len_sq
      t2 = ((b2.x - a1.x) * rx + (b2.y - a1.y) * ry) / r_len_sq
      lo = t1 < t2 ? t1 : t2
      hi = t1 > t2 ? t1 : t2
      ov_lo = lo > 0.0 ? lo : 0.0
      ov_hi = hi < 1.0 ? hi : 1.0
      (ov_hi - ov_lo) * Math.sqrt(r_len_sq) > EPS
    end

    private def self.lines_have_1d_overlap?(g1 : Geometry, g2 : Geometry) : Bool
      p1s = flatten_primitives(g1)
      p2s = flatten_primitives(g2)
      p1s.each do |p1|
        next unless p1.is_a?(LineString)
        p2s.each do |p2|
          next unless p2.is_a?(LineString)
          each_linestring_segment(p1) do |a1, a2|
            each_linestring_segment(p2) do |b1, b2|
              return true if segments_have_1d_overlap?(a1, a2, b1, b2)
            end
          end
        end
      end
      false
    end

    private def self.linestring_interior_intersects_polygon?(line : LineString, poly : Polygon) : Bool
      return false if line.empty? || poly.empty?
      return false unless line.bbox.intersects?(poly.bbox)
      pts = line.points
      (pts.size - 1).times do |i|
        a = pts[i]
        b = pts[i + 1]
        return true if i > 0 && contains?(poly, a)
        next if points_equal?(a, b)
        ts = [0.0, 1.0]
        each_polygon_segment(poly) do |c, d|
          collect_segment_split_params(a, b, c, d, ts)
        end
        ts.sort!
        dx = b.x - a.x
        dy = b.y - a.y
        k = 0
        while k + 1 < ts.size
          t0 = ts[k]
          t1 = ts[k + 1]
          k += 1
          next if t1 - t0 <= EPS
          tm = (t0 + t1) * 0.5
          mid = Point.new(a.x + dx * tm, a.y + dy * tm)
          return true if contains?(poly, mid)
        end
      end
      false
    end

    # Returns true iff the open 2D interiors of `p1` and `p2` have a non-empty intersection.
    private def self.polygon_interiors_intersect?(p1 : Polygon, p2 : Polygon) : Bool
      return false if p1.empty? || p2.empty?
      return false unless p1.bbox.intersects?(p2.bbox)

      # 1. Any proper edge crossing between p1 and p2 guarantees interior overlap
      each_polygon_segment(p1) do |a1, a2|
        each_polygon_segment(p2) do |b1, b2|
          return true if segments_properly_cross?(a1, a2, b1, b2)
        end
      end

      # 2. Any edge of p1 entering p2's interior (or vice versa)
      each_polygon_segment(p1) do |a, b|
        return true if segment_enters_polygon_interior?(a, b, p2)
      end
      each_polygon_segment(p2) do |a, b|
        return true if segment_enters_polygon_interior?(a, b, p1)
      end

      # 3. Scanline interior sample points (catches identical polygons or one fully inside another)
      if s1 = polygon_interior_point(p1)
        return true if contains?(p2, s1)
      end
      if s2 = polygon_interior_point(p2)
        return true if contains?(p1, s2)
      end

      false
    end

    private def self.segment_enters_polygon_interior?(a : Point, b : Point, poly : Polygon) : Bool
      return true if contains?(poly, a) || contains?(poly, b)
      return false if points_equal?(a, b)
      ts = [0.0, 1.0]
      each_polygon_segment(poly) do |c, d|
        collect_segment_split_params(a, b, c, d, ts)
      end
      ts.sort!
      dx = b.x - a.x
      dy = b.y - a.y
      i = 0
      while i + 1 < ts.size
        t0 = ts[i]
        t1 = ts[i + 1]
        i += 1
        next if t1 - t0 <= EPS
        tm = (t0 + t1) * 0.5
        mid = Point.new(a.x + dx * tm, a.y + dy * tm)
        return true if contains?(poly, mid)
      end
      false
    end

    private def self.linestring_intersects_polygon?(line : LineString, poly : Polygon) : Bool
      return false if line.empty? || poly.empty?
      line.points.each do |pt|
        return true if covers?(poly, pt)
      end
      each_linestring_segment(line) do |a1, a2|
        each_polygon_segment(poly) do |b1, b2|
          return true if segments_intersect?(a1, a2, b1, b2)
        end
      end
      false
    end

    private def self.polygon_intersects_polygon?(p1 : Polygon, p2 : Polygon) : Bool
      return false if p1.empty? || p2.empty?
      each_polygon_segment(p1) do |a1, a2|
        each_polygon_segment(p2) do |b1, b2|
          return true if segments_intersect?(a1, a2, b1, b2)
        end
      end
      p1.exterior.each do |pt|
        return true if covers?(p2, pt)
      end
      p2.exterior.each do |pt|
        return true if covers?(p1, pt)
      end
      false
    end

    private def self.point_to_segment_distance(pt : Point, a : Point, b : Point) : Float64
      dx = b.x - a.x
      dy = b.y - a.y
      len_sq = dx * dx + dy * dy
      return Math.hypot(pt.x - a.x, pt.y - a.y) if len_sq <= 0.0
      t = ((pt.x - a.x) * dx + (pt.y - a.y) * dy) / len_sq
      t = 0.0 if t < 0.0
      t = 1.0 if t > 1.0
      proj_x = a.x + t * dx
      proj_y = a.y + t * dy
      Math.hypot(pt.x - proj_x, pt.y - proj_y)
    end

    private def self.segment_to_segment_distance(a1 : Point, a2 : Point, b1 : Point, b2 : Point) : Float64
      return 0.0 if segments_intersect?(a1, a2, b1, b2)
      d1 = point_to_segment_distance(a1, b1, b2)
      d2 = point_to_segment_distance(a2, b1, b2)
      d3 = point_to_segment_distance(b1, a1, a2)
      d4 = point_to_segment_distance(b2, a1, a2)
      m1 = d1 < d2 ? d1 : d2
      m2 = d3 < d4 ? d3 : d4
      m1 < m2 ? m1 : m2
    end

    private def self.point_to_linestring_distance(pt : Point, line : LineString) : Float64
      best = Float64::INFINITY
      each_linestring_segment(line) do |a, b|
        d = point_to_segment_distance(pt, a, b)
        best = d if d < best
      end
      best
    end

    private def self.point_to_polygon_distance(pt : Point, poly : Polygon) : Float64
      return 0.0 if covers?(poly, pt)
      best = Float64::INFINITY
      each_polygon_segment(poly) do |a, b|
        d = point_to_segment_distance(pt, a, b)
        best = d if d < best
      end
      best
    end

    private def self.linestring_to_linestring_distance(l1 : LineString, l2 : LineString) : Float64
      best = Float64::INFINITY
      each_linestring_segment(l1) do |a1, a2|
        each_linestring_segment(l2) do |b1, b2|
          d = segment_to_segment_distance(a1, a2, b1, b2)
          return 0.0 if d == 0.0
          best = d if d < best
        end
      end
      best
    end

    private def self.linestring_to_polygon_distance(line : LineString, poly : Polygon) : Float64
      return 0.0 if linestring_intersects_polygon?(line, poly)
      best = Float64::INFINITY
      each_linestring_segment(line) do |a1, a2|
        each_polygon_segment(poly) do |b1, b2|
          d = segment_to_segment_distance(a1, a2, b1, b2)
          best = d if d < best
        end
      end
      best
    end

    private def self.polygon_to_polygon_distance(p1 : Polygon, p2 : Polygon) : Float64
      return 0.0 if polygon_intersects_polygon?(p1, p2)
      best = Float64::INFINITY
      each_polygon_segment(p1) do |a1, a2|
        each_polygon_segment(p2) do |b1, b2|
          d = segment_to_segment_distance(a1, a2, b1, b2)
          best = d if d < best
        end
      end
      best
    end

    # ------------------------------------------------------------------
    # Ramer-Douglas-Peucker Simplification
    # ------------------------------------------------------------------
    private def self.rdp_simplify(pts : Array(Point), tolerance : Float64) : Array(Point)
      return pts.dup if pts.size <= 2
      keep = Array(Bool).new(pts.size, false)
      keep[0] = true
      keep[pts.size - 1] = true
      rdp_mark(pts, 0, pts.size - 1, tolerance, keep)
      acc = [] of Point
      pts.each_with_index { |pt, i| acc << pt if keep[i] }
      acc
    end

    private def self.rdp_mark(pts : Array(Point), first : Int32, last : Int32, tol : Float64, keep : Array(Bool)) : Nil
      return if last - first <= 1
      a = pts[first]
      b = pts[last]
      max_d = -1.0
      max_idx = first
      ((first + 1)...last).each do |i|
        d = point_to_segment_distance(pts[i], a, b)
        if d > max_d
          max_d = d
          max_idx = i
        end
      end
      if max_d > tol
        keep[max_idx] = true
        rdp_mark(pts, first, max_idx, tol, keep)
        rdp_mark(pts, max_idx, last, tol, keep)
      end
    end

    private def self.simplify_ring(ring : Array(Point), tolerance : Float64) : Array(Point)
      closed = ring.dup
      if !closed.empty? && !points_equal?(closed.first, closed.last)
        closed << closed.first
      end
      return closed if closed.size <= 4
      # Split ring at farthest vertex from closed[0] so RDP doesn't collapse closed start==end
      start = closed[0]
      far_idx = 1
      far_d = -1.0
      (1...(closed.size - 1)).each do |i|
        d = Math.hypot(closed[i].x - start.x, closed[i].y - start.y)
        if d > far_d
          far_d = d
          far_idx = i
        end
      end
      part1 = rdp_simplify(closed[0..far_idx], tolerance)
      part2 = rdp_simplify(closed[far_idx..], tolerance)
      combined = part1 + part2[1..]
      combined.size >= 4 ? combined : closed
    end

    # ------------------------------------------------------------------
    # Polygon Ring Validation
    # ------------------------------------------------------------------
    private def self.polygon_valid?(poly : Polygon) : Bool
      return true if poly.empty?
      return false unless ring_valid?(poly.exterior)
      ext_poly = Polygon.new(poly.exterior)

      hole_polys = Array(Polygon).new(poly.holes.size)
      poly.holes.each do |hole|
        return false unless ring_valid?(hole)
        hp = Polygon.new(hole)
        # Hole must lie completely inside exterior ring (not outside, not crossing exterior)
        return false unless polygon_covers_polygon?(ext_poly, hp)
        # Hole must not touch exterior along a shared 1D edge or enclose the whole exterior
        return false if area(hp) >= area(ext_poly) - EPS
        hole_polys << hp
      end

      # Holes must not overlap or nest inside each other
      hn = hole_polys.size
      (0...hn).each do |i|
        ((i + 1)...hn).each do |j|
          return false if polygon_interiors_intersect?(hole_polys[i], hole_polys[j])
        end
      end

      true
    end

    private def self.ring_valid?(ring : Array(Point)) : Bool
      return false unless ring.all? { |p| p.x.finite? && p.y.finite? }
      # Build closed point array
      closed = ring.dup
      if closed.empty? || !points_equal?(closed.first, closed.last)
        closed << closed.first unless closed.empty?
      end
      # Closed ring must have >= 4 points (3 distinct vertices + closing vertex)
      return false if closed.size < 4
      return false if ring_area(closed) <= EPS

      # Build edge list (m edges)
      m = closed.size - 1
      return false if m < 3
      # Reject zero-length edges
      m.times do |i|
        return false if points_equal?(closed[i], closed[i + 1])
      end

      # Check no self-intersections:
      # - Non-adjacent edges must not intersect at all
      # - Adjacent edges must only meet at their shared vertex (no collinear backtracking overlap)
      m.times do |i|
        a1 = closed[i]
        a2 = closed[i + 1]
        ((i + 1)...m).each do |j|
          b1 = closed[j]
          b2 = closed[j + 1]
          adjacent = (j == i + 1) || (i == 0 && j == m - 1)
          if adjacent
            return false if segments_have_1d_overlap?(a1, a2, b1, b2)
          else
            return false if segments_intersect?(a1, a2, b1, b2)
          end
        end
      end

      true
    end
  end
end
