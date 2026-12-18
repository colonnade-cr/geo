require "json"

module Querious
  module Geo
    # Mean Earth radius in meters (IUGG / PostGIS ST_DistanceSphere).
    EARTH_RADIUS_METERS     = 6_371_008.8
    private TWO_EARTH_R     = 2.0 * EARTH_RADIUS_METERS
    private EPS             = 1e-12
    private EPS_SQ          = EPS * EPS
    private DEG_TO_RAD      = Math::PI / 180.0
    private HALF_DEG_TO_RAD = Math::PI / 360.0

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

      def self.from_point(x : Float64, y : Float64) : BBox
        new(x, y, x, y)
      end

      @[AlwaysInline]
      def intersects?(other : BBox) : Bool
        !(other.max_x < @min_x || other.min_x > @max_x ||
          other.max_y < @min_y || other.min_y > @max_y)
      end

      @[AlwaysInline]
      def contains?(x : Float64, y : Float64) : Bool
        x >= @min_x && x <= @max_x && y >= @min_y && y <= @max_y
      end

      @[AlwaysInline]
      def expand(other : BBox) : BBox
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
      abstract def bbox : BBox
      abstract def to_wkt : String
      abstract def to_geojson : String
      abstract def ==(other : Geometry) : Bool

      def to_s(io : IO) : Nil
        io << to_wkt
      end

      # Parses a WKT string (`POINT`, `LINESTRING`, or `POLYGON`).
      def self.from_wkt(wkt : String) : Geometry
        WktParser.new(wkt).parse
      end

      # Parses a GeoJSON geometry object (`Point`, `LineString`, or `Polygon`).
      def self.from_geojson(json_str : String) : Geometry
        any = JSON.parse(json_str)
        obj = any.as_h? || raise ArgumentError.new("GeoJSON geometry must be a JSON object")
        type_val = obj["type"]?.try(&.as_s?) || raise ArgumentError.new("GeoJSON missing string 'type'")
        coords = obj["coordinates"]? || raise ArgumentError.new("GeoJSON missing 'coordinates'")

        case type_val
        when "Point"
          parse_geojson_point(coords)
        when "LineString"
          pts = parse_geojson_point_array(coords)
          LineString.new(pts)
        when "Polygon"
          rings_raw = coords.as_a? || raise ArgumentError.new("GeoJSON Polygon 'coordinates' must be an array of rings")
          raise ArgumentError.new("GeoJSON Polygon must have at least one ring") if rings_raw.empty?
          exterior = parse_geojson_point_array(rings_raw[0])
          holes = [] of Array(Point)
          (1...rings_raw.size).each do |i|
            holes << parse_geojson_point_array(rings_raw[i])
          end
          Polygon.new(exterior, holes)
        else
          raise ArgumentError.new("Unsupported GeoJSON geometry type: #{type_val.inspect}")
        end
      rescue ex : JSON::ParseException
        raise ArgumentError.new("Invalid GeoJSON: #{ex.message}")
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
    end

    # 2D Point (`x` = lon, `y` = lat).
    class Point < Geometry
      getter x : Float64
      getter y : Float64

      def initialize(@x : Float64, @y : Float64)
      end

      def bbox : BBox
        BBox.new(@x, @y, @x, @y)
      end

      def to_wkt : String
        String.build do |io|
          io << "POINT("
          Geometry.write_coord(io, @x)
          io << ' '
          Geometry.write_coord(io, @y)
          io << ')'
        end
      end

      def to_geojson : String
        JSON.build do |json|
          json.object do
            json.field "type", "Point"
            json.field "coordinates" do
              json.array do
                Geometry.write_json_coord(json, @x)
                Geometry.write_json_coord(json, @y)
              end
            end
          end
        end
      end

      def ==(other : Geometry) : Bool
        other.is_a?(Point) && @x == other.x && @y == other.y
      end
    end

    # 2D Polyline consisting of two or more vertices.
    class LineString < Geometry
      getter points : Array(Point)
      getter bbox : BBox

      def initialize(@points : Array(Point))
        raise ArgumentError.new("LineString requires at least 2 points") if @points.size < 2
        @bbox = compute_bbox(@points)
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
        JSON.build do |json|
          json.object do
            json.field "type", "LineString"
            json.field "coordinates" do
              json.array do
                @points.each do |pt|
                  json.array do
                    Geometry.write_json_coord(json, pt.x)
                    Geometry.write_json_coord(json, pt.y)
                  end
                end
              end
            end
          end
        end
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

      def initialize(@exterior : Array(Point), @holes : Array(Array(Point)) = [] of Array(Point))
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
        JSON.build do |json|
          json.object do
            json.field "type", "Polygon"
            json.field "coordinates" do
              json.array do
                Geometry.write_geojson_ring(json, @exterior)
                @holes.each do |hole|
                  Geometry.write_geojson_ring(json, hole)
                end
              end
            end
          end
        end
      end

      def ==(other : Geometry) : Bool
        other.is_a?(Polygon) && @exterior == other.exterior && @holes == other.holes
      end
    end

    # ------------------------------------------------------------------
    # Recursive-Descent WKT Parser
    # ------------------------------------------------------------------
    private struct WktParser
      def initialize(@src : String)
        @pos = 0
        @len = @src.bytesize
      end

      def parse : Geometry
        skip_ws
        kw = read_word.upcase
        geom = case kw
               when "POINT"
                 parse_point
               when "LINESTRING"
                 parse_linestring
               when "POLYGON"
                 parse_polygon
               else
                 raise ArgumentError.new("Unsupported or invalid WKT geometry type: #{kw.inspect}")
               end
        skip_ws
        unless @pos == @len
          raise ArgumentError.new("Unexpected trailing characters in WKT at byte #{@pos}: #{@src[@pos..].inspect}")
        end
        geom
      end

      private def parse_point : Point
        expect('(')
        pt = parse_coord_pair
        expect(')')
        pt
      end

      private def parse_linestring : LineString
        pts = parse_point_list
        LineString.new(pts)
      end

      private def parse_polygon : Polygon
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
    def self.distance(a : Geometry, b : Geometry) : Float64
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
        raise ArgumentError.new("Unsupported geometry pair for distance: #{a.class}, #{b.class}")
      end
    end

    # Computes great-circle distance in meters using the Haversine formula
    # (`Point#x` = longitude in degrees, `Point#y` = latitude in degrees, `R = 6_371_008.8`).
    @[AlwaysInline]
    def self.distance_sphere(p1 : Point, p2 : Point) : Float64
      y1 = p1.y
      y2 = p2.y
      sin_dlat = Math.sin((y2 - y1) * HALF_DEG_TO_RAD)
      sin_dlon = Math.sin((p2.x - p1.x) * HALF_DEG_TO_RAD)
      a = sin_dlat * sin_dlat + Math.cos(y1 * DEG_TO_RAD) * Math.cos(y2 * DEG_TO_RAD) * sin_dlon * sin_dlon
      a = 0.0 if a < 0.0
      a = 1.0 if a > 1.0
      TWO_EARTH_R * Math.asin(Math.sqrt(a))
    end

    # Returns `true` if `pt` lies inside or on the boundary of `poly`
    # (ray-casting with interior hole support and exact boundary check).
    def self.contains?(poly : Polygon, pt : Point) : Bool
      px = pt.x
      py = pt.y
      bb = poly.bbox
      return false if px < bb.min_x - EPS || px > bb.max_x + EPS ||
                      py < bb.min_y - EPS || py > bb.max_y + EPS

      inside_ext, on_ext = ring_coords_point_status(poly.ext_coords, px, py)
      return false unless inside_ext || on_ext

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

    # General containment dispatch for arbitrary `Geometry` pairs.
    def self.contains?(g1 : Geometry, g2 : Geometry) : Bool
      case {g1, g2}
      when {Polygon, Point}
        contains?(g1, g2)
      when {Point, Point}
        (g1.x - g2.x).abs <= EPS && (g1.y - g2.y).abs <= EPS
      when {LineString, Point}
        point_on_linestring?(g2, g1)
      when {Polygon, LineString}
        return false unless g1.bbox.intersects?(g2.bbox)
        g2.points.each do |pt|
          return false unless contains?(g1, pt)
        end
        each_linestring_segment(g2) do |a, b|
          mid = Point.new((a.x + b.x) * 0.5, (a.y + b.y) * 0.5)
          return false unless contains?(g1, mid)
        end
        true
      when {Polygon, Polygon}
        return false unless g1.bbox.intersects?(g2.bbox)
        g2.exterior.each do |pt|
          return false unless contains?(g1, pt)
        end
        each_polygon_segment(g2) do |a, b|
          mid = Point.new((a.x + b.x) * 0.5, (a.y + b.y) * 0.5)
          return false unless contains?(g1, mid)
        end
        true
      else
        false
      end
    end

    # Returns `true` if `pt` is within (inside or on the boundary of) `poly`.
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
      b1 = g1.bbox
      b2 = g2.bbox
      return false if b2.max_x < b1.min_x - EPS || b2.min_x > b1.max_x + EPS ||
                      b2.max_y < b1.min_y - EPS || b2.min_y > b1.max_y + EPS

      case {g1, g2}
      when {Point, Point}
        (g1.x - g2.x).abs <= EPS && (g1.y - g2.y).abs <= EPS
      when {Point, LineString}
        point_on_linestring?(g1, g2)
      when {LineString, Point}
        point_on_linestring?(g2, g1)
      when {Point, Polygon}
        contains?(g2, g1)
      when {Polygon, Point}
        contains?(g1, g2)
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
        false
      end
    end

    # Computes planar area of `poly` via the shoelace formula minus interior holes.
    def self.area(poly : Polygon) : Float64
      total = ring_area(poly.exterior)
      poly.holes.each do |hole|
        total -= ring_area(hole)
      end
      total < 0.0 ? 0.0 : total
    end

    # ------------------------------------------------------------------
    # Internal Geometric Primitives
    # ------------------------------------------------------------------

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
      each_linestring_segment(line) do |a, b|
        return true if point_on_segment?(pt, a, b)
      end
      false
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

    private def self.linestring_intersects_polygon?(line : LineString, poly : Polygon) : Bool
      line.points.each do |pt|
        return true if contains?(poly, pt)
      end
      each_linestring_segment(line) do |a1, a2|
        each_polygon_segment(poly) do |b1, b2|
          return true if segments_intersect?(a1, a2, b1, b2)
        end
      end
      false
    end

    private def self.polygon_intersects_polygon?(p1 : Polygon, p2 : Polygon) : Bool
      each_polygon_segment(p1) do |a1, a2|
        each_polygon_segment(p2) do |b1, b2|
          return true if segments_intersect?(a1, a2, b1, b2)
        end
      end
      p1.exterior.each do |pt|
        return true if contains?(p2, pt)
      end
      p2.exterior.each do |pt|
        return true if contains?(p1, pt)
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
      return 0.0 if contains?(poly, pt)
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
  end
end
