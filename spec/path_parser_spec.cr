require "./spec_helper"

describe Pathological::PathParser do
  describe ".parse" do
    it "parses simple key access" do
      segments = Pathological::PathParser.parse("name")
      segments.size.should eq(1)
      segments[0].should be_a(Pathological::KeySegment)
      segments[0].as(Pathological::KeySegment).key.should eq("name")
    end

    it "parses nested key access" do
      segments = Pathological::PathParser.parse("user.profile.name")
      segments.size.should eq(3)
      
      segments[0].should be_a(Pathological::KeySegment)
      segments[0].as(Pathological::KeySegment).key.should eq("user")
      
      segments[1].should be_a(Pathological::KeySegment)
      segments[1].as(Pathological::KeySegment).key.should eq("profile")
      
      segments[2].should be_a(Pathological::KeySegment)
      segments[2].as(Pathological::KeySegment).key.should eq("name")
    end

    it "parses array index access" do
      segments = Pathological::PathParser.parse("users[0]")
      segments.size.should eq(2)
      
      segments[0].should be_a(Pathological::KeySegment)
      segments[0].as(Pathological::KeySegment).key.should eq("users")
      
      segments[1].should be_a(Pathological::IndexSegment)
      segments[1].as(Pathological::IndexSegment).index.should eq(0)
    end

    it "parses negative array indices" do
      segments = Pathological::PathParser.parse("users[-1]")
      segments.size.should eq(2)
      
      segments[1].should be_a(Pathological::IndexSegment)
      segments[1].as(Pathological::IndexSegment).index.should eq(-1)
    end

    it "parses wildcard access" do
      segments = Pathological::PathParser.parse("users[*]")
      segments.size.should eq(2)
      
      segments[1].should be_a(Pathological::WildcardSegment)
    end

    it "parses slice access with both bounds" do
      segments = Pathological::PathParser.parse("users[1:3]")
      segments.size.should eq(2)
      
      segments[1].should be_a(Pathological::SliceSegment)
      slice = segments[1].as(Pathological::SliceSegment)
      slice.start_index.should eq(1)
      slice.end_index.should eq(3)
    end

    it "parses slice access with start only" do
      segments = Pathological::PathParser.parse("users[2:]")
      segments.size.should eq(2)
      
      segments[1].should be_a(Pathological::SliceSegment)
      slice = segments[1].as(Pathological::SliceSegment)
      slice.start_index.should eq(2)
      slice.end_index.should be_nil
    end

    it "parses slice access with end only" do
      segments = Pathological::PathParser.parse("users[:5]")
      segments.size.should eq(2)
      
      segments[1].should be_a(Pathological::SliceSegment)
      slice = segments[1].as(Pathological::SliceSegment)
      slice.start_index.should be_nil
      slice.end_index.should eq(5)
    end

    it "parses recursive descent with specific key" do
      segments = Pathological::PathParser.parse("..name")
      segments.size.should eq(1)
      
      segments[0].should be_a(Pathological::RecursiveSegment)
      segments[0].as(Pathological::RecursiveSegment).key.should eq("name")
    end
    
    it "parses recursive descent without specific key" do
      segments = Pathological::PathParser.parse("..")
      segments.size.should eq(1)
      
      segments[0].should be_a(Pathological::RecursiveSegment)
      segments[0].as(Pathological::RecursiveSegment).key.should be_nil
    end

    it "parses recursive descent with key" do
      segments = Pathological::PathParser.parse("data..name")
      segments.size.should eq(2)
      
      segments[0].should be_a(Pathological::KeySegment)
      segments[0].as(Pathological::KeySegment).key.should eq("data")
      
      segments[1].should be_a(Pathological::RecursiveSegment)
      segments[1].as(Pathological::RecursiveSegment).key.should eq("name")
    end

    it "parses filter expressions" do
      segments = Pathological::PathParser.parse("users[?(@.age > 18)]")
      segments.size.should eq(2)
      
      segments[1].should be_a(Pathological::FilterSegment)
      filter_segment = segments[1].as(Pathological::FilterSegment)
      filter_segment.filter_expression.should be_a(Pathological::FilterExpression)
      # Test that the expression was parsed correctly by checking the string representation
      filter_segment.to_s.should eq("[?(@.age > 18)]")
    end

    it "parses complex nested paths" do
      segments = Pathological::PathParser.parse("data.users[0].profile.settings[*].name")
      segments.size.should eq(7)
      
      segments[0].as(Pathological::KeySegment).key.should eq("data")
      segments[1].as(Pathological::KeySegment).key.should eq("users")
      segments[2].as(Pathological::IndexSegment).index.should eq(0)
      segments[3].as(Pathological::KeySegment).key.should eq("profile")
      segments[4].as(Pathological::KeySegment).key.should eq("settings")
      segments[5].should be_a(Pathological::WildcardSegment)
      segments[6].as(Pathological::KeySegment).key.should eq("name")
    end

    it "raises InvalidPathError for malformed paths" do
      expect_raises(Pathological::InvalidPathError) do
        Pathological::PathParser.parse("users[")
      end
      
      expect_raises(Pathological::InvalidPathError) do
        Pathological::PathParser.parse("users[abc]")
      end
      
      expect_raises(Pathological::InvalidPathError) do
        Pathological::PathParser.parse("users[?(@.age > 18]")
      end
    end

    it "handles whitespace correctly" do
      segments = Pathological::PathParser.parse("  users [ 0 ]  .  name  ")
      segments.size.should eq(3)
      
      segments[0].as(Pathological::KeySegment).key.should eq("users")
      segments[1].as(Pathological::IndexSegment).index.should eq(0)
      segments[2].as(Pathological::KeySegment).key.should eq("name")
    end
  end
end