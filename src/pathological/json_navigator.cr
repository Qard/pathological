require "json"

module Pathological
  # A concrete navigator implementation for JSON::Any objects
  # This serves as both a useful implementation and an example of how to use the Navigator
  class JsonNavigator < Navigator
    # The current position in the JSON structure
    @current : JSON::Any

    def initialize(@root : JSON::Any, @path_cache : PathCache? = nil)
      @current = @root
    end

    # Fast-path string navigation: uses `path_cache` when configured, or zero-segment
    # `DottedPath` traversal for simple dotted paths without allocating an AST.
    def navigate(path : String) : Nil
      if cache = @path_cache
        navigate(cache.parse(path))
      elsif dp = DottedPath.try_parse(path)
        navigate(dp)
      else
        navigate(PathParser.parse(path))
      end
    end

    # Reset to root position
    def reset
      @current = @root
    end

    # Get the current value
    def current_value : JSON::Any
      @current
    end

    def handle_key_access(key : String) : Bool
      case raw = @current.raw
      when Hash
        if val = raw[key]?
          @current = val
          true
        else
          false
        end
      else
        raise WrongTypeError.new("", "", "Hash", get_type_name)
      end
    end

    def handle_index_access(index : Int32) : Bool
      case @current.raw
      when Array
        array = @current.as_a
        # Handle negative indices
        actual_index = index < 0 ? array.size + index : index

        if actual_index < 0 || actual_index >= array.size
          false
        else
          @current = array[actual_index]
          true
        end
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    def handle_wildcard_access : Bool
      case @current.raw
      when Array
        # For arrays, wildcard returns the array itself
        true
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    def handle_slice_access(start_index : Int32?, end_index : Int32?) : Bool
      case @current.raw
      when Array
        array = @current.as_a
        size = array.size

        # Calculate actual indices
        start_idx = start_index || 0
        start_idx = start_idx < 0 ? size + start_idx : start_idx
        start_idx = Math.max(0, start_idx)

        end_idx = end_index || size
        end_idx = end_idx < 0 ? size + end_idx : end_idx
        end_idx = Math.min(size, end_idx)

        # Update current to the sliced array
        if start_idx >= end_idx
          @current = JSON::Any.new([] of JSON::Any)
        else
          sliced = array[start_idx...end_idx]
          @current = JSON::Any.new(sliced)
        end
        true
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    def handle_recursive_access(key : String?) : Bool
      results = [] of JSON::Any
      collect_recursive(@current, key, results)
      @current = JSON::Any.new(results)
      true
    end

    def handle_filter_access(filter_expression : FilterExpression) : Bool
      handle_filter_access_with_params(filter_expression, EMPTY_PARAMS)
    end

    protected def handle_filter_access_with_params(
      filter_expression : FilterExpression,
      params : Indexable(ParamValue),
    ) : Bool
      case raw = @current.raw
      when Array
        filtered = Array(JSON::Any).new
        raw.each do |item|
          filtered << item if evaluate_filter_ast(item, filter_expression, params)
        end
        @current = JSON::Any.new(filtered)
        true
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    def ensure_key_exists(key : String, create_arrays : Bool) : Bool
      case raw = @current.raw
      when Hash
        if existing = raw[key]?
          @current = existing
          return true
        end
        # Create new empty hash by default, or array if key looks numeric and create_arrays is true
        new_value = if create_arrays && !key.empty? && key.each_byte.all? { |b| b >= '0'.ord && b <= '9'.ord }
                      JSON::Any.new([] of JSON::Any)
                    else
                      JSON::Any.new({} of String => JSON::Any)
                    end
        raw[key] = new_value
        @current = new_value
        true
      else
        raise WrongTypeError.new("", "", "Hash", get_type_name)
      end
    end

    def ensure_index_exists(index : Int32, create_arrays : Bool) : Bool
      case @current.raw
      when Array
        array = @current.as_a

        # Extend array if necessary
        while array.size <= index
          array << JSON::Any.new({} of String => JSON::Any)
        end

        @current = array[index]
        true
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    def current_position_exists? : Bool
      !@current.raw.nil?
    end

    def get_type_name : String
      case @current.raw
      when Nil
        "null"
      when Bool
        "boolean"
      when Int64
        "integer"
      when Float64
        "number"
      when String
        "string"
      when Array
        "array"
      when Hash
        "object"
      else
        "unknown"
      end
    end

    def save_state
      @current
    end

    def restore_state(state)
      @current = state.as(JSON::Any)
    end

    # Helper method for recursive descent
    private def collect_recursive(current : JSON::Any, target_key : String?, results : Array(JSON::Any))
      case current.raw
      when Hash
        hash = current.as_h
        hash.each do |key, value|
          if target_key.nil? || key == target_key
            results << value
          end
          collect_recursive(value, target_key, results)
        end
      when Array
        array = current.as_a
        array.each do |item|
          collect_recursive(item, target_key, results)
        end
      end
    end

    # Basic filter expression evaluator (simplified)
    # In a real implementation, you'd want a proper expression parser
    protected def handle_wildcard_chaining(remaining_segments : Array(PathSegment)) : Nil
      case @current.raw
      when Array
        array = @current.as_a
        results = [] of JSON::Any

        array.each do |element|
          # Save our current state
          saved_state = @current

          begin
            # Set current to this element and navigate through remaining segments
            @current = element
            navigate(remaining_segments)
            # Collect the result
            results << @current
          rescue
            # If navigation fails for this element, skip it
            # You might want different behavior here depending on requirements
          ensure
            # Restore our state to continue with next element
            @current = saved_state
          end
        end

        # Set current to the collected results
        @current = JSON::Any.new(results)
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    protected def handle_recursive_chaining(remaining_segments : Array(PathSegment)) : Nil
      case @current.raw
      when Array
        array = @current.as_a
        results = [] of JSON::Any

        array.each do |element|
          # Save our current state
          saved_state = @current

          begin
            # Set current to this element and navigate through remaining segments
            @current = element
            navigate(remaining_segments)

            # Collect the result - flatten arrays to avoid nested structure
            case @current.raw
            when Array
              # If the result is an array, add each element individually (flatten)
              @current.as_a.each { |item| results << item }
            else
              # If the result is not an array, add it directly
              results << @current
            end
          rescue
            # If navigation fails for this element, skip it (common for recursive searches)
          ensure
            # Restore our state to continue with next element
            @current = saved_state
          end
        end

        # Set current to the flattened results
        @current = JSON::Any.new(results)
      else
        raise WrongTypeError.new("", "", "Array", get_type_name)
      end
    end

    # Evaluate filter expression AST directly against a `JSON::Any` item without
    # allocating a sub-navigator per array element.
    private def evaluate_filter_ast(item : JSON::Any, expr : FilterExpression, params : Indexable(ParamValue)) : Bool
      case expr
      when PathExpression
        val = resolve_filter_path(item, expr, params)
        !val.nil? && !val.raw.nil?
      when ComparisonExpression
        left_val = evaluate_expression_value(item, expr.left, params)
        right_val = evaluate_expression_value(item, expr.right, params)
        compare_values(left_val, expr.operator, right_val)
      when LogicalExpression
        case expr.operator
        when "&&"
          return false unless evaluate_filter_ast(item, expr.left, params)
          if right = expr.right
            evaluate_filter_ast(item, right, params)
          else
            true
          end
        when "||"
          return true if evaluate_filter_ast(item, expr.left, params)
          if right = expr.right
            evaluate_filter_ast(item, right, params)
          else
            false
          end
        when "!"
          !evaluate_filter_ast(item, expr.left, params)
        else
          false
        end
      when LiteralExpression
        case expr.value
        when Nil, false
          false
        else
          true
        end
      when ParamExpression
        case params[expr.slot]
        when Nil, false
          false
        else
          true
        end
      when FunctionExpression
        evaluate_function(item, expr.name, expr.arguments, params)
      else
        false
      end
    end

    # Fast path for resolving a `PathExpression` on `item`:
    # single-key (`@.age`) and simple multi-key/index paths avoid sub-navigators
    # and exception handling entirely.
    private def resolve_filter_path(item : JSON::Any, expr : PathExpression, params : Indexable(ParamValue)) : JSON::Any?
      if key = expr.single_key
        raw = item.raw
        return raw.is_a?(Hash) ? raw[key]? : nil
      end

      segs = expr.path_segments
      cur = item
      i = 0
      n = segs.size
      while i < n
        seg = segs.unsafe_fetch(i)
        case seg
        when KeySegment
          raw = cur.raw
          return nil unless raw.is_a?(Hash)
          nxt = raw[seg.key]?
          return nil unless nxt
          cur = nxt
        when ParamKeySegment
          raw = cur.raw
          return nil unless raw.is_a?(Hash)
          key = params[seg.slot].as?(String) || return nil
          nxt = raw[key]?
          return nil unless nxt
          cur = nxt
        when IndexSegment
          raw = cur.raw
          return nil unless raw.is_a?(Array)
          idx = seg.index < 0 ? raw.size + seg.index : seg.index
          return nil if idx < 0 || idx >= raw.size
          cur = raw.unsafe_fetch(idx)
        when ParamIndexSegment
          raw = cur.raw
          return nil unless raw.is_a?(Array)
          pidx = Plan.extract_index_param(params, seg.slot)
          idx = pidx < 0 ? raw.size + pidx : pidx
          return nil if idx < 0 || idx >= raw.size
          cur = raw.unsafe_fetch(idx)
        else
          # Complex segment (wildcard, slice, recursive, nested filter)
          saved = @current
          begin
            @current = cur
            navigate(Plan.from_segments(segs[i..-1]), params)
            return @current
          rescue
            return nil
          ensure
            @current = saved
          end
        end
        i &+= 1
      end
      cur
    end

    # Extract the actual value from an expression for comparison
    private def evaluate_expression_value(item : JSON::Any, expr : FilterExpression, params : Indexable(ParamValue)) : JSON::Any?
      case expr
      when PathExpression
        resolve_filter_path(item, expr, params)
      when LiteralExpression
        param_to_json(expr.value)
      when ParamExpression
        param_to_json(params[expr.slot])
      else
        JSON::Any.new(nil)
      end
    end

    @[AlwaysInline]
    private def param_to_json(val : ParamValue) : JSON::Any
      case val
      when String  then JSON::Any.new(val)
      when Int32   then JSON::Any.new(val.to_i64)
      when Int64   then JSON::Any.new(val)
      when Float64 then JSON::Any.new(val)
      when Bool    then JSON::Any.new(val)
      when Nil     then JSON::Any.new(nil)
      else              JSON::Any.new(nil)
      end
    end

    # Compare two JSON::Any values using the specified operator
    private def compare_values(left : JSON::Any?, operator : String, right : JSON::Any?) : Bool
      return false if left.nil? || right.nil?

      case operator
      when "=="
        values_equal?(left, right)
      when "!="
        !values_equal?(left, right)
      when "<", ">", "<=", ">="
        compare_numbers(left, operator, right)
      else
        false
      end
    end

    # Check if two JSON::Any values are equal
    private def values_equal?(left : JSON::Any, right : JSON::Any) : Bool
      # Handle different type comparisons
      case {left.raw, right.raw}
      when {String, String}
        left.as_s == right.as_s
      when {Int64, Int64}
        left.as_i64 == right.as_i64
      when {Float64, Float64}
        left.as_f == right.as_f
      when {Bool, Bool}
        left.as_bool == right.as_bool
      when {Nil, Nil}
        true
      when {Int64, Float64}
        left.as_i64.to_f64 == right.as_f
      when {Float64, Int64}
        left.as_f == right.as_i64.to_f64
      when {String, Int64}
        left.as_s == right.as_i64.to_s
      when {Int64, String}
        left.as_i64.to_s == right.as_s
      else
        false
      end
    end

    # Compare numbers using numeric operators
    private def compare_numbers(left : JSON::Any, operator : String, right : JSON::Any) : Bool
      left_num = extract_number(left)
      right_num = extract_number(right)

      return false if left_num.nil? || right_num.nil?

      case operator
      when "<"
        left_num < right_num
      when ">"
        left_num > right_num
      when "<="
        left_num <= right_num
      when ">="
        left_num >= right_num
      else
        false
      end
    end

    # Extract numeric value from JSON::Any
    private def extract_number(value : JSON::Any) : Float64?
      case value.raw
      when Int64
        value.as_i64.to_f64
      when Float64
        value.as_f
      when String
        # Try to parse string as number
        begin
          value.as_s.to_f64
        rescue
          nil
        end
      else
        nil
      end
    end

    # Evaluate built-in filter functions
    private def evaluate_function(item : JSON::Any, name : String, arguments : Array(FilterExpression), params : Indexable(ParamValue)) : Bool
      return false if arguments.empty?
      path_expr = arguments.first
      return false unless path_expr.is_a?(PathExpression)

      case name
      when "exists"
        val = resolve_filter_path(item, path_expr, params)
        !val.nil? && !val.raw.nil?
      when "length"
        val = resolve_filter_path(item, path_expr, params)
        return false unless val
        case raw = val.raw
        when Array  then raw.size > 0
        when String then raw.size > 0
        else             false
        end
      when "type"
        !resolve_filter_path(item, path_expr, params).nil?
      when "empty"
        val = resolve_filter_path(item, path_expr, params)
        return true unless val
        case raw = val.raw
        when Array  then raw.empty?
        when String then raw.empty?
        when Hash   then raw.empty?
        else             false
        end
      else
        false # Unknown function
      end
    end

    def handle_multi_select(fields : Array(MultiSelectSegment::Field)) : Bool
      case @current.raw
      when Hash
        # Create new hash with selected fields
        result = {} of String => JSON::Any
        original = @current.as_h

        fields.each do |field|
          if field.source_path.nil?
            # Simple key selection - use output_key as the source key
            if original.has_key?(field.output_key)
              result[field.output_key] = original[field.output_key]
            end
            # If key doesn't exist, silently skip (like jq)
          else
            # Path-based selection - navigate using source path
            saved_state = save_state
            begin
              @current = JSON::Any.new(original)
              navigate(field.source_path.not_nil!)
              result[field.output_key] = @current
            rescue
              # If navigation fails, skip this field (like jq)
            ensure
              restore_state(saved_state)
            end
          end
        end

        @current = JSON::Any.new(result)
        true
      when Array
        # Apply selection to each array element
        array = @current.as_a
        results = array.map do |element|
          # Create a sub-navigator for this array element
          sub_nav = JsonNavigator.new(element)
          sub_nav.handle_multi_select(fields)
          sub_nav.current_value
        end
        @current = JSON::Any.new(results)
        true
      else
        raise WrongTypeError.new("", "", "Object or Array", get_type_name)
      end
    end
  end
end
