module Pathological
  # Allowed runtime value types for bound Plan parameters (`$0`, `$1`, ...).
  alias ParamValue = String | Int32 | Int64 | Float64 | Bool | Nil

  # Empty parameter slice constant for zero-alloc non-parameterized calls.
  EMPTY_PARAMS = StaticArray(ParamValue, 0).new(nil).to_slice

  # Base class for filter expression AST nodes
  abstract class FilterExpression
  end

  # Path navigation expression like `@.age` or `@.profile.settings.theme`.
  # Stores single-key paths (`@.age`) directly without allocating an `Array(PathSegment)`.
  class PathExpression < FilterExpression
    getter single_key : String?
    @segments : Array(PathSegment)?

    def initialize(@single_key : String)
      @segments = nil
    end

    def initialize(segments : Array(PathSegment))
      if segments.size == 1 && (ks = segments.unsafe_fetch(0).as?(KeySegment))
        @single_key = ks.key
        @segments = nil
      else
        @single_key = nil
        @segments = segments
      end
    end

    def path_segments : Array(PathSegment)
      if segs = @segments
        segs
      elsif key = @single_key
        segs = Array(PathSegment).new(1)
        segs << KeySegment.new(key)
        @segments = segs
        segs
      else
        Array(PathSegment).new
      end
    end

    def ==(other : PathExpression)
      if k1 = @single_key
        return other.single_key == k1
      end
      return false unless other.single_key.nil?
      @segments == other.@segments
    end
  end

  # Comparison operators: ==, !=, <, >, <=, >=
  class ComparisonExpression < FilterExpression
    getter left : FilterExpression
    getter operator : String
    getter right : FilterExpression

    def initialize(@left : FilterExpression, @operator : String, @right : FilterExpression)
    end

    def ==(other : ComparisonExpression)
      @left == other.left && @operator == other.operator && @right == other.right
    end
  end

  # Logical operators: &&, ||, !.
  # Stores unary/binary children directly without allocating a heap `Array`.
  class LogicalExpression < FilterExpression
    getter operator : String
    getter left : FilterExpression
    getter right : FilterExpression?

    def initialize(@operator : String, @left : FilterExpression, @right : FilterExpression? = nil)
    end

    # Backwards-compatible constructor accepting an operand array.
    def initialize(@operator : String, operands : Array(FilterExpression))
      @left = operands[0]
      @right = operands.size > 1 ? operands[1] : nil
    end

    def operands : Array(FilterExpression)
      if r = @right
        [@left, r]
      else
        [@left]
      end
    end

    def ==(other : LogicalExpression)
      @operator == other.operator && @left == other.left && @right == other.right
    end
  end

  # Literal values: "dark", 42, true, null.
  # Pools booleans, null, and common small integers (`-16..63`).
  class LiteralExpression < FilterExpression
    TRUE         = new(true)
    FALSE        = new(false)
    NULL         = new(nil)
    INT_POOL_MIN = -16
    INT_POOL_MAX =  63
    INT_POOL     = Array(LiteralExpression).new(INT_POOL_MAX - INT_POOL_MIN + 1) { |i| new(i + INT_POOL_MIN) }

    getter value : String | Int32 | Int64 | Float64 | Bool | Nil

    @[AlwaysInline]
    def self.for(value : Bool) : LiteralExpression
      value ? TRUE : FALSE
    end

    @[AlwaysInline]
    def self.for(value : Int32) : LiteralExpression
      if INT_POOL_MIN <= value <= INT_POOL_MAX
        INT_POOL.unsafe_fetch(value - INT_POOL_MIN)
      else
        new(value)
      end
    end

    @[AlwaysInline]
    def self.for(value : Int64) : LiteralExpression
      if INT_POOL_MIN <= value <= INT_POOL_MAX
        INT_POOL.unsafe_fetch(value.to_i32 - INT_POOL_MIN)
      elsif Int32::MIN <= value <= Int32::MAX
        new(value.to_i32)
      else
        new(value)
      end
    end

    @[AlwaysInline]
    def self.null : LiteralExpression
      NULL
    end

    def initialize(@value : String | Int32 | Int64 | Float64 | Bool | Nil)
    end

    def ==(other : LiteralExpression)
      @value == other.value
    end
  end

  # Parameterized literal inside a filter expression (e.g., `$1` in `@.qty > $1`).
  class ParamExpression < FilterExpression
    getter slot : Int32

    def initialize(@slot : Int32)
    end

    def ==(other : ParamExpression)
      @slot == other.slot
    end
  end

  # Function calls like exists(@.profile), length(@.items)
  class FunctionExpression < FilterExpression
    getter name : String
    getter arguments : Array(FilterExpression)

    def initialize(@name : String, @arguments : Array(FilterExpression))
    end

    def ==(other : FunctionExpression)
      @name == other.name && @arguments == other.arguments
    end
  end
end
