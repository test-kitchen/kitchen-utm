require "minitest/autorun"
require "kitchen/driver/utm"

class UtmSpec < Minitest::Test
  class FakeUtm < Kitchen::Driver::Utm
    attr_reader :events
    attr_accessor :vms

    def initialize
      super(ssh_host: "127.0.0.1", ssh_port: 2222)
      @events = []
      @vms = []
    end

    private

    def checkpoint(state)
      @events << [:checkpoint, state.dup]
    end

    def box_source(*)
      "fixture.box"
    end

    def import_box(_, name)
      uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
      @vms << [uuid, "stopped", name]
      @events << [:import, uuid]
      uuid
    end

    def registered_vms
      @vms
    end

    def utmctl(*args, timeout:)
      @events << args
    end
  end

  def setup
    @driver = FakeUtm.new
    @state = {}
  end

  def test_checkpoints_identity_before_start_and_configures_ssh
    @driver.create(@state)
    before_import, import, before_start, start = @driver.events
    assert_match(/kitchen-/, before_import.last.fetch(:utm_name))
    assert_equal [:import, @state.fetch(:utm_uuid)], import
    assert_equal @state.fetch(:utm_uuid), before_start.last.fetch(:utm_uuid)
    assert_equal ["start", @state.fetch(:utm_uuid)], start
    assert_equal "127.0.0.1", @state[:hostname]
    assert_equal 2222, @state[:port]
  end

  def test_recovers_import_by_name_and_destroys_by_uuid_after_rename
    @state[:utm_name] = "kitchen-recovery"
    @driver.vms = [["owned", "started", "kitchen-recovery"], ["other", "started", "other VM"]]
    @driver.create(@state)
    assert_equal "owned", @state[:utm_uuid]
    @driver.vms.first[2] = "Renamed VM"

    @driver.destroy(@state)
    assert_equal [["stop", "owned", "--force"], ["delete", "owned"]], @driver.events.last(2)
    assert_empty @state
  end
end
