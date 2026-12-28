require "./spec_helper"
require "json"

private def hex_to_bytes(hex : String) : Bytes
  clean = hex.gsub(/\s+/, "")
  clean.hexbytes
end

describe Pathological::Plan do
  describe "IR_SPEC.md canonical test vectors" do
    it "matches Vector 1: root path (.)" do
      expected = hex_to_bytes("50 49 11 00")
      plan = Pathological::Plan.compile(".")
      plan.key_only?.should be_true
      plan.has_params?.should be_false
      plan.has_complex?.should be_false
      plan.to_bytes.should eq(expected)
      Pathological::Plan.decode(expected).should eq(plan)
    end

    it "matches Vector 2: user.profile.name" do
      expected = hex_to_bytes(<<-HEX)
        50 49 11 03
        01 04 75 73 65 72
        01 07 70 72 6f 66 69 6c 65
        01 04 6e 61 6d 65
      HEX
      plan = Pathological::Plan.compile("user.profile.name")
      plan.key_only?.should be_true
      plan.to_bytes.should eq(expected)
      Pathological::Plan.decode(expected).should eq(plan)
    end

    it "matches Vector 3: users[-1].items[*][1:3]" do
      expected = hex_to_bytes(<<-HEX)
        50 49 14 05
        01 05 75 73 65 72 73
        02 01
        01 05 69 74 65 6d 73
        03
        04 03 02 06
      HEX
      plan = Pathological::Plan.compile("users[-1].items[*][1:3]")
      plan.has_complex?.should be_true
      plan.to_bytes.should eq(expected)
      Pathological::Plan.decode(expected).should eq(plan)
    end

    it "matches Vector 4: parameterized filter query" do
      expected = hex_to_bytes(<<-HEX)
        50 49 16 05 02
        01 08 73 65 73 73 69 6f 6e 73
        08 00
        01 04 63 61 72 74
        06
          30
            24
              10 01 01 03 71 74 79
              17 01
            20
              10 01 01 06 61 63 74 69 76 65
              13
        01 03 73 6b 75
      HEX
      plan = Pathological::Plan.compile("sessions.$0.cart[?(@.qty > $1 && @.active == true)].sku")
      plan.has_params?.should be_true
      plan.has_complex?.should be_true
      plan.param_count.should eq(2)
      plan.to_bytes.should eq(expected)
      Pathological::Plan.decode(expected).should eq(plan)

      # Builder produces the exact same canonical bytes!
      built = Pathological.builder
        .key("sessions")
        .param_key(0)
        .key("cart")
        .filter { |f| (f.path("qty") > f.param(1)) & (f.path("active") == true) }
        .key("sku")
        .build
      built.to_bytes.should eq(expected)
    end

    it "matches Vector 5: built-in function and recursive descent" do
      expected = hex_to_bytes(<<-HEX)
        50 49 14 02
        05 01 06 6f 72 64 65 72 73
        06
          40 01 01
            10 01 01 06 63 6f 75 70 6f 6e
      HEX
      plan = Pathological::Plan.compile("..orders[?(exists(@.coupon))]")
      plan.to_bytes.should eq(expected)
      Pathological::Plan.decode(expected).should eq(plan)
    end
  end

  describe "full AST round-trip and Builder" do
    it "round-trips all segment and filter expression types" do
      paths = [
        "a.b.c",
        "users[0].items[-123456]",
        "a[:].b[2:].c[:5].d[-3:-1]",
        "..a..b",
        %(items[?(@.price <= -99.5 || !(@.tag == "x\\"y") && @.flag != null && @.ok == false)]),
        %(items[?(length(@.tags) && !empty(@.name) && type(@.id) && custom_fn(@.a, 42))]),
        "users[0].{id,firstName:profile.first_name,firstTag:tags[0]}",
        "tenants.$0.users[$1].orders[?(@.total >= $2 && @.code == $3)].sku",
      ]

      paths.each do |path_str|
        plan = Pathological::Plan.compile(path_str)
        bytes = plan.to_bytes
        decoded = Pathological::Plan.decode(bytes)
        decoded.should eq(plan)
        decoded.to_bytes.should eq(bytes)
      end
    end

    it "handles arbitrary keys with dots, brackets, spaces, and UTF-8 via Builder without escaping" do
      plan = Pathological.builder
        .key("a.b[0]")
        .key("hello world")
        .key("café 🚀")
        .build

      plan.key_only?.should be_true
      bytes = plan.to_bytes
      decoded = Pathological::Plan.decode(bytes)
      decoded.should eq(plan)

      ep = Pathological::EncodedPath.try_parse(bytes).not_nil!
      ep.size.should eq(3)
      ep.segment_string(0).should eq("a.b[0]")
      ep.segment_string(1).should eq("hello world")
      ep.segment_string(2).should eq("café 🚀")

      json = JSON.parse(%({"a.b[0]": {"hello world": {"café 🚀": 99}}}))
      nav = Pathological::JsonNavigator.new(json)
      nav.navigate(ep)
      nav.current_value.as_i.should eq(99)
    end

    it "executes parameterized plans directly on JsonNavigator and prevents path injection" do
      data = JSON.parse(%(
        {
          "sessions": {
            "s1": {
              "cart": [
                {"sku": "apple", "qty": 1, "active": true},
                {"sku": "laptop", "qty": 3, "active": true},
                {"sku": "mouse", "qty": 5, "active": false}
              ]
            },
            "..admin": {
              "role": "literal-key-not-recursive"
            }
          }
        }
      ))

      plan = Pathological::Plan.compile("sessions.$0.cart[?(@.qty > $1 && @.active == true)][*].sku")
      wire = plan.to_bytes
      decoded = Pathological::Plan.decode(wire)

      nav = Pathological::JsonNavigator.new(data)
      nav.navigate(decoded, ["s1", 2_i64] of Pathological::ParamValue)
      nav.current_value.as_a.map(&.as_s).should eq(["laptop"])

      # Re-run with different parameter values using the same decoded plan
      nav.reset
      nav.navigate(decoded, ["s1", 0_i64] of Pathological::ParamValue)
      nav.current_value.as_a.map(&.as_s).should eq(["apple", "laptop"])

      # Path injection safety: binding "..admin" into $0 looks up the literal key "..admin"
      safe_plan = Pathological::Plan.compile("sessions.$0.role")
      nav.reset
      nav.navigate(safe_plan, ["..admin"] of Pathological::ParamValue)
      nav.current_value.as_s.should eq("literal-key-not-recursive")

      # bind_into reuses caller scratch buffer
      scratch = Array(Pathological::PathSegment).new(8)
      safe_plan.bind_into(["..admin"] of Pathological::ParamValue, scratch)
      scratch.size.should eq(3)
      scratch[1].as(Pathological::KeySegment).key.should eq("..admin")
    end
  end

  describe Pathological::EncodedPath do
    it "returns nil for non-KEY_ONLY, empty, truncated, invalid UTF-8, or trailing-byte buffers" do
      Pathological::EncodedPath.try_parse(Bytes.empty).should be_nil
      Pathological::EncodedPath.try_parse(Pathological::Plan.compile(".").to_bytes).should be_nil
      Pathological::EncodedPath.try_parse(Pathological::Plan.compile("a[0]").to_bytes).should be_nil
      Pathological::EncodedPath.try_parse(Pathological::Plan.compile("a.$0").to_bytes).should be_nil

      valid = Pathological::Plan.compile("a.b").to_bytes
      Pathological::EncodedPath.try_parse(valid).should_not be_nil
      # Truncated
      Pathological::EncodedPath.try_parse(valid[0, valid.size - 1]).should be_nil
      # Trailing byte
      with_trailing = Bytes.new(valid.size + 1)
      valid.copy_to(with_trailing)
      with_trailing[valid.size] = 0_u8
      Pathological::EncodedPath.try_parse(with_trailing).should be_nil
      # Invalid UTF-8 in key
      bad_utf8 = hex_to_bytes("50 49 11 01 01 02 ff fe")
      Pathological::EncodedPath.try_parse(bad_utf8).should be_nil
    end
  end

  describe Pathological::PlanCache do
    it "caches decoded binary plans safely across concurrent fibers" do
      cache = Pathological::PlanCache.new
      wire = Pathological::Plan.compile("sessions.$0.cart[?(@.qty > $1)].sku").to_bytes

      done = Channel(Nil).new
      8.times do
        spawn do
          100.times do
            p = cache.decode(wire)
            p.param_count.should eq(2)
          end
          done.send(nil)
        end
      end
      8.times { done.receive }

      cache.hits.get.should be > 700_i64
      cache.misses.get.should be <= 8_i64
    end
  end

  describe "untrusted / hostile binary input validation" do
    it "rejects malformed headers, forged lengths, overlong varints, bad flags, and resource abuse" do
      bad_payloads = [
        hex_to_bytes(""),                           # empty
        hex_to_bytes("50 49 11"),                   # truncated header
        hex_to_bytes("00 00 11 00"),                # bad magic
        hex_to_bytes("50 49 21 00"),                # unsupported version 2
        hex_to_bytes("50 49 19 00"),                # reserved flag bit
        hex_to_bytes("50 49 13 01 01 08 00"),       # KEY_ONLY | HAS_PARAMS
        hex_to_bytes("50 49 15 01 03"),             # KEY_ONLY | HAS_COMPLEX
        hex_to_bytes("50 49 11 01 02 00"),          # non-KEY in KEY_ONLY
        hex_to_bytes("50 49 10 01 03"),             # complex tag without HAS_COMPLEX
        hex_to_bytes("50 49 10 01 08 00"),          # param tag without HAS_PARAMS
        hex_to_bytes("50 49 12 01 00 08 00"),       # ParamCount == 0
        hex_to_bytes("50 49 12 01 01 08 01"),       # param slot >= ParamCount
        hex_to_bytes("50 49 11 80 00"),             # overlong non-canonical varint
        hex_to_bytes("50 49 11 01 01 ff ff ff 0f"), # forged huge string length (no OOM)
        hex_to_bytes("50 49 14 01 07 ff ff ff 0f"), # forged huge multi-select field count
        hex_to_bytes("50 49 11 00 00"),             # trailing byte
        hex_to_bytes("50 49 11 01 01 02 ff fe"),    # invalid UTF-8
        hex_to_bytes("50 49 14 01 04 04"),          # invalid slice bound_flags
        hex_to_bytes("50 49 14 01 05 02"),          # invalid recursive has_key
        hex_to_bytes("50 49 14 01 7f"),             # unknown segment tag
        hex_to_bytes("50 49 14 01 06 7f"),          # unknown filter expr tag
        hex_to_bytes("50 49 14 01 06 40 99 00"),    # unknown built-in func id
      ]

      bad_payloads.each do |payload|
        expect_raises(Pathological::InvalidPathError) do
          Pathological::Plan.decode(payload)
        end
      end

      # Deep filter nesting exceeding max_filter_depth
      deep_io = IO::Memory.new
      deep_io.write(hex_to_bytes("50 49 14 01 06"))
      40.times { deep_io.write_byte(0x32_u8) } # 40 nested NOTs
      deep_io.write_byte(0x13_u8)              # TRUE
      expect_raises(Pathological::InvalidPathError) do
        Pathological::Plan.decode(deep_io.to_slice)
      end

      # Respects custom strict limits
      plan_bytes = Pathological::Plan.compile("a.b.c.d.e").to_bytes
      expect_raises(Pathological::InvalidPathError) do
        Pathological::Plan.decode(plan_bytes, Pathological::DecodeLimits.new(max_segments: 4))
      end
    end
  end

  describe "spec/ir_vectors.json cross-language conformance suite" do
    it "passes all valid and invalid IR vectors" do
      vectors = JSON.parse(File.read(File.join(__DIR__, "ir_vectors.json")))
      vectors["version"].as_i.should eq(1)

      vectors["valid"].as_a.each do |vec|
        expected = hex_to_bytes(vec["hex"].as_s)
        plan = if path_str = vec["path"].as_s?
                 Pathological::Plan.compile(path_str)
               else
                 b = Pathological.builder
                 vec["keys"].as_a.each { |k| b.key(k.as_s) }
                 b.build
               end

        plan.to_bytes.should eq(expected)
        plan.key_only?.should eq(vec["key_only"].as_bool)
        plan.has_params?.should eq(vec["has_params"].as_bool)
        plan.has_complex?.should eq(vec["has_complex"].as_bool)
        plan.param_count.should eq(vec["param_count"].as_i)

        decoded = Pathological::Plan.decode(expected)
        decoded.should eq(plan)
        decoded.to_bytes.should eq(expected)
      end

      vectors["invalid"].as_a.each do |vec|
        expect_raises(Pathological::InvalidPathError) do
          Pathological::Plan.decode(hex_to_bytes(vec["hex"].as_s))
        end
      end
    end
  end
end
