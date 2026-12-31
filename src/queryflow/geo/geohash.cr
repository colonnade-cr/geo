require "geo"

module QueryFlow
  module Geo
    # Standard Base32 Geohash encoder/decoder delegated to `::Geo::Geohash`.
    alias Geohash = ::Geo::Geohash
  end
end
