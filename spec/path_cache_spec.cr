require "./spec_helper"

describe Pathological::PathCache do
  it "interns common key segments and reuses complex suffix ASTs across dynamic prefixes" do
    cache = Pathological::PathCache.new

    s1 = cache.parse("sessions.s1.user.name")
    s1.size.should eq(4)
    cache.fast_dot_hits.get.should eq(1_i64)

    s2 = cache.parse("sessions.s2.user.name")
    s2.size.should eq(4)
    cache.segment_hits.get.should be >= 3_i64
    s1[0].as(Pathological::KeySegment).key.should be(s2[0].as(Pathological::KeySegment).key)
    s1[2].as(Pathological::KeySegment).key.should be(s2[2].as(Pathological::KeySegment).key)
    s1[3].as(Pathological::KeySegment).key.should be(s2[3].as(Pathological::KeySegment).key)

    q1 = cache.parse("sessions.u1.cart[?(@.qty > 1)].sku")
    q2 = cache.parse("sessions.u2.cart[?(@.qty > 1)].sku")
    q1.size.should eq(q2.size)
    cache.suffix_hits.get.should eq(1_i64)
    q1.last.as(Pathological::KeySegment).key.should be(q2.last.as(Pathological::KeySegment).key)
  end

  it "promotes repeated static paths to the zero-allocation whole-path tier" do
    cache = Pathological::PathCache.new
    path = %(friends[?(@.age > 25 && @.name == "Bob")].name)

    first = cache.parse(path)
    second = cache.parse(path)
    third = cache.parse(path)
    first.should eq(second)
    third.should be(second)
    cache.whole_path_hits.get.should be >= 1_i64
  end

  it "enforces max_segments when configured" do
    cache = Pathological::PathCache.new(max_segments: 4)
    cache.parse("a.b.c.d").size.should eq(4)
    expect_raises(Pathological::InvalidPathError) { cache.parse("a.b.c.d.e") }
    expect_raises(Pathological::InvalidPathError) { cache.parse("a.b.c.d[0]") }
  end

  it "handles root, empty, recursive descent, and trailing dot errors" do
    cache = Pathological::PathCache.new
    cache.parse("").should be_empty
    cache.parse(".").should be_empty
    cache.parse("..name").should eq([Pathological::RecursiveSegment.for("name")])
    cache.parse("r.a..name").should eq([
      Pathological::KeySegment.new("r"),
      Pathological::KeySegment.new("a"),
      Pathological::RecursiveSegment.for("name"),
    ])
    expect_raises(Pathological::InvalidPathError) { cache.parse("a.") }
  end

  it "is safe under concurrent multi-fiber access" do
    cache = Pathological::PathCache.new(max_segments: 128)
    done = Channel(Nil).new
    8.times do |worker|
      spawn do
        200.times do |i|
          id = "550e8400-e29b-41d4-a716-#{(worker * 1000 + i).to_s.rjust(12, '0')}"
          cache.parse("sessions.#{id}.user.name").size.should eq(4)
          cache.parse("sessions.#{id}.cart[?(@.qty > 1)].sku").size.should eq(5)
          cache.parse("config.theme.colors.primary").size.should eq(4)
        end
        done.send(nil)
      end
    end
    8.times { done.receive }
    cache.stats["whole_path_hits"].should be > 0_i64
    cache.stats["suffix_hits"].should be > 0_i64
  end

  it "does not thrash the whole-path tier on streaming unique UUIDs while still promoting hot paths" do
    cache = Pathological::PathCache.new

    4_000.times do |i|
      id = "550e8400-e29b-41d4-a716-#{i.to_s.rjust(12, '0')}"
      cache.parse("sessions.#{id}.user.name").size.should eq(4)
    end
    # Streaming one-shot UUIDs should not fill up whole_entries
    cache.stats["whole_entries"].should eq(0_i64)

    # Hot static paths still promote cleanly after a streaming scan
    hot = "config.theme.colors.primary"
    a = cache.parse(hot)
    b = cache.parse(hot)
    c = cache.parse(hot)
    a.size.should eq(4)
    c.should be(b)
    cache.whole_path_hits.get.should be >= 1_i64
  end

  it "shares parsed prefixes across both deep simple prefixes and complex filter+wildcard prefixes" do
    cache = Pathological::PathCache.new

    # Warm a 4-segment complex prefix: `orders[?(@.status == "open")].items[*]`
    leaves = ["price", "qty", "sku", "tax", "discount", "weight", "currency"]
    leaves.each do |leaf|
      segs = cache.parse(%(orders[?(@.status == "open")].items[*].#{leaf}))
      segs.size.should eq(5)
      segs[0].as(Pathological::KeySegment).key.should eq("orders")
      segs[1].should be_a(Pathological::FilterSegment)
      segs[2].as(Pathological::KeySegment).key.should eq("items")
      segs[3].should be_a(Pathological::WildcardSegment)
      segs[4].as(Pathological::KeySegment).key.should eq(leaf)
    end
    cache.prefix_hits.get.should be > 0_i64
    cache.stats["trie_nodes"].should be >= 4_i64

    # Brand new leaf shares the exact same FilterExpression AST object from the Prefix Trie!
    r1 = cache.parse(%(orders[?(@.status == "open")].items[*].brand_new_a))
    r2 = cache.parse(%(orders[?(@.status == "open")].items[*].brand_new_b))
    r1[1].as(Pathological::FilterSegment).filter_expression.should be(
      r2[1].as(Pathological::FilterSegment).filter_expression
    )

    # parse_into reuses caller scratch buffer cleanly
    scratch = Array(Pathological::PathSegment).new(8)
    cache.parse_into(%(orders[?(@.status == "open")].items[*].brand_new_c), scratch)
    scratch.size.should eq(5)
    scratch[4].as(Pathological::KeySegment).key.should eq("brand_new_c")

    # Exact match on the shortcut target itself (0-alloc prefix return)
    exact = cache.parse(%(orders[?(@.status == "open")].items[*]))
    exact.size.should eq(4)
    exact[3].should be_a(Pathological::WildcardSegment)

    # Alternate branch under the same anchor (`orders`) falls back cleanly past the shortcut
    alt = cache.parse(%(orders[?(@.status == "open")].customer.email))
    alt.size.should eq(4)
    alt[2].as(Pathological::KeySegment).key.should eq("customer")
    alt[3].as(Pathological::KeySegment).key.should eq("email")
  end
end
