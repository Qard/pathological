require "./spec_helper"

describe Pathological do
  describe "version" do
    it "has a version number" do
      Pathological::VERSION.should_not be_nil
    end
  end
end
