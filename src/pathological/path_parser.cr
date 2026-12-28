require "./dotted_path"
require "./errors"
require "./filter_parser"
require "./path_segment"

module Pathological
  # High-performance byte-scanning parser for JQ/JSONPath-like path expressions.
  #
  # Uses a zero-allocation stack scanner over raw UTF-8 bytes with a dedicated
  # single-pass fast path for simple dotted key paths (`a.b.c`), pooled common
  # segments (`WildcardSegment`, small `IndexSegment`s, `RecursiveSegment::ANY`),
  # and zero-copy filter expression slicing.
  class PathParser
    FAST_STACK_SEGMENTS = 16

    def self.parse(path : String, max_segments : Int32? = nil) : Array(PathSegment)
      parse_slice(path, 0, path.bytesize, max_segments)
    end

    # Parses `path` into a caller-owned scratch array `target` (clearing it first),
    # eliminating the `Array` + backing-buffer allocations on repeated calls.
    def self.parse_into(path : String, target : Array(PathSegment), max_segments : Int32? = nil) : Array(PathSegment)
      target.clear
      parse_slice_into(path, 0, path.bytesize, target, max_segments)
    end

    # Parses a byte range `[start, start + length)` of `source` without allocating
    # an intermediate substring.
    def self.parse_slice(source : String, start : Int32, length : Int32, max_segments : Int32? = nil) : Array(PathSegment)
      return Array(PathSegment).new if length == 0
      ptr = source.to_unsafe + start
      return Array(PathSegment).new if length == 1 && ptr[0] == '.'.ord

      # Fast path: single-pass scan for pure simple dotted keys (e.g. `user.profile.name`,
      # `sessions.550e8400-e29b-41d4-a716-446655440000.cart`).
      if segs = try_parse_simple_dotted(source, start, length, max_segments)
        return segs
      end

      Scanner.new(source, start, start + length, max_segments).parse
    end

    # Appends parsed segments for `[start, start + length)` into `target` without
    # allocating a new `Array`.
    def self.parse_slice_into(
      source : String,
      start : Int32,
      length : Int32,
      target : Array(PathSegment),
      max_segments : Int32? = nil,
    ) : Array(PathSegment)
      return target if length == 0
      ptr = source.to_unsafe + start
      return target if length == 1 && ptr[0] == '.'.ord

      if try_parse_simple_dotted_into(source, start, length, target, max_segments)
        return target
      end

      Scanner.new(source, start, start + length, max_segments).parse_into(target)
    end

    # Splits a raw UTF-8 path slice into `{keys_end, expression_start}` where:
    # - `bytes[0, keys_end]` is the leading run of simple dot-separated keys (`[A-Za-z0-9_-]+`)
    # - `bytes[expression_start..]` is the remaining complex expression (empty if `expression_start == bytes.size`)
    def self.split_simple_prefix(bytes : Bytes) : {Int32, Int32}
      size = bytes.size
      return {0, 0} if size == 0

      ptr = bytes.to_unsafe
      table = KEY_BYTE_TABLE.to_unsafe
      last_dot = -1
      i = 0

      while i < size
        kind = table[ptr[i]]
        if kind == 1_u8
          i &+= 1
          next
        elsif kind == 2_u8
          # `a..b` is recursive descent: both dots belong to the expression.
          if i == last_dot + 1
            pos = Math.max(last_dot, 0)
            return {pos, pos}
          end
          last_dot = i
          i &+= 1
          next
        elsif ptr[i] == '['.ord && i > last_dot + 1
          return {i, i}
        else
          return {Math.max(last_dot, 0), last_dot + 1}
        end
      end

      # A trailing dot is left for the expression parser to reject.
      last_dot == size - 1 ? {0, 0} : {size, size}
    end

    # Single-pass fast parse for pure simple dotted key paths (`a.b.c`).
    # Records segment spans on the stack for paths <= 16 segments so the input bytes
    # are scanned only once. Returns nil if complex syntax, whitespace, or
    # leading/trailing/consecutive dots appear.
    private def self.try_parse_simple_dotted(source : String, start : Int32, length : Int32, max_segments : Int32?) : Array(PathSegment)?
      ptr = source.to_unsafe + start
      table = KEY_BYTE_TABLE.to_unsafe
      return nil unless table[ptr[0]] == 1_u8

      offsets = uninitialized StaticArray(Int32, FAST_STACK_SEGMENTS)
      lengths = uninitialized StaticArray(Int32, FAST_STACK_SEGMENTS)
      seg_count = 0
      seg_start = 0
      prev_dot = false
      i = 1

      while i < length
        kind = table[ptr[i]]
        if kind == 1_u8
          prev_dot = false
        elsif kind == 2_u8
          return nil if prev_dot || i == length - 1
          if seg_count < FAST_STACK_SEGMENTS
            offsets.to_unsafe[seg_count] = seg_start
            lengths.to_unsafe[seg_count] = i - seg_start
          end
          seg_count &+= 1
          seg_start = i &+ 1
          prev_dot = true
        else
          return nil
        end
        i &+= 1
      end

      if seg_count < FAST_STACK_SEGMENTS
        offsets.to_unsafe[seg_count] = seg_start
        lengths.to_unsafe[seg_count] = length - seg_start
      end
      seg_count &+= 1

      if max = max_segments
        if seg_count > max
          raise InvalidPathError.new(source.byte_slice(start, length), nil, "Path has #{seg_count} segments, the limit is #{max}")
        end
      end

      segs = Array(PathSegment).new(seg_count)
      if seg_count == 1
        key = (start == 0 && length == source.bytesize) ? source : source.byte_slice(start, length)
        segs << KeySegment.new(key)
        return segs
      end

      if seg_count <= FAST_STACK_SEGMENTS
        k = 0
        while k < seg_count
          segs << KeySegment.new(Pathological.ascii_slice(ptr + offsets.unsafe_fetch(k), lengths.unsafe_fetch(k)))
          k &+= 1
        end
        return segs
      end

      # Fallback for very deep simple paths (> 16 segments)
      seg_start = 0
      i = 0
      while i < length
        if ptr[i] == '.'.ord
          segs << KeySegment.new(Pathological.ascii_slice(ptr + seg_start, i - seg_start))
          seg_start = i &+ 1
        end
        i &+= 1
      end
      segs << KeySegment.new(Pathological.ascii_slice(ptr + seg_start, length - seg_start))
      segs
    end

    private def self.try_parse_simple_dotted_into(
      source : String,
      start : Int32,
      length : Int32,
      target : Array(PathSegment),
      max_segments : Int32?,
    ) : Bool
      ptr = source.to_unsafe + start
      table = KEY_BYTE_TABLE.to_unsafe
      return false unless table[ptr[0]] == 1_u8

      offsets = uninitialized StaticArray(Int32, FAST_STACK_SEGMENTS)
      lengths = uninitialized StaticArray(Int32, FAST_STACK_SEGMENTS)
      seg_count = 0
      seg_start = 0
      prev_dot = false
      i = 1

      while i < length
        kind = table[ptr[i]]
        if kind == 1_u8
          prev_dot = false
        elsif kind == 2_u8
          return false if prev_dot || i == length - 1
          if seg_count < FAST_STACK_SEGMENTS
            offsets.to_unsafe[seg_count] = seg_start
            lengths.to_unsafe[seg_count] = i - seg_start
          end
          seg_count &+= 1
          seg_start = i &+ 1
          prev_dot = true
        else
          return false
        end
        i &+= 1
      end

      if seg_count < FAST_STACK_SEGMENTS
        offsets.to_unsafe[seg_count] = seg_start
        lengths.to_unsafe[seg_count] = length - seg_start
      end
      seg_count &+= 1

      if max = max_segments
        if target.size + seg_count > max
          raise InvalidPathError.new(source.byte_slice(start, length), nil, "Path has #{target.size + seg_count} segments, the limit is #{max}")
        end
      end

      if seg_count == 1
        key = (start == 0 && length == source.bytesize) ? source : Pathological.ascii_slice(ptr, length)
        target << KeySegment.new(key)
        return true
      end

      if seg_count <= FAST_STACK_SEGMENTS
        k = 0
        while k < seg_count
          target << KeySegment.new(Pathological.ascii_slice(ptr + offsets.unsafe_fetch(k), lengths.unsafe_fetch(k)))
          k &+= 1
        end
        return true
      end

      seg_start = 0
      i = 0
      while i < length
        if ptr[i] == '.'.ord
          target << KeySegment.new(Pathological.ascii_slice(ptr + seg_start, i - seg_start))
          seg_start = i &+ 1
        end
        i &+= 1
      end
      target << KeySegment.new(Pathological.ascii_slice(ptr + seg_start, length - seg_start))
      true
    end

    def initialize(@path : String, @max_segments : Int32? = nil)
    end

    def parse : Array(PathSegment)
      PathParser.parse(@path, @max_segments)
    end

    # Stack-allocated byte scanner for general JQ/JSONPath expressions.
    private struct Scanner
      @source : String
      @ptr : Pointer(UInt8)
      @start : Int32
      @pos : Int32
      @end_pos : Int32
      @max_segments : Int32?

      def initialize(@source : String, @start : Int32, @end_pos : Int32, @max_segments : Int32?)
        @ptr = @source.to_unsafe
        @pos = @start
      end

      def parse : Array(PathSegment)
        parse_into(Array(PathSegment).new(4))
      end

      def parse_into(segments : Array(PathSegment)) : Array(PathSegment)
        skip_whitespace

        # Handle root or leading dot/recursive descent
        if !at_end? && current_byte == '.'.ord
          advance
          if !at_end? && current_byte == '.'.ord
            advance
            push_segment(segments, parse_recursive_segment)
          end
        end

        while !at_end?
          skip_whitespace
          break if at_end?
          push_segment(segments, parse_segment)
        end

        segments
      rescue ex : InvalidPathError
        raise ex
      rescue ex : Exception
        path_str = (@start == 0 && @end_pos == @source.bytesize) ? @source : @source.byte_slice(@start, @end_pos - @start)
        raise InvalidPathError.new(path_str, @pos - @start, ex.message)
      end

      @[AlwaysInline]
      private def push_segment(segments : Array(PathSegment), seg : PathSegment) : Nil
        if max = @max_segments
          if segments.size >= max
            path_str = (@start == 0 && @end_pos == @source.bytesize) ? @source : @source.byte_slice(@start, @end_pos - @start)
            raise InvalidPathError.new(path_str, @pos - @start, "Path has more than #{max} segments")
          end
        end
        segments << seg
      end

      private def parse_segment : PathSegment
        raise "Unexpected end of path" if at_end?
        case current_byte
        when '.'.ord then parse_dot_segment
        when '['.ord then parse_bracket_segment
        when '{'.ord then parse_multi_select_segment
        when '$'.ord then parse_param_key_segment
        else              parse_key_segment
        end
      end

      private def parse_dot_segment : PathSegment
        advance # skip '.'
        skip_whitespace
        raise "Unexpected trailing '.'" if at_end?

        if current_byte == '.'.ord
          advance # skip second '.'
          parse_recursive_segment
        else
          parse_segment
        end
      end

      private def parse_recursive_segment : PathSegment
        if at_end? || current_byte == '['.ord || current_byte == '.'.ord || current_byte == '{'.ord || whitespace?(current_byte)
          RecursiveSegment.for(nil)
        else
          RecursiveSegment.for(parse_key_name)
        end
      end

      private def parse_bracket_segment : PathSegment
        advance # skip '['
        skip_whitespace
        raise "Unclosed '['" if at_end?

        case current_byte
        when '*'.ord
          advance
          skip_whitespace
          expect(']'.ord)
          WildcardSegment.instance
        when '?'.ord
          parse_filter_segment
        when '$'.ord
          slot = parse_param_slot
          skip_whitespace
          expect(']'.ord)
          ParamIndexSegment.new(slot)
        else
          parse_index_or_slice_segment
        end
      end

      private def parse_filter_segment : PathSegment
        advance # skip '?'
        expect('('.ord)

        expr_start = @pos
        paren_count = 1
        in_string = false

        while !at_end? && paren_count > 0
          b = current_byte
          if in_string
            if b == '\\'.ord
              advance
            elsif b == '"'.ord
              in_string = false
            end
          else
            if b == '"'.ord
              in_string = true
            elsif b == '('.ord
              paren_count &+= 1
            elsif b == ')'.ord
              paren_count &-= 1
            end
          end
          advance
        end

        raise "Unclosed parentheses in filter expression" if paren_count > 0

        expr_len = (@pos - 1) - expr_start
        skip_whitespace
        expect(']'.ord)

        # Zero-copy slice directly into FilterParser!
        filter_ast = FilterParser.parse_slice(@source, expr_start, expr_len)
        FilterSegment.new(filter_ast)
      end

      private def parse_index_or_slice_segment : PathSegment
        start_index : Int32? = nil
        end_index : Int32? = nil

        if !at_end? && (digit?(current_byte) || current_byte == '-'.ord)
          start_index = parse_signed_int32
        end

        skip_whitespace

        if !at_end? && current_byte == ':'.ord
          advance
          skip_whitespace
          if !at_end? && (digit?(current_byte) || current_byte == '-'.ord)
            end_index = parse_signed_int32
          end
          skip_whitespace
          expect(']'.ord)
          SliceSegment.for(start_index, end_index)
        else
          skip_whitespace
          expect(']'.ord)
          raise "Expected index number" if start_index.nil?
          IndexSegment.for(start_index)
        end
      end

      private def parse_key_segment : PathSegment
        KeySegment.new(parse_key_name)
      end

      private def parse_param_key_segment : PathSegment
        ParamKeySegment.new(parse_param_slot)
      end

      private def parse_param_slot : Int32
        expect('$'.ord)
        raise "Expected parameter slot index after '$'" if at_end? || !digit?(current_byte)
        val = 0_i64
        while @pos < @end_pos && digit?(@ptr[@pos])
          val = val * 10 + (@ptr[@pos] - '0'.ord)
          raise "Parameter slot index out of range" if val > Int32::MAX
          @pos &+= 1
        end
        val.to_i32
      end

      # Parses a key segment matching `[A-Za-z0-9_-]+` (supports identifiers, UUIDs,
      # numeric IDs, and hyphenated slugs) using O(1) `KEY_BYTE_TABLE` and `byte_slice`.
      private def parse_key_name : String
        start_pos = @pos
        table = KEY_BYTE_TABLE.to_unsafe

        if at_end? || table[current_byte] != 1_u8
          ch = at_end? ? "end of input" : "'#{current_byte.unsafe_chr}'"
          raise "Invalid key start character: #{ch}"
        end

        @pos &+= 1
        while @pos < @end_pos && table[@ptr[@pos]] == 1_u8
          @pos &+= 1
        end

        Pathological.ascii_slice(@ptr + start_pos, @pos - start_pos)
      end

      # Zero-allocation ASCII signed Int32 parser directly over bytes.
      private def parse_signed_int32 : Int32
        neg = false
        if !at_end? && current_byte == '-'.ord
          neg = true
          advance
        end
        raise "Expected digit in number" if at_end? || !digit?(current_byte)
        val = 0_i64
        while @pos < @end_pos && digit?(@ptr[@pos])
          val = val * 10 + (@ptr[@pos] - '0'.ord)
          @pos &+= 1
        end
        neg ? (-val).to_i32 : val.to_i32
      end

      private def parse_multi_select_segment : PathSegment
        advance # skip '{'
        skip_whitespace

        fields = Array(MultiSelectSegment::Field).new(4)
        if !at_end? && current_byte == '}'.ord
          advance
          return MultiSelectSegment.new(fields)
        end

        loop do
          skip_whitespace
          field_name = parse_key_name
          skip_whitespace

          if !at_end? && current_byte == ':'.ord
            advance
            skip_whitespace
            source_path = parse_field_source_path
            fields << MultiSelectSegment::Field.new(field_name, source_path)
          else
            fields << MultiSelectSegment::Field.new(field_name)
          end

          skip_whitespace
          raise "Expected ',' or '}' in multi-select, got 'end of input'" if at_end?

          case current_byte
          when ','.ord
            advance
            skip_whitespace
          when '}'.ord
            advance
            break
          else
            raise "Expected ',' or '}' in multi-select, got '#{current_byte.unsafe_chr}'"
          end
        end

        MultiSelectSegment.new(fields)
      end

      private def parse_field_source_path : Array(PathSegment)
        segments = Array(PathSegment).new(2)
        if !at_end? && current_byte == '.'.ord
          advance
          skip_whitespace
        end

        segments << KeySegment.new(parse_key_name)
        table = KEY_BYTE_TABLE.to_unsafe

        while !at_end? && (current_byte == '.'.ord || current_byte == '['.ord)
          if current_byte == '.'.ord
            advance
            skip_whitespace
            break if at_end?
            if table[current_byte] == 1_u8
              segments << KeySegment.new(parse_key_name)
            elsif current_byte == '['.ord
              segments << parse_bracket_segment
            else
              break
            end
          elsif current_byte == '['.ord
            segments << parse_bracket_segment
          else
            break
          end
        end

        segments
      end

      @[AlwaysInline]
      private def expect(expected : Int32) : Nil
        if at_end? || current_byte != expected
          actual = at_end? ? "end of input" : "'#{current_byte.unsafe_chr}'"
          raise "Expected '#{expected.unsafe_chr}', got #{actual}"
        end
        advance
      end

      @[AlwaysInline]
      private def skip_whitespace : Nil
        while @pos < @end_pos && whitespace?(@ptr[@pos])
          @pos &+= 1
        end
      end

      @[AlwaysInline]
      private def current_byte : UInt8
        @ptr[@pos]
      end

      @[AlwaysInline]
      private def advance : Nil
        @pos &+= 1
      end

      @[AlwaysInline]
      private def at_end? : Bool
        @pos >= @end_pos
      end

      @[AlwaysInline]
      private def whitespace?(b : UInt8) : Bool
        b == ' '.ord || b == '\t'.ord || b == '\n'.ord || b == '\r'.ord
      end

      @[AlwaysInline]
      private def digit?(b : UInt8) : Bool
        b >= '0'.ord && b <= '9'.ord
      end
    end
  end
end
