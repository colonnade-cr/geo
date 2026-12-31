require "geo"
require "queryflow-engine"
require "./queryflow/geo/geometry"
require "./queryflow/geo/wkb"
require "./queryflow/geo/geohash"
require "./queryflow/geo/rtree"
require "./queryflow/geo/geo_functions"

module QueryFlow
  class Session
    # Registers the vectorized geospatial SQL `ST_*` scalar functions on this
    # session (see `QueryFlow::Geo.register_all` for the complete list of
    # `st_point`, `st_distance`, `st_distance_sphere`, `st_contains`,
    # `st_within`, `st_intersects`, `st_geohash`, and OGC codec/measure UDFs).
    #
    # ```
    # require "queryflow-geo"
    #
    # session = QueryFlow::Session.new
    # session.register_geo_functions
    # batches = session.collect(session.sql("SELECT st_geohash(37.7749, -122.4194, 7)"))
    # batches.each(&.release)
    # ```
    def register_geo_functions : Nil
      Geo.register_all(self)
    end
  end
end
