require "geo"
require "querious-engine"
require "./querious/geo/geometry"
require "./querious/geo/wkb"
require "./querious/geo/geohash"
require "./querious/geo/rtree"
require "./querious/geo/geo_functions"

module Querious
  class Session
    # Registers the vectorized geospatial SQL `ST_*` scalar functions.
    def register_geo_functions : Nil
      Geo.register_all(self)
    end
  end
end
