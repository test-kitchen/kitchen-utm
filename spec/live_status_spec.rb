require "minitest/autorun"
require "kitchen/driver/utm"

class UtmLiveStatusSpec < Minitest::Test
  UUID = "5ce3fefc-b68b-4f2e-a634-646295421d9a"
  HEADER = "UUID                                 Status   Name\n"

  class FakeUtm < Kitchen::Driver::Utm
    attr_accessor :inventory
    attr_reader :queries

    def initialize
      super
      @queries = []
    end

    private

    def utmctl(*arguments, timeout: 30)
      @queries << arguments
      raise inventory if inventory.is_a?(Exception)

      inventory
    end
  end

  def setup
    @driver = FakeUtm.new
    @state = { utm_uuid: UUID, utm_name: "original" }.freeze
  end

  def test_unrecorded_instance_does_not_query_utm
    report = @driver.status({})
    assert_equal [false, "not_created"], report.values_at(:live, :state)
    assert_empty @driver.queries
  end

  def test_matches_the_renamed_running_vm_by_uuid
    @driver.inventory = "#{HEADER}#{UUID.upcase} started  renamed VM"
    report = @driver.status(@state)
    assert_equal [true, "started", "driver", UUID.upcase], report.values_at(:live, :state, :source, :resource_id)
    assert_instance_of Time, Time.iso8601(report.fetch(:checked_at))
    assert_equal [["list"]], @driver.queries
  end

  def test_reports_a_stopped_vm_and_definitive_absence
    @driver.inventory = "#{HEADER}#{UUID} stopped  original"
    assert_equal [false, "stopped"], @driver.status(@state).values_at(:live, :state)

    @driver.inventory = HEADER
    assert_equal [false, "not_created", UUID], @driver.status(@state).values_at(:live, :state, :resource_id)
  end

  def test_failed_or_invalid_inventory_is_unknown
    ["", "#{HEADER}invalid row", "#{HEADER}#{UUID} unavailable  original",
     Kitchen::ActionFailed.new("UTM unavailable")].each do |inventory|
      @driver.inventory = inventory
      assert_equal [nil, "unknown", UUID], @driver.status(@state).values_at(:live, :state, :resource_id)
    end
  end
end
