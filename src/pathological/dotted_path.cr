require "./path_segment"

module Pathological
  # Fast 256-byte character classification table for ASCII path parsing:
  #   0 = special/delimiter/invalid
  #   1 = simple key byte ([A-Za-z0-9_-])
  #   2 = dot ('.')
  KEY_BYTE_TABLE = StaticArray(UInt8, 256).new do |i|
    c = i.unsafe_chr
    if c.ascii_alphanumeric? || i == '_'.ord || i == '-'.ord
      1_u8
    elsif i == '.'.ord
      2_u8
    else
      0_u8
    end
  end

  @[AlwaysInline]
  def self.key_byte?(byte : UInt8) : Bool
    KEY_BYTE_TABLE.unsafe_fetch(byte.to_i32) == 1_u8
  end

  # Allocates an ASCII-only String directly from a raw pointer + byte length
  # without UTF-8 validation or codepoint counting. Caller must guarantee all
  # bytes in `[ptr, ptr + len)` are 7-bit ASCII.
  @[AlwaysInline]
  def self.ascii_slice(ptr : Pointer(UInt8), len : Int32) : String
    return "" if len == 0
    String.new(len) do |buf|
      buf.copy_from(ptr, len)
      {len, len}
    end
  end

  # Compact, single-cache-line (56-byte) stack-allocated representation of a
  # simple dotted key path (e.g. `sessions.s42.user.name`).
  # Backed by raw UTF-8 `Bytes` (from either a `String` or a zero-copy wire buffer),
  # requiring zero heap allocations to parse, inspect, route, or traverse.
  struct DottedPath
    MAX_SEGMENTS = 16

    getter bytes : Bytes

    def initialize(
      @bytes : Bytes,
      @ends : StaticArray(UInt16, MAX_SEGMENTS),
      @size : UInt8,
    )
    end

    @[AlwaysInline]
    def size : Int32
      @size.to_i32
    end

    def self.try_parse(path : String) : DottedPath?
      try_parse(path.to_slice)
    end

    # Attempts a single-pass stack parse of a simple dotted key path from raw Bytes.
    # Returns nil if empty, > 65,535 bytes, > MAX_SEGMENTS, or contains complex
    # pathological syntax (brackets, braces, whitespace, leading/trailing/consecutive dots).
    def self.try_parse(bytes : Bytes) : DottedPath?
      n = bytes.size
      return nil if n == 0 || n > UInt16::MAX

      ptr = bytes.to_unsafe
      table = KEY_BYTE_TABLE.to_unsafe
      return nil unless table[ptr[0]] == 1_u8

      ends = uninitialized StaticArray(UInt16, MAX_SEGMENTS)
      seg_count = 0
      prev_dot = false

      i = 1
      while i < n
        kind = table[ptr[i]]
        if kind == 1_u8
          prev_dot = false
        elsif kind == 2_u8
          return nil if prev_dot || i == n - 1 || seg_count >= MAX_SEGMENTS - 1
          ends.to_unsafe[seg_count] = i.to_u16
          seg_count &+= 1
          prev_dot = true
        else
          return nil
        end
        i &+= 1
      end

      ends.to_unsafe[seg_count] = n.to_u16
      seg_count &+= 1

      new(bytes, ends, seg_count.to_u8)
    end

    @[AlwaysInline]
    def segment_bytes(idx : Int32) : Bytes
      start = idx == 0 ? 0 : @ends.unsafe_fetch(idx &- 1).to_i32 &+ 1
      end_pos = @ends.unsafe_fetch(idx).to_i32
      Slice.new(@bytes.to_unsafe + start, end_pos &- start)
    end

    @[AlwaysInline]
    def segment_eq?(idx : Int32, other : String) : Bool
      segment_bytes(idx) == other.to_slice
    end

    @[AlwaysInline]
    def segment_string(idx : Int32) : String
      start = idx == 0 ? 0 : @ends.unsafe_fetch(idx &- 1).to_i32 &+ 1
      end_pos = @ends.unsafe_fetch(idx).to_i32
      Pathological.ascii_slice(@bytes.to_unsafe + start, end_pos &- start)
    end

    @[AlwaysInline]
    def prefix_bytes(depth : Int32) : Bytes
      Slice.new(@bytes.to_unsafe, @ends.unsafe_fetch(depth &- 1).to_i32)
    end

    @[AlwaysInline]
    def prefix_string(depth : Int32) : String
      Pathological.ascii_slice(@bytes.to_unsafe, @ends.unsafe_fetch(depth &- 1).to_i32)
    end

    def each_segment_bytes(& : Bytes ->) : Nil
      i = 0
      n = @size.to_i32
      while i < n
        yield segment_bytes(i)
        i &+= 1
      end
    end

    def to_segments : Array(PathSegment)
      n = @size.to_i32
      segs = Array(PathSegment).new(n)
      i = 0
      while i < n
        segs << KeySegment.new(segment_string(i))
        i &+= 1
      end
      segs
    end
  end
end
