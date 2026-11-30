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
    @directory = Dir.mktmpdir
    @app = File.join(File.realpath(@directory), "UTM Fixture.app")
    @tool = File.join(@app, "Contents", "MacOS", "utmctl")
    FileUtils.mkdir_p(File.dirname(@tool))
    File.write(@tool, "")
    File.chmod(0o700, @tool)
    @driver = FakeUtm.new(utmctl: @tool)
    @state = { utm_uuid: UUID, utm_name: "original" }.freeze
  end

  def teardown
    FileUtils.remove_entry(@directory)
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
                   @app]], @driver.queries
  end

  def test_targets_the_bundle_of_the_configured_utmctl_symlink
    link = File.join(@directory, "utmctl")
    File.symlink(@tool, link)
    driver = FakeUtm.new(utmctl: link)
    driver.inventory = "[]"
    driver.status(@state)
    assert_equal @app, driver.queries.first.last

    driver.inventory = UUID
    driver.send(:import_vm, "/tmp/staged.utm")
    assert_equal ["/tmp/staged.utm", @app], driver.queries.last.last(2)
  end

  def test_resolves_an_executable_on_path
    link = File.join(@directory, "test-utmctl-on-path")
    File.symlink(@tool, link)
    previous_path = ENV["PATH"]
    ENV["PATH"] = @directory
    driver = FakeUtm.new(utmctl: File.basename(link))
    driver.inventory = "[]"

    assert_equal "not_created", driver.status(@state)[:state]
    assert_equal @app, driver.queries.first.last
  ensure
    ENV["PATH"] = previous_path
  end

  def test_a_valid_unbundled_wrapper_can_use_the_default_app
    wrapper = File.join(@directory, "wrapper")
    File.write(wrapper, "")
    File.chmod(0o700, wrapper)
    driver = FakeUtm.new(utmctl: wrapper)
    driver.inventory = "[]"

    assert_equal "not_created", driver.status(@state)[:state]
    assert_equal "", driver.queries.first.last
  end

  def test_reports_a_stopped_vm_and_definitive_absence
    @driver.inventory = JSON.generate([[UUID, "stopped", "original"]])
    assert_equal [false, "stopped"], @driver.status(@state).values_at(:live, :state)

    @driver.inventory = "[]"
    assert_equal [false, "not_created", UUID], @driver.status(@state).values_at(:live, :state, :resource_id)
  end

  def test_unresolvable_cli_path_blocks_inventory_and_import
    missing_in_app = File.join(File.dirname(@tool), "missing-utmctl")
    unbundled_missing = File.join(@directory, "missing-utmctl")
    nonexecutable = File.join(@directory, "nonexecutable-utmctl")
    File.write(nonexecutable, "")
    File.chmod(0o600, nonexecutable)
    [missing_in_app, unbundled_missing, nonexecutable, "/bin/sh/utmctl", nil, 123, ""].each do |value|
      driver = FakeUtm.new(utmctl: value)
      driver.inventory = "[]"

      report = driver.status(@state)
      assert_equal [nil, "unknown", UUID], report.values_at(:live, :state, :resource_id)
      assert_match(/Could not resolve the configured utmctl path/, report[:message])
      assert_raises(Kitchen::ActionFailed) { driver.send(:import_vm, "/tmp/staged.utm") }
      assert_empty driver.queries
    end
  end

  def test_native_failure_with_unicode_arguments_preserves_the_error
    driver = Kitchen::Driver::Utm.new
    error = assert_raises(Kitchen::ActionFailed) do
      driver.send(:command, RbConfig.ruby, "-e", 'STDERR.write("échec"); exit 1', "/tmp/é.app")
    end
    assert_match(/échec/, error.message)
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
