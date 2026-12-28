require "benchmark"
require "json"
require "../src/pathological"

SIMPLE_UUID_STR = "sessions.550e8400-e29b-41d4-a716-446655440000.user.profile.name"
SIMPLE_UUID_IR  = Pathological::Plan.compile(SIMPLE_UUID_STR).to_bytes

FILTER_STR = %(sessions.550e8400-e29b-41d4-a716-446655440000.cart[?(@.qty > 2 && @.active == true)][*].sku)
FILTER_IR  = Pathological::Plan.compile(FILTER_STR).to_bytes

PARAM_PLAN = Pathological::Plan.compile(%(sessions.$0.cart[?(@.qty > $1 && @.active == true)][*].sku))
PARAM_IR   = PARAM_PLAN.to_bytes
PLAN_CACHE = Pathological::PlanCache.new
PATH_CACHE = Pathological::PathCache.new
PLAN_CACHE.decode(PARAM_IR)
3.times { PATH_CACHE.parse(FILTER_STR) }

DATA = JSON.parse(%(
  {
    "sessions": {
      "550e8400-e29b-41d4-a716-446655440000": {
        "cart": [
          {"sku": "apple", "qty": 1, "active": true},
          {"sku": "laptop", "qty": 3, "active": true},
          {"sku": "mouse", "qty": 5, "active": false}
        ]
      }
    }
  }
))
PARAMS = ["550e8400-e29b-41d4-a716-446655440000", 2_i64] of Pathological::ParamValue

puts "=== KEY_ONLY Zero-Copy: DottedPath (text) vs EncodedPath (Binary IR) ==="
UUID_BYTES = SIMPLE_UUID_STR.to_slice
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("DottedPath.try_parse (63B UUID)") { Pathological::DottedPath.try_parse(UUID_BYTES) }
  x.report("EncodedPath.try_parse (IR UUID)") { Pathological::EncodedPath.try_parse(SIMPLE_UUID_IR) }
end

puts "\n=== Complex Filter: Text Parse vs Binary IR Decode vs Cached Plan ==="
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("PathParser.parse (text filter)") { Pathological::PathParser.parse(FILTER_STR) }
  x.report("Plan.decode (cold binary IR)") { Pathological::Plan.decode(FILTER_IR) }
  x.report("PlanCache#decode (cached IR)") { PLAN_CACHE.decode(PARAM_IR) }
end

puts "\n=== Parameterized Navigation: Interpolated Text vs Pre-Compiled Plan ==="
nav = Pathological::JsonNavigator.new(DATA)
cached_nav = Pathological::JsonNavigator.new(DATA, path_cache: PATH_CACHE)
uuid = "550e8400-e29b-41d4-a716-446655440000"
qty = 2_i64
Benchmark.ips(warmup: 1.second, calculation: 2.seconds) do |x|
  x.report("interp string + navigate") do
    nav.reset
    nav.navigate(%(sessions.#{uuid}.cart[?(@.qty > #{qty} && @.active == true)][*].sku))
  end
  x.report("interp string + PathCache nav") do
    cached_nav.reset
    cached_nav.navigate(%(sessions.#{uuid}.cart[?(@.qty > #{qty} && @.active == true)][*].sku))
  end
  x.report("Plan + params (pre-compiled)") do
    nav.reset
    nav.navigate(PARAM_PLAN, PARAMS)
  end
  x.report("PlanCache.decode + nav(params)") do
    nav.reset
    nav.navigate(PLAN_CACHE.decode(PARAM_IR), PARAMS)
  end
end
