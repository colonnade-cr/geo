require "geo"

module Colonnade
  module Geo
    # OGC Well-Known Binary (WKB / EWKB) codec delegated to `::Geo::WKB`.
    alias WKB = ::Geo::WKB
  end
end
