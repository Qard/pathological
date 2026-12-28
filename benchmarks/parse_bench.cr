require "benchmark"
require "json"
require "../src/pathological"

SIMPLE_3 = "user.profile.name"
SIMPLE_6 = "sessions.s1.cart.items.total.usd"
MIXED    = "data.users[0].profile.settings[*].name"
COMPLEX  = "users[1:5].orders[0].items[*].{name,total:price.usd}"
FILTER   = %(friends[?(@.age > 25 && @.name == "Bob")].name)
NAV_FILT = %(friends[?(@.age > 25 && @.name == "Bob")][*].name)
RECURS   = "..settings.theme"

# 16,384 unique UUIDs (> 2,048 whole-path capacity) to measure TRUE Tier 2 + Tier 3 speed!
UNIQUE_SIMPLE = Array.new(16_384) { |i| "sessions.550e8400-e29b-41d4-a716-#{i.to_s.rjust(12, '0')}.user.profile.name" }
UNIQUE_FILTER = Array.new(16_384) { |i| %(sessions.550e8400-e29b-41d4-a716-#{i.to_s.rjust(12, '0')}.cart[?(@.qty > 1 && @.active == true)].sku) }
DEEP_PREFIX   = Array.new(16_384) { |i| "tenants.acme.orgs.eng.projects.550e8400-e29b-41d4-a716-#{i.to_s.rjust(12, '0')}" }
COMPLEX_PREF  = Array.new(16_384) { |i| %(orders[?(@.status == "open")].items[*].field_#{i}) }

DATA = JSON.parse(%(
  {
    "config": {"theme": {"colors": {"primary": "#007bff"}}},
    "friends": [
      {"name": "Alice", "age": 28},
      {"name": "Bob", "age": 32},
      {"name": "Carol", "age": 25}
    ]
  }
))
PRE_PARSED_NAV = Pathological::PathParser.parse("config.theme.colors.primary")

puts "=== PathParser.parse (uncached) ==="
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("simple 3-seg") { Pathological::PathParser.parse(SIMPLE_3) }
  x.report("simple 6-seg") { Pathological::PathParser.parse(SIMPLE_6) }
  x.report("mixed index+wild") { Pathological::PathParser.parse(MIXED) }
  x.report("slice+multiselect") { Pathological::PathParser.parse(COMPLEX) }
  x.report("filter expr") { Pathological::PathParser.parse(FILTER) }
  x.report("recursive") { Pathological::PathParser.parse(RECURS) }
end

puts "\n=== DottedPath.try_parse (zero-alloc stack parser) ==="
SIMPLE_3_BYTES = SIMPLE_3.to_slice
SIMPLE_6_BYTES = SIMPLE_6.to_slice
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("DottedPath 3-seg (Bytes)") { Pathological::DottedPath.try_parse(SIMPLE_3_BYTES) }
  x.report("DottedPath 6-seg (Bytes)") { Pathological::DottedPath.try_parse(SIMPLE_6_BYTES) }
end

puts "\n=== PathCache#parse (static + 16,384 unique dynamic UUIDs) ==="
cache = Pathological::PathCache.new
3.times do
  cache.parse(SIMPLE_3)
  cache.parse(FILTER)
end
# Warm prefix trie + suffix cache with a few initial sightings (not in WholeBucket)
8.times do |i|
  cache.parse(UNIQUE_SIMPLE[i])
  cache.parse(UNIQUE_FILTER[i])
  cache.parse(DEEP_PREFIX[i])
  cache.parse(COMPLEX_PREF[i])
end

idx1 = 0
idx2 = 0
idx3 = 0
idx4 = 0
idx5 = 0
idx6 = 0
idx7 = 0
scratch = Array(Pathological::PathSegment).new(16)
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("PathCache static 3-seg") { cache.parse(SIMPLE_3) }
  x.report("PathCache static filter") { cache.parse(FILTER) }
  x.report("PathParser 16k UUID simple") do
    p = UNIQUE_SIMPLE[idx1 & 16_383]
    idx1 &+= 1
    Pathological::PathParser.parse(p)
  end
  x.report("PathCache 16k UUID simple") do
    p = UNIQUE_SIMPLE[idx2 & 16_383]
    idx2 &+= 1
    cache.parse(p)
  end
  x.report("PathCache parse_into 16k UUID") do
    p = UNIQUE_SIMPLE[idx7 & 16_383]
    idx7 &+= 1
    cache.parse_into(p, scratch)
  end
  x.report("PathParser 16k UUID filter") do
    p = UNIQUE_FILTER[idx3 & 16_383]
    idx3 &+= 1
    Pathological::PathParser.parse(p)
  end
  x.report("PathCache 16k UUID filter") do
    p = UNIQUE_FILTER[idx4 & 16_383]
    idx4 &+= 1
    cache.parse(p)
  end
  x.report("PathCache 16k deep prefix") do
    p = DEEP_PREFIX[idx5 & 16_383]
    idx5 &+= 1
    cache.parse(p)
  end
  x.report("PathCache parse_into deep") do
    p = DEEP_PREFIX[idx5 & 16_383]
    idx5 &+= 1
    cache.parse_into(p, scratch)
  end
  x.report("PathParser 16k complex prefix") do
    p = COMPLEX_PREF[idx6 & 16_383]
    idx6 &+= 1
    Pathological::PathParser.parse(p)
  end
  x.report("PathCache 16k complex prefix") do
    p = COMPLEX_PREF[idx6 & 16_383]
    idx6 &+= 1
    cache.parse(p)
  end
  x.report("PathCache parse_into complex") do
    p = COMPLEX_PREF[idx6 & 16_383]
    idx6 &+= 1
    cache.parse_into(p, scratch)
  end
end

puts "\n=== JsonNavigator#navigate ==="
nav = Pathological::JsonNavigator.new(DATA)
cached_nav = Pathological::JsonNavigator.new(DATA, path_cache: cache)
3.times do
  cached_nav.reset
  cached_nav.navigate("config.theme.colors.primary")
  cached_nav.reset
  cached_nav.navigate(NAV_FILT)
end
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("navigate(pre-parsed 4-seg)") do
    nav.reset
    nav.navigate(PRE_PARSED_NAV)
  end
  x.report("navigate(string 4-seg)") do
    nav.reset
    nav.navigate("config.theme.colors.primary")
  end
  x.report("navigate(cached 4-seg)") do
    cached_nav.reset
    cached_nav.navigate("config.theme.colors.primary")
  end
  x.report("navigate(string filter)") do
    nav.reset
    nav.navigate(NAV_FILT)
  end
  x.report("navigate(cached filter)") do
    cached_nav.reset
    cached_nav.navigate(NAV_FILT)
  end
end
