require "geo"

module Colonnade
  module Geo
    # Generic 2D R*-Tree spatial index delegated to `::Geo::RTree`.
    alias RTree = ::Geo::RTree
  end
end
