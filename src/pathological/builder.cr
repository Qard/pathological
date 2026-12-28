require "./filter_expression"
require "./path_segment"
require "./plan"

module Pathological
  # Fluent programmatic builder for constructing `Plan` instances without
  # text parsing. Supports arbitrary UTF-8 key bytes (including `.`, `[`, spaces)
  # and positional parameters (`$0`, `$1`, ...).
  #
  # ```
  # plan = Pathological::Builder.new
  #   .key("sessions")
  #   .param_key(0)
  #   .key("cart")
  #   .filter { |f| (f.path("qty") > f.param(1)) & (f.path("active") == true) }
  #   .key("sku")
  #   .build
  # ```
  class Builder
    # Fluent expression wrapper for constructing filter ASTs.
    struct Expr
      getter ast : FilterExpression

      def initialize(@ast : FilterExpression)
      end

      def ==(other : Expr) : Expr
        Expr.new(ComparisonExpression.new(@ast, "==", other.ast))
      end

      def ==(other : ParamValue) : Expr
        Expr.new(ComparisonExpression.new(@ast, "==", Builder.literal(other)))
      end

      def !=(other : Expr) : Expr
        Expr.new(ComparisonExpression.new(@ast, "!=", other.ast))
      end

      def !=(other : ParamValue) : Expr
        Expr.new(ComparisonExpression.new(@ast, "!=", Builder.literal(other)))
      end

      def <(other : Expr) : Expr
        Expr.new(ComparisonExpression.new(@ast, "<", other.ast))
      end

      def <(other : Int32 | Int64 | Float64) : Expr
        Expr.new(ComparisonExpression.new(@ast, "<", Builder.literal(other)))
      end

      def <=(other : Expr) : Expr
        Expr.new(ComparisonExpression.new(@ast, "<=", other.ast))
      end

      def <=(other : Int32 | Int64 | Float64) : Expr
        Expr.new(ComparisonExpression.new(@ast, "<=", Builder.literal(other)))
      end

      def >(other : Expr) : Expr
        Expr.new(ComparisonExpression.new(@ast, ">", other.ast))
      end

      def >(other : Int32 | Int64 | Float64) : Expr
        Expr.new(ComparisonExpression.new(@ast, ">", Builder.literal(other)))
      end

      def >=(other : Expr) : Expr
        Expr.new(ComparisonExpression.new(@ast, ">=", other.ast))
      end

      def >=(other : Int32 | Int64 | Float64) : Expr
        Expr.new(ComparisonExpression.new(@ast, ">=", Builder.literal(other)))
      end

      def &(other : Expr) : Expr
        Expr.new(LogicalExpression.new("&&", @ast, other.ast))
      end

      def |(other : Expr) : Expr
        Expr.new(LogicalExpression.new("||", @ast, other.ast))
      end

      def not : Expr
        Expr.new(LogicalExpression.new("!", @ast))
      end
    end

    # Context yielded to `Builder#filter` for building filter expressions.
    struct FilterBuilder
      def path(key : String) : Expr
        Expr.new(PathExpression.new(key))
      end

      def path(*keys : String) : Expr
        if keys.size == 1
          Expr.new(PathExpression.new(keys[0]))
        else
          segs = Array(PathSegment).new(keys.size)
          keys.each { |k| segs << KeySegment.new(k) }
          Expr.new(PathExpression.new(segs))
        end
      end

      def path(& : Builder ->) : Expr
        sub = Builder.new
        yield sub
        Expr.new(PathExpression.new(sub.segments))
      end

      def param(slot : Int32) : Expr
        raise ArgumentError.new("Parameter slot must be >= 0") if slot < 0
        Expr.new(ParamExpression.new(slot))
      end

      def literal(val : ParamValue) : Expr
        Expr.new(Builder.literal(val))
      end

      def not(expr : Expr) : Expr
        Expr.new(LogicalExpression.new("!", expr.ast))
      end

      def exists(expr : Expr) : Expr
        Expr.new(FunctionExpression.new("exists", [expr.ast] of FilterExpression))
      end

      def length(expr : Expr) : Expr
        Expr.new(FunctionExpression.new("length", [expr.ast] of FilterExpression))
      end

      def type(expr : Expr) : Expr
        Expr.new(FunctionExpression.new("type", [expr.ast] of FilterExpression))
      end

      def empty(expr : Expr) : Expr
        Expr.new(FunctionExpression.new("empty", [expr.ast] of FilterExpression))
      end

      def call(name : String, *args : Expr) : Expr
        list = Array(FilterExpression).new(args.size)
        args.each { |a| list << a.ast }
        Expr.new(FunctionExpression.new(name, list))
      end
    end

    getter segments : Array(PathSegment)

    def initialize(initial_capacity : Int32 = 4)
      @segments = Array(PathSegment).new(initial_capacity)
    end

    def key(name : String) : self
      @segments << KeySegment.new(name)
      self
    end

    def keys(*names : String) : self
      names.each { |n| @segments << KeySegment.new(n) }
      self
    end

    def index(idx : Int32) : self
      @segments << IndexSegment.new(idx)
      self
    end

    def wildcard : self
      @segments << WildcardSegment.instance
      self
    end

    def slice(start_index : Int32? = nil, end_index : Int32? = nil) : self
      @segments << SliceSegment.new(start_index, end_index)
      self
    end

    def recursive(key : String? = nil) : self
      @segments << RecursiveSegment.for(key)
      self
    end

    def param_key(slot : Int32) : self
      raise ArgumentError.new("Parameter slot must be >= 0") if slot < 0
      @segments << ParamKeySegment.new(slot)
      self
    end

    def param_index(slot : Int32) : self
      raise ArgumentError.new("Parameter slot must be >= 0") if slot < 0
      @segments << ParamIndexSegment.new(slot)
      self
    end

    def filter(expr : FilterExpression) : self
      @segments << FilterSegment.new(expr)
      self
    end

    def filter(& : FilterBuilder -> Expr) : self
      expr = yield FilterBuilder.new
      @segments << FilterSegment.new(expr.ast)
      self
    end

    def select(*field_names : String) : self
      fields = Array(MultiSelectSegment::Field).new(field_names.size)
      field_names.each { |n| fields << MultiSelectSegment::Field.new(n) }
      @segments << MultiSelectSegment.new(fields)
      self
    end

    def select(fields : Array(MultiSelectSegment::Field)) : self
      @segments << MultiSelectSegment.new(fields)
      self
    end

    def build : Plan
      Plan.from_segments(@segments.dup)
    end

    def to_bytes : Bytes
      build.to_bytes
    end

    def self.literal(val : ParamValue) : FilterExpression
      case val
      when Nil     then LiteralExpression.null
      when Bool    then LiteralExpression.for(val)
      when Int32   then LiteralExpression.for(val)
      when Int64   then LiteralExpression.for(val)
      when Float64 then LiteralExpression.new(val)
      when String  then LiteralExpression.new(val)
      else              LiteralExpression.null
      end
    end
  end
end
