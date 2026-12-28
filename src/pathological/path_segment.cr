module Pathological
  # Value-type base struct representing a single segment in a path expression.
  # Every concrete segment fits in <= 8 bytes of payload so `Array(PathSegment)`
  # stores segments contiguously inline (16 bytes/element) with zero per-segment
  # heap allocations and zero pointer chasing during traversal.
  abstract struct PathSegment
    abstract def to_s(io : IO) : Nil

    # Lazily formats a prefix of segments into a dotted path string (for error messages).
    def self.format_path(segments : Array(PathSegment), up_to : Int32 = segments.size - 1) : String
      return "" if segments.empty? || up_to < 0
      limit = Math.min(up_to, segments.size - 1)
      String.build do |io|
        0.upto(limit) do |i|
          io << '.' if i > 0
          segments.unsafe_fetch(i).to_s(io)
        end
      end
    end

    # Joins concrete key and index segments back into canonical path syntax (e.g. `a.b[0].c`).
    def self.join_concrete(segments : Array(PathSegment)) : String
      String.build do |io|
        segments.each_with_index do |segment, i|
          io << '.' if i > 0 && segment.is_a?(KeySegment)
          case segment
          when KeySegment   then io << segment.key
          when IndexSegment then io << '[' << segment.index << ']'
          else                   raise ArgumentError.new("Not a concrete path segment: #{segment}")
          end
        end
      end
    end
  end

  # A simple key access (e.g., "user", "name")
  struct KeySegment < PathSegment
    getter key : String

    def initialize(@key : String)
    end

    def to_s(io : IO) : Nil
      io << @key
    end
  end

  # An array index access (e.g., "[0]", "[123]", "[-1]")
  struct IndexSegment < PathSegment
    getter index : Int32

    @[AlwaysInline]
    def self.for(index : Int32) : IndexSegment
      new(index)
    end

    def initialize(@index : Int32)
    end

    def to_s(io : IO) : Nil
      io << '[' << @index << ']'
    end
  end

  # A wildcard array access (e.g., "[*]")
  struct WildcardSegment < PathSegment
    INSTANCE = new

    @[AlwaysInline]
    def self.instance : WildcardSegment
      INSTANCE
    end

    def to_s(io : IO) : Nil
      io << "[*]"
    end
  end

  # A slice access (e.g., "[1:3]", "[:5]", "[2:]").
  # Packs both optional bounds into 8 bytes using `Int32::MIN` as the nil sentinel
  # so `SliceSegment` requires zero heap allocations and keeps `PathSegment` 16 bytes.
  struct SliceSegment < PathSegment
    NONE = Int32::MIN
    FULL = new(nil, nil)

    @start_raw : Int32
    @end_raw : Int32

    @[AlwaysInline]
    def self.for(start_index : Int32? = nil, end_index : Int32? = nil) : SliceSegment
      new(start_index, end_index)
    end

    def initialize(start_index : Int32? = nil, end_index : Int32? = nil)
      @start_raw = start_index || NONE
      @end_raw = end_index || NONE
    end

    @[AlwaysInline]
    def start_index : Int32?
      @start_raw == NONE ? nil : @start_raw
    end

    @[AlwaysInline]
    def end_index : Int32?
      @end_raw == NONE ? nil : @end_raw
    end

    def to_s(io : IO) : Nil
      io << '['
      io << @start_raw if @start_raw != NONE
      io << ':'
      io << @end_raw if @end_raw != NONE
      io << ']'
    end
  end

  # A recursive descent (e.g., "..key", "..")
  struct RecursiveSegment < PathSegment
    ANY = new(nil)

    getter key : String?

    @[AlwaysInline]
    def self.for(key : String? = nil) : RecursiveSegment
      key ? new(key) : ANY
    end

    def initialize(@key : String? = nil)
    end

    def to_s(io : IO) : Nil
      io << ".."
      io << @key if @key
    end
  end

  # A parameterized key segment (e.g., "$0", "$1")
  struct ParamKeySegment < PathSegment
    getter slot : Int32

    def initialize(@slot : Int32)
    end

    def to_s(io : IO) : Nil
      io << '$' << @slot
    end
  end

  # A parameterized array index segment (e.g., "[$0]", "[$1]")
  struct ParamIndexSegment < PathSegment
    getter slot : Int32

    def initialize(@slot : Int32)
    end

    def to_s(io : IO) : Nil
      io << "[$" << @slot << ']'
    end
  end

  # A filtered array access (e.g., "[?(@.age > 18)]")
  struct FilterSegment < PathSegment
    getter filter_expression : FilterExpression

    def initialize(@filter_expression : FilterExpression)
    end

    # Convenience constructor parsing a raw filter expression string
    def initialize(expression_string : String)
      @filter_expression = FilterParser.parse(expression_string)
    end

    def to_s(io : IO) : Nil
      io << "[?("
      write_expression(@filter_expression, io)
      io << ")]"
    end

    private def write_expression(expr : FilterExpression, io : IO) : Nil
      case expr
      when PathExpression
        io << '@'
        if key = expr.single_key
          io << '.' << key
        else
          segs = expr.path_segments
          segs.each_with_index do |seg, i|
            if seg.is_a?(KeySegment) || seg.is_a?(ParamKeySegment)
              io << '.'
            elsif i == 0 && !seg.is_a?(IndexSegment) && !seg.is_a?(ParamIndexSegment) && !seg.is_a?(WildcardSegment) && !seg.is_a?(SliceSegment) && !seg.is_a?(RecursiveSegment)
              io << '.'
            end
            seg.to_s(io)
          end
        end
      when ComparisonExpression
        write_expression(expr.left, io)
        io << ' ' << expr.operator << ' '
        write_expression(expr.right, io)
      when LogicalExpression
        if expr.operator == "!"
          io << '!'
          write_expression(expr.left, io)
        else
          write_expression(expr.left, io)
          if right = expr.right
            io << ' ' << expr.operator << ' '
            write_expression(right, io)
          end
        end
      when LiteralExpression
        case val = expr.value
        when String then io << '"' << val << '"'
        when Nil    then io << "null"
        else             io << val
        end
      when ParamExpression
        io << '$' << expr.slot
      when FunctionExpression
        io << expr.name << '('
        expr.arguments.each_with_index do |arg, i|
          io << ", " if i > 0
          write_expression(arg, io)
        end
        io << ')'
      else
        io << "unknown"
      end
    end
  end

  # A multi-field selection (e.g., "{name,age}", "{firstName:first_name,age}")
  struct MultiSelectSegment < PathSegment
    struct Field
      getter output_key : String
      getter source_path : Array(PathSegment)?

      def initialize(@output_key : String, @source_path : Array(PathSegment)? = nil)
      end

      def aliased? : Bool
        !@source_path.nil?
      end

      def to_s(io : IO) : Nil
        if path = @source_path
          io << @output_key << ':'
          path.each_with_index do |seg, i|
            io << '.' if i > 0 && seg.is_a?(KeySegment)
            seg.to_s(io)
          end
        else
          io << @output_key
        end
      end
    end

    getter fields : Array(Field)

    def initialize(@fields : Array(Field))
    end

    # Convenience constructor for simple field names
    def self.from_names(names : Array(String)) : MultiSelectSegment
      fields = names.map { |name| Field.new(name) }
      new(fields)
    end

    def to_s(io : IO) : Nil
      io << '{'
      @fields.each_with_index do |field, i|
        io << ',' if i > 0
        field.to_s(io)
      end
      io << '}'
    end
  end
end
