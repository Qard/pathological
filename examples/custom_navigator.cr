require "../src/pathological"

# This example shows how to create a custom navigator for your own data structures

# Example custom data structure
struct User
  property name : String
  property age : Int32
  property profile : Profile?

  def initialize(@name : String, @age : Int32, @profile : Profile? = nil)
  end
end

struct Profile
  property bio : String
  property settings : Hash(String, CustomValue)

  def initialize(@bio : String, @settings : Hash(String, CustomValue) = {} of String => CustomValue)
  end
end

# Union type for our custom data structures
alias CustomValue = User | Profile | String | Int32 | Array(CustomValue) | Hash(String, CustomValue)

# Custom navigator implementation
class CustomNavigator < Pathological::Navigator
  # The current position in the data structure
  @current : CustomValue

  def initialize(@root : CustomValue)
    @current = @root
  end

  # Reset to root position
  def reset
    @current = @root
  end

  # Get the current value
  def current_value : CustomValue
    @current
  end

  def handle_key_access(key : String) : Bool
    case @current
    when User
      case key
      when "name"
        @current = @current.as(User).name.as(CustomValue)
        true
      when "age"
        @current = @current.as(User).age.as(CustomValue)
        true
      when "profile"
        profile = @current.as(User).profile
        if profile
          @current = profile.as(CustomValue)
          true
        else
          false
        end
      else
        false
      end
    when Profile
      case key
      when "bio"
        @current = @current.as(Profile).bio.as(CustomValue)
        true
      when "settings"
        @current = @current.as(Profile).settings.as(CustomValue)
        true
      else
        false
      end
    when Hash(String, CustomValue)
      hash = @current.as(Hash(String, CustomValue))
      if hash.has_key?(key)
        @current = hash[key]
        true
      else
        false
      end
    else
      raise Pathological::WrongTypeError.new("", "", "Object with keys", get_type_name)
    end
  end

  def handle_index_access(index : Int32) : Bool
    case @current
    when Array(CustomValue)
      array = @current.as(Array(CustomValue))
      actual_index = index < 0 ? array.size + index : index
      if actual_index < 0 || actual_index >= array.size
        false
      else
        @current = array[actual_index]
        true
      end
    else
      raise Pathological::WrongTypeError.new("", "", "Array", get_type_name)
    end
  end

  def handle_wildcard_access : Bool
    case @current
    when Array(CustomValue), Hash(String, CustomValue)
      true
    else
      raise Pathological::WrongTypeError.new("", "", "Array or Hash", get_type_name)
    end
  end

  def handle_slice_access(start_index : Int32?, end_index : Int32?) : Bool
    case @current
    when Array(CustomValue)
      array = @current.as(Array(CustomValue))
      size = array.size
      start_idx = start_index || 0
      start_idx = start_idx < 0 ? size + start_idx : start_idx
      start_idx = Math.max(0, start_idx)

      end_idx = end_index || size
      end_idx = end_idx < 0 ? size + end_idx : end_idx
      end_idx = Math.min(size, end_idx)

      if start_idx >= end_idx
        @current = [] of CustomValue
      else
        @current = array[start_idx...end_idx].as(CustomValue)
      end
      true
    else
      raise Pathological::WrongTypeError.new("", "", "Array", get_type_name)
    end
  end

  def handle_recursive_access(key : String?) : Bool
    # Simplified recursive implementation
    @current = [] of CustomValue
    true
  end

  def handle_filter_access(filter_expression : Pathological::FilterExpression) : Bool
    # Simplified filter implementation - in a real implementation,
    # you would create sub-navigators and evaluate the filter AST
    case @current
    when Array(CustomValue)
      # For demonstration, just return the array as-is
      # A real implementation would filter based on the expression
      true
    else
      raise Pathological::WrongTypeError.new("", "", "Array", get_type_name)
    end
  end

  def handle_multi_select(fields : Array(Pathological::MultiSelectSegment::Field)) : Bool
    # Simplified multi-select implementation - in a real implementation,
    # you would construct a new object/hash from the selected fields
    case @current
    when Hash(String, CustomValue), User, Profile
      # For demonstration, just return success
      # A real implementation would select the specified fields
      true
    when Array(CustomValue)
      # Apply to each element in the array
      true
    else
      raise Pathological::WrongTypeError.new("", "", "Object or Array", get_type_name)
    end
  end

  def ensure_key_exists(key : String, create_arrays : Bool) : Bool
    case @current
    when Hash(String, CustomValue)
      hash = @current.as(Hash(String, CustomValue))
      unless hash.has_key?(key)
        hash[key] = {} of String => CustomValue
      end
      @current = hash[key]
      true
    else
      raise Pathological::WrongTypeError.new("", "", "Hash", get_type_name)
    end
  end

  def ensure_index_exists(index : Int32, create_arrays : Bool) : Bool
    case @current
    when Array(CustomValue)
      array = @current.as(Array(CustomValue))
      while array.size <= index
        array << ({} of String => CustomValue).as(CustomValue)
      end
      @current = array[index]
      true
    else
      raise Pathological::WrongTypeError.new("", "", "Array", get_type_name)
    end
  end

  def current_position_exists? : Bool
    true
  end

  def get_type_name : String
    case @current
    when User
      "User"
    when Profile
      "Profile"
    when String
      "String"
    when Int32
      "Int32"
    when Array(CustomValue)
      "Array"
    when Hash(String, CustomValue)
      "Hash"
    else
      "Unknown"
    end
  end

  def save_state
    @current
  end

  def restore_state(state)
    @current = state.as(CustomValue)
  end
end

# Usage example
puts "=== Custom Navigator Example ==="
puts

# Create sample data
profile = Profile.new(
  "Software developer who loves Crystal",
  {"theme" => "dark".as(CustomValue), "notifications" => "enabled".as(CustomValue)},
)
user = User.new("Alice Johnson", 28, profile)

# Create navigator
navigator = CustomNavigator.new(user.as(CustomValue))

puts "1. Basic property access:"
navigator.navigate("name")
puts "Name: #{navigator.current_value}"

navigator.reset
navigator.navigate("age")
puts "Age: #{navigator.current_value}"
puts

puts "2. Nested property access:"
navigator.reset
navigator.navigate("profile.bio")
puts "Bio: #{navigator.current_value}"

navigator.reset
navigator.navigate("profile.settings.theme")
puts "Theme: #{navigator.current_value}"
puts

puts "3. Path existence checks:"
navigator.reset
puts "Has name? #{navigator.path_exists?("name")}"

navigator.reset
puts "Has email? #{navigator.path_exists?("email")}"

navigator.reset
puts "Has profile? #{navigator.path_exists?("profile")}"

navigator.reset
puts "Has profile bio? #{navigator.path_exists?("profile.bio")}"
puts

puts "4. Type information:"
navigator.reset
puts "Type of user: #{navigator.get_type_name}"

navigator.navigate("name")
puts "Type of name: #{navigator.get_type_name}"

navigator.reset
navigator.navigate("profile")
puts "Type of profile: #{navigator.get_type_name}"

navigator.navigate("settings")
puts "Type of settings: #{navigator.get_type_name}"
puts

puts "6. Error handling:"
begin
  navigator.reset
  navigator.navigate("profile.email")
rescue ex : Pathological::PathNotFoundError
  puts "PathNotFoundError: #{ex.message}"
rescue
  puts "Navigation failed - email doesn't exist"
end

begin
  navigator.reset
  navigator.navigate("name")
  navigator.handle_index_access(0) # Trying to index a string
rescue ex : Pathological::WrongTypeError
  puts "WrongTypeError: #{ex.message}"
end

puts
puts "=== Custom Navigator Example Complete ==="
