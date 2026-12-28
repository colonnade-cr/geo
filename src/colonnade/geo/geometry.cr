require "geo"

module Colonnade
  # Pure-Crystal geospatial geometry types, WKT/WKB/GeoJSON codecs, Geohash,
  # generic `RTree` spatial index (delegated to `algo-cr/geo`), and vectorized
  # SQL `ST_*` scalar UDFs for Colonnade.
  #
  # ```
  # require "colonnade-geo"
  #
  # sf = Colonnade::Geo::Geometry.from_wkt("POINT(-122.4194 37.7749)").as(Colonnade::Geo::Point)
  # nyc = Colonnade::Geo::Point.new(-74.0060, 40.7128)
  # km = Colonnade::Geo.distance_sphere(sf, nyc) / 1000.0
  #
  # session = Colonnade::Session.new
  # session.register_geo_functions
  # ```
  module Geo
    # Mean Earth radius in meters (IUGG / PostGIS ST_DistanceSphere).
    EARTH_RADIUS_METERS = ::Geo::EARTH_RADIUS_METERS

    # Base error class for geospatial operations, delegated to `::Geo::Error`.
    alias Error = ::Geo::Error
    # Error raised when parsing geospatial text or binary inputs fails, delegated to `::Geo::ParseError`.
    alias ParseError = ::Geo::ParseError
    # Error raised when parsing WKT/EWKT strings fails, delegated to `::Geo::WKTError`.
    alias WKTError = ::Geo::WKTError
    # Error raised when decoding WKB/EWKB binary payloads fails, delegated to `::Geo::WKBError`.
    alias WKBError = ::Geo::WKBError
    # Error raised when parsing GeoJSON payloads fails, delegated to `::Geo::GeoJSONError`.
    alias GeoJSONError = ::Geo::GeoJSONError
    # Error raised when encoding or decoding Geohash strings fails, delegated to `::Geo::GeohashError`.
    alias GeohashError = ::Geo::GeohashError

    # Axis-aligned 2D bounding box delegated to `::Geo::BBox`.
    alias BBox = ::Geo::BBox
    # Abstract base class for OGC 2D geometries delegated to `::Geo::Geometry`.
    alias Geometry = ::Geo::Geometry
    # 2D point geometry delegated to `::Geo::Point`.
    alias Point = ::Geo::Point
    # Ordered sequence of 2D vertices delegated to `::Geo::LineString`.
    alias LineString = ::Geo::LineString
    # 2D polygon geometry with exterior ring and optional interior holes, delegated to `::Geo::Polygon`.
    alias Polygon = ::Geo::Polygon
    # Collection of 2D points delegated to `::Geo::MultiPoint`.
    alias MultiPoint = ::Geo::MultiPoint
    # Collection of 2D linestrings delegated to `::Geo::MultiLineString`.
    alias MultiLineString = ::Geo::MultiLineString
    # Collection of 2D polygons delegated to `::Geo::MultiPolygon`.
    alias MultiPolygon = ::Geo::MultiPolygon
    # Heterogeneous collection of geometries delegated to `::Geo::GeometryCollection`.
    alias GeometryCollection = ::Geo::GeometryCollection

    # Returns the minimum planar Euclidean distance between geometries `a` and `b`.
    #
    # ```
    # a = Colonnade::Geo::Point.new(0.0, 0.0)
    # b = Colonnade::Geo::Point.new(3.0, 4.0)
    # Colonnade::Geo.distance(a, b) # => 5.0
    # ```
    def self.distance(a : Geometry, b : Geometry) : Float64
      ::Geo.distance(a, b)
    end

    # Returns the great-circle Haversine distance in meters between two WGS84
    # lon/lat `Point` geometries (`x = longitude`, `y = latitude`).
    #
    # ```
    # sf = Colonnade::Geo::Point.new(-122.4194, 37.7749)
    # nyc = Colonnade::Geo::Point.new(-74.0060, 40.7128)
    # meters = Colonnade::Geo.distance_sphere(sf, nyc)
    # ```
    def self.distance_sphere(p1 : Point, p2 : Point) : Float64
      ::Geo.distance_sphere(p1, p2)
    end

    # Returns `true` if `poly` covers `pt` (including its boundary).
    def self.covers?(poly : Polygon, pt : Point) : Bool
      ::Geo.covers?(poly, pt)
    end

    # Returns `true` if `poly` strictly contains `pt` (excluding its boundary).
    def self.contains?(poly : Polygon, pt : Point) : Bool
      ::Geo.contains?(poly, pt)
    end

    # Returns `true` if no point of `g2` lies in the exterior of `g1` (OGC `ST_Covers`).
    def self.covers?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.covers?(g1, g2)
    end

    # Returns `true` if `g1` is completely covered by `g2` (OGC `ST_CoveredBy`).
    def self.covered_by?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.covered_by?(g1, g2)
    end

    # Returns `true` if `g1` contains `g2` according to OGC `ST_Contains`.
    #
    # ```
    # box = Colonnade::Geo::Geometry.from_wkt("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
    # pt = Colonnade::Geo::Point.new(5.0, 5.0)
    # Colonnade::Geo.contains?(box, pt) # => true
    # ```
    def self.contains?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.contains?(g1, g2)
    end

    # Returns `true` if `pt` lies strictly within `poly`.
    def self.within?(pt : Point, poly : Polygon) : Bool
      ::Geo.within?(pt, poly)
    end

    # Returns `true` if `g1` lies completely within `g2` (OGC `ST_Within`).
    def self.within?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.within?(g1, g2)
    end

    # Returns `true` if `g1` and `g2` share any point (OGC `ST_Intersects`).
    def self.intersects?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.intersects?(g1, g2)
    end

    # Returns `true` if `g1` and `g2` have no points in common (OGC `ST_Disjoint`).
    def self.disjoint?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.disjoint?(g1, g2)
    end

    # Returns `true` if `g1` and `g2` share at least one boundary point and no interior points (OGC `ST_Touches`).
    def self.touches?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.touches?(g1, g2)
    end

    # Returns `true` if `g1` and `g2` have some, but not all, interior points in common (OGC `ST_Crosses`).
    def self.crosses?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.crosses?(g1, g2)
    end

    # Returns `true` if `g1` and `g2` share space of the same dimension without either containing the other (OGC `ST_Overlaps`).
    def self.overlaps?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.overlaps?(g1, g2)
    end

    # Returns `true` if `g1` and `g2` are topologically equal (OGC `ST_Equals`).
    def self.equals?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.equals?(g1, g2)
    end

    # Returns `true` if the planar distance between `g1` and `g2` is at most `dist` (OGC `ST_DWithin`).
    def self.dwithin?(g1 : Geometry, g2 : Geometry, dist : Float64) : Bool
      ::Geo.dwithin?(g1, g2, dist)
    end

    # Returns the planar area of `poly`.
    def self.area(poly : Polygon) : Float64
      ::Geo.area(poly)
    end

    # Returns the planar area of `geom` (`0.0` for non-areal geometries).
    def self.area(geom : Geometry) : Float64
      ::Geo.area(geom)
    end

    # Returns the planar length of linear geometries (`0.0` for points or polygons).
    def self.length(geom : Geometry) : Float64
      ::Geo.length(geom)
    end

    # Returns the planar perimeter of areal geometries (`0.0` for non-areal geometries).
    def self.perimeter(geom : Geometry) : Float64
      ::Geo.perimeter(geom)
    end

    # Returns the geometric centroid of `geom` as a `Point`.
    def self.centroid(geom : Geometry) : Point
      ::Geo.centroid(geom)
    end

    # Returns the minimum bounding rectangle of `geom` as a `Geometry`.
    def self.envelope(geom : Geometry) : Geometry
      ::Geo.envelope(geom)
    end

    # Returns the convex hull of `geom` as a `Geometry`.
    def self.convex_hull(geom : Geometry) : Geometry
      ::Geo.convex_hull(geom)
    end

    # Simplifies `geom` using the Douglas-Peucker algorithm with the given `tolerance`.
    #
    # ```
    # line = Colonnade::Geo::Geometry.from_wkt("LINESTRING(0 0, 1 0.1, 2 0)")
    # simplified = Colonnade::Geo.simplify(line, 0.5)
    # ```
    def self.simplify(geom : Geometry, tolerance : Float64) : Geometry
      ::Geo.simplify(geom, tolerance)
    end

    # Returns `true` if `geom` is topologically valid according to OGC Simple Features rules.
    def self.is_valid?(geom : Geometry) : Bool
      ::Geo.is_valid?(geom)
    end
  end
end
