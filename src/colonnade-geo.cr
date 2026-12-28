require "geo"
require "colonnade-engine"
require "./colonnade/geo/geometry"
require "./colonnade/geo/wkb"
require "./colonnade/geo/geohash"
require "./colonnade/geo/rtree"
require "./colonnade/geo/geo_functions"

module Colonnade
  class Session
    # Registers the vectorized geospatial SQL `ST_*` scalar functions on this
    # session (see `Colonnade::Geo.register_all` for the complete list of
    # `st_point`, `st_distance`, `st_distance_sphere`, `st_contains`,
    # `st_within`, `st_intersects`, `st_geohash`, and OGC codec/measure UDFs).
    #
    # ```
    # require "colonnade-geo"
    #
    # session = Colonnade::Session.new
    # session.register_geo_functions
    # batches = session.collect(session.sql("SELECT st_geohash(37.7749, -122.4194, 7)"))
    # batches.each(&.release)
    # ```
    def register_geo_functions : Nil
      Geo.register_all(self)
    end
  end
end
