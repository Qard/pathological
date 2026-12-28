{% if compare_versions(Crystal::VERSION, "1.19.0") >= 0 %}
  require "sync"

  module Pathological
    # :nodoc:
    alias InternalMutex = Sync::Mutex
  end
{% else %}
  module Pathological
    # :nodoc:
    alias InternalMutex = Mutex
  end
{% end %}
