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

    it "parses extended keys including UUIDs, numeric keys, and hyphenated slugs" do
      uuid = "550e8400-e29b-41d4-a716-446655440000"
      segments = Pathological::PathParser.parse("sessions.#{uuid}.42.-x.my-list[0]")
      segments.size.should eq(6)
      segments[0].as(Pathological::KeySegment).key.should eq("sessions")
      segments[1].as(Pathological::KeySegment).key.should eq(uuid)
      segments[2].as(Pathological::KeySegment).key.should eq("42")
      segments[3].as(Pathological::KeySegment).key.should eq("-x")
      segments[4].as(Pathological::KeySegment).key.should eq("my-list")
      segments[5].as(Pathological::IndexSegment).index.should eq(0)
      Pathological.join(segments).should eq("sessions.#{uuid}.42.-x.my-list[0]")
    end

    it "enforces max_segments on both simple and complex paths" do
      Pathological::PathParser.parse("a.b.c", max_segments: 3).size.should eq(3)
      expect_raises(Pathological::InvalidPathError) do
        Pathological::PathParser.parse("a.b.c.d", max_segments: 3)
      end
      expect_raises(Pathological::InvalidPathError) do
        Pathological::PathParser.parse("a.b[0].c", max_segments: 3)
      end
    end

    it "rejects trailing dots and malformed filters" do
      expect_raises(Pathological::InvalidPathError) { Pathological::PathParser.parse("a.") }
      expect_raises(Pathological::InvalidPathError) { Pathological::PathParser.parse("a.b.") }
      expect_raises(Pathological::InvalidPathError) { Pathological::PathParser.parse("users[?(@.age > 18 extra)]") }
    end

    it "uses compact value-type segments and supports parse_into" do
      sizeof(Pathological::PathSegment).should eq(16)
      sizeof(Pathological::DottedPath).should be <= 64

      s1 = Pathological::PathParser.parse("a[0][*][:]")
      s2 = Pathological::PathParser.parse("b[0][*][:]")
      s1[1].should eq(s2[1])
      s1[2].should eq(s2[2])
      s1[3].should eq(s2[3])

      scratch = Array(Pathological::PathSegment).new(8)
      Pathological::PathParser.parse_into("user.profile.name", scratch)
      scratch.size.should eq(3)
      scratch[2].as(Pathological::KeySegment).key.should eq("name")
      Pathological::PathParser.parse_into("items[1:3].sku", scratch)
      scratch.size.should eq(3)
      scratch[1].should eq(Pathological::SliceSegment.new(1, 3))
    end

    it "parses filter expressions with UUID keys, wildcards, slices, negative numbers, floats, and escaped strings" do
      uuid = "550e8400-e29b-41d4-a716-446655440000"
      segs = Pathological::PathParser.parse(%(items[?(@.#{uuid} >= -3.5 && @.user-id != "a (b) \\"c\\"")]))
      segs.size.should eq(2)
      filter = segs[1].as(Pathological::FilterSegment).filter_expression.as(Pathological::LogicalExpression)
      filter.operator.should eq("&&")

      left_cmp = filter.operands[0].as(Pathological::ComparisonExpression)
      left_cmp.left.as(Pathological::PathExpression).path_segments[0].as(Pathological::KeySegment).key.should eq(uuid)
      left_cmp.right.as(Pathological::LiteralExpression).value.should eq(-3.5)

      right_cmp = filter.operands[1].as(Pathological::ComparisonExpression)
      right_cmp.left.as(Pathological::PathExpression).path_segments[0].as(Pathological::KeySegment).key.should eq("user-id")
      right_cmp.right.as(Pathological::LiteralExpression).value.should eq(%(a (b) "c"))

      # Wildcard and slice inside filter path
      w_segs = Pathological::PathParser.parse("orders[?(exists(@.items[*]) && exists(@.tags[0:2]))]")
      w_segs.size.should eq(2)
      w_expr = w_segs[1].as(Pathological::FilterSegment).filter_expression.as(Pathological::LogicalExpression)
      fn1 = w_expr.operands[0].as(Pathological::FunctionExpression)
      fn1.arguments[0].as(Pathological::PathExpression).path_segments[1].should be_a(Pathological::WildcardSegment)
      fn2 = w_expr.operands[1].as(Pathological::FunctionExpression)
      fn2.arguments[0].as(Pathological::PathExpression).path_segments[1].should eq(Pathological::SliceSegment.new(0, 2))
    end
  end
end
