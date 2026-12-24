require "geo"
require "querious-engine"
require "./querious/geo/geometry"
require "./querious/geo/wkb"
require "./querious/geo/geohash"
require "./querious/geo/rtree"
require "./querious/geo/geo_functions"

module Querious
  class Session
    # Registers the vectorized geospatial SQL `ST_*` scalar functions on this
    # session (see `Querious::Geo.register_all` for the complete list of
    # `st_point`, `st_distance`, `st_distance_sphere`, `st_contains`,
    # `st_within`, `st_intersects`, `st_geohash`, and OGC codec/measure UDFs).
    #
    # ```
    # require "querious-geo"
    #
    # session = Querious::Session.new
    # session.register_geo_functions
    # batches = session.collect(session.sql("SELECT st_geohash(37.7749, -122.4194, 7)"))
    # batches.each(&.release)
    # ```
    def register_geo_functions : Nil
      Geo.register_all(self)
    end
  end
end
