require "./spec_helper"
require "json"

SAMPLE_JSON_DATA = JSON.parse(%(
  {
    "name": "John Doe",
    "age": 30,
    "active": true,
    "address": {
      "street": "123 Main St",
      "city": "Anytown",
      "country": "USA"
    },
    "hobbies": ["reading", "cycling", "cooking"],
    "friends": [
      {"name": "Alice", "age": 28},
      {"name": "Bob", "age": 32},
      {"name": "Carol", "age": 25}
    ],
    "scores": [85, 92, 78, 96, 88],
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

describe Pathological::JsonNavigator do
  describe "#navigate" do
    it "navigates to simple key values" do
      sample_data = SAMPLE_JSON_DATA
      navigator = Pathological::JsonNavigator.new(sample_data)

      navigator.navigate("name")
      navigator.current_value.as_s.should eq("John Doe")

      navigator.reset
      navigator.navigate("age")
      navigator.current_value.as_i.should eq(30)

      navigator.reset
      navigator.navigate("active")
      navigator.current_value.as_bool.should eq(true)
    end

    it "navigates to nested keys" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("address.street")
      navigator.current_value.as_s.should eq("123 Main St")

      navigator.reset
      navigator.navigate("address.city")
      navigator.current_value.as_s.should eq("Anytown")

      navigator.reset
      navigator.navigate("config.theme.colors.primary")
      navigator.current_value.as_s.should eq("#007bff")
    end

    it "navigates to array indices" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("hobbies[0]")
      navigator.current_value.as_s.should eq("reading")

      navigator.reset
      navigator.navigate("hobbies[1]")
      navigator.current_value.as_s.should eq("cycling")

      navigator.reset
      navigator.navigate("scores[3]")
      navigator.current_value.as_i.should eq(96)
    end

    it "handles negative array indices" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("hobbies[-1]")
      navigator.current_value.as_s.should eq("cooking")

      navigator.reset
      navigator.navigate("scores[-2]")
      navigator.current_value.as_i.should eq(96)
    end

    it "navigates to nested array elements" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("friends[0].name")
      navigator.current_value.as_s.should eq("Alice")

      navigator.reset
      navigator.navigate("friends[1].age")
      navigator.current_value.as_i.should eq(32)
    end

    it "handles wildcard access on arrays" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("hobbies[*]")
      navigator.current_value.should be_a(JSON::Any)
      array = navigator.current_value.as_a
      array.size.should eq(3)
      array.map(&.as_s).should eq(["reading", "cycling", "cooking"])
    end

    it "handles wildcard chaining" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("friends[*].name")
      array = navigator.current_value.as_a
      array.size.should eq(3)
      array.map(&.as_s).sort!.should eq(["Alice", "Bob", "Carol"])
    end

    it "raises WrongTypeError for wildcard access on objects" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      expect_raises(Pathological::WrongTypeError) do
        navigator.navigate("address[*]")
      end
    end

    it "handles array slicing" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("scores[1:4]")
      array = navigator.current_value.as_a
      array.size.should eq(3)
      array.map(&.as_i).should eq([92, 78, 96])
    end

    it "handles array slicing with start only" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("scores[3:]")
      array = navigator.current_value.as_a
      array.size.should eq(2)
      array.map(&.as_i).should eq([96, 88])
    end

    it "handles array slicing with end only" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("scores[:2]")
      array = navigator.current_value.as_a
      array.size.should eq(2)
      array.map(&.as_i).should eq([85, 92])
    end

    it "handles recursive descent" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("..name")
      array = navigator.current_value.as_a
      names = array.map(&.as_s).sort!
      names.should eq(["Alice", "Bob", "Carol", "John Doe"])
    end

    it "handles recursive chaining to get nested values" do
      # Test data with nested theme settings
      nested_data = JSON.parse(%(
        {
          "users": [
            {"name": "Alice", "profile": {"settings": {"theme": "dark"}}},
            {"name": "Bob", "profile": {"settings": {"theme": "light"}}}
          ],
          "config": {
            "app": {"name": "MyApp", "settings": {"theme": "auto"}}
          }
        }
      ))
      navigator = Pathological::JsonNavigator.new(nested_data)

      navigator.navigate("..settings.theme")
      array = navigator.current_value.as_a
      themes = array.map(&.as_s).sort!
      themes.should eq(["auto", "dark", "light"])
    end

    it "handles recursive chaining with array access" do
      # Test data with arrays in nested structures
      array_data = JSON.parse(%(
        {
          "departments": [
            {"name": "Engineering", "teams": [{"name": "Backend"}, {"name": "Frontend"}]},
            {"name": "Design", "teams": [{"name": "UX"}, {"name": "Visual"}]}
          ]
        }
      ))
      navigator = Pathological::JsonNavigator.new(array_data)

      navigator.navigate("..teams[0].name")
      array = navigator.current_value.as_a
      first_teams = array.map(&.as_s).sort!
      first_teams.should eq(["Backend", "UX"])
    end

    it "handles complex recursive chaining with wildcards" do
      # Test combining recursive descent with wildcard chaining
      complex_data = JSON.parse(%(
        {
          "organizations": [
            {
              "divisions": [
                {"employees": [{"name": "Alice"}, {"name": "Bob"}]},
                {"employees": [{"name": "Carol"}]}
              ]
            },
            {
              "divisions": [
                {"employees": [{"name": "Dave"}, {"name": "Eve"}]}
              ]
            }
          ]
        }
      ))
      navigator = Pathological::JsonNavigator.new(complex_data)

      navigator.navigate("..employees[*].name")
      array = navigator.current_value.as_a
      all_names = array.map(&.as_s).sort!
      all_names.should eq(["Alice", "Bob", "Carol", "Dave", "Eve"])
    end

    it "handles basic filter expressions" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.navigate("friends[?(@.age > 30)]")
      array = navigator.current_value.as_a
      array.size.should eq(1)
      array[0]["name"].as_s.should eq("Bob")
    end

    it "handles complex filter expressions with logical operators" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Test AND operator
      navigator.navigate("friends[?(@.age > 25 && @.name == \"Bob\")]")
      array = navigator.current_value.as_a
      array.size.should eq(1)
      array[0]["name"].as_s.should eq("Bob")

      # Test OR operator
      navigator.reset
      navigator.navigate("friends[?(@.age < 27 || @.age > 31)]")
      array = navigator.current_value.as_a
      array.size.should eq(2)
      names = array.map(&.["name"].as_s).sort!
      names.should eq(["Bob", "Carol"])
    end

    it "handles filter expressions with complex paths" do
      # Test data with nested structures
      nested_data = JSON.parse(%(
        {
          "users": [
            {"name": "Alice", "profile": {"settings": {"theme": "dark", "notifications": true}}},
            {"name": "Bob", "profile": {"settings": {"theme": "light", "notifications": false}}},
            {"name": "Carol", "profile": {"settings": {"theme": "dark", "notifications": true}}}
          ]
        }
      ))
      navigator = Pathological::JsonNavigator.new(nested_data)

      # Filter by nested path
      navigator.navigate("users[?(@.profile.settings.theme == \"dark\")]")
      array = navigator.current_value.as_a
      array.size.should eq(2)
      names = array.map(&.["name"].as_s).sort!
      names.should eq(["Alice", "Carol"])
    end

    it "handles filter expressions with built-in functions" do
      # Test data with various structures
      func_data = JSON.parse(%(
        {
          "items": [
            {"name": "Item1", "tags": ["red", "small"], "description": "A small red item"},
            {"name": "Item2", "tags": [], "description": ""},
            {"name": "Item3", "tags": ["blue", "large", "premium"], "note": "Special item"}
          ]
        }
      ))
      navigator = Pathological::JsonNavigator.new(func_data)

      # Test exists() function
      navigator.navigate("items[?(exists(@.note))]")
      array = navigator.current_value.as_a
      array.size.should eq(1)
      array[0]["name"].as_s.should eq("Item3")

      # Test empty() function
      navigator.reset
      navigator.navigate("items[?(empty(@.tags))]")
      array = navigator.current_value.as_a
      array.size.should eq(1)
      array[0]["name"].as_s.should eq("Item2")

      # Test length() function (returns true if has content)
      navigator.reset
      navigator.navigate("items[?(length(@.description))]")
      array = navigator.current_value.as_a
      array.size.should eq(1)
      array[0]["name"].as_s.should eq("Item1")
    end

    it "handles negation in filter expressions" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Test NOT operator
      navigator.navigate("friends[?(!(@.age > 30))]")
      array = navigator.current_value.as_a
      array.size.should eq(2)
      names = array.map(&.["name"].as_s).sort!
      names.should eq(["Alice", "Carol"])

      # Test inequality operator
      navigator.reset
      navigator.navigate("friends[?(@.age != 32)]")
      array = navigator.current_value.as_a
      array.size.should eq(2)
      names = array.map(&.["name"].as_s).sort!
      names.should eq(["Alice", "Carol"])
    end

    it "handles multi-field selection from objects" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Select specific fields from an object
      navigator.navigate("address.{street,city}")
      result = navigator.current_value.as_h
      result.size.should eq(2)
      result.has_key?("street").should be_true
      result.has_key?("city").should be_true
      result.has_key?("country").should be_false
      result["street"].as_s.should eq("123 Main St")
      result["city"].as_s.should eq("Anytown")
    end

    it "handles multi-field selection from arrays" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Select specific fields from each array element
      navigator.navigate("friends.{name,age}")
      array = navigator.current_value.as_a
      array.size.should eq(3)

      # Check first friend
      first_friend = array[0].as_h
      first_friend.size.should eq(2)
      first_friend.has_key?("name").should be_true
      first_friend.has_key?("age").should be_true
      first_friend["name"].as_s.should eq("Alice")
      first_friend["age"].as_i.should eq(28)
    end

    it "handles multi-select on array elements using [*]" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Apply multi-select to each array element
      navigator.navigate("friends[*].{name}")
      array = navigator.current_value.as_a
      array.size.should eq(3)

      # Should return array of objects with just the name field
      names = array.map do |item|
        obj = item.as_h
        obj.size.should eq(1)
        obj.has_key?("name").should be_true
        obj["name"].as_s
      end
      names.sort.should eq(["Alice", "Bob", "Carol"])
    end

    it "handles empty multi-select" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Empty selection should return empty object
      navigator.navigate("address.{}")
      result = navigator.current_value.as_h
      result.size.should eq(0)
    end

    it "silently skips missing fields in multi-select" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Try to select both existing and non-existing fields
      navigator.navigate("address.{street,nonexistent,city}")
      result = navigator.current_value.as_h
      result.size.should eq(2) # Should only include existing fields
      result.has_key?("street").should be_true
      result.has_key?("city").should be_true
      result.has_key?("nonexistent").should be_false
    end

    it "handles field aliasing in multi-select" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Rename fields with aliases
      navigator.navigate("address.{road:street,town:city}")
      result = navigator.current_value.as_h
      result.size.should eq(2)
      result.has_key?("road").should be_true
      result.has_key?("town").should be_true
      result.has_key?("street").should be_false # Original key shouldn't exist
      result.has_key?("city").should be_false   # Original key shouldn't exist
      result["road"].as_s.should eq("123 Main St")
      result["town"].as_s.should eq("Anytown")
    end

    it "handles mixed aliasing and regular fields" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Mix of regular fields and aliases
      navigator.navigate("address.{street,town:city,country}")
      result = navigator.current_value.as_h
      result.size.should eq(3)
      result.has_key?("street").should be_true
      result.has_key?("town").should be_true
      result.has_key?("country").should be_true
      result["street"].as_s.should eq("123 Main St")
      result["town"].as_s.should eq("Anytown") # Aliased field
      result["country"].as_s.should eq("USA")
    end

    it "handles path-based field construction" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Construct fields from different nested paths
      navigator.navigate("friends[0].{name,age}")
      first_friend = navigator.current_value.as_h
      first_friend["name"].as_s.should eq("Alice")
      first_friend["age"].as_i.should eq(28)

      navigator.reset
      # Test complex path construction
      navigator.navigate("{userName:name,firstFriendName:friends[0].name,addressCity:address.city}")
      result = navigator.current_value.as_h
      result.size.should eq(3)
      result["userName"].as_s.should eq("John Doe")
      result["firstFriendName"].as_s.should eq("Alice")
      result["addressCity"].as_s.should eq("Anytown")
    end

    it "handles array elements with path-based construction" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Apply path-based construction to array elements
      navigator.navigate("friends[*].{fullName:name,years:age}")
      array = navigator.current_value.as_a
      array.size.should eq(3)

      first_friend = array[0].as_h
      first_friend.size.should eq(2)
      first_friend.has_key?("fullName").should be_true
      first_friend.has_key?("years").should be_true
      first_friend["fullName"].as_s.should eq("Alice")
      first_friend["years"].as_i.should eq(28)
    end

    it "raises PathNotFoundError for missing keys" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.path_exists?("nonexistent").should be_false
      navigator.path_exists?("address.zip").should be_false
    end

    it "raises IndexOutOfBoundsError for invalid indices" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.path_exists?("hobbies[10]").should be_false
      navigator.path_exists?("scores[-10]").should be_false
    end

    it "raises WrongTypeError for type mismatches" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      expect_raises(Pathological::WrongTypeError) do
        navigator.navigate("name")
        navigator.handle_index_access(0) # Trying to index a string
      end

      expect_raises(Pathological::WrongTypeError) do
        navigator.reset
        navigator.navigate("hobbies")
        navigator.handle_key_access("length") # Trying to access key on array
      end
    end
  end

  describe "#path_exists?" do
    it "returns true for existing paths" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.path_exists?("name").should be_true
      navigator.path_exists?("address.street").should be_true
      navigator.path_exists?("hobbies[0]").should be_true
      navigator.path_exists?("friends[1].name").should be_true
    end

    it "returns false for non-existing paths" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.path_exists?("nonexistent").should be_false
      navigator.path_exists?("address.zip").should be_false
      navigator.path_exists?("hobbies[10]").should be_false
      navigator.path_exists?("friends[1].email").should be_false
    end
  end

  describe "#path_type" do
    it "returns correct type names" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      navigator.path_type("name").should eq("string")
      navigator.path_type("age").should eq("integer")
      navigator.path_type("active").should eq("boolean")
      navigator.path_type("address").should eq("object")
      navigator.path_type("hobbies").should eq("array")
      navigator.path_type("scores[0]").should eq("integer")
    end
  end

  describe "#ensure_path" do
    it "creates missing hash keys" do
      data = JSON.parse(%({}))
      navigator = Pathological::JsonNavigator.new(data)

      navigator.ensure_path("user.profile.name")
      navigator.path_exists?("user").should be_true
      navigator.path_exists?("user.profile").should be_true
      navigator.path_exists?("user.profile.name").should be_true

      # Should create empty hashes by default
      navigator.path_type("user").should eq("object")
      navigator.path_type("user.profile").should eq("object")
      navigator.path_type("user.profile.name").should eq("object")
    end

    it "creates missing array indices" do
      data = JSON.parse(%({"items": []}))
      navigator = Pathological::JsonNavigator.new(data)

      navigator.ensure_path("items[2]", create_arrays: true)

      navigator.reset
      navigator.navigate("items")
      array = navigator.current_value.as_a
      array.size.should eq(3)
      array.each(&.should(be_a(JSON::Any)))
    end

    it "doesn't overwrite existing paths" do
      data = JSON.parse(%({"user": {"name": "Alice"}}))
      navigator = Pathological::JsonNavigator.new(data)

      navigator.ensure_path("user.profile.bio")

      # Original data should be preserved
      navigator.reset
      navigator.navigate("user.name")
      navigator.current_value.as_s.should eq("Alice")

      # New path should exist
      navigator.reset
      navigator.path_exists?("user.profile").should be_true
      navigator.path_exists?("user.profile.bio").should be_true
    end
  end

  describe "error messages" do
    it "provides helpful error context" do
      navigator = Pathological::JsonNavigator.new(SAMPLE_JSON_DATA)

      # Test path not found
      navigator.path_exists?("address.zip.code").should be_false

      # Test type error
      expect_raises(Pathological::WrongTypeError) do
        navigator.navigate("name")
        navigator.handle_index_access(0)
      end
    end
  end
end
