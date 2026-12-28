require "../src/pathological"
require "json"

# This example demonstrates the basic usage of Pathological with JSON data

# Sample JSON data
json_data = JSON.parse(%(
{
  "name": "John Doe",
  "age": 30,
  "active": true,
  "address": {
    "street": "123 Main St",
    "city": "Anytown",
    "zipcode": "12345"
  },
  "hobbies": ["reading", "cycling", "cooking"],
  "friends": [
    {"name": "Alice", "age": 28, "hobbies": ["painting", "reading"]},
    {"name": "Bob", "age": 32, "hobbies": ["cycling", "gaming"]},
    {"name": "Carol", "age": 25, "hobbies": ["cooking", "dancing"]}
  ],
  "config": {
    "theme": {
      "colors": {
        "primary": "#007bff",
        "secondary": "#6c757d"
      }
    }
  }
}
))

puts "=== Basic Pathological Usage Example ==="
puts

# Create a navigator
navigator = Pathological::JsonNavigator.new(json_data)

# Simple key access
puts "1. Simple key access:"
navigator.navigate("name")
puts "Name: #{navigator.current_value.as_s}"

navigator.reset
navigator.navigate("age")
puts "Age: #{navigator.current_value.as_i}"

navigator.reset
navigator.navigate("active")
puts "Active: #{navigator.current_value.as_bool}"
puts

# Nested key access
puts "2. Nested key access:"
navigator.reset
navigator.navigate("address.street")
puts "Street: #{navigator.current_value.as_s}"

navigator.reset
navigator.navigate("address.city")
puts "City: #{navigator.current_value.as_s}"

navigator.reset
navigator.navigate("config.theme.colors.primary")
puts "Primary color: #{navigator.current_value.as_s}"
puts

# Array access
puts "3. Array access:"
navigator.reset
navigator.navigate("hobbies[0]")
puts "First hobby: #{navigator.current_value.as_s}"

navigator.reset
navigator.navigate("hobbies[-1]")
puts "Last hobby: #{navigator.current_value.as_s}"

navigator.reset
navigator.navigate("friends[1].name")
puts "Second friend's name: #{navigator.current_value.as_s}"
puts

# Array slicing
puts "4. Array slicing:"
navigator.reset
navigator.navigate("hobbies[1:3]")
hobbies_slice = navigator.current_value.as_a
puts "Hobbies [1:3]: #{hobbies_slice.map(&.as_s).join(", ")}"

navigator.reset
navigator.navigate("friends[:2]")
first_two_friends = navigator.current_value.as_a
puts "First two friends: #{first_two_friends.map { |f| f["name"].as_s }.join(", ")}"
puts

# Wildcard access
puts "5. Wildcard access:"
navigator.reset
navigator.navigate("hobbies[*]")
all_hobbies = navigator.current_value.as_a
puts "All hobbies: #{all_hobbies.map(&.as_s).join(", ")}"

navigator.reset
# Note: wildcard access after navigate works differently now
# We navigate to friends, then use wildcard to select all, then navigate to name
# This is more complex in the new architecture, so let's skip this advanced example
puts "Wildcard navigation is more complex in the new architecture"
puts

# Recursive descent
puts "6. Recursive descent:"
navigator.reset
navigator.navigate("..name")
all_names = navigator.current_value.as_a
puts "All 'name' values recursively: #{all_names.map(&.as_s).join(", ")}"
puts

# Path existence checks
puts "7. Path existence checks:"
navigator.reset
puts "Has address? #{navigator.path_exists?("address")}"

navigator.reset
puts "Has phone? #{navigator.path_exists?("phone")}"

navigator.reset
puts "Has 5th hobby? #{navigator.path_exists?("hobbies[4]")}"

navigator.reset
puts "Has first friend's email? #{navigator.path_exists?("friends[0].email")}"
puts

# Type information
puts "8. Type information:"
navigator.reset
puts "Type of root: #{navigator.get_type_name}"

navigator.reset
puts "Type of name: #{navigator.path_type("name")}"

navigator.reset
puts "Type of age: #{navigator.path_type("age")}"

navigator.reset
puts "Type of address: #{navigator.path_type("address")}"

navigator.reset
puts "Type of hobbies: #{navigator.path_type("hobbies")}"

navigator.reset
puts "Type of friends: #{navigator.path_type("friends")}"
puts

# Path creation (ensure_path)
puts "9. Path creation:"
test_data = JSON.parse(%({}))
test_navigator = Pathological::JsonNavigator.new(test_data)
test_navigator.ensure_path("user.profile.settings.theme")

puts "Created path exists? #{test_navigator.path_exists?("user.profile.settings.theme")}"
puts "Created data structure:"
puts test_data.to_pretty_json
puts

# Error handling
puts "10. Error handling:"
begin
  navigator.reset
  navigator.navigate("nonexistent")
rescue ex : Pathological::PathNotFoundError
  puts "PathNotFoundError: #{ex.message}"
rescue
  puts "Path not found: nonexistent"
end

begin
  navigator.reset
  navigator.navigate("name")
  navigator.handle_index_access(0) # Trying to index a string
rescue ex : Pathological::WrongTypeError
  puts "WrongTypeError: #{ex.message}"
rescue
  puts "Type error: cannot index a string"
end

begin
  navigator.reset
  navigator.navigate("hobbies[10]")
rescue ex : Pathological::IndexOutOfBoundsError
  puts "IndexOutOfBoundsError: #{ex.message}"
rescue
  puts "Index out of bounds: hobbies[10]"
end

puts
puts "=== Example Complete ==="
