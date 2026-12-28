require "random/secure"
require "./sync_compat"
require "./dotted_path"
require "./path_parser"
require "./path_segment"

module Pathological
  # High-throughput, non-thrashing, multi-thread-friendly path parser cache.
  #
  # Combines four complementary lock-free-read tiers published via acquire/release
  # copy-on-write tables (so cache hits allocate zero intermediate `String`s and
  # take zero locks):
  #
  # 1. **2-hit promoted, 2-generation whole-path cache (`WholeBucket`)** — hot
  #    repeated paths (static keys or complex filters) return directly in ~5-6 ns
  #    with zero heap allocations. Gated by a 64-slot exact 64-bit recent-hash
  #    filter so one-shot UUIDs never cause false promotions or locking.
  # 2. **Segment-level Prefix Trie with speculative chain shortcuts (`TrieNode`)** —
  #    shares parsed leading segments across paths with common prefixes, including
  #    *both* deep simple prefixes (`tenants.acme.orgs.eng.projects.<id>`) and
  #    complex prefixes (`orders[?(@.status == "open")].items[*].<leaf>`).
  #    Depth-1 anchors cache a speculative multi-segment `ChainShortcut` so deep
  #    or complex prefixes resolve in a single `memcmp` (~2-4 ns) without scanning
  #    intermediate filter/bracket syntax. Nodes with `<= 4` children use direct
  #    zero-hash linear byte matches, with per-node exact 64-bit 2-hit admission
  #    so dynamic IDs never pollute the trie.
  # 3. **Sharded Suffix AST cache (`SuffixBucket`)** — when a prefix match hits
  #    a dynamic segment (`sessions.<uuid>.user.profile.name` or
  #    `sessions.<uuid>.cart[?(@.qty > 1)].sku`), resolves the entire trailing
  #    remainder (dotted *or* complex) in a single lock-free lookup and assembles
  #    `prefix + dynamic + suffix` via `memcpy`.
  # 4. **Sharded `KeySegment` string intern pool (`KeyBucket`)** — reuses short
  #    static key strings (`<= 32` bytes) on cold prefixes and dynamic leaves.
  #
  # Also provides `parse_into(path, target)` to fill a caller-owned scratch
  # `Array(PathSegment)` with zero array/buffer allocations on dynamic paths.
  #
  # Returned `Array(PathSegment)` instances from `parse` may be shared across
  # callers and must be treated as immutable.
  class PathCache
    NUM_BUCKETS              =   16
    MAX_KEYS_PER_BUCKET      =  256 # 4,096 total interned static segments
    MAX_SUFFIX_PER_BKT       =  128 # 2,048 total cached suffix ASTs
    MAX_WHOLE_PER_BKT        =  128 # 2,048 total promoted whole paths per generation
    MAX_INTERN_KEY_LEN       =   32 # Avoid interning long UUIDs/tokens
    MAX_TRIE_COMPLEX_SEG_LEN =   64 # Allow complex segments like `[?(@.status == "open")]` in prefix trie
    MAX_WHOLE_PATH_LEN       =   96 # Avoid whole-path caching huge strings
    MAX_SUFFIX_LEN           =  128 # Avoid suffix caching huge strings
    FAST_STACK_SEGMENTS      =   16
    RECENT_SLOTS             =   64 # Exact 64-bit recent-hash slots per WholeBucket
    TRIE_RECENT_SLOTS        =    8 # Exact 64-bit recent-hash slots per TrieNode
    MAX_TRIE_NODES           = 2048
    MAX_TRIE_DEPTH           =   16
    MAX_CHILDREN_PER_NODE    =   64
    LINEAR_CHILD_THRESHOLD   =    4

    getter whole_path_hits : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter prefix_hits : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter fast_dot_hits : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter segment_hits : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter suffix_hits : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter full_parses : Atomic(Int64) = Atomic(Int64).new(0_i64)

    getter max_segments : Int32?

    private HASH_SEED_0 = Random::Secure.rand(UInt64) | 1_u64
    private HASH_SEED_1 = Random::Secure.rand(UInt64) | 1_u64

    # Per-process randomly seeded word-at-a-time (8-byte + 4-byte + packed tail)
    # fast hash for paths, suffixes, and keys.
    @[AlwaysInline]
    protected def self.hash_bytes_fast(ptr : Pointer(UInt8), n : Int32) : UInt64
      h = HASH_SEED_0 ^ (n.to_u64 &* 0x9e3779b97f4a7c15_u64)
      i = 0
      while i + 8 <= n
        word = (ptr + i).as(Pointer(UInt64)).value
        h ^= word
        h &*= 0xbf58476d1ce4e5b9_u64
        h ^= h >> 31
        i &+= 8
      end
      rem = n - i
      if rem >= 4
        word32 = (ptr + i).as(Pointer(UInt32)).value.to_u64
        h ^= word32
        h &*= 0x94d049bb133111eb_u64
        i &+= 4
        rem &-= 4
      end
      if rem > 0
        tail = ptr[i].to_u64
        tail |= (ptr[i + 1].to_u64 << 8) if rem >= 2
        tail |= (ptr[i + 2].to_u64 << 16) if rem == 3
        h ^= tail ^ HASH_SEED_1
        h &*= 0xbf58476d1ce4e5b9_u64
      end
      h ^ (h >> 33)
    end

    # Compact open-addressing hash table keyed by raw UTF-8 `Bytes`.
    # Immutable once published so concurrent readers need no mutex and allocate zero bytes.
    private class BytesTable(V)
      private struct Entry(V)
        getter key : String
        getter value : V?
        getter hash : UInt64

        def initialize(@key : String = "", @value : V? = nil, @hash : UInt64 = 0_u64)
        end
      end

      getter size : Int32
      @mask : Int32
      @entries : Array(Entry(V))

      def initialize(capacity : Int32 = 8)
        cap = 8
        while cap < capacity
          cap <<= 1
        end
        @entries = Array(Entry(V)).new(cap) { Entry(V).new }
        @mask = cap - 1
        @size = 0
      end

      def initialize(@entries : Array(Entry(V)), @mask : Int32, @size : Int32)
      end

      @[AlwaysInline]
      def get_bytes?(key_bytes : Bytes, h : UInt64) : V?
        return nil if @size == 0
        ptr = @entries.to_unsafe
        mask = @mask
        idx = (h & mask.to_u64).to_i32
        loop do
          entry = ptr[idx]
          v = entry.value
          return nil if v.nil?
          if entry.hash == h && entry.key.to_slice == key_bytes
            return v
          end
          idx = (idx &+ 1) & mask
        end
      end

      # Returns a new immutable table with `(key, value)` inserted (or self if already present).
      def with(key : String, value : V, h : UInt64) : BytesTable(V)
        return self if get_bytes?(key.to_slice, h)

        new_cap = (@size + 1) * 10 >= @entries.size * 7 ? (@entries.size << 1) : @entries.size
        new_mask = new_cap - 1
        new_entries = Array(Entry(V)).new(new_cap) { Entry(V).new }
        new_ptr = new_entries.to_unsafe

        old_ptr = @entries.to_unsafe
        @entries.size.times do |i|
          entry = old_ptr[i]
          next if entry.value.nil?
          insert_raw(new_ptr, new_mask, entry)
        end
        insert_raw(new_ptr, new_mask, Entry(V).new(key, value, h))
        BytesTable(V).new(new_entries, new_mask, @size + 1)
      end

      private def insert_raw(ptr : Pointer(Entry(V)), mask : Int32, entry : Entry(V)) : Nil
        idx = (entry.hash & mask.to_u64).to_i32
        loop do
          if ptr[idx].value.nil?
            ptr[idx] = entry
            return
          end
          idx = (idx &+ 1) & mask
        end
      end
    end

    # Copy-on-write child map for `TrieNode`.
    # Uses direct zero-hash linear prefix matching for `<= 4` children (90%+ of trie nodes),
    # upgrading seamlessly to power-of-2 open addressing for wider fan-out.
    private class ChildTable
      struct Entry
        getter key : String
        getter node : TrieNode?
        getter hash : UInt64

        def initialize(@key : String = "", @node : TrieNode? = nil, @hash : UInt64 = 0_u64)
        end
      end

      EMPTY = new(Array(Entry).new, 0, 0, true)

      getter size : Int32
      getter? linear : Bool
      @mask : Int32
      @entries : Array(Entry)

      def initialize(@entries : Array(Entry), @size : Int32, @mask : Int32, @linear : Bool)
      end

      # Direct zero-hash match at `ptr[pos...size]` when in linear mode (`size <= 4`),
      # avoiding `next_raw_segment` scanning altogether on cache hits.
      @[AlwaysInline]
      def match_linear_at?(ptr : Pointer(UInt8), pos : Int32, size : Int32) : {TrieNode, Int32}?
        n = @size
        return nil if n == 0
        entries = @entries.to_unsafe
        rem = size &- pos
        i = 0
        while i < n
          entry = entries[i]
          key = entry.key
          klen = key.bytesize
          if klen <= rem && Slice.new(ptr + pos, klen) == key.to_slice
            end_pos = pos &+ klen
            if end_pos == size
              return {entry.node.not_nil!, size}
            end
            nb = ptr[end_pos]
            if nb == '.'.ord
              if end_pos &+ 1 < size
                nxt = ptr[end_pos &+ 1] == '.'.ord ? end_pos : end_pos &+ 1
                return {entry.node.not_nil!, nxt}
              end
            elsif nb == '['.ord || nb == '{'.ord
              return {entry.node.not_nil!, end_pos}
            end
          end
          i &+= 1
        end
        nil
      end

      @[AlwaysInline]
      def get_bytes_hashed?(seg_bytes : Bytes, h : UInt64) : TrieNode?
        n = @size
        return nil if n == 0
        ptr = @entries.to_unsafe
        if @linear
          i = 0
          while i < n
            entry = ptr[i]
            if entry.key.to_slice == seg_bytes
              return entry.node
            end
            i &+= 1
          end
          return nil
        end

        mask = @mask
        idx = (h & mask.to_u64).to_i32
        loop do
          entry = ptr[idx]
          node = entry.node
          return nil if node.nil?
          if entry.hash == h && entry.key.to_slice == seg_bytes
            return node
          end
          idx = (idx &+ 1) & mask
        end
      end

      def with(key : String, node : TrieNode, h : UInt64) : ChildTable
        return self if get_bytes_hashed?(key.to_slice, h)

        new_size = @size + 1
        if @linear && new_size <= LINEAR_CHILD_THRESHOLD
          new_entries = Array(Entry).new(new_size)
          @entries.each { |e| new_entries << e }
          new_entries << Entry.new(key, node, h)
          return ChildTable.new(new_entries, new_size, 0, true)
        end

        new_cap = if @linear
                    16
                  elsif new_size * 10 >= @entries.size * 7
                    @entries.size << 1
                  else
                    @entries.size
                  end
        new_mask = new_cap - 1
        new_entries = Array(Entry).new(new_cap) { Entry.new }
        new_ptr = new_entries.to_unsafe

        @entries.each do |entry|
          next if entry.node.nil?
          insert_raw(new_ptr, new_mask, entry)
        end
        insert_raw(new_ptr, new_mask, Entry.new(key, node, h))
        ChildTable.new(new_entries, new_size, new_mask, false)
      end

      private def insert_raw(ptr : Pointer(Entry), mask : Int32, entry : Entry) : Nil
        idx = (entry.hash & mask.to_u64).to_i32
        loop do
          if ptr[idx].node.nil?
            ptr[idx] = entry
            return
          end
          idx = (idx &+ 1) & mask
        end
      end
    end

    # Speculative multi-segment prefix shortcut attached to depth-1 anchor nodes.
    # Matches an entire deep or complex prefix chain (e.g. `acme.orgs.eng.projects`
    # or `[?(@.status == "open")].items[*]`) in a single `memcmp` without scanning
    # intermediate brackets, quotes, or filter syntax.
    private class ChainShortcut
      getter edge : String
      getter target : TrieNode

      def initialize(@edge : String, @target : TrieNode)
      end
    end

    # Reference wrapper around `Atomic(Int32)` so `TrieNode`s share one live counter.
    private class NodeCounter
      @value = Atomic(Int32).new(0)

      @[AlwaysInline]
      def get : Int32
        @value.get(:relaxed)
      end

      @[AlwaysInline]
      def increment : Nil
        @value.add(1, :relaxed)
      end

      @[AlwaysInline]
      def reset : Nil
        @value.set(0, :relaxed)
      end
    end

    # Segment-level prefix trie node storing the pre-parsed immutable prefix up
    # to this node, lock-free children, optional speculative chain shortcut, and
    # an exact 64-bit 2-hit admission gate.
    private class TrieNode
      getter prefix_segments : Array(PathSegment)
      getter depth : Int32
      getter anchor : TrieNode?
      getter rest_from_anchor : String
      @children : Atomic(ChildTable) = Atomic(ChildTable).new(ChildTable::EMPTY)
      @shortcut : Atomic(ChainShortcut?) = Atomic(ChainShortcut?).new(nil)
      @children_full = Atomic(Bool).new(false)
      @recent = StaticArray(UInt64, TRIE_RECENT_SLOTS).new(0_u64)
      @mutex = InternalMutex.new

      def initialize(
        @prefix_segments : Array(PathSegment),
        @depth : Int32,
        @anchor : TrieNode? = nil,
        @rest_from_anchor : String = "",
      )
      end

      @[AlwaysInline]
      def children_table : ChildTable
        @children.get(:acquire)
      end

      @[AlwaysInline]
      def shortcut : ChainShortcut?
        @shortcut.get(:acquire)
      end

      @[AlwaysInline]
      def children_full? : Bool
        @children_full.get(:relaxed)
      end

      def update_shortcut(edge : String, target : TrieNode) : Nil
        return if edge.empty?
        cur = @shortcut.get(:relaxed)
        return if cur && cur.target.depth >= target.depth
        @mutex.synchronize do
          cur = @shortcut.get(:relaxed)
          return if cur && cur.target.depth >= target.depth
          @shortcut.set(ChainShortcut.new(edge, target), :release)
        end
      end

      # Observes a raw segment under this node with a precomputed hash `h` (0 to compute).
      # On 1st sighting, records its exact 64-bit hash lock-free. On 2nd sighting,
      # promotes a new child `TrieNode` holding `prefix_segments + [seg]` and updates
      # the depth-1 anchor's speculative `ChainShortcut`.
      def observe_child(
        raw_ptr : Pointer(UInt8),
        raw_len : Int32,
        is_complex : Bool,
        seg : PathSegment,
        node_count : NodeCounter,
        precomputed_h : UInt64 = 0_u64,
      ) : TrieNode?
        return nil if @depth >= MAX_TRIE_DEPTH || @children_full.get(:relaxed)
        max_len = is_complex ? MAX_TRIE_COMPLEX_SEG_LEN : MAX_INTERN_KEY_LEN
        return nil if raw_len == 0 || raw_len > max_len
        return nil if node_count.get >= MAX_TRIE_NODES

        h = precomputed_h != 0_u64 ? precomputed_h : PathCache.hash_bytes_fast(raw_ptr, raw_len)
        tag = h == 0_u64 ? 1_u64 : h
        slot = ((h >> 8) & (TRIE_RECENT_SLOTS - 1).to_u64).to_i32
        slot_ptr = pointerof(@recent).as(Pointer(UInt64)) + slot
        prev = Atomic::Ops.load(slot_ptr, :monotonic, false)
        if prev != tag
          Atomic::Ops.store(slot_ptr, tag, :monotonic, false)
          return nil
        end

        seg_bytes = Slice.new(raw_ptr, raw_len)
        child_node : TrieNode? = nil
        @mutex.synchronize do
          cur = @children.get(:relaxed)
          if existing = cur.get_bytes_hashed?(seg_bytes, h)
            return existing
          end
          if cur.size >= MAX_CHILDREN_PER_NODE
            @children_full.set(true, :relaxed)
            return nil
          end
          return nil if node_count.get >= MAX_TRIE_NODES

          new_prefix = Array(PathSegment).new(@prefix_segments.size + 1)
          new_prefix.concat(@prefix_segments)
          new_prefix << seg

          raw_key = if is_complex
                      String.new(seg_bytes)
                    elsif ks = seg.as?(KeySegment)
                      ks.key
                    else
                      Pathological.ascii_slice(raw_ptr, raw_len)
                    end

          child_depth = @depth + 1
          child_anchor : TrieNode? = nil
          child_rest = ""
          if child_depth == 2
            child_anchor = self
            child_rest = raw_key
          elsif child_depth > 2
            child_anchor = @anchor
            child_rest = if raw_key.starts_with?('[') || raw_key.starts_with?('{') || raw_key.starts_with?("..")
                           "#{@rest_from_anchor}#{raw_key}"
                         else
                           "#{@rest_from_anchor}.#{raw_key}"
                         end
          end

          child = TrieNode.new(new_prefix, child_depth, child_anchor, child_rest)
          next_table = cur.with(raw_key, child, h)
          @children.set(next_table, :release)
          @children_full.set(true, :relaxed) if next_table.size >= MAX_CHILDREN_PER_NODE
          node_count.increment
          child_node = child
        end

        if (c = child_node) && (anc = c.anchor)
          anc.update_shortcut(c.rest_from_anchor, c)
        end
        child_node
      end

      def clear : Nil
        @mutex.synchronize do
          @children.set(ChildTable::EMPTY, :release)
          @shortcut.set(nil, :release)
          @children_full.set(false, :relaxed)
          base = pointerof(@recent).as(Pointer(UInt64))
          TRIE_RECENT_SLOTS.times { |i| Atomic::Ops.store(base + i, 0_u64, :monotonic, false) }
        end
      end
    end

    # Lock-free read / mutex-guarded copy-on-write bucket for interned `KeySegment`s.
    private class KeyBucket
      @table : Atomic(BytesTable(String)) = Atomic(BytesTable(String)).new(BytesTable(String).new(16))
      @mutex = InternalMutex.new
      @full = Atomic(Bool).new(false)

      @[AlwaysInline]
      def fetch_or_create(ptr : Pointer(UInt8), length : Int32, h : UInt64) : {KeySegment, Bool}
        key_bytes = Slice.new(ptr, length)
        if existing = @table.get(:acquire).get_bytes?(key_bytes, h)
          return {KeySegment.new(existing), true}
        end

        key = Pathological.ascii_slice(ptr, length)
        if @full.get(:relaxed)
          return {KeySegment.new(key), false}
        end

        @mutex.synchronize do
          cur = @table.get(:relaxed)
          if existing = cur.get_bytes?(key_bytes, h)
            return {KeySegment.new(existing), true}
          end
          unless @full.get(:relaxed)
            next_table = cur.with(key, key, h)
            @table.set(next_table, :release)
            @full.set(true, :relaxed) if next_table.size >= MAX_KEYS_PER_BUCKET
          end
          {KeySegment.new(key), false}
        end
      end

      def size : Int32
        @table.get(:acquire).size
      end

      def clear : Nil
        @mutex.synchronize do
          @table.set(BytesTable(String).new(16), :release)
          @full.set(false, :relaxed)
        end
      end
    end

    # Lock-free read / mutex-guarded bucket for reusable suffix ASTs
    # (both dotted tails like `user.profile.name` and complex tails like `cart[?(@.qty > 1)].sku`).
    private class SuffixBucket
      @table : Atomic(BytesTable(Array(PathSegment))) = Atomic(BytesTable(Array(PathSegment))).new(BytesTable(Array(PathSegment)).new(16))
      @mutex = InternalMutex.new

      @[AlwaysInline]
      def get?(suffix_bytes : Bytes, h : UInt64) : Array(PathSegment)?
        @table.get(:acquire).get_bytes?(suffix_bytes, h)
      end

      def fetch_or_parse(
        source : String,
        start : Int32,
        length : Int32,
        h : UInt64,
        max_segments : Int32?,
      ) : {Array(PathSegment), Bool}
        suffix_bytes = Slice.new(source.to_unsafe + start, length)
        if cached = @table.get(:acquire).get_bytes?(suffix_bytes, h)
          return {cached, true}
        end

        parsed = PathParser.parse_slice(source, start, length, max_segments)
        store(source, start, length, suffix_bytes, h, parsed)
        {parsed, false}
      end

      def store(
        source : String,
        start : Int32,
        length : Int32,
        suffix_bytes : Bytes,
        h : UInt64,
        parsed : Array(PathSegment),
      ) : Nil
        @mutex.synchronize do
          cur = @table.get(:relaxed)
          return if cur.get_bytes?(suffix_bytes, h)
          key = (start == 0 && length == source.bytesize) ? source : source.byte_slice(start, length)
          next_table = if cur.size >= MAX_SUFFIX_PER_BKT
                         BytesTable(Array(PathSegment)).new(16).with(key, parsed, h)
                       else
                         cur.with(key, parsed, h)
                       end
          @table.set(next_table, :release)
        end
      end

      def size : Int32
        @table.get(:acquire).size
      end

      def clear : Nil
        @mutex.synchronize do
          @table.set(BytesTable(Array(PathSegment)).new(16), :release)
        end
      end
    end

    # 2-hit promoted, 2-generation whole-path cache bucket (`@hot` + `@warm`).
    # Uses a lock-free 64-slot direct-mapped exact 64-bit recent-hash table so
    # one-shot or streaming high-cardinality paths (e.g. UUIDs) have essentially
    # zero false-positive promotions and never lock or copy the table.
    private class WholeBucket
      @hot : Atomic(BytesTable(Array(PathSegment))) = Atomic(BytesTable(Array(PathSegment))).new(BytesTable(Array(PathSegment)).new(16))
      @warm : Atomic(BytesTable(Array(PathSegment))) = Atomic(BytesTable(Array(PathSegment))).new(BytesTable(Array(PathSegment)).new(8))
      @recent = StaticArray(UInt64, RECENT_SLOTS).new(0_u64)
      @mutex = InternalMutex.new

      @[AlwaysInline]
      def get?(path_bytes : Bytes, h : UInt64) : Array(PathSegment)?
        hot = @hot.get(:acquire)
        return nil if hot.size == 0
        if v = hot.get_bytes?(path_bytes, h)
          return v
        end
        warm = @warm.get(:acquire)
        warm.size == 0 ? nil : warm.get_bytes?(path_bytes, h)
      end

      def observe(path : String, segments : Array(PathSegment), h : UInt64) : Nil
        observe_lazy(path, h) { segments }
      end

      def observe_lazy(path : String, h : UInt64, & : -> Array(PathSegment)) : Nil
        return if path.bytesize > MAX_WHOLE_PATH_LEN

        tag = h == 0_u64 ? 1_u64 : h
        slot = ((h >> 8) & (RECENT_SLOTS - 1).to_u64).to_i32
        slot_ptr = pointerof(@recent).as(Pointer(UInt64)) + slot
        prev = Atomic::Ops.load(slot_ptr, :monotonic, false)
        if prev != tag
          Atomic::Ops.store(slot_ptr, tag, :monotonic, false)
          return
        end

        @mutex.synchronize do
          cur_hot = @hot.get(:relaxed)
          return if cur_hot.get_bytes?(path.to_slice, h)
          segments = yield
          if cur_hot.size >= MAX_WHOLE_PER_BKT
            @warm.set(cur_hot, :release)
            @hot.set(BytesTable(Array(PathSegment)).new(16).with(path, segments, h), :release)
          else
            @hot.set(cur_hot.with(path, segments, h), :release)
          end
        end
      end

      def size : Int32
        @hot.get(:acquire).size + @warm.get(:acquire).size
      end

      def clear : Nil
        @mutex.synchronize do
          @hot.set(BytesTable(Array(PathSegment)).new(16), :release)
          @warm.set(BytesTable(Array(PathSegment)).new(8), :release)
          base = pointerof(@recent).as(Pointer(UInt64))
          RECENT_SLOTS.times { |i| Atomic::Ops.store(base + i, 0_u64, :monotonic, false) }
        end
      end
    end

    def initialize(@max_segments : Int32? = nil, @track_stats : Bool = true)
      @root = TrieNode.new(Array(PathSegment).new, 0)
      @trie_node_count = NodeCounter.new
      @key_buckets = Array(KeyBucket).new(NUM_BUCKETS) { KeyBucket.new }
      @suffix_buckets = Array(SuffixBucket).new(NUM_BUCKETS) { SuffixBucket.new }
      @whole_buckets = Array(WholeBucket).new(NUM_BUCKETS) { WholeBucket.new }
    end

    def parse(path : String) : Array(PathSegment)
      bytes = path.to_slice
      size = bytes.size
      return Array(PathSegment).new if size == 0 || (size == 1 && bytes.to_unsafe[0] == '.'.ord)

      # Tier 1: Lock-free whole-path hit check for short repeated paths.
      whole_h = 0_u64
      whole_bkt : WholeBucket? = nil
      if size <= MAX_WHOLE_PATH_LEN
        whole_h = PathCache.hash_bytes_fast(bytes.to_unsafe, size)
        bkt = @whole_buckets.unsafe_fetch((whole_h & (NUM_BUCKETS - 1).to_u64).to_i32)
        if cached = bkt.get?(bytes, whole_h)
          @whole_path_hits.add(1_i64, :relaxed) if @track_stats
          return cached
        end
        whole_bkt = bkt
      end

      result, dynamic = parse_via_trie(path, bytes.to_unsafe, size, nil)
      check_max_segments(path, result.size)
      whole_bkt.try(&.observe(path, result, whole_h)) unless dynamic
      result
    end

    # Parses `path` into a caller-owned scratch array `target` (clearing it first).
    # Combined with value-type `PathSegment` structs, dynamic UUID paths allocate
    # only the single dynamic key `String` (zero `Array`/buffer allocations).
    def parse_into(path : String, target : Array(PathSegment)) : Array(PathSegment)
      target.clear
      bytes = path.to_slice
      size = bytes.size
      return target if size == 0 || (size == 1 && bytes.to_unsafe[0] == '.'.ord)

      whole_h = 0_u64
      whole_bkt : WholeBucket? = nil
      if size <= MAX_WHOLE_PATH_LEN
        whole_h = PathCache.hash_bytes_fast(bytes.to_unsafe, size)
        bkt = @whole_buckets.unsafe_fetch((whole_h & (NUM_BUCKETS - 1).to_u64).to_i32)
        if cached = bkt.get?(bytes, whole_h)
          @whole_path_hits.add(1_i64, :relaxed) if @track_stats
          target.concat(cached)
          return target
        end
        whole_bkt = bkt
      end

      _, dynamic = parse_via_trie(path, bytes.to_unsafe, size, target)
      check_max_segments(path, target.size)
      if !dynamic && (bkt = whole_bkt)
        bkt.observe_lazy(path, whole_h) { target.dup }
      end
      target
    end

    def clear : Nil
      @root.clear
      @trie_node_count.reset
      @key_buckets.each(&.clear)
      @suffix_buckets.each(&.clear)
      @whole_buckets.each(&.clear)
    end

    def stats : Hash(String, Int64)
      interned = @key_buckets.sum(&.size).to_i64
      suffixes = @suffix_buckets.sum(&.size).to_i64
      whole = @whole_buckets.sum(&.size).to_i64
      Hash(String, Int64){
        "trie_nodes"        => @trie_node_count.get.to_i64,
        "interned_segments" => interned,
        "suffix_entries"    => suffixes,
        "whole_entries"     => whole,
        "whole_path_hits"   => @whole_path_hits.get(:relaxed),
        "prefix_hits"       => @prefix_hits.get(:relaxed),
        "fast_dot_hits"     => @fast_dot_hits.get(:relaxed),
        "segment_hits"      => @segment_hits.get(:relaxed),
        "suffix_hits"       => @suffix_hits.get(:relaxed),
        "full_parses"       => @full_parses.get(:relaxed),
      }
    end

    @[AlwaysInline]
    private def check_max_segments(path : String, count : Int32) : Nil
      if max = @max_segments
        if count > max
          raise InvalidPathError.new(path, nil, "Path has #{count} segments, the limit is #{max}")
        end
      end
    end

    # Tier 2 + Tier 3 + Tier 4 resolution starting from the Prefix Trie.
    # Returns `{segments, saw_dynamic_long_segment}`.
    private def parse_via_trie(
      path : String,
      ptr : Pointer(UInt8),
      size : Int32,
      target : Array(PathSegment)?,
    ) : {Array(PathSegment), Bool}
      node = @root
      pos = 0
      seg_start = 0
      seg_len = 0
      next_pos = 0
      seg_kind = 0_u8
      seg_h = 0_u64

      # Walk the Prefix Trie with direct linear matching + speculative chain shortcuts.
      while pos < size
        # On depth-1 anchors (e.g. `tenants`, `orders`), try the single-`memcmp`
        # multi-segment ChainShortcut first to skip intermediate nodes & filter scanning!
        if sc = node.shortcut
          edge = sc.edge
          elen = edge.bytesize
          if pos &+ elen <= size && Slice.new(ptr + pos, elen) == edge.to_slice
            end_pos = pos &+ elen
            if end_pos == size
              node = sc.target
              pos = size
              break
            end
            nb = ptr[end_pos]
            if nb == '.'.ord
              if end_pos &+ 1 < size
                node = sc.target
                pos = ptr[end_pos &+ 1] == '.'.ord ? end_pos : end_pos &+ 1
                next
              end
            elsif nb == '['.ord || nb == '{'.ord
              node = sc.target
              pos = end_pos
              next
            end
          end
        end

        ct = node.children_table
        if ct.size > 0 && ct.linear?
          if matched = ct.match_linear_at?(ptr, pos, size)
            node = matched[0]
            pos = matched[1]
            next
          end
          # Linear miss: scan the single unmatched segment once and stop!
          seg_start, seg_len, next_pos, seg_kind = next_raw_segment(ptr, pos, size)
          if seg_kind == 0_u8
            @full_parses.add(1_i64, :relaxed) if @track_stats
            res = target ? PathParser.parse_slice_into(path, 0, size, target, @max_segments) : PathParser.parse_slice(path, 0, size, @max_segments)
            return {res, false}
          end
          break
        end

        # Either leaf node (`ct.size == 0`) or hash-table node (`!ct.linear?`).
        seg_start, seg_len, next_pos, seg_kind = next_raw_segment(ptr, pos, size)
        if seg_kind == 0_u8
          @full_parses.add(1_i64, :relaxed) if @track_stats
          res = target ? PathParser.parse_slice_into(path, 0, size, target, @max_segments) : PathParser.parse_slice(path, 0, size, @max_segments)
          return {res, false}
        end

        if ct.size == 0 || (seg_kind == 1_u8 && seg_len > MAX_INTERN_KEY_LEN)
          break
        end

        seg_h = PathCache.hash_bytes_fast(ptr + seg_start, seg_len)
        if child = ct.get_bytes_hashed?(Slice.new(ptr + seg_start, seg_len), seg_h)
          node = child
          pos = next_pos
          seg_h = 0_u64
        else
          break
        end
      end

      prefix = node.prefix_segments
      depth = node.depth

      # Full exact match in the Prefix Trie!
      if pos >= size
        if @track_stats
          @prefix_hits.add(1_i64, :relaxed)
          @segment_hits.add(depth.to_i64, :relaxed) if depth > 0
        end
        if buf = target
          buf.concat(prefix)
          return {buf, false}
        end
        return {prefix, false}
      end

      rem_len = size &- next_pos
      is_dynamic_long = (seg_kind == 1_u8 && seg_len > MAX_INTERN_KEY_LEN)

      # Case 1: The single unmatched segment is the final segment of the path
      # (e.g. `tenants.acme.orgs.eng.projects.<uuid>` or `orders[?(@.status == "open")].items[*].qty`).
      if rem_len == 0
        @prefix_hits.add(1_i64, :relaxed) if depth > 0 && @track_stats
        if seg_kind == 1_u8
          @fast_dot_hits.add(1_i64, :relaxed) if @track_stats
          mid_seg, hit, used_h = resolve_key_segment_hashed(ptr + seg_start, seg_len, seg_h)
          check_max_segments(path, depth + 1)

          result = if buf = target
                     buf.concat(prefix)
                     buf << mid_seg
                     buf
                   else
                     arr = Array(PathSegment).new(depth + 1)
                     arr.concat(prefix)
                     arr << mid_seg
                     arr
                   end

          if @track_stats
            reused = depth.to_i64 + (hit ? 1_i64 : 0_i64)
            @segment_hits.add(reused, :relaxed) if reused > 0
          end
          unless is_dynamic_long || node.children_full?
            node.observe_child(ptr + seg_start, seg_len, false, mid_seg, @trie_node_count, used_h)
          end
          return {result, is_dynamic_long}
        else
          suffix_h = seg_h != 0_u64 ? seg_h : PathCache.hash_bytes_fast(ptr + seg_start, seg_len)
          sbkt = @suffix_buckets.unsafe_fetch((suffix_h & (NUM_BUCKETS - 1).to_u64).to_i32)
          tail, hit = sbkt.fetch_or_parse(path, seg_start, seg_len, suffix_h, @max_segments)
          @suffix_hits.add(1_i64, :relaxed) if hit && @track_stats
          check_max_segments(path, depth + tail.size)

          result = if buf = target
                     buf.concat(prefix)
                     buf.concat(tail)
                     buf
                   else
                     arr = Array(PathSegment).new(depth + tail.size)
                     arr.concat(prefix)
                     arr.concat(tail)
                     arr
                   end

          if @track_stats && depth > 0
            @segment_hits.add(depth.to_i64, :relaxed)
          end
          if tail.size == 1 && !node.children_full?
            node.observe_child(ptr + seg_start, seg_len, true, tail.unsafe_fetch(0), @trie_node_count, suffix_h)
          end
          return {result, false}
        end
      end

      # Case 2: Matched a prefix (`depth > 0`), stopped at 1 dynamic/unmatched segment,
      # and there is a trailing remainder (`sessions.<uuid>.user.profile.name` or
      # `sessions.<uuid>.cart[?(@.qty > 1)].sku`).
      if depth > 0
        @prefix_hits.add(1_i64, :relaxed) if @track_stats
        res = resolve_prefix_mid_suffix(path, ptr, size, node, seg_start, seg_len, seg_kind, seg_h, next_pos, rem_len, target)
        return {res, is_dynamic_long}
      end

      # Case 3: Cold root (`depth == 0`) — split simple-key prefix + complex suffix,
      # intern segments via KeyBucket, cache complex suffix in SuffixBucket, and
      # observe the first segment on `@root` so subsequent calls enter the Prefix Trie.
      res = parse_cold_root(path, ptr, size, seg_start, seg_len, seg_kind, target)
      {res, is_dynamic_long}
    end

    # Resolves `prefix + mid + suffix` using SuffixBucket for the entire trailing remainder.
    private def resolve_prefix_mid_suffix(
      path : String,
      ptr : Pointer(UInt8),
      size : Int32,
      node : TrieNode,
      seg_start : Int32,
      seg_len : Int32,
      seg_kind : UInt8,
      seg_h : UInt64,
      next_pos : Int32,
      rem_len : Int32,
      target : Array(PathSegment)?,
    ) : Array(PathSegment)
      prefix = node.prefix_segments
      depth = node.depth

      mid_hit = false
      used_h = seg_h
      mid_single : PathSegment? = nil
      mid_multi : Array(PathSegment)? = nil

      if seg_kind == 1_u8
        mid_seg, mid_hit, used_h = resolve_key_segment_hashed(ptr + seg_start, seg_len, seg_h)
        mid_single = mid_seg
      else
        parsed_mid = PathParser.parse_slice(path, seg_start, seg_len, @max_segments)
        if parsed_mid.size == 1
          mid_single = parsed_mid.unsafe_fetch(0)
        else
          mid_multi = parsed_mid
        end
      end

      # Resolve the remainder via SuffixBucket (handles BOTH dotted and complex tails in 1 probe!)
      suffix_hit = false
      suffix : Array(PathSegment)
      if rem_len <= MAX_SUFFIX_LEN
        suffix_h = PathCache.hash_bytes_fast(ptr + next_pos, rem_len)
        sbkt = @suffix_buckets.unsafe_fetch((suffix_h & (NUM_BUCKETS - 1).to_u64).to_i32)
        if cached_suf = sbkt.get?(Slice.new(ptr + next_pos, rem_len), suffix_h)
          suffix = cached_suf
          suffix_hit = true
        else
          suffix = parse_suffix_with_interning(path, ptr, next_pos, rem_len)
          sbkt.store(path, next_pos, rem_len, Slice.new(ptr + next_pos, rem_len), suffix_h, suffix)
        end
      else
        suffix = parse_suffix_with_interning(path, ptr, next_pos, rem_len)
      end

      mid_count = mid_single ? 1 : mid_multi.not_nil!.size
      total = depth + mid_count + suffix.size
      check_max_segments(path, total)

      result = if buf = target
                 buf.concat(prefix)
                 if ms = mid_single
                   buf << ms
                 else
                   buf.concat(mid_multi.not_nil!)
                 end
                 buf.concat(suffix)
                 buf
               else
                 arr = Array(PathSegment).new(total)
                 arr.concat(prefix)
                 if ms = mid_single
                   arr << ms
                 else
                   arr.concat(mid_multi.not_nil!)
                 end
                 arr.concat(suffix)
                 arr
               end

      if @track_stats
        @suffix_hits.add(1_i64, :relaxed) if suffix_hit
        reused = depth.to_i64 + (mid_hit ? 1_i64 : 0_i64) + (suffix_hit ? suffix.size.to_i64 : 0_i64)
        @segment_hits.add(reused, :relaxed) if reused > 0
      end

      if (ms = mid_single) && !node.children_full? && !(seg_kind == 1_u8 && seg_len > MAX_INTERN_KEY_LEN)
        if promoted = node.observe_child(ptr + seg_start, seg_len, seg_kind == 2_u8, ms, @trie_node_count, used_h)
          if suffix.size > 0
            n_start, n_len, _, n_kind = next_raw_segment(ptr, next_pos, size)
            if n_kind != 0_u8
              promoted.observe_child(ptr + n_start, n_len, n_kind == 2_u8, suffix.unsafe_fetch(0), @trie_node_count)
            end
          end
        end
      end

      result
    end

    private def parse_suffix_with_interning(
      path : String,
      ptr : Pointer(UInt8),
      start : Int32,
      length : Int32,
    ) : Array(PathSegment)
      _, expr_start = PathParser.split_simple_prefix(Slice.new(ptr + start, length))
      if expr_start == length
        return parse_dotted_slice_interned(ptr + start, length)
      end
      PathParser.parse_slice(path, start, length, @max_segments)
    end

    private def parse_dotted_slice_interned(ptr : Pointer(UInt8), length : Int32) : Array(PathSegment)
      segs = Array(PathSegment).new(4)
      seg_start = 0
      i = 0
      while i < length
        if ptr[i] == '.'.ord
          seg, _ = resolve_key_segment(ptr + seg_start, i - seg_start)
          segs << seg
          seg_start = i &+ 1
        end
        i &+= 1
      end
      seg, _ = resolve_key_segment(ptr + seg_start, length - seg_start)
      segs << seg
      segs
    end

    # Cold root path (`depth == 0`): single-pass scan of leading simple keys +
    # optional complex suffix, seeding `@root` for future prefix trie hits.
    private def parse_cold_root(
      path : String,
      ptr : Pointer(UInt8),
      size : Int32,
      first_start : Int32,
      first_len : Int32,
      first_kind : UInt8,
      target : Array(PathSegment)?,
    ) : Array(PathSegment)
      table = KEY_BYTE_TABLE.to_unsafe
      offsets = uninitialized StaticArray(Int32, FAST_STACK_SEGMENTS)
      lengths = uninitialized StaticArray(Int32, FAST_STACK_SEGMENTS)

      seg_count = 0
      seg_start = 0
      last_dot = -1
      keys_end = size
      expr_start = size
      i = 0

      while i < size
        b = ptr[i]
        kind = table[b]
        if kind == 1_u8
          i &+= 1
          next
        elsif kind == 2_u8
          if i == last_dot + 1
            pos = Math.max(last_dot, 0)
            keys_end = pos
            expr_start = pos
            break
          end
          if seg_count < FAST_STACK_SEGMENTS
            offsets.to_unsafe[seg_count] = seg_start
            lengths.to_unsafe[seg_count] = i - seg_start
          end
          seg_count &+= 1
          last_dot = i
          seg_start = i &+ 1
          i &+= 1
          next
        elsif b == '['.ord && i > last_dot + 1
          if seg_count < FAST_STACK_SEGMENTS
            offsets.to_unsafe[seg_count] = seg_start
            lengths.to_unsafe[seg_count] = i - seg_start
          end
          seg_count &+= 1
          keys_end = i
          expr_start = i
          break
        else
          keys_end = Math.max(last_dot, 0)
          expr_start = last_dot + 1
          break
        end
      end

      if expr_start == size
        if last_dot == size - 1
          @full_parses.add(1_i64, :relaxed) if @track_stats
          return target ? PathParser.parse_slice_into(path, 0, size, target, @max_segments) : PathParser.parse_slice(path, 0, size, @max_segments)
        end
        if seg_count < FAST_STACK_SEGMENTS
          offsets.to_unsafe[seg_count] = seg_start
          lengths.to_unsafe[seg_count] = size - seg_start
        end
        seg_count &+= 1

        @fast_dot_hits.add(1_i64, :relaxed) if @track_stats
        result = build_key_segments(path, ptr, keys_end, seg_count, 0, offsets, lengths, target)
        if result.size > 0
          @root.observe_child(ptr + first_start, first_len, first_kind == 2_u8, result.unsafe_fetch(0), @trie_node_count)
        end
        return result
      end

      if keys_end == 0
        @full_parses.add(1_i64, :relaxed) if @track_stats
        result = target ? PathParser.parse_slice_into(path, expr_start, size - expr_start, target, @max_segments) : PathParser.parse_slice(path, expr_start, size - expr_start, @max_segments)
        if result.size > 0 && first_kind != 0_u8
          @root.observe_child(ptr + first_start, first_len, first_kind == 2_u8, result.unsafe_fetch(0), @trie_node_count)
        end
        return result
      end

      suffix_len = size - expr_start
      suffix_h = PathCache.hash_bytes_fast(ptr + expr_start, suffix_len)
      sbkt = @suffix_buckets.unsafe_fetch((suffix_h & (NUM_BUCKETS - 1).to_u64).to_i32)
      suffix, hit = sbkt.fetch_or_parse(path, expr_start, suffix_len, suffix_h, @max_segments)
      @suffix_hits.add(1_i64, :relaxed) if hit && @track_stats

      combined = build_key_segments(path, ptr, keys_end, seg_count, suffix.size, offsets, lengths, target)
      combined.concat(suffix)
      if combined.size > 0
        @root.observe_child(ptr + first_start, first_len, first_kind == 2_u8, combined.unsafe_fetch(0), @trie_node_count)
      end
      combined
    end

    private def build_key_segments(
      path : String,
      ptr : Pointer(UInt8),
      keys_end : Int32,
      seg_count : Int32,
      extra_capacity : Int32,
      offsets : StaticArray(Int32, FAST_STACK_SEGMENTS),
      lengths : StaticArray(Int32, FAST_STACK_SEGMENTS),
      target : Array(PathSegment)?,
    ) : Array(PathSegment)
      check_max_segments(path, seg_count + extra_capacity)
      segs = target || Array(PathSegment).new(seg_count + extra_capacity)
      hits = 0_i64

      if seg_count <= FAST_STACK_SEGMENTS
        k = 0
        while k < seg_count
          len = lengths.unsafe_fetch(k)
          off = offsets.unsafe_fetch(k)
          seg, hit = resolve_key_segment(ptr + off, len)
          hits &+= 1 if hit
          segs << seg
          k &+= 1
        end
      else
        start = 0
        i = 0
        while i < keys_end
          if ptr[i] == '.'.ord
            seg, hit = resolve_key_segment(ptr + start, i - start)
            hits &+= 1 if hit
            segs << seg
            start = i &+ 1
          end
          i &+= 1
        end
        seg, hit = resolve_key_segment(ptr + start, keys_end - start)
        hits &+= 1 if hit
        segs << seg
      end

      @segment_hits.add(hits, :relaxed) if hits > 0 && @track_stats
      segs
    end

    @[AlwaysInline]
    private def resolve_key_segment(seg_ptr : Pointer(UInt8), len : Int32) : {KeySegment, Bool}
      seg, hit, _ = resolve_key_segment_hashed(seg_ptr, len, 0_u64)
      {seg, hit}
    end

    @[AlwaysInline]
    private def resolve_key_segment_hashed(seg_ptr : Pointer(UInt8), len : Int32, precomputed_h : UInt64) : {KeySegment, Bool, UInt64}
      if len > MAX_INTERN_KEY_LEN
        {KeySegment.new(Pathological.ascii_slice(seg_ptr, len)), false, 0_u64}
      else
        h = precomputed_h != 0_u64 ? precomputed_h : PathCache.hash_bytes_fast(seg_ptr, len)
        bkt = @key_buckets.unsafe_fetch((h & (NUM_BUCKETS - 1).to_u64).to_i32)
        seg, hit = bkt.fetch_or_create(seg_ptr, len, h)
        {seg, hit, h}
      end
    end

    # Scans a single canonical top-level segment from `ptr[pos...size]` with zero allocations.
    # Returns `{seg_start, seg_len, next_pos, kind}`:
    # - `kind == 0`: unsupported/whitespace/malformed (caller delegates to `PathParser`)
    # - `kind == 1`: simple key (`[A-Za-z0-9_-]+`)
    # - `kind == 2`: complex segment (`[...]`, `{...}`, `..key`, `..`)
    private def next_raw_segment(ptr : Pointer(UInt8), pos : Int32, size : Int32) : {Int32, Int32, Int32, UInt8}
      table = KEY_BYTE_TABLE.to_unsafe
      b = ptr[pos]
      kind = table[b]

      if kind == 1_u8
        start = pos
        i = pos &+ 1
        while i < size && table[ptr[i]] == 1_u8
          i &+= 1
        end
        seg_len = i &- start
        if i == size
          return {start, seg_len, size, 1_u8}
        end
        nb = ptr[i]
        if nb == '.'.ord
          return {0, 0, 0, 0_u8} if i &+ 1 == size # trailing dot
          if ptr[i &+ 1] == '.'.ord
            return {start, seg_len, i, 1_u8} # next segment is `..`
          else
            return {start, seg_len, i &+ 1, 1_u8}
          end
        elsif nb == '['.ord || nb == '{'.ord
          return {start, seg_len, i, 1_u8}
        else
          return {0, 0, 0, 0_u8}
        end
      elsif b == '['.ord
        start = pos
        i = pos &+ 1
        depth = 1
        in_str = false
        while i < size && depth > 0
          c = ptr[i]
          if in_str
            if c == '\\'.ord
              i &+= 1
            elsif c == '"'.ord
              in_str = false
            end
          else
            if c == '"'.ord
              in_str = true
            elsif c == '['.ord
              depth &+= 1
            elsif c == ']'.ord
              depth &-= 1
            end
          end
          i &+= 1
        end
        return {0, 0, 0, 0_u8} if depth != 0 || in_str
        return finish_complex_segment(ptr, start, i, size)
      elsif b == '.'.ord && pos &+ 1 < size && ptr[pos &+ 1] == '.'.ord
        start = pos
        i = pos &+ 2
        while i < size && table[ptr[i]] == 1_u8
          i &+= 1
        end
        return finish_complex_segment(ptr, start, i, size)
      elsif b == '{'.ord
        start = pos
        i = pos &+ 1
        depth = 1
        in_str = false
        while i < size && depth > 0
          c = ptr[i]
          if in_str
            if c == '\\'.ord
              i &+= 1
            elsif c == '"'.ord
              in_str = false
            end
          else
            if c == '"'.ord
              in_str = true
            elsif c == '{'.ord
              depth &+= 1
            elsif c == '}'.ord
              depth &-= 1
            end
          end
          i &+= 1
        end
        return {0, 0, 0, 0_u8} if depth != 0 || in_str
        return finish_complex_segment(ptr, start, i, size)
      else
        return {0, 0, 0, 0_u8}
      end
    end

    @[AlwaysInline]
    private def finish_complex_segment(ptr : Pointer(UInt8), start : Int32, end_pos : Int32, size : Int32) : {Int32, Int32, Int32, UInt8}
      seg_len = end_pos &- start
      return {start, seg_len, size, 2_u8} if end_pos == size
      nb = ptr[end_pos]
      if nb == '.'.ord
        return {0, 0, 0, 0_u8} if end_pos &+ 1 == size
        if ptr[end_pos &+ 1] == '.'.ord
          {start, seg_len, end_pos, 2_u8}
        else
          {start, seg_len, end_pos &+ 1, 2_u8}
        end
      elsif nb == '['.ord || nb == '{'.ord
        {start, seg_len, end_pos, 2_u8}
      else
        {0, 0, 0, 0_u8}
      end
    end
  end
end
