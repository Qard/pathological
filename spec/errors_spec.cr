require "./spec_helper"

describe "Pathological error types" do
  describe Pathological::PathNotFoundError do
    it "creates with path and segment" do
      error = Pathological::PathNotFoundError.new("user.profile.name", "user.profile")
      error.path.should eq("user.profile.name")
      error.segment.should eq("user.profile")
      error.message.should_not be_nil
      error.message.not_nil!.should contain("Path segment 'user.profile' not found in path 'user.profile.name'")
    end

    it "allows custom message" do
      error = Pathological::PathNotFoundError.new("test.path", "test", "Custom error message")
      error.message.should eq("Custom error message")
    end
  end

  describe Pathological::WrongTypeError do
    it "creates with type information" do
      error = Pathological::WrongTypeError.new("user.name[0]", "user.name", "Array", "String")
      error.path.should eq("user.name[0]")
      error.segment.should eq("user.name")
      error.expected_type.should eq("Array")
      error.actual_type.should eq("String")
      error.message.should_not be_nil
      error.message.not_nil!.should contain("Expected Array at 'user.name' in path 'user.name[0]', got String")
    end
  end

  describe Pathological::InvalidPathError do
    it "creates with path information" do
      error = Pathological::InvalidPathError.new("users[")
      error.path.should eq("users[")
      error.message.should_not be_nil
      error.message.not_nil!.should contain("Invalid path syntax in 'users['")
    end

    it "includes position when provided" do
      error = Pathological::InvalidPathError.new("users[", 6)
      error.path.should eq("users[")
      error.position.should eq(6)
      error.message.should_not be_nil
      error.message.not_nil!.should contain("Invalid path syntax in 'users[' at position 6")
    end
  end

  describe Pathological::IndexOutOfBoundsError do
    it "creates with index and size information" do
      error = Pathological::IndexOutOfBoundsError.new("items[5]", 5, 3)
      error.path.should eq("items[5]")
      error.index.should eq(5)
      error.size.should eq(3)
      error.message.should_not be_nil
      error.message.not_nil!.should contain("Array index 5 out of bounds (size: 3) in path 'items[5]'")
    end
  end

  describe Pathological::PathConflictError do
    it "creates with conflict information" do
      error = Pathological::PathConflictError.new("config.database.host", "config.database")
      error.path.should eq("config.database.host")
      error.conflicting_segment.should eq("config.database")
      error.message.should_not be_nil
      error.message.not_nil!.should contain("Cannot create path 'config.database.host': segment 'config.database' already exists with incompatible type")
    end
  end

  describe "error hierarchy" do
    it "all errors inherit from Pathological::Error" do
      Pathological::PathNotFoundError.new("", "").should be_a(Pathological::Error)
      Pathological::WrongTypeError.new("", "", "", "").should be_a(Pathological::Error)
      Pathological::InvalidPathError.new("").should be_a(Pathological::Error)
      Pathological::IndexOutOfBoundsError.new("", 0, 0).should be_a(Pathological::Error)
      Pathological::PathConflictError.new("", "").should be_a(Pathological::Error)
    end

    it "all errors inherit from Exception" do
      Pathological::PathNotFoundError.new("", "").should be_a(Exception)
      Pathological::WrongTypeError.new("", "", "", "").should be_a(Exception)
      Pathological::InvalidPathError.new("").should be_a(Exception)
      Pathological::IndexOutOfBoundsError.new("", 0, 0).should be_a(Exception)
      Pathological::PathConflictError.new("", "").should be_a(Exception)
    end
  end
end
