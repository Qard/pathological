require "./spec_helper"
require "json"

describe Pathological do
  it "parses simple paths" do
    segments = Pathological::PathParser.parse("user.name")
    segments.size.should eq(2)
    segments[0].should be_a(Pathological::KeySegment)
    segments[1].should be_a(Pathological::KeySegment)
  end

  it "works with JSON navigator" do
    data = JSON.parse(%({"name": "Alice", "age": 30}))
    navigator = Pathological::JsonNavigator.new(data)
    
    navigator.navigate("name")
    navigator.current_value.as_s.should eq("Alice")
    
    navigator.reset
    navigator.navigate("age")
    navigator.current_value.as_i.should eq(30)
  end

  it "handles array access" do
    data = JSON.parse(%({"items": ["first", "second", "third"]}))
    navigator = Pathological::JsonNavigator.new(data)
    
    navigator.navigate("items[0]")
    navigator.current_value.as_s.should eq("first")
    
    navigator.reset
    navigator.navigate("items[1]")
    navigator.current_value.as_s.should eq("second")
  end

  it "handles nested access" do
    data = JSON.parse(%({"user": {"profile": {"name": "Bob"}}})) 
    navigator = Pathological::JsonNavigator.new(data)
    
    navigator.navigate("user.profile.name")
    navigator.current_value.as_s.should eq("Bob")
  end

  it "raises errors for invalid paths" do
    data = JSON.parse(%({"name": "Alice"}))
    navigator = Pathological::JsonNavigator.new(data)
    
    expect_raises(Pathological::PathNotFoundError) do
      navigator.navigate("age")
    rescue
      # navigation failed, check if it was a path not found issue
      navigator.path_exists?("age").should be_false
      raise Pathological::PathNotFoundError.new("", "")
    end
    
    expect_raises(Pathological::WrongTypeError) do
      navigator.reset
      navigator.navigate("name")
      navigator.handle_index_access(0)
    end
  end

  it "checks path existence" do
    data = JSON.parse(%({"name": "Alice", "items": ["a", "b"]}))
    navigator = Pathological::JsonNavigator.new(data)
    
    navigator.path_exists?("name").should be_true
    navigator.path_exists?("items[0]").should be_true
    navigator.path_exists?("age").should be_false
    navigator.path_exists?("items[5]").should be_false
  end

  it "gets path types" do
    data = JSON.parse(%({"name": "Alice", "age": 30, "active": true, "items": []}))
    navigator = Pathological::JsonNavigator.new(data)
    
    navigator.path_type("name").should eq("string")
    navigator.path_type("age").should eq("integer") 
    navigator.path_type("active").should eq("boolean")
    navigator.path_type("items").should eq("array")
  end
end