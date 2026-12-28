require "./sync_compat"
require "./dotted_path"
require "./errors"
require "./filter_expression"
require "./path_cache"
require "./path_parser"
require "./path_segment"

module Pathological
  # Resource budgets enforced by `Plan.decode` when reading untrusted binary IR.
  struct DecodeLimits
    getter max_bytes : Int32
    getter max_segments : Int32
    getter max_filter_depth : Int32
    getter max_filter_nodes : Int32
    getter max_multi_fields : Int32
    getter max_params : Int32
    getter max_initial_capacity : Int32

    DEFAULT = new

    def initialize(
      @max_bytes : Int32 = 65_536,
      @max_segments : Int32 = 128,
      @max_filter_depth : Int32 = 32,
      @max_filter_nodes : Int32 = 256,
      @max_multi_fields : Int32 = 64,
      @max_params : Int32 = 64,
      @max_initial_capacity : Int32 = 64,
    )
    end
  end

  # Zero-copy, stack-allocated reader over a `FLAG_KEY_ONLY` binary Path IR buffer.
  # Jumps directly from segment length to segment length (no delimiter scanning,
  # zero heap allocations) while validating framing and UTF-8 safety.
  struct EncodedPath
    MAX_SEGMENTS = 16

    getter bytes : Bytes

    def initialize(
      @bytes : Bytes,
      @starts : StaticArray(UInt16, MAX_SEGMENTS),
      @lengths : StaticArray(UInt16, MAX_SEGMENTS),
      @size : UInt8,
    )
    end

    @[AlwaysInline]
    def size : Int32
      @size.to_i32
    end

    # Attempts a zero-allocation stack parse of a `FLAG_KEY_ONLY` binary Path IR buffer.
    # Returns nil if not a valid non-empty key-only v1 plan, > MAX_SEGMENTS,
    # > 65,535 bytes, malformed, invalid UTF-8, or contains trailing bytes.
    def self.try_parse(bytes : Bytes) : EncodedPath?
      n = bytes.size
      return nil if n < 4 || n > UInt16::MAX

      ptr = bytes.to_unsafe
      return nil unless ptr[0] == Plan::MAGIC_0 && ptr[1] == Plan::MAGIC_1 && ptr[2] == (Plan::VERSION_BYTE | Plan::FLAG_KEY_ONLY)

      # Fast uvarint read for segment count (1..16 fits in 1 byte < 0x80)
      count_b = ptr[3]
      return nil if count_b == 0_u8 || count_b > MAX_SEGMENTS.to_u8
      seg_count = count_b.to_i32

      starts = uninitialized StaticArray(UInt16, MAX_SEGMENTS)
      lengths = uninitialized StaticArray(UInt16, MAX_SEGMENTS)

      pos = 4
      k = 0
      while k < seg_count
        return nil if pos >= n || ptr[pos] != Plan::SEG_KEY
        pos &+= 1
        return nil if pos >= n

        # Decode canonical uvarint key length (fast 1-byte path for len < 128)
        b0 = ptr[pos]
        pos &+= 1
        key_len = if b0 < 0x80_u8
                    b0.to_i32
                  else
                    val = (b0 & 0x7f_u8).to_u32
                    shift = 7
                    loop do
                      return nil if pos >= n || shift > 28
                      b = ptr[pos]
                      pos &+= 1
                      return nil if b == 0_u8 # non-canonical overlong
                      return nil if shift == 28 && b > 0x0f_u8
                      val |= (b & 0x7f_u8).to_u32 << shift
                      break if b < 0x80_u8
                      shift &+= 7
                    end
                    return nil if val > n.to_u32
                    val.to_i32
                  end

        return nil if key_len > n &- pos
        unless valid_utf8_fast?(ptr + pos, key_len)
          return nil
        end

        starts.to_unsafe[k] = pos.to_u16
        lengths.to_unsafe[k] = key_len.to_u16
        pos &+= key_len
        k &+= 1
      end

      return nil unless pos == n
      new(bytes, starts, lengths, seg_count.to_u8)
    end

    # Word-at-a-time ASCII fast path (~8 bytes/cycle), falling back to a zero-alloc
    # RFC 3629 UTF-8 validator only if any byte has its high bit set.
    @[AlwaysInline]
    protected def self.valid_utf8_fast?(ptr : Pointer(UInt8), len : Int32) : Bool
      i = 0
      while i + 8 <= len
        word = (ptr + i).as(Pointer(UInt64)).value
        if (word & 0x8080808080808080_u64) != 0_u64
          return valid_utf8_bytes?(ptr, len, i)
        end
        i &+= 8
      end
      while i < len
        if ptr[i] >= 0x80_u8
          return valid_utf8_bytes?(ptr, len, i)
        end
        i &+= 1
      end
      true
    end

    # Zero-allocation RFC 3629 UTF-8 validator.
    private def self.valid_utf8_bytes?(ptr : Pointer(UInt8), len : Int32, start : Int32) : Bool
      i = start
      while i < len
        b0 = ptr[i]
        if b0 < 0x80_u8
          i &+= 1
        elsif b0 >= 0xc2_u8 && b0 <= 0xdf_u8
          return false if i + 1 >= len
          b1 = ptr[i + 1]
          return false unless (b1 & 0xc0_u8) == 0x80_u8
          i &+= 2
        elsif b0 >= 0xe0_u8 && b0 <= 0xef_u8
          return false if i + 2 >= len
          b1 = ptr[i + 1]
          b2 = ptr[i + 2]
          return false unless (b1 & 0xc0_u8) == 0x80_u8 && (b2 & 0xc0_u8) == 0x80_u8
          return false if b0 == 0xe0_u8 && b1 < 0xa0_u8  # overlong
          return false if b0 == 0xed_u8 && b1 >= 0xa0_u8 # UTF-16 surrogate
          i &+= 3
        elsif b0 >= 0xf0_u8 && b0 <= 0xf4_u8
          return false if i + 3 >= len
          b1 = ptr[i + 1]
          b2 = ptr[i + 2]
          b3 = ptr[i + 3]
          return false unless (b1 & 0xc0_u8) == 0x80_u8 && (b2 & 0xc0_u8) == 0x80_u8 && (b3 & 0xc0_u8) == 0x80_u8
          return false if b0 == 0xf0_u8 && b1 < 0x90_u8  # overlong
          return false if b0 == 0xf4_u8 && b1 >= 0x90_u8 # > U+10FFFF
          i &+= 4
        else
          return false
        end
      end
      true
    end

    @[AlwaysInline]
    def segment_bytes(idx : Int32) : Bytes
      Slice.new(@bytes.to_unsafe + @starts.unsafe_fetch(idx).to_i32, @lengths.unsafe_fetch(idx).to_i32)
    end

    @[AlwaysInline]
    def segment_eq?(idx : Int32, other : String) : Bool
      segment_bytes(idx) == other.to_slice
    end

    @[AlwaysInline]
    def segment_string(idx : Int32) : String
      s = segment_bytes(idx)
      String.new(s)
    end

    def prefix_string(depth : Int32) : String
      String.build do |io|
        depth.times do |i|
          io << '.' if i > 0
          io.write(segment_bytes(i))
        end
      end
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

  # Serializable, canonical parsed path plan implementing Pathological Binary IR v1
  # (see `IR_SPEC.md`). Supports ahead-of-time client compilation, programmatic
  # building (`Pathological::Builder`), positional parameters (`$0`, `$1`, ...),
  # and safe bounded decoding on untrusted wire input.
  class Plan
    MAGIC_0      = 0x50_u8 # 'P'
    MAGIC_1      = 0x49_u8 # 'I'
    VERSION      =    1_u8
    VERSION_BYTE = (VERSION << 4)

    FLAG_KEY_ONLY    = 0x01_u8
    FLAG_HAS_PARAMS  = 0x02_u8
    FLAG_HAS_COMPLEX = 0x04_u8
    FLAG_RESERVED    = 0x08_u8

    # Segment tags
    SEG_KEY          = 0x01_u8
    SEG_INDEX        = 0x02_u8
    SEG_WILDCARD     = 0x03_u8
    SEG_SLICE        = 0x04_u8
    SEG_RECURSIVE    = 0x05_u8
    SEG_FILTER       = 0x06_u8
    SEG_MULTI_SELECT = 0x07_u8
    SEG_PARAM_KEY    = 0x08_u8
    SEG_PARAM_INDEX  = 0x09_u8

    # Filter expression tags
    EXPR_PATH         = 0x10_u8
    EXPR_NULL         = 0x11_u8
    EXPR_FALSE        = 0x12_u8
    EXPR_TRUE         = 0x13_u8
    EXPR_INT          = 0x14_u8
    EXPR_FLOAT        = 0x15_u8
    EXPR_STRING       = 0x16_u8
    EXPR_PARAM        = 0x17_u8
    EXPR_EQ           = 0x20_u8
    EXPR_NEQ          = 0x21_u8
    EXPR_LT           = 0x22_u8
    EXPR_LTE          = 0x23_u8
    EXPR_GT           = 0x24_u8
    EXPR_GTE          = 0x25_u8
    EXPR_AND          = 0x30_u8
    EXPR_OR           = 0x31_u8
    EXPR_NOT          = 0x32_u8
    EXPR_FUNC_BUILTIN = 0x40_u8
    EXPR_FUNC_NAMED   = 0x41_u8

    FUNC_EXISTS = 0x01_u8
    FUNC_LENGTH = 0x02_u8
    FUNC_TYPE   = 0x03_u8
    FUNC_EMPTY  = 0x04_u8

    getter segments : Array(PathSegment)
    getter param_count : Int32
    getter? key_only : Bool
    getter? has_params : Bool
    getter? has_complex : Bool

    def initialize(
      @segments : Array(PathSegment),
      @param_count : Int32,
      @key_only : Bool,
      @has_params : Bool,
      @has_complex : Bool,
    )
    end

    # Parses a text path (including optional `$0`, `$1` parameters) into a `Plan`.
    def self.compile(path : String, max_segments : Int32? = nil) : Plan
      from_segments(PathParser.parse(path, max_segments))
    end

    # Inspects `segments` to compute header flags and `param_count`.
    def self.from_segments(segments : Array(PathSegment)) : Plan
      key_only = true
      has_complex = false
      max_param = -1

      segments.each do |seg|
        case seg
        when KeySegment
          # keeps key_only
        when IndexSegment
          key_only = false
        when ParamKeySegment
          key_only = false
          max_param = seg.slot if seg.slot > max_param
        when ParamIndexSegment
          key_only = false
          max_param = seg.slot if seg.slot > max_param
        when WildcardSegment, SliceSegment, RecursiveSegment
          key_only = false
          has_complex = true
        when FilterSegment
          key_only = false
          has_complex = true
          max_param = scan_expr_params(seg.filter_expression, max_param)
        when MultiSelectSegment
          key_only = false
          has_complex = true
          seg.fields.each do |field|
            if src = field.source_path
              max_param = scan_segments_params(src, max_param)
            end
          end
        end
      end

      param_count = max_param + 1
      has_params = param_count > 0
      key_only = false if has_params || has_complex
      new(segments, param_count, key_only, has_params, has_complex)
    end

    private def self.scan_segments_params(segments : Array(PathSegment), max_param : Int32) : Int32
      segments.each do |seg|
        case seg
        when ParamKeySegment
          max_param = seg.slot if seg.slot > max_param
        when ParamIndexSegment
          max_param = seg.slot if seg.slot > max_param
        when FilterSegment
          max_param = scan_expr_params(seg.filter_expression, max_param)
        when MultiSelectSegment
          seg.fields.each do |f|
            if src = f.source_path
              max_param = scan_segments_params(src, max_param)
            end
          end
        end
      end
      max_param
    end

    private def self.scan_expr_params(expr : FilterExpression, max_param : Int32) : Int32
      case expr
      when ParamExpression
        expr.slot > max_param ? expr.slot : max_param
      when PathExpression
        expr.single_key ? max_param : scan_segments_params(expr.path_segments, max_param)
      when ComparisonExpression
        max_param = scan_expr_params(expr.left, max_param)
        scan_expr_params(expr.right, max_param)
      when LogicalExpression
        max_param = scan_expr_params(expr.left, max_param)
        if right = expr.right
          max_param = scan_expr_params(right, max_param)
        end
        max_param
      when FunctionExpression
        expr.arguments.each { |arg| max_param = scan_expr_params(arg, max_param) }
        max_param
      else
        max_param
      end
    end

    # Returns true if `bytes` starts with the Path IR v1 magic header (`"PI"`).
    @[AlwaysInline]
    def self.ir_bytes?(bytes : Bytes) : Bool
      bytes.size >= 3 && bytes.to_unsafe[0] == MAGIC_0 && bytes.to_unsafe[1] == MAGIC_1
    end

    # Decodes a canonical Path IR v1 binary buffer with strict untrusted-input limits.
    def self.decode(bytes : Bytes, limits : DecodeLimits = DecodeLimits::DEFAULT) : Plan
      Decoder.new(bytes, limits).decode
    end

    def header_flags : UInt8
      flags = 0_u8
      flags |= FLAG_KEY_ONLY if @key_only
      flags |= FLAG_HAS_PARAMS if @has_params
      flags |= FLAG_HAS_COMPLEX if @has_complex
      flags
    end

    def to_bytes : Bytes
      io = IO::Memory.new(Math.max(32, @segments.size * 12))
      encode(io)
      io.to_slice
    end

    def encode(io : IO) : Nil
      io.write_byte(MAGIC_0)
      io.write_byte(MAGIC_1)
      io.write_byte(VERSION_BYTE | header_flags)
      write_uvarint32(io, @segments.size.to_u32)
      write_uvarint32(io, @param_count.to_u32) if @has_params
      @segments.each { |seg| encode_segment(io, seg) }
    end

    # Materializes a concrete `Array(PathSegment)` with all parameter slots bound.
    def bind(params : Indexable(ParamValue)) : Array(PathSegment)
      validate_params!(params)
      return @segments unless @has_params
      bind_into(params, Array(PathSegment).new(@segments.size))
    end

    # Materializes bound segments into caller-owned `target` (clearing it first).
    def bind_into(params : Indexable(ParamValue), target : Array(PathSegment)) : Array(PathSegment)
      validate_params!(params)
      target.clear
      unless @has_params
        target.concat(@segments)
        return target
      end
      bind_segments_into(@segments, params, target)
      target
    end

    def validate_params!(params : Indexable(ParamValue)) : Nil
      if params.size < @param_count
        raise InvalidPathError.new(to_s, nil, "Plan requires #{@param_count} parameter(s), got #{params.size}")
      end
    end

    def to_s(io : IO) : Nil
      @segments.each_with_index do |seg, i|
        if i > 0 && (seg.is_a?(KeySegment) || seg.is_a?(ParamKeySegment))
          io << '.'
        end
        seg.to_s(io)
      end
    end

    def ==(other : Plan) : Bool
      @param_count == other.param_count &&
        @key_only == other.key_only? &&
        @has_params == other.has_params? &&
        @has_complex == other.has_complex? &&
        @segments == other.segments
    end

    private def bind_segments_into(
      segs : Array(PathSegment),
      params : Indexable(ParamValue),
      target : Array(PathSegment),
    ) : Nil
      segs.each do |seg|
        case seg
        when ParamKeySegment
          val = params[seg.slot]
          unless val.is_a?(String)
            raise InvalidPathError.new(to_s, nil, "Parameter $#{seg.slot} for key segment must be a String, got #{val.class}")
          end
          target << KeySegment.new(val)
        when ParamIndexSegment
          target << IndexSegment.new(Plan.extract_index_param(params, seg.slot))
        when FilterSegment
          target << FilterSegment.new(bind_expr(seg.filter_expression, params))
        when MultiSelectSegment
          fields = seg.fields.map do |f|
            if src = f.source_path
              bound_src = Array(PathSegment).new(src.size)
              bind_segments_into(src, params, bound_src)
              MultiSelectSegment::Field.new(f.output_key, bound_src)
            else
              f
            end
          end
          target << MultiSelectSegment.new(fields)
        else
          target << seg
        end
      end
    end

    private def bind_expr(expr : FilterExpression, params : Indexable(ParamValue)) : FilterExpression
      case expr
      when ParamExpression
        val = params[expr.slot]
        case val
        when Nil     then LiteralExpression.null
        when Bool    then LiteralExpression.for(val)
        when Int32   then LiteralExpression.for(val)
        when Int64   then LiteralExpression.for(val)
        when Float64 then LiteralExpression.new(val)
        when String  then LiteralExpression.new(val)
        else              LiteralExpression.null
        end
      when PathExpression
        return expr if expr.single_key
        bound = Array(PathSegment).new(expr.path_segments.size)
        bind_segments_into(expr.path_segments, params, bound)
        PathExpression.new(bound)
      when ComparisonExpression
        ComparisonExpression.new(bind_expr(expr.left, params), expr.operator, bind_expr(expr.right, params))
      when LogicalExpression
        if r = expr.right
          LogicalExpression.new(expr.operator, bind_expr(expr.left, params), bind_expr(r, params))
        else
          LogicalExpression.new(expr.operator, bind_expr(expr.left, params))
        end
      when FunctionExpression
        bound_args = Array(FilterExpression).new(expr.arguments.size)
        expr.arguments.each { |a| bound_args << bind_expr(a, params) }
        FunctionExpression.new(expr.name, bound_args)
      else
        expr
      end
    end

    # Extracts an Int32 index from a parameter slot with strict range checking.
    def self.extract_index_param(params : Indexable(ParamValue), slot : Int32) : Int32
      val = params[slot]
      case val
      when Int32
        val
      when Int64
        if val < Int32::MIN || val > Int32::MAX
          raise InvalidPathError.new("[$#{slot}]", nil, "Parameter $#{slot} index #{val} out of Int32 range")
        end
        val.to_i32
      else
        raise InvalidPathError.new("[$#{slot}]", nil, "Parameter $#{slot} for index segment must be an integer, got #{val.class}")
      end
    end

    # --- Binary Encoding Helpers ---

    private def encode_segment(io : IO, seg : PathSegment) : Nil
      case seg
      when KeySegment
        io.write_byte(SEG_KEY)
        write_str(io, seg.key)
      when IndexSegment
        io.write_byte(SEG_INDEX)
        write_svarint32(io, seg.index)
      when WildcardSegment
        io.write_byte(SEG_WILDCARD)
      when SliceSegment
        io.write_byte(SEG_SLICE)
        bf = 0_u8
        s = seg.start_index
        e = seg.end_index
        bf |= 0x01_u8 if s
        bf |= 0x02_u8 if e
        io.write_byte(bf)
        write_svarint32(io, s) if s
        write_svarint32(io, e) if e
      when RecursiveSegment
        io.write_byte(SEG_RECURSIVE)
        if k = seg.key
          io.write_byte(1_u8)
          write_str(io, k)
        else
          io.write_byte(0_u8)
        end
      when FilterSegment
        io.write_byte(SEG_FILTER)
        encode_expr(io, seg.filter_expression)
      when MultiSelectSegment
        io.write_byte(SEG_MULTI_SELECT)
        write_uvarint32(io, seg.fields.size.to_u32)
        seg.fields.each do |f|
          write_str(io, f.output_key)
          if src = f.source_path
            io.write_byte(1_u8)
            write_uvarint32(io, src.size.to_u32)
            src.each { |sub| encode_segment(io, sub) }
          else
            io.write_byte(0_u8)
          end
        end
      when ParamKeySegment
        io.write_byte(SEG_PARAM_KEY)
        write_uvarint32(io, seg.slot.to_u32)
      when ParamIndexSegment
        io.write_byte(SEG_PARAM_INDEX)
        write_uvarint32(io, seg.slot.to_u32)
      else
        raise InvalidPathError.new(to_s, nil, "Unsupported segment type: #{seg.class}")
      end
    end

    private def encode_expr(io : IO, expr : FilterExpression) : Nil
      case expr
      when PathExpression
        io.write_byte(EXPR_PATH)
        if key = expr.single_key
          write_uvarint32(io, 1_u32)
          io.write_byte(SEG_KEY)
          write_str(io, key)
        else
          segs = expr.path_segments
          write_uvarint32(io, segs.size.to_u32)
          segs.each { |s| encode_segment(io, s) }
        end
      when LiteralExpression
        case val = expr.value
        when Nil
          io.write_byte(EXPR_NULL)
        when Bool
          io.write_byte(val ? EXPR_TRUE : EXPR_FALSE)
        when Int32
          io.write_byte(EXPR_INT)
          write_svarint64(io, val.to_i64)
        when Int64
          io.write_byte(EXPR_INT)
          write_svarint64(io, val)
        when Float64
          io.write_byte(EXPR_FLOAT)
          IO::ByteFormat::BigEndian.encode(val, io)
        when String
          io.write_byte(EXPR_STRING)
          write_str(io, val)
        end
      when ParamExpression
        io.write_byte(EXPR_PARAM)
        write_uvarint32(io, expr.slot.to_u32)
      when ComparisonExpression
        tag = case expr.operator
              when "==" then EXPR_EQ
              when "!=" then EXPR_NEQ
              when "<"  then EXPR_LT
              when "<=" then EXPR_LTE
              when ">"  then EXPR_GT
              when ">=" then EXPR_GTE
              else           raise InvalidPathError.new(to_s, nil, "Unsupported comparison operator: #{expr.operator}")
              end
        io.write_byte(tag)
        encode_expr(io, expr.left)
        encode_expr(io, expr.right)
      when LogicalExpression
        case expr.operator
        when "&&"
          io.write_byte(EXPR_AND)
          encode_expr(io, expr.left)
          encode_expr(io, expr.right.not_nil!)
        when "||"
          io.write_byte(EXPR_OR)
          encode_expr(io, expr.left)
          encode_expr(io, expr.right.not_nil!)
        when "!"
          io.write_byte(EXPR_NOT)
          encode_expr(io, expr.left)
        else
          raise InvalidPathError.new(to_s, nil, "Unsupported logical operator: #{expr.operator}")
        end
      when FunctionExpression
        builtin = case expr.name
                  when "exists" then FUNC_EXISTS
                  when "length" then FUNC_LENGTH
                  when "type"   then FUNC_TYPE
                  when "empty"  then FUNC_EMPTY
                  else               0_u8
                  end
        if builtin != 0_u8
          io.write_byte(EXPR_FUNC_BUILTIN)
          io.write_byte(builtin)
        else
          io.write_byte(EXPR_FUNC_NAMED)
          write_str(io, expr.name)
        end
        write_uvarint32(io, expr.arguments.size.to_u32)
        expr.arguments.each { |arg| encode_expr(io, arg) }
      else
        raise InvalidPathError.new(to_s, nil, "Unsupported filter expression: #{expr.class}")
      end
    end

    private def write_str(io : IO, str : String) : Nil
      write_uvarint32(io, str.bytesize.to_u32)
      io.write(str.to_slice) if str.bytesize > 0
    end

    private def write_uvarint32(io : IO, value : UInt32) : Nil
      v = value
      while v >= 0x80_u32
        io.write_byte(((v & 0x7f_u32) | 0x80_u32).to_u8)
        v >>= 7
      end
      io.write_byte(v.to_u8)
    end

    private def write_uvarint64(io : IO, value : UInt64) : Nil
      v = value
      while v >= 0x80_u64
        io.write_byte(((v & 0x7f_u64) | 0x80_u64).to_u8)
        v >>= 7
      end
      io.write_byte(v.to_u8)
    end

    private def write_svarint32(io : IO, value : Int32) : Nil
      zz = ((value << 1) ^ (value >> 31)).to_u32!
      write_uvarint32(io, zz)
    end

    private def write_svarint64(io : IO, value : Int64) : Nil
      zz = ((value << 1) ^ (value >> 63)).to_u64!
      write_uvarint64(io, zz)
    end

    # Stack-allocated, bounded binary IR decoder for untrusted payloads.
    private struct Decoder
      @bytes : Bytes
      @ptr : Pointer(UInt8)
      @size : Int32
      @pos : Int32
      @limits : DecodeLimits
      @param_count : Int32
      @has_params : Bool
      @key_only : Bool
      @has_complex : Bool
      @filter_nodes : Int32

      def initialize(@bytes : Bytes, @limits : DecodeLimits)
        @ptr = @bytes.to_unsafe
        @size = @bytes.size
        @pos = 0
        @param_count = 0
        @has_params = false
        @key_only = false
        @has_complex = false
        @filter_nodes = 0
      end

      def decode : Plan
        fail("Path IR exceeds max_bytes (#{@limits.max_bytes})") if @size > @limits.max_bytes
        fail("Truncated Path IR header") if @size < 4

        unless @ptr[0] == MAGIC_0 && @ptr[1] == MAGIC_1
          fail("Invalid Path IR magic")
        end

        ver_flags = @ptr[2]
        version = ver_flags >> 4
        fail("Unsupported Path IR version: #{version}") unless version == VERSION
        flags = ver_flags & 0x0f_u8
        fail("Reserved Path IR flag bit is set") if (flags & FLAG_RESERVED) != 0_u8

        @key_only = (flags & FLAG_KEY_ONLY) != 0_u8
        @has_params = (flags & FLAG_HAS_PARAMS) != 0_u8
        @has_complex = (flags & FLAG_HAS_COMPLEX) != 0_u8
        if @key_only && (@has_params || @has_complex)
          fail("Invalid Path IR flags: KEY_ONLY cannot combine with HAS_PARAMS or HAS_COMPLEX")
        end
        @pos = 3

        seg_count = read_uvarint32.to_i32
        fail("Segment count #{seg_count} exceeds max_segments (#{@limits.max_segments})") if seg_count > @limits.max_segments

        if @has_params
          @param_count = read_uvarint32.to_i32
          fail("ParamCount must be >= 1 when HAS_PARAMS is set") if @param_count <= 0
          fail("ParamCount #{@param_count} exceeds max_params (#{@limits.max_params})") if @param_count > @limits.max_params
        end

        init_cap = Math.min(seg_count, Math.min(@limits.max_initial_capacity, remaining))
        segments = Array(PathSegment).new(init_cap)
        seg_count.times do
          segments << read_segment(top_level: true)
        end

        fail("Trailing bytes in Path IR (#{remaining} remaining)") if @pos != @size
        Plan.new(segments, @param_count, @key_only, @has_params, @has_complex)
      end

      private def read_segment(top_level : Bool) : PathSegment
        tag = read_byte
        if top_level && @key_only && tag != SEG_KEY
          fail("Non-KEY segment tag 0x#{tag.to_s(16)} in KEY_ONLY Path IR")
        end

        case tag
        when SEG_KEY
          KeySegment.new(read_str)
        when SEG_INDEX
          IndexSegment.new(read_svarint32)
        when SEG_WILDCARD
          fail("Complex segment in non-complex Path IR") if top_level && !@has_complex
          WildcardSegment.instance
        when SEG_SLICE
          fail("Complex segment in non-complex Path IR") if top_level && !@has_complex
          bf = read_byte
          fail("Invalid slice bound_flags: 0x#{bf.to_s(16)}") if (bf & 0xfc_u8) != 0_u8
          start_idx = (bf & 0x01_u8) != 0_u8 ? read_svarint32 : nil
          end_idx = (bf & 0x02_u8) != 0_u8 ? read_svarint32 : nil
          SliceSegment.new(start_idx, end_idx)
        when SEG_RECURSIVE
          fail("Complex segment in non-complex Path IR") if top_level && !@has_complex
          has_key = read_byte
          case has_key
          when 0_u8 then RecursiveSegment::ANY
          when 1_u8 then RecursiveSegment.new(read_str)
          else           fail("Invalid recursive has_key byte: #{has_key}")
          end
        when SEG_FILTER
          fail("Complex segment in non-complex Path IR") if top_level && !@has_complex
          FilterSegment.new(read_expr(0))
        when SEG_MULTI_SELECT
          fail("Complex segment in non-complex Path IR") if top_level && !@has_complex
          fcount = read_uvarint32.to_i32
          fail("Multi-select field count #{fcount} exceeds max_multi_fields (#{@limits.max_multi_fields})") if fcount > @limits.max_multi_fields
          init_cap = Math.min(fcount, Math.min(@limits.max_initial_capacity, remaining))
          fields = Array(MultiSelectSegment::Field).new(init_cap)
          fcount.times do
            out_key = read_str
            has_src = read_byte
            case has_src
            when 0_u8
              fields << MultiSelectSegment::Field.new(out_key)
            when 1_u8
              scount = read_uvarint32.to_i32
              fail("Multi-select source path must have >= 1 segment") if scount == 0
              fail("Multi-select source path exceeds max_segments (#{@limits.max_segments})") if scount > @limits.max_segments
              s_cap = Math.min(scount, Math.min(@limits.max_initial_capacity, remaining))
              src = Array(PathSegment).new(s_cap)
              scount.times { src << read_segment(top_level: false) }
              fields << MultiSelectSegment::Field.new(out_key, src)
            else
              fail("Invalid multi-select has_source byte: #{has_src}")
            end
          end
          MultiSelectSegment.new(fields)
        when SEG_PARAM_KEY
          fail("Parameter segment without HAS_PARAMS flag") unless @has_params
          slot = read_uvarint32.to_i32
          fail("Parameter slot #{slot} out of range (param_count=#{@param_count})") if slot >= @param_count
          ParamKeySegment.new(slot)
        when SEG_PARAM_INDEX
          fail("Parameter segment without HAS_PARAMS flag") unless @has_params
          slot = read_uvarint32.to_i32
          fail("Parameter slot #{slot} out of range (param_count=#{@param_count})") if slot >= @param_count
          ParamIndexSegment.new(slot)
        else
          fail("Unknown segment tag: 0x#{tag.to_s(16)}")
        end
      end

      private def read_expr(depth : Int32) : FilterExpression
        fail("Filter expression depth exceeds max_filter_depth (#{@limits.max_filter_depth})") if depth > @limits.max_filter_depth
        @filter_nodes &+= 1
        fail("Filter expression node count exceeds max_filter_nodes (#{@limits.max_filter_nodes})") if @filter_nodes > @limits.max_filter_nodes

        tag = read_byte
        case tag
        when EXPR_PATH
          scount = read_uvarint32.to_i32
          fail("Filter path segment count exceeds max_segments (#{@limits.max_segments})") if scount > @limits.max_segments
          if scount == 1
            seg = read_segment(top_level: false)
            if ks = seg.as?(KeySegment)
              return PathExpression.new(ks.key)
            end
            return PathExpression.new([seg] of PathSegment)
          end
          s_cap = Math.min(scount, Math.min(@limits.max_initial_capacity, remaining))
          segs = Array(PathSegment).new(s_cap)
          scount.times { segs << read_segment(top_level: false) }
          PathExpression.new(segs)
        when EXPR_NULL  then LiteralExpression.null
        when EXPR_FALSE then LiteralExpression::FALSE
        when EXPR_TRUE  then LiteralExpression::TRUE
        when EXPR_INT   then LiteralExpression.for(read_svarint64)
        when EXPR_FLOAT then LiteralExpression.new(read_f64_be)
        when EXPR_STRING
          LiteralExpression.new(read_str)
        when EXPR_PARAM
          fail("Parameter expression without HAS_PARAMS flag") unless @has_params
          slot = read_uvarint32.to_i32
          fail("Parameter slot #{slot} out of range (param_count=#{@param_count})") if slot >= @param_count
          ParamExpression.new(slot)
        when EXPR_EQ  then ComparisonExpression.new(read_expr(depth + 1), "==", read_expr(depth + 1))
        when EXPR_NEQ then ComparisonExpression.new(read_expr(depth + 1), "!=", read_expr(depth + 1))
        when EXPR_LT  then ComparisonExpression.new(read_expr(depth + 1), "<", read_expr(depth + 1))
        when EXPR_LTE then ComparisonExpression.new(read_expr(depth + 1), "<=", read_expr(depth + 1))
        when EXPR_GT  then ComparisonExpression.new(read_expr(depth + 1), ">", read_expr(depth + 1))
        when EXPR_GTE then ComparisonExpression.new(read_expr(depth + 1), ">=", read_expr(depth + 1))
        when EXPR_AND then LogicalExpression.new("&&", read_expr(depth + 1), read_expr(depth + 1))
        when EXPR_OR  then LogicalExpression.new("||", read_expr(depth + 1), read_expr(depth + 1))
        when EXPR_NOT then LogicalExpression.new("!", read_expr(depth + 1))
        when EXPR_FUNC_BUILTIN
          fid = read_byte
          name = case fid
                 when FUNC_EXISTS then "exists"
                 when FUNC_LENGTH then "length"
                 when FUNC_TYPE   then "type"
                 when FUNC_EMPTY  then "empty"
                 else                  fail("Unknown built-in function id: 0x#{fid.to_s(16)}")
                 end
          read_func_args(name, depth)
        when EXPR_FUNC_NAMED
          name = read_str
          fail("Extension function name must not be empty") if name.empty?
          read_func_args(name, depth)
        else
          fail("Unknown filter expression tag: 0x#{tag.to_s(16)}")
        end
      end

      private def read_func_args(name : String, depth : Int32) : FunctionExpression
        argc = read_uvarint32.to_i32
        fail("Function argc #{argc} exceeds max_filter_nodes (#{@limits.max_filter_nodes})") if argc > @limits.max_filter_nodes
        a_cap = Math.min(argc, Math.min(@limits.max_initial_capacity, remaining))
        args = Array(FilterExpression).new(a_cap)
        argc.times { args << read_expr(depth + 1) }
        FunctionExpression.new(name, args)
      end

      @[AlwaysInline]
      private def remaining : Int32
        @size &- @pos
      end

      @[AlwaysInline]
      private def read_byte : UInt8
        fail("Truncated Path IR") if @pos >= @size
        b = @ptr[@pos]
        @pos &+= 1
        b
      end

      private def read_uvarint32 : UInt32
        b0 = read_byte
        return b0.to_u32 if b0 < 0x80_u8

        val = (b0 & 0x7f_u8).to_u32
        shift = 7
        loop do
          b = read_byte
          fail("Non-canonical uvarint32") if b == 0_u8
          fail("uvarint32 overflow") if shift == 28 && b > 0x0f_u8
          fail("uvarint32 too long") if shift > 28
          val |= (b & 0x7f_u8).to_u32 << shift
          return val if b < 0x80_u8
          shift &+= 7
        end
      end

      private def read_uvarint64 : UInt64
        b0 = read_byte
        return b0.to_u64 if b0 < 0x80_u8

        val = (b0 & 0x7f_u8).to_u64
        shift = 7
        loop do
          b = read_byte
          fail("Non-canonical uvarint64") if b == 0_u8
          fail("uvarint64 overflow") if shift == 63 && b > 0x01_u8
          fail("uvarint64 too long") if shift > 63
          val |= (b & 0x7f_u8).to_u64 << shift
          return val if b < 0x80_u8
          shift &+= 7
        end
      end

      @[AlwaysInline]
      private def read_svarint32 : Int32
        u = read_uvarint32
        ((u >> 1) ^ (0_u32 &- (u & 1_u32))).to_i32!
      end

      @[AlwaysInline]
      private def read_svarint64 : Int64
        u = read_uvarint64
        ((u >> 1) ^ (0_u64 &- (u & 1_u64))).to_i64!
      end

      private def read_f64_be : Float64
        fail("Truncated f64 in Path IR") if remaining < 8
        slice = Slice.new(@ptr + @pos, 8)
        @pos &+= 8
        IO::ByteFormat::BigEndian.decode(Float64, slice)
      end

      private def read_str : String
        len_u = read_uvarint32
        fail("String length #{len_u} exceeds remaining bytes (#{remaining})") if len_u > remaining.to_u32
        len = len_u.to_i32
        slice = Slice.new(@ptr + @pos, len)
        @pos &+= len
        return "" if len == 0
        # Fast ASCII path: avoid UTF-8 scan if all bytes < 0x80
        i = 0
        sptr = slice.to_unsafe
        ascii = true
        while i + 8 <= len
          if ((sptr + i).as(Pointer(UInt64)).value & 0x8080808080808080_u64) != 0_u64
            ascii = false
            break
          end
          i &+= 8
        end
        if ascii
          while i < len
            if sptr[i] >= 0x80_u8
              ascii = false
              break
            end
            i &+= 1
          end
        end
        return Pathological.ascii_slice(sptr, len) if ascii

        str = String.new(slice)
        fail("Invalid UTF-8 in Path IR string") unless str.valid_encoding?
        str
      end

      private def fail(msg : String) : NoReturn
        raise InvalidPathError.new("<binary-ir>", @pos, msg)
      end
    end
  end

  # Lock-free-read sharded cache mapping raw canonical binary Path IR `Bytes`
  # to decoded `Plan` instances. Enables stateless clients to send the same
  # binary template repeatedly while the server decodes it only once.
  class PlanCache
    NUM_BUCKETS     =   16
    MAX_PER_BUCKET  =  128
    MAX_CACHED_SIZE = 1024

    getter hits : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter misses : Atomic(Int64) = Atomic(Int64).new(0_i64)
    getter limits : DecodeLimits

    private class Table
      struct Entry
        getter key : Bytes
        getter value : Plan?
        getter hash : UInt64

        def initialize(@key : Bytes = Bytes.empty, @value : Plan? = nil, @hash : UInt64 = 0_u64)
        end
      end

      getter size : Int32
      @mask : Int32
      @entries : Array(Entry)

      def initialize(capacity : Int32 = 16)
        cap = 16
        while cap < capacity
          cap <<= 1
        end
        @entries = Array(Entry).new(cap) { Entry.new }
        @mask = cap - 1
        @size = 0
      end

      def initialize(@entries : Array(Entry), @mask : Int32, @size : Int32)
      end

      @[AlwaysInline]
      def get?(bytes : Bytes, h : UInt64) : Plan?
        return nil if @size == 0
        ptr = @entries.to_unsafe
        mask = @mask
        idx = (h & mask.to_u64).to_i32
        loop do
          entry = ptr[idx]
          v = entry.value
          return nil if v.nil?
          if entry.hash == h && entry.key == bytes
            return v
          end
          idx = (idx &+ 1) & mask
        end
      end

      def with(key : Bytes, value : Plan, h : UInt64) : Table
        return self if get?(key, h)
        new_cap = (@size + 1) * 10 >= @entries.size * 7 ? (@entries.size << 1) : @entries.size
        new_mask = new_cap - 1
        new_entries = Array(Entry).new(new_cap) { Entry.new }
        new_ptr = new_entries.to_unsafe
        @entries.each do |entry|
          next if entry.value.nil?
          insert_raw(new_ptr, new_mask, entry)
        end
        insert_raw(new_ptr, new_mask, Entry.new(key, value, h))
        Table.new(new_entries, new_mask, @size + 1)
      end

      private def insert_raw(ptr : Pointer(Entry), mask : Int32, entry : Entry) : Nil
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

    private class Bucket
      @hot : Atomic(Table) = Atomic(Table).new(Table.new(16))
      @warm : Atomic(Table) = Atomic(Table).new(Table.new(16))
      @mutex = InternalMutex.new

      @[AlwaysInline]
      def get?(bytes : Bytes, h : UInt64) : Plan?
        hot = @hot.get(:acquire)
        return nil if hot.size == 0
        if v = hot.get?(bytes, h)
          return v
        end
        warm = @warm.get(:acquire)
        warm.size == 0 ? nil : warm.get?(bytes, h)
      end

      def put(bytes : Bytes, plan : Plan, h : UInt64) : Nil
        @mutex.synchronize do
          cur = @hot.get(:relaxed)
          return if cur.get?(bytes, h)
          owned = bytes.dup
          if cur.size >= MAX_PER_BUCKET
            @warm.set(cur, :release)
            @hot.set(Table.new(16).with(owned, plan, h), :release)
          else
            @hot.set(cur.with(owned, plan, h), :release)
          end
        end
      end

      def clear : Nil
        @mutex.synchronize do
          @hot.set(Table.new(16), :release)
          @warm.set(Table.new(16), :release)
        end
      end
    end

    def initialize(@limits : DecodeLimits = DecodeLimits::DEFAULT)
      @buckets = Array(Bucket).new(NUM_BUCKETS) { Bucket.new }
    end

    def decode(bytes : Bytes) : Plan
      if bytes.size <= MAX_CACHED_SIZE
        h = PathCache.hash_bytes_fast(bytes.to_unsafe, bytes.size)
        bkt = @buckets.unsafe_fetch((h & (NUM_BUCKETS - 1).to_u64).to_i32)
        if cached = bkt.get?(bytes, h)
          @hits.add(1_i64, :relaxed)
          return cached
        end
        @misses.add(1_i64, :relaxed)
        plan = Plan.decode(bytes, @limits)
        bkt.put(bytes, plan, h)
        return plan
      end

      @misses.add(1_i64, :relaxed)
      Plan.decode(bytes, @limits)
    end

    def clear : Nil
      @buckets.each(&.clear)
    end
  end
end
