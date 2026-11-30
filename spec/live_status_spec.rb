require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "kitchen/driver/utm"

class UtmLiveStatusSpec < Minitest::Test
  UUID = "5ce3fefc-b68b-4f2e-a634-646295421d9a"
  OTHER_UUID = "035f7330-9087-4fe3-aa54-10829e589e25"

  class FakeUtm < Kitchen::Driver::Utm
    attr_accessor :inventory
    attr_reader :queries

    def initialize(config = {})
      super(config)
      @queries = []
    end

    private

    def command(*arguments, timeout: 30)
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
    @driver.inventory = JSON.generate([[OTHER_UUID, "stopped", "another\nVM"], [UUID.upcase, "started", "renamed\nVM"]])
    report = @driver.status(@state)
    assert_equal [true, "started", "driver", UUID.upcase], report.values_at(:live, :state, :source, :resource_id)
    assert_instance_of Time, Time.iso8601(report.fetch(:checked_at))
    assert_equal [["/usr/bin/osascript", "-e", Kitchen::Driver::UtmControl::INVENTORY_SCRIPT,
                   "/Applications/UTM.app"]], @driver.queries
  end

  def test_targets_the_bundle_of_the_configured_utmctl_symlink
    Dir.mktmpdir do |directory|
      app = File.join(File.realpath(directory), "UTM Test.app")
      tool = File.join(app, "Contents", "MacOS", "utmctl")
      FileUtils.mkdir_p(File.dirname(tool))
      File.write(tool, "")
      link = File.join(directory, "utmctl")
      File.symlink(tool, link)
      driver = FakeUtm.new(utmctl: link)
      driver.inventory = "[]"
      driver.status(@state)
      assert_equal app, driver.queries.first.last

      driver.inventory = UUID
      driver.send(:import_vm, "/tmp/staged.utm")
      assert_equal ["/tmp/staged.utm", app], driver.queries.last.last(2)
    end
  end

  def test_reports_a_stopped_vm_and_definitive_absence
    @driver.inventory = JSON.generate([[UUID, "stopped", "original"]])
    assert_equal [false, "stopped"], @driver.status(@state).values_at(:live, :state)

    @driver.inventory = "[]"
    assert_equal [false, "not_created", UUID], @driver.status(@state).values_at(:live, :state, :resource_id)
  end

  def test_unresolvable_cli_path_reports_unknown
    driver = FakeUtm.new(utmctl: "/bin/sh/utmctl")
    report = driver.status(@state)
    assert_equal [nil, "unknown", UUID], report.values_at(:live, :state, :resource_id)
    assert_match(/Could not resolve the configured utmctl path/, report[:message])
    assert_empty driver.queries
  end

  def test_failed_or_invalid_inventory_is_unknown
    ["", "{}", JSON.generate([[OTHER_UUID, "unavailable", "unrelated"]]),
     JSON.generate([[OTHER_UUID, "started", "one"], [OTHER_UUID.upcase, "stopped", "duplicate"]]),
     Kitchen::ActionFailed.new("UTM unavailable")].each do |inventory|
      @driver.inventory = inventory
      assert_equal [nil, "unknown", UUID], @driver.status(@state).values_at(:live, :state, :resource_id)
    end
  end
end
