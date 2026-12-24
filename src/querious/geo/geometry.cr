require "geo"

module Querious
  # Pure-Crystal geospatial geometry types, WKT/WKB/GeoJSON codecs, Geohash,
  # generic `RTree` spatial index (delegated to `algo-cr/geo`), and vectorized
  # SQL `ST_*` scalar UDFs for Querious.
  #
  # ```
  # require "querious-geo"
  #
  # sf = Querious::Geo::Geometry.from_wkt("POINT(-122.4194 37.7749)").as(Querious::Geo::Point)
  # nyc = Querious::Geo::Point.new(-74.0060, 40.7128)
  # km = Querious::Geo.distance_sphere(sf, nyc) / 1000.0
  #
  # session = Querious::Session.new
  # session.register_geo_functions
  # ```
  module Geo
    # Mean Earth radius in meters (IUGG / PostGIS ST_DistanceSphere).
    EARTH_RADIUS_METERS = ::Geo::EARTH_RADIUS_METERS

    # Error hierarchy delegated to `::Geo`.
    alias Error = ::Geo::Error
    alias ParseError = ::Geo::ParseError
    alias WKTError = ::Geo::WKTError
    alias WKBError = ::Geo::WKBError
    alias GeoJSONError = ::Geo::GeoJSONError
    alias GeohashError = ::Geo::GeohashError

    # Geometry types delegated to `::Geo`.
    alias BBox = ::Geo::BBox
    alias Geometry = ::Geo::Geometry
    alias Point = ::Geo::Point
    alias LineString = ::Geo::LineString
    alias Polygon = ::Geo::Polygon
    alias MultiPoint = ::Geo::MultiPoint
    alias MultiLineString = ::Geo::MultiLineString
    alias MultiPolygon = ::Geo::MultiPolygon
    alias GeometryCollection = ::Geo::GeometryCollection

    # Spatial measures and OGC predicates delegated to `::Geo`.
    def self.distance(a : Geometry, b : Geometry) : Float64
      ::Geo.distance(a, b)
    end

    def self.distance_sphere(p1 : Point, p2 : Point) : Float64
      ::Geo.distance_sphere(p1, p2)
    end

    def self.covers?(poly : Polygon, pt : Point) : Bool
      ::Geo.covers?(poly, pt)
    end

    def self.contains?(poly : Polygon, pt : Point) : Bool
      ::Geo.contains?(poly, pt)
    end

    def self.covers?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.covers?(g1, g2)
    end

    def self.covered_by?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.covered_by?(g1, g2)
    end

    def self.contains?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.contains?(g1, g2)
    end

    def self.within?(pt : Point, poly : Polygon) : Bool
      ::Geo.within?(pt, poly)
    end

    def self.within?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.within?(g1, g2)
    end

    def self.intersects?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.intersects?(g1, g2)
    end

    def self.disjoint?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.disjoint?(g1, g2)
    end

    def self.touches?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.touches?(g1, g2)
    end

    def self.crosses?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.crosses?(g1, g2)
    end

    def self.overlaps?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.overlaps?(g1, g2)
    end

    def self.equals?(g1 : Geometry, g2 : Geometry) : Bool
      ::Geo.equals?(g1, g2)
    end

    def self.dwithin?(g1 : Geometry, g2 : Geometry, dist : Float64) : Bool
      ::Geo.dwithin?(g1, g2, dist)
    end

    def self.area(poly : Polygon) : Float64
      ::Geo.area(poly)
    end

    def self.area(geom : Geometry) : Float64
      ::Geo.area(geom)
    end

    def self.length(geom : Geometry) : Float64
      ::Geo.length(geom)
    end

    def self.perimeter(geom : Geometry) : Float64
      ::Geo.perimeter(geom)
    end

    def self.centroid(geom : Geometry) : Point
      ::Geo.centroid(geom)
    end

    def self.envelope(geom : Geometry) : Geometry
      ::Geo.envelope(geom)
    end

    def self.convex_hull(geom : Geometry) : Geometry
      ::Geo.convex_hull(geom)
    end

    def self.simplify(geom : Geometry, tolerance : Float64) : Geometry
      ::Geo.simplify(geom, tolerance)
    end

    def self.is_valid?(geom : Geometry) : Bool
      ::Geo.is_valid?(geom)
    end
  end
end
