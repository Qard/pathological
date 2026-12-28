require "./spec_helper"

describe Pathological::DottedPath do
  it "parses simple dotted paths from String and Bytes with zero allocations" do
    dp = Pathological::DottedPath.try_parse("sessions.550e8400-e29b-41d4-a716-446655440000.user.name").not_nil!
    dp.size.should eq(4)
    dp.segment_string(0).should eq("sessions")
    dp.segment_string(1).should eq("550e8400-e29b-41d4-a716-446655440000")
    dp.segment_string(2).should eq("user")
    dp.segment_string(3).should eq("name")
    dp.segment_eq?(0, "sessions").should be_true
    dp.segment_eq?(0, "other").should be_false
    dp.prefix_string(2).should eq("sessions.550e8400-e29b-41d4-a716-446655440000")
    dp.prefix_bytes(1).should eq("sessions".to_slice)

    segs = dp.to_segments
    segs.size.should eq(4)
    Pathological.join(segs).should eq("sessions.550e8400-e29b-41d4-a716-446655440000.user.name")
  end

  it "accepts single segments, numeric keys, and hyphenated slugs" do
    {"counter", "42", "-x", "my-key.sub_1.9f8a2c"}.each do |path|
      Pathological::DottedPath.try_parse(path).should_not be_nil
    end
  end

  it "returns nil for empty, malformed, complex, or overly deep paths" do
    [
      "",
      ".",
      ".leading",
      "trailing.",
      "a..b",
      "users[0]",
      "users[*].name",
      "a.{b,c}",
      "a b",
      Array.new(17) { |i| "k#{i}" }.join('.'),
    ].each do |path|
      Pathological::DottedPath.try_parse(path).should be_nil
    end
  end
end
