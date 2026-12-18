require "./geometry"

module Querious
  module Geo
    # Pure-Crystal generic 2D R*-Tree spatial index with cache-local contiguous
    # bounding-box storage and branch-and-bound k-nearest-neighbor search.
    class RTree(T)
      private class Node(T)
        property bbox : BBox
        getter? leaf : Bool
        getter bboxes : Array(BBox)
        getter values : Array(T)
        getter children : Array(Node(T))

        def initialize(@leaf : Bool, capacity : Int32 = 4)
          @bbox = BBox.new(0.0, 0.0, 0.0, 0.0)
          @bboxes = Array(BBox).new(capacity)
          if @leaf
            @values = Array(T).new(capacity)
            @children = [] of Node(T)
          else
            @values = [] of T
            @children = Array(Node(T)).new(capacity)
          end
        end

        def recompute_bbox : Nil
          n = @bboxes.size
          return if n == 0
          ptr = @bboxes.to_unsafe
          bb = ptr[0]
          i = 1
          while i < n
            bb = bb.expand(ptr[i])
            i += 1
          end
          @bbox = bb
        end
      end

      private struct KnnItem(T)
        getter dist_sq : Float64
        getter value : T

        def initialize(@dist_sq : Float64, @value : T)
        end
      end

      # Fixed-capacity binary max-heap tracking the top-k closest entries during
      # branch-and-bound k-NN search. Uses a stack-allocated buffer for k <= 32
      # to eliminate heap allocations during typical k-NN queries.
      private struct TopKHeap(T)
        getter k : Int32
        getter max_dist_sq : Float64
        getter size : Int32

        @inline_buf : StaticArray(KnnItem(T), 32)
        @heap_buf : Array(KnnItem(T))?

        def initialize(@k : Int32, initial_cap : Int32)
          @size = 0
          @max_dist_sq = Float64::INFINITY
          @inline_buf = uninitialized StaticArray(KnnItem(T), 32)
          @heap_buf = initial_cap > 32 ? Array(KnnItem(T)).new(initial_cap) : nil
        end

        @[AlwaysInline]
        def full? : Bool
          @size == @k
        end

        @[AlwaysInline]
        private def buf_ptr : Pointer(KnnItem(T))
          if hb = @heap_buf
            hb.to_unsafe
          else
            @inline_buf.to_unsafe
          end
        end

        @[AlwaysInline]
        def consider(dist_sq : Float64, value : T) : Nil
          if @size < @k
            if hb = @heap_buf
              hb << KnnItem(T).new(dist_sq, value)
              @size = hb.size
            else
              @inline_buf.to_unsafe[@size] = KnnItem(T).new(dist_sq, value)
              @size += 1
            end
            sift_up(@size - 1)
            if @size == @k
              @max_dist_sq = buf_ptr[0].dist_sq
            end
          elsif dist_sq < @max_dist_sq
            buf_ptr[0] = KnnItem(T).new(dist_sq, value)
            sift_down(0)
            @max_dist_sq = buf_ptr[0].dist_sq
          end
        end

        def into_sorted_results : Array({T, Float64})
          count = @size
          return [] of {T, Float64} if count == 0
          Array({T, Float64}).build(count) do |buf|
            idx = count - 1
            while idx >= 0
              top = pop_max
              buf[idx] = {top.value, Math.sqrt(top.dist_sq)}
              idx -= 1
            end
            count
          end
        end

        private def pop_max : KnnItem(T)
          ptr = buf_ptr
          top = ptr[0]
          @size -= 1
          if @size > 0
            ptr[0] = ptr[@size]
            sift_down(0)
          end
          top
        end

        @[AlwaysInline]
        private def sift_up(idx : Int32) : Nil
          ptr = buf_ptr
          item = ptr[idx]
          item_d = item.dist_sq
          while idx > 0
            parent = (idx - 1) >> 1
            p_item = ptr[parent]
            break if p_item.dist_sq >= item_d
            ptr[idx] = p_item
            idx = parent
          end
          ptr[idx] = item
        end

        @[AlwaysInline]
        private def sift_down(idx : Int32) : Nil
          n = @size
          ptr = buf_ptr
          item = ptr[idx]
          item_d = item.dist_sq
          loop do
            left = (idx << 1) + 1
            break if left >= n
            right = left + 1
            largest = left
            largest_d = ptr[left].dist_sq
            if right < n
              rd = ptr[right].dist_sq
              if rd > largest_d
                largest = right
                largest_d = rd
              end
            end
            break if item_d >= largest_d
            ptr[idx] = ptr[largest]
            idx = largest
          end
          ptr[idx] = item
        end
      end

      getter size : Int32
      getter max_entries : Int32
      getter min_entries : Int32

      @root : Node(T)

      def initialize(@max_entries : Int32 = 16)
        raise ArgumentError.new("RTree max_entries must be >= 4, got #{@max_entries}") if @max_entries < 4
        @min_entries = Math.max(2, (@max_entries * 2) // 5)
        @size = 0
        @root = Node(T).new(leaf: true, capacity: @max_entries + 1)
      end

      # Inserts `value` indexed by `bbox`.
      def insert(bbox : BBox, value : T) : Nil
        split_node = insert_recursive(@root, bbox, value)
        @size += 1
        if split_node
          new_root = Node(T).new(leaf: false, capacity: @max_entries + 1)
          new_root.bboxes << @root.bbox
          new_root.children << @root
          new_root.bboxes << split_node.bbox
          new_root.children << split_node
          new_root.bbox = @root.bbox.expand(split_node.bbox)
          @root = new_root
        end
      end

      # Returns all values whose bounding boxes intersect `bbox`.
      def query(bbox : BBox) : Array(T)
        return [] of T if @size == 0 || !@root.bbox.intersects?(bbox)
        results = Array(T).new(16)
        query_node(@root, bbox.min_x, bbox.min_y, bbox.max_x, bbox.max_y, results)
        results
      end

      # Returns all values whose bounding boxes contain point `(x, y)`.
      def query_point(x : Float64, y : Float64) : Array(T)
        query(BBox.new(x, y, x, y))
      end

      # Returns up to `k` nearest `{value, distance}` pairs ordered by ascending
      # Euclidean distance from `(x, y)` to each entry's bounding box.
      def nearest(x : Float64, y : Float64, k : Int32) : Array({T, Float64})
        return [] of {T, Float64} if k <= 0 || @size == 0
        cap = k < @size ? k : @size
        heap = TopKHeap(T).new(k, cap)
        nearest_dfs(@root, x, y, pointerof(heap))
        heap.into_sorted_results
      end

      private def query_node(
        node : Node(T),
        q_min_x : Float64,
        q_min_y : Float64,
        q_max_x : Float64,
        q_max_y : Float64,
        results : Array(T),
      ) : Nil
        bboxes = node.bboxes
        n = bboxes.size
        bptr = bboxes.to_unsafe
        if node.leaf?
          vptr = node.values.to_unsafe
          i = 0
          while i < n
            bb = bptr[i]
            if bb.max_x >= q_min_x && bb.min_x <= q_max_x &&
               bb.max_y >= q_min_y && bb.min_y <= q_max_y
              results << vptr[i]
            end
            i += 1
          end
        else
          cptr = node.children.to_unsafe
          i = 0
          while i < n
            bb = bptr[i]
            if bb.max_x >= q_min_x && bb.min_x <= q_max_x &&
               bb.max_y >= q_min_y && bb.min_y <= q_max_y
              query_node(cptr[i], q_min_x, q_min_y, q_max_x, q_max_y, results)
            end
            i += 1
          end
        end
      end

      private def nearest_dfs(node : Node(T), x : Float64, y : Float64, heap_ptr : Pointer(TopKHeap(T))) : Nil
        bboxes = node.bboxes
        n = bboxes.size
        bptr = bboxes.to_unsafe

        if node.leaf?
          vptr = node.values.to_unsafe
          i = 0
          while i < n
            d2 = bptr[i].min_dist_sq(x, y)
            if d2 < heap_ptr.value.max_dist_sq || !heap_ptr.value.full?
              heap_ptr.value.consider(d2, vptr[i])
            end
            i += 1
          end
          return
        end

        cptr = node.children.to_unsafe
        if n <= 32
          dists = uninitialized StaticArray(Float64, 32)
          idxs = uninitialized StaticArray(Int32, 32)
          count = 0
          limit = heap_ptr.value.max_dist_sq
          full = heap_ptr.value.full?

          i = 0
          while i < n
            d2 = bptr[i].min_dist_sq(x, y)
            if !full || d2 < limit
              # Insertion sort into ascending distance order
              pos = count
              while pos > 0 && dists.to_unsafe[pos - 1] > d2
                dists.to_unsafe[pos] = dists.to_unsafe[pos - 1]
                idxs.to_unsafe[pos] = idxs.to_unsafe[pos - 1]
                pos -= 1
              end
              dists.to_unsafe[pos] = d2
              idxs.to_unsafe[pos] = i
              count += 1
            end
            i += 1
          end

          j = 0
          while j < count
            d2 = dists.to_unsafe[j]
            break if heap_ptr.value.full? && d2 >= heap_ptr.value.max_dist_sq
            nearest_dfs(cptr[idxs.to_unsafe[j]], x, y, heap_ptr)
            j += 1
          end
        else
          # Fallback for max_entries > 32
          cands = Array({Float64, Int32}).new(n)
          limit = heap_ptr.value.max_dist_sq
          full = heap_ptr.value.full?
          i = 0
          while i < n
            d2 = bptr[i].min_dist_sq(x, y)
            cands << {d2, i} if !full || d2 < limit
            i += 1
          end
          cands.sort_by!(&.[0])
          cands.each do |d2, ci|
            break if heap_ptr.value.full? && d2 >= heap_ptr.value.max_dist_sq
            nearest_dfs(cptr[ci], x, y, heap_ptr)
          end
        end
      end

      private def insert_recursive(node : Node(T), bbox : BBox, value : T) : Node(T)?
        if node.leaf?
          node.bbox = node.bboxes.empty? ? bbox : node.bbox.expand(bbox)
          node.bboxes << bbox
          node.values << value
          if node.bboxes.size > @max_entries
            return split_leaf(node)
          end
          nil
        else
          child_idx = choose_child_index(node, bbox)
          child = node.children.unsafe_fetch(child_idx)
          split_child = insert_recursive(child, bbox, value)
          node.bboxes[child_idx] = child.bbox
          if split_child
            node.bboxes << split_child.bbox
            node.children << split_child
            if node.bboxes.size > @max_entries
              return split_internal(node)
            else
              node.recompute_bbox
            end
          else
            node.bbox = node.bbox.expand(bbox)
          end
          nil
        end
      end

      private def choose_child_index(node : Node(T), bbox : BBox) : Int32
        bboxes = node.bboxes
        n = bboxes.size
        bptr = bboxes.to_unsafe

        # For parents of leaves (R*-Tree heuristic), minimize overlap enlargement
        # when fanout is modest; otherwise minimize area enlargement.
        if node.children.unsafe_fetch(0).leaf? && n <= 32
          best_idx = 0
          best_ovl_enl = Float64::INFINITY
          best_area_enl = Float64::INFINITY
          best_area = Float64::INFINITY

          i = 0
          while i < n
            bb = bptr[i]
            exp = bb.expand(bbox)
            ovl_before = 0.0
            ovl_after = 0.0
            j = 0
            while j < n
              if j != i
                other = bptr[j]
                ovl_before += overlap_area(bb, other)
                ovl_after += overlap_area(exp, other)
              end
              j += 1
            end
            ovl_enl = ovl_after - ovl_before
            area_before = bb.area
            area_enl = exp.area - area_before

            if ovl_enl < best_ovl_enl ||
               (ovl_enl == best_ovl_enl && (area_enl < best_area_enl ||
               (area_enl == best_area_enl && area_before < best_area)))
              best_idx = i
              best_ovl_enl = ovl_enl
              best_area_enl = area_enl
              best_area = area_before
            end
            i += 1
          end
          return best_idx
        end

        best_idx = 0
        best_enl = bptr[0].enlargement(bbox)
        best_area = bptr[0].area
        i = 1
        while i < n
          bb = bptr[i]
          enl = bb.enlargement(bbox)
          if enl < best_enl || (enl == best_enl && bb.area < best_area)
            best_idx = i
            best_enl = enl
            best_area = bb.area
          end
          i += 1
        end
        best_idx
      end

      @[AlwaysInline]
      private def overlap_area(a : BBox, b : BBox) : Float64
        ox = (a.max_x < b.max_x ? a.max_x : b.max_x) - (a.min_x > b.min_x ? a.min_x : b.min_x)
        return 0.0 if ox <= 0.0
        oy = (a.max_y < b.max_y ? a.max_y : b.max_y) - (a.min_y > b.min_y ? a.min_y : b.min_y)
        oy <= 0.0 ? 0.0 : ox * oy
      end

      @[AlwaysInline]
      private def margin(b : BBox) : Float64
        (b.max_x - b.min_x) + (b.max_y - b.min_y)
      end

      # R*-Tree topological axis split: chooses split axis by minimum total margin
      # across all valid partitions, then split index by minimum overlap (tiebreak area).
      private def rstar_split_order(bboxes : Array(BBox)) : {Array(Int32), Int32}
        n = bboxes.size
        bptr = bboxes.to_unsafe

        # Sort indices along X and Y (min coord, tiebreak max coord)
        order_x = Array(Int32).new(n) { |i| i }
        order_x.sort! do |a, b|
          ba = bptr[a]
          bb = bptr[b]
          cmp = ba.min_x <=> bb.min_x
          cmp != 0 ? cmp : (ba.max_x <=> bb.max_x)
        end

        order_y = Array(Int32).new(n) { |i| i }
        order_y.sort! do |a, b|
          ba = bptr[a]
          bb = bptr[b]
          cmp = ba.min_y <=> bb.min_y
          cmp != 0 ? cmp : (ba.max_y <=> bb.max_y)
        end

        margin_x, split_x = evaluate_axis_split(bptr, order_x, n)
        margin_y, split_y = evaluate_axis_split(bptr, order_y, n)

        if margin_x <= margin_y
          {order_x, split_x}
        else
          {order_y, split_y}
        end
      end

      private def evaluate_axis_split(bptr : Pointer(BBox), order : Array(Int32), n : Int32) : {Float64, Int32}
        optr = order.to_unsafe
        prefix = Array(BBox).new(n)
        cur = bptr[optr[0]]
        prefix << cur
        i = 1
        while i < n
          cur = cur.expand(bptr[optr[i]])
          prefix << cur
          i += 1
        end

        suffix = Array(BBox).new(n, cur)
        cur = bptr[optr[n - 1]]
        suffix[n - 1] = cur
        i = n - 2
        while i >= 0
          cur = cur.expand(bptr[optr[i]])
          suffix[i] = cur
          i -= 1
        end

        total_margin = 0.0
        best_k = @min_entries
        best_ovl = Float64::INFINITY
        best_area = Float64::INFINITY

        k = @min_entries
        max_k = n - @min_entries
        while k <= max_k
          b1 = prefix.unsafe_fetch(k - 1)
          b2 = suffix.unsafe_fetch(k)
          total_margin += margin(b1) + margin(b2)
          ovl = overlap_area(b1, b2)
          a = b1.area + b2.area
          if ovl < best_ovl || (ovl == best_ovl && a < best_area)
            best_ovl = ovl
            best_area = a
            best_k = k
          end
          k += 1
        end

        {total_margin, best_k}
      end

      private def split_leaf(node : Node(T)) : Node(T)
        old_bboxes = node.bboxes.dup
        old_values = node.values.dup
        order, split_k = rstar_split_order(old_bboxes)
        n = old_bboxes.size

        node.bboxes.clear
        node.values.clear
        sibling = Node(T).new(leaf: true, capacity: @max_entries + 1)

        i = 0
        while i < split_k
          idx = order.unsafe_fetch(i)
          node.bboxes << old_bboxes.unsafe_fetch(idx)
          node.values << old_values.unsafe_fetch(idx)
          i += 1
        end
        while i < n
          idx = order.unsafe_fetch(i)
          sibling.bboxes << old_bboxes.unsafe_fetch(idx)
          sibling.values << old_values.unsafe_fetch(idx)
          i += 1
        end

        node.recompute_bbox
        sibling.recompute_bbox
        sibling
      end

      private def split_internal(node : Node(T)) : Node(T)
        old_bboxes = node.bboxes.dup
        old_children = node.children.dup
        order, split_k = rstar_split_order(old_bboxes)
        n = old_bboxes.size

        node.bboxes.clear
        node.children.clear
        sibling = Node(T).new(leaf: false, capacity: @max_entries + 1)

        i = 0
        while i < split_k
          idx = order.unsafe_fetch(i)
          node.bboxes << old_bboxes.unsafe_fetch(idx)
          node.children << old_children.unsafe_fetch(idx)
          i += 1
        end
        while i < n
          idx = order.unsafe_fetch(i)
          sibling.bboxes << old_bboxes.unsafe_fetch(idx)
          sibling.children << old_children.unsafe_fetch(idx)
          i += 1
        end

        node.recompute_bbox
        sibling.recompute_bbox
        sibling
      end
    end
  end
end
