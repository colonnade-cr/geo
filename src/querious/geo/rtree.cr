require "./geometry"

module Querious
  module Geo
    # Pure-Crystal generic 2D R-Tree spatial index using Guttman's quadratic node split
    # and Hjaltason-Samet best-first k-nearest-neighbor search.
    class RTree(T)
      private struct Entry(T)
        getter bbox : BBox
        getter value : T

        def initialize(@bbox : BBox, @value : T)
        end
      end

      private class Node(T)
        property bbox : BBox
        getter? leaf : Bool
        getter entries : Array(Entry(T))
        getter children : Array(Node(T))

        def initialize(@leaf : Bool)
          @bbox = BBox.new(0.0, 0.0, 0.0, 0.0)
          @entries = [] of Entry(T)
          @children = [] of Node(T)
        end

        def recompute_bbox : Nil
          if @leaf
            return if @entries.empty?
            bb = @entries[0].bbox
            (1...@entries.size).each do |i|
              bb = bb.expand(@entries[i].bbox)
            end
            @bbox = bb
          else
            return if @children.empty?
            bb = @children[0].bbox
            (1...@children.size).each do |i|
              bb = bb.expand(@children[i].bbox)
            end
            @bbox = bb
          end
        end
      end

      private struct HeapItem(T)
        getter dist_sq : Float64
        getter node : Node(T)?
        getter entry : Entry(T)?

        def initialize(@dist_sq : Float64, @node : Node(T)? = nil, @entry : Entry(T)? = nil)
        end
      end

      private class MinHeap(T)
        def initialize
          @data = [] of HeapItem(T)
        end

        def empty? : Bool
          @data.empty?
        end

        def push(item : HeapItem(T)) : Nil
          @data << item
          sift_up(@data.size - 1)
        end

        def pop : HeapItem(T)
          top = @data[0]
          last = @data.pop
          unless @data.empty?
            @data[0] = last
            sift_down(0)
          end
          top
        end

        private def sift_up(idx : Int32) : Nil
          while idx > 0
            parent = (idx - 1) >> 1
            break if @data[parent].dist_sq <= @data[idx].dist_sq
            @data.swap(parent, idx)
            idx = parent
          end
        end

        private def sift_down(idx : Int32) : Nil
          n = @data.size
          loop do
            left = (idx << 1) + 1
            break if left >= n
            right = left + 1
            smallest = (right < n && @data[right].dist_sq < @data[left].dist_sq) ? right : left
            break if @data[idx].dist_sq <= @data[smallest].dist_sq
            @data.swap(idx, smallest)
            idx = smallest
          end
        end
      end

      getter size : Int32
      getter max_entries : Int32
      getter min_entries : Int32

      @root : Node(T)

      def initialize(@max_entries : Int32 = 16)
        raise ArgumentError.new("RTree max_entries must be >= 4, got #{@max_entries}") if @max_entries < 4
        @min_entries = Math.max(2, @max_entries // 2)
        @size = 0
        @root = Node(T).new(leaf: true)
      end

      # Inserts `value` indexed by `bbox`.
      def insert(bbox : BBox, value : T) : Nil
        split_node = insert_recursive(@root, Entry(T).new(bbox, value))
        @size += 1
        if split_node
          new_root = Node(T).new(leaf: false)
          new_root.children << @root
          new_root.children << split_node
          new_root.recompute_bbox
          @root = new_root
        end
      end

      # Returns all values whose bounding boxes intersect `bbox`.
      def query(bbox : BBox) : Array(T)
        results = [] of T
        return results if @size == 0 || !@root.bbox.intersects?(bbox)

        stack = [@root]
        while !stack.empty?
          node = stack.pop
          if node.leaf?
            node.entries.each do |entry|
              results << entry.value if entry.bbox.intersects?(bbox)
            end
          else
            node.children.each do |child|
              stack << child if child.bbox.intersects?(bbox)
            end
          end
        end
        results
      end

      # Returns all values whose bounding boxes contain point `(x, y)`.
      def query_point(x : Float64, y : Float64) : Array(T)
        query(BBox.new(x, y, x, y))
      end

      # Returns up to `k` nearest `{value, distance}` pairs ordered by ascending
      # Euclidean distance from `(x, y)` to each entry's bounding box.
      def nearest(x : Float64, y : Float64, k : Int32) : Array({T, Float64})
        results = [] of {T, Float64}
        return results if k <= 0 || @size == 0

        heap = MinHeap(T).new
        heap.push(HeapItem(T).new(@root.bbox.min_dist_sq(x, y), node: @root))

        while !heap.empty? && results.size < k
          item = heap.pop
          if entry = item.entry
            results << {entry.value, Math.sqrt(item.dist_sq)}
          elsif node = item.node
            if node.leaf?
              node.entries.each do |e|
                heap.push(HeapItem(T).new(e.bbox.min_dist_sq(x, y), entry: e))
              end
            else
              node.children.each do |c|
                heap.push(HeapItem(T).new(c.bbox.min_dist_sq(x, y), node: c))
              end
            end
          end
        end

        results
      end

      private def insert_recursive(node : Node(T), entry : Entry(T)) : Node(T)?
        if node.leaf?
          node.bbox = node.entries.empty? ? entry.bbox : node.bbox.expand(entry.bbox)
          node.entries << entry
          if node.entries.size > @max_entries
            return split_leaf(node)
          end
          nil
        else
          child = choose_child(node, entry.bbox)
          split_child = insert_recursive(child, entry)
          if split_child
            node.children << split_child
            if node.children.size > @max_entries
              return split_internal(node)
            else
              node.recompute_bbox
            end
          else
            node.bbox = node.bbox.expand(entry.bbox)
          end
          nil
        end
      end

      private def choose_child(node : Node(T), bbox : BBox) : Node(T)
        best = node.children[0]
        best_enlargement = best.bbox.enlargement(bbox)
        best_area = best.bbox.area

        (1...node.children.size).each do |i|
          cand = node.children[i]
          enl = cand.bbox.enlargement(bbox)
          if enl < best_enlargement || (enl == best_enlargement && cand.bbox.area < best_area)
            best = cand
            best_enlargement = enl
            best_area = cand.bbox.area
          end
        end
        best
      end

      private def split_leaf(node : Node(T)) : Node(T)
        all = node.entries.dup
        g1, g2 = quadratic_split(all)

        node.entries.clear
        node.entries.concat(g1)
        node.recompute_bbox

        sibling = Node(T).new(leaf: true)
        sibling.entries.concat(g2)
        sibling.recompute_bbox
        sibling
      end

      private def split_internal(node : Node(T)) : Node(T)
        all = node.children.dup
        g1, g2 = quadratic_split(all)

        node.children.clear
        node.children.concat(g1)
        node.recompute_bbox

        sibling = Node(T).new(leaf: false)
        sibling.children.concat(g2)
        sibling.recompute_bbox
        sibling
      end

      # Guttman's quadratic split: picks worst-waste seed pair, then greedily assigns
      # remaining items maximizing enlargement preference while respecting `min_entries`.
      private def quadratic_split(items : Array(U)) : {Array(U), Array(U)} forall U
        n = items.size
        seed1 = 0
        seed2 = 1
        max_waste = -Float64::INFINITY

        (0...(n - 1)).each do |i|
          bi = items[i].bbox
          ai = bi.area
          ((i + 1)...n).each do |j|
            bj = items[j].bbox
            waste = bi.expand(bj).area - ai - bj.area
            if waste > max_waste
              max_waste = waste
              seed1 = i
              seed2 = j
            end
          end
        end

        g1 = [items[seed1]]
        g2 = [items[seed2]]
        bb1 = items[seed1].bbox
        bb2 = items[seed2].bbox

        remaining = Array(U).new(n - 2)
        n.times do |i|
          next if i == seed1 || i == seed2
          remaining << items[i]
        end

        while !remaining.empty?
          if g1.size + remaining.size == @min_entries
            remaining.each { |it| g1 << it }
            break
          end
          if g2.size + remaining.size == @min_entries
            remaining.each { |it| g2 << it }
            break
          end

          # PickNext: item with greatest difference in enlargement between groups
          best_idx = 0
          best_diff = -1.0
          best_d1 = 0.0
          best_d2 = 0.0

          remaining.each_with_index do |it, idx|
            d1 = bb1.enlargement(it.bbox)
            d2 = bb2.enlargement(it.bbox)
            diff = (d1 - d2).abs
            if diff > best_diff
              best_diff = diff
              best_idx = idx
              best_d1 = d1
              best_d2 = d2
            end
          end

          chosen = remaining.delete_at(best_idx)
          assign_to_1 = if best_d1 < best_d2
                          true
                        elsif best_d2 < best_d1
                          false
                        else
                          a1 = bb1.area
                          a2 = bb2.area
                          if a1 < a2
                            true
                          elsif a2 < a1
                            false
                          else
                            g1.size <= g2.size
                          end
                        end

          if assign_to_1
            g1 << chosen
            bb1 = bb1.expand(chosen.bbox)
          else
            g2 << chosen
            bb2 = bb2.expand(chosen.bbox)
          end
        end

        {g1, g2}
      end
    end
  end
end
