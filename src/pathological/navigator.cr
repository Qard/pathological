module Pathological
  # Abstract base class for navigating data structures using path expressions
  #
  # Implementors must provide handler methods for each type of navigation operation.
  # The navigator handles parsing the path and calling the appropriate handlers
  # for each segment, allowing the implementor to focus on the data access logic.
  #
  # This is a pure navigation helper - it only helps locate positions within
  # data structures. The implementor is responsible for all data access and
  # type management.
  abstract class Navigator
    # Optional path cache for repeated string navigations.
    property path_cache : PathCache?

    # Navigate using the given path expression
    #
    # @param path [String] The path expression (e.g., "user.profile.name", "users[0].email")
    # @raises [PathNotFoundError] When a path segment cannot be found
    # @raises [WrongTypeError] When a path segment is the wrong type
    # @raises [InvalidPathError] When the path expression is malformed
    def navigate(path : String) : Nil
      segments = (cache = @path_cache) ? cache.parse(path) : PathParser.parse(path)
      navigate(segments)
    end

    # Navigate using a zero-allocation `DottedPath`
    def navigate(path : DottedPath) : Nil
      i = 0
      n = path.size
      while i < n
        unless handle_key_access_bytes(path.segment_bytes(i))
          failed = path.prefix_string(i + 1)
          raise PathNotFoundError.new(failed, failed)
        end
        i &+= 1
      end
    end

    # Navigate using a zero-allocation `EncodedPath` (KEY_ONLY binary IR)
    def navigate(path : EncodedPath) : Nil
      i = 0
      n = path.size
      while i < n
        unless handle_key_access_bytes(path.segment_bytes(i))
          failed = path.segment_string(i)
          raise PathNotFoundError.new(failed, failed)
        end
        i &+= 1
      end
    end

    # Navigate using a pre-compiled `Plan` and optional runtime parameter values
    # without re-parsing or rewriting the AST.
    def navigate(plan : Plan, params : Indexable(ParamValue) = EMPTY_PARAMS) : Nil
      plan.validate_params!(params)
      if !plan.has_params?
        navigate(plan.segments)
        return
      end

      segments = plan.segments
      size = segments.size
      index = 0
      while index < size
        segment = segments.unsafe_fetch(index)

        success = case segment
                  when KeySegment
                    handle_key_access(segment.key)
                  when ParamKeySegment
                    val = params[segment.slot]
                    unless val.is_a?(String)
                      raise InvalidPathError.new(plan.to_s, nil, "Parameter $#{segment.slot} for key segment must be a String, got #{val.class}")
                    end
                    handle_key_access(val)
                  when IndexSegment
                    handle_index_access(segment.index)
                  when ParamIndexSegment
                    handle_index_access(Plan.extract_index_param(params, segment.slot))
                  when WildcardSegment
                    handle_wildcard_access
                    if index < size - 1
                      remaining_plan = Plan.from_segments(segments[(index + 1)..-1])
                      handle_wildcard_chaining(remaining_plan.bind(params))
                      return
                    else
                      true
                    end
                  when SliceSegment
                    handle_slice_access(segment.start_index, segment.end_index)
                  when RecursiveSegment
                    handle_recursive_access(segment.key)
                    if index < size - 1
                      remaining_plan = Plan.from_segments(segments[(index + 1)..-1])
                      handle_recursive_chaining(remaining_plan.bind(params))
                      return
                    else
                      true
                    end
                  when FilterSegment
                    handle_filter_access_with_params(segment.filter_expression, params)
                  when MultiSelectSegment
                    bound_fields = segment.fields.map do |f|
                      if src = f.source_path
                        MultiSelectSegment::Field.new(f.output_key, Plan.from_segments(src).bind(params))
                      else
                        f
                      end
                    end
                    handle_multi_select(bound_fields)
                  else
                    raise "Unknown segment type: #{segment.class}"
                  end

        unless success
          failed_path = PathSegment.format_path(segments, index)
          raise PathNotFoundError.new(failed_path, failed_path)
        end

        index &+= 1
      end
    end

    # Parameterized filter hook. Subclasses (like `JsonNavigator`) may override to
    # evaluate `ParamExpression` directly without rewriting the filter AST.
    protected def handle_filter_access_with_params(
      filter_expression : FilterExpression,
      params : Indexable(ParamValue),
    ) : Bool
      bound = Plan.from_segments([FilterSegment.new(filter_expression)] of PathSegment).bind(params)
      handle_filter_access(bound.unsafe_fetch(0).as(FilterSegment).filter_expression)
    end

    # Navigate using pre-parsed path segments
    #
    # @param segments [Array(PathSegment)] The parsed path segments
    def navigate(segments : Array(PathSegment)) : Nil
      size = segments.size
      index = 0
      while index < size
        segment = segments.unsafe_fetch(index)

        success = case segment
                  when KeySegment
                    handle_key_access(segment.key)
                  when IndexSegment
                    handle_index_access(segment.index)
                  when WildcardSegment
                    handle_wildcard_access
                    # If there are remaining segments after wildcard, apply them to each element
                    if index < size - 1
                      remaining_segments = segments[(index + 1)..-1]
                      handle_wildcard_chaining(remaining_segments)
                      return # Early return since chaining handles the rest
                    else
                      true
                    end
                  when SliceSegment
                    handle_slice_access(segment.start_index, segment.end_index)
                  when RecursiveSegment
                    handle_recursive_access(segment.key)
                    # If there are remaining segments after recursive, apply them to each collected element
                    if index < size - 1
                      remaining_segments = segments[(index + 1)..-1]
                      handle_recursive_chaining(remaining_segments)
                      return # Early return since chaining handles the rest
                    else
                      true
                    end
                  when FilterSegment
                    handle_filter_access(segment.filter_expression)
                  when MultiSelectSegment
                    handle_multi_select(segment.fields)
                  else
                    raise "Unknown segment type: #{segment.class}"
                  end

        unless success
          failed_path = PathSegment.format_path(segments, index)
          raise PathNotFoundError.new(failed_path, failed_path)
        end

        index &+= 1
      end
    end

    # Check if an `EncodedPath` exists without allocating segments
    def path_exists?(path : EncodedPath) : Bool
      saved_state = save_state
      begin
        i = 0
        n = path.size
        while i < n
          unless handle_key_access_bytes(path.segment_bytes(i))
            restore_state(saved_state)
            return false
          end
          i &+= 1
        end
        result = current_position_exists?
        restore_state(saved_state)
        result
      rescue
        restore_state(saved_state)
        false
      end
    end

    # Check if a `DottedPath` exists without allocating segments
    def path_exists?(path : DottedPath) : Bool
      saved_state = save_state
      begin
        i = 0
        n = path.size
        while i < n
          unless handle_key_access_bytes(path.segment_bytes(i))
            restore_state(saved_state)
            return false
          end
          i &+= 1
        end
        result = current_position_exists?
        restore_state(saved_state)
        result
      rescue
        restore_state(saved_state)
        false
      end
    end

    # Check if a path exists
    #
    # @param path [String] The path expression to check
    # @return [Bool] True if the path exists, false otherwise
    def path_exists?(path : String) : Bool
      segments = PathParser.parse(path)
      path_exists?(segments)
    end

    # Check if a path exists using pre-parsed segments
    #
    # @param segments [Array(PathSegment)] The parsed path segments
    # @return [Bool] True if the path exists, false otherwise
    def path_exists?(segments : Array(PathSegment)) : Bool
      # Save current state
      saved_state = save_state

      begin
        segments.each do |segment|
          success = case segment
                    when KeySegment
                      handle_key_access(segment.key)
                    when IndexSegment
                      handle_index_access(segment.index)
                    when WildcardSegment
                      handle_wildcard_access
                    when SliceSegment
                      handle_slice_access(segment.start_index, segment.end_index)
                    when RecursiveSegment
                      handle_recursive_access(segment.key)
                    when FilterSegment
                      handle_filter_access(segment.filter_expression)
                    when MultiSelectSegment
                      handle_multi_select(segment.fields)
                    else
                      false
                    end

          unless success
            restore_state(saved_state)
            return false
          end
        end

        result = current_position_exists?
        restore_state(saved_state)
        result
      rescue
        restore_state(saved_state)
        false
      end
    end

    # Get the type information at a specific path
    #
    # @param path [String] The path expression
    # @return [String] A string describing the type at that path
    def path_type(path : String) : String
      segments = PathParser.parse(path)
      path_type(segments)
    end

    # Get the type information using pre-parsed segments
    #
    # @param segments [Array(PathSegment)] The parsed path segments
    # @return [String] A string describing the type at that path
    def path_type(segments : Array(PathSegment)) : String
      # Save current state
      saved_state = save_state

      begin
        navigate(segments)
        result = get_type_name
        restore_state(saved_state)
        result
      rescue ex
        restore_state(saved_state)
        raise ex
      end
    end

    # Create a path by ensuring all intermediate segments exist
    # This is similar to `mkdir -p` for file systems
    #
    # @param path [String] The path to create
    # @param create_arrays [Bool] Whether to create arrays for numeric indices
    def ensure_path(path : String, create_arrays : Bool = false) : Nil
      segments = PathParser.parse(path)
      ensure_path(segments, create_arrays)
    end

    # Create a path using pre-parsed segments
    #
    # @param segments [Array(PathSegment)] The parsed path segments
    # @param create_arrays [Bool] Whether to create arrays for numeric indices
    def ensure_path(segments : Array(PathSegment), create_arrays : Bool = false) : Nil
      saved_state = save_state
      begin
        segments.each do |segment|
          case segment
          when KeySegment
            ensure_key_exists(segment.key, create_arrays)
          when IndexSegment
            ensure_index_exists(segment.index, create_arrays)
          else
            raise "Cannot create path with segment type: #{segment.class}"
          end
        end
      ensure
        restore_state(saved_state)
      end
    end

    # Handle wildcard chaining - apply remaining segments to each element
    # This is a protected method that subclasses can override if needed
    protected def handle_wildcard_chaining(remaining_segments : Array(PathSegment)) : Nil
      # This default implementation assumes the current position contains an array-like collection
      # Subclasses should override this if they need different behavior
      raise "Wildcard chaining not implemented - subclass must override handle_wildcard_chaining"
    end

    # Handle recursive chaining - apply remaining segments to each recursively collected element
    # This is a protected method that subclasses can override if needed
    protected def handle_recursive_chaining(remaining_segments : Array(PathSegment)) : Nil
      # This default implementation assumes the current position contains an array-like collection
      # Subclasses should override this if they need different behavior
      raise "Recursive chaining not implemented - subclass must override handle_recursive_chaining"
    end

    # Abstract methods that implementors must provide

    # Optional zero-allocation hook for `DottedPath` / `EncodedPath` navigation on
    # byte-keyed stores (e.g. flat maps). Defaults to allocating a UTF-8 `String`
    # and calling `handle_key_access`.
    def handle_key_access_bytes(key : Bytes) : Bool
      handle_key_access(String.new(key))
    end

    # Handle accessing a key in a hash-like structure
    #
    # @param key [String] The key to access
    # @return [Bool] True if successful, false otherwise
    # @raises [PathNotFoundError] If the key doesn't exist
    # @raises [WrongTypeError] If current position is not a hash-like structure
    abstract def handle_key_access(key : String) : Bool

    # Handle accessing an index in an array-like structure
    #
    # @param index [Int32] The index to access
    # @return [Bool] True if successful, false otherwise
    # @raises [IndexOutOfBoundsError] If the index is out of bounds
    # @raises [WrongTypeError] If current position is not an array-like structure
    abstract def handle_index_access(index : Int32) : Bool

    # Handle wildcard access (selects all elements)
    #
    # @return [Bool] True if successful, false otherwise
    # @raises [WrongTypeError] If current position is not iterable
    abstract def handle_wildcard_access : Bool

    # Handle slice access (selects a subset of elements)
    #
    # @param start_index [Int32?] The start index (nil for beginning)
    # @param end_index [Int32?] The end index (nil for end)
    # @return [Bool] True if successful, false otherwise
    # @raises [WrongTypeError] If current position is not an array-like structure
    abstract def handle_slice_access(start_index : Int32?, end_index : Int32?) : Bool

    # Handle recursive descent (searches for keys at any depth)
    #
    # @param key [String?] The key to search for (nil for all values)
    # @return [Bool] True if successful, false otherwise
    abstract def handle_recursive_access(key : String?) : Bool

    # Handle filtered access (selects elements matching a condition)
    #
    # @param filter_expression [FilterExpression] The parsed filter expression AST
    # @return [Bool] True if successful, false otherwise
    # @raises [WrongTypeError] If current position is not iterable
    abstract def handle_filter_access(filter_expression : FilterExpression) : Bool

    # Handle multi-field selection (constructs new object from selected fields)
    #
    # @param fields [Array(MultiSelectSegment::Field)] The fields to select
    # @return [Bool] True if successful, false otherwise
    # @raises [WrongTypeError] If current position is not compatible with selection
    abstract def handle_multi_select(fields : Array(MultiSelectSegment::Field)) : Bool

    # Ensure a key exists in a hash-like structure (for path creation)
    #
    # @param key [String] The key to ensure exists
    # @param create_arrays [Bool] Whether to create arrays for numeric-looking keys
    # @return [Bool] True if successful, false otherwise
    abstract def ensure_key_exists(key : String, create_arrays : Bool) : Bool

    # Ensure an index exists in an array-like structure (for path creation)
    #
    # @param index [Int32] The index to ensure exists
    # @param create_arrays [Bool] Whether to create arrays
    # @return [Bool] True if successful, false otherwise
    abstract def ensure_index_exists(index : Int32, create_arrays : Bool) : Bool

    # Check if the current position exists
    #
    # @return [Bool] True if the current position exists
    abstract def current_position_exists? : Bool

    # Get a human-readable type name for the current position
    #
    # @return [String] The type name
    abstract def get_type_name : String

    # Save the current navigator state (for path_exists? and path_type)
    # Implementors should return their current internal state
    abstract def save_state

    # Restore the navigator state from a saved state
    # Implementors should restore their internal state from the saved value
    abstract def restore_state(state)
  end
end
