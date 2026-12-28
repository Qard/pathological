require "./pathological/sync_compat"
require "./pathological/errors"
require "./pathological/path_segment"
require "./pathological/filter_expression"
require "./pathological/dotted_path"
require "./pathological/filter_parser"
require "./pathological/path_parser"
require "./pathological/path_cache"
require "./pathological/plan"
require "./pathological/builder"
require "./pathological/navigator"
require "./pathological/json_navigator"

module Pathological
  VERSION = "0.2.0"

  def self.parse(path : String, max_segments : Int32? = nil) : Array(PathSegment)
    PathParser.parse(path, max_segments)
  end

  def self.parse_dotted(path : String | Bytes) : DottedPath?
    DottedPath.try_parse(path)
  end

  def self.join(segments : Array(PathSegment)) : String
    PathSegment.join_concrete(segments)
  end

  def self.compile(path : String, max_segments : Int32? = nil) : Plan
    Plan.compile(path, max_segments)
  end

  def self.decode_plan(bytes : Bytes, limits : DecodeLimits = DecodeLimits::DEFAULT) : Plan
    Plan.decode(bytes, limits)
  end

  def self.builder : Builder
    Builder.new
  end
end
