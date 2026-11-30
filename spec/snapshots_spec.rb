require "minitest/autorun"
require "kitchen/driver/utm"

class UtmSnapshotsSpec < Minitest::Test
  VM_ID = "88209AD6-8D3A-473E-B58F-B0938BE0F71E"
  SNAPSHOT_ID = "4AB84831-3E12-4546-ADDD-D0111BCEC5E1"

  class FakeDriver < Kitchen::Driver::Utm
    attr_accessor :vm_status, :snapshot_output
    attr_reader :calls, :state_at_restore

    def initialize(directory, utmctl: "/bin/sh")
      super(kitchen_root: directory, utmctl: utmctl)
      @calls = []
      @vm_status = "stopped"
    end

    def instance
      Struct.new(:name).new("default-linux")
    end

    private

    def registered_vms
      [[VM_ID, vm_status, "renamed after import"]]
    end

    def command(*arguments, timeout:)
      operation = arguments.fetch(3)
      @calls << arguments + [timeout]
      @state_at_restore = snapshot_state_file.read if operation == "restore"
      %w[save list].include?(operation) ? snapshot_output : "[]"
    end
  end

  def setup
    @root = Dir.mktmpdir
    @driver = FakeDriver.new(@root)
    @state_file = Kitchen::StateFile.new(@root, "default-linux")
    @state = { utm_uuid: VM_ID, utm_name: "old name", hostname: "127.0.0.1", port: 23231,
               utm_ssh_forward_port: 23231, last_action: "verify", box_cache_lease: "retain" }
    @state_file.write(@state)
    @name = "quoted \"snapshot\"\n☃"
    @driver.snapshot_output = JSON.generate([[SNAPSHOT_ID, @name, false, false]])
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_lists_and_saves_using_the_managed_uuid
    expected = { id: SNAPSHOT_ID, name: @name, includes_running_state: false, data_missing: false }

    assert_equal [expected], @driver.list_snapshots
    assert_equal expected, @driver.save_snapshot(@name)
    save = @driver.calls.last
    assert_equal ["/usr/bin/osascript", "-e"], save.first(2)
    refute_includes save.fetch(2), @name
    assert_equal ["save", VM_ID, @name], save[3, 3]
    assert_equal "", save.fetch(6)
    assert_equal @state, @state_file.read
  end

  def test_snapshot_operations_target_the_app_of_the_configured_executable
    app = File.join(File.realpath(@root), "Alternate UTM.app")
    executable = File.join(app, "Contents", "MacOS", "utmctl")
    FileUtils.mkdir_p(File.dirname(executable))
    File.write(executable, "#!/bin/sh\n")
    File.chmod(0o755, executable)
    symlink = File.join(@root, "utmctl-link")
    File.symlink(executable, symlink)
    driver = FakeDriver.new(@root, utmctl: symlink)
    driver.snapshot_output = @driver.snapshot_output

    driver.save_snapshot(@name)
    driver.list_snapshots
    driver.restore_snapshot(SNAPSHOT_ID)
    driver.delete_snapshot(SNAPSHOT_ID)

    assert_equal %w[save list list restore list delete], driver.calls.map { |call| call.fetch(3) }
    assert_equal [app], driver.calls.map { |call| call.fetch(6) }.uniq
  end

  def test_restore_clears_transport_and_progress_before_switch
    @driver.restore_snapshot("{#{SNAPSHOT_ID.downcase}}")

    expected = @state.except(:last_action, :hostname, :port)
    assert_equal expected, @driver.state_at_restore
    assert_equal expected, @state_file.read
    assert_equal ["restore", VM_ID, SNAPSHOT_ID], @driver.calls.last[3, 3]
  end

  def test_restore_refuses_running_vm_or_missing_snapshot_data
    @driver.vm_status = "started"
    assert_match(/Shut down/, assert_raises(Kitchen::ActionFailed) { @driver.restore_snapshot(SNAPSHOT_ID) }.message)
    assert_empty @driver.calls

    @driver.vm_status = "stopped"
    @driver.snapshot_output = JSON.generate([[SNAPSHOT_ID, @name, false, true]])
    assert_match(/data is missing/, assert_raises(Kitchen::ActionFailed) { @driver.restore_snapshot(SNAPSHOT_ID) }.message)
    assert_equal ["list"], @driver.calls.map { |call| call.fetch(3) }
    assert_equal @state, @state_file.read
  end

  def test_delete_requires_a_snapshot_owned_by_the_managed_vm
    @driver.snapshot_output = "[]"
    assert_match(/was not found/, assert_raises(Kitchen::ActionFailed) { @driver.delete_snapshot(SNAPSHOT_ID) }.message)
    assert_equal ["list"], @driver.calls.map { |call| call.fetch(3) }

    @driver.snapshot_output = JSON.generate([[SNAPSHOT_ID, @name, false, true]])
    @driver.delete_snapshot(SNAPSHOT_ID)
    assert_equal ["delete", VM_ID, SNAPSHOT_ID], @driver.calls.last[3, 3]
    assert_equal @state, @state_file.read
  end

  def test_refuses_operations_without_a_registered_managed_uuid
    @state_file.write(utm_name: "uncheckpointed-import")

    assert_match(/No managed UTM VM/, assert_raises(Kitchen::ActionFailed) { @driver.list_snapshots }.message)
    assert_empty @driver.calls
  end

  def test_refuses_malformed_snapshot_inventory
    @driver.snapshot_output = JSON.generate([[SNAPSHOT_ID, @name, "false", false]])

    assert_match(/Invalid UTM snapshot inventory/, assert_raises(Kitchen::ActionFailed) { @driver.list_snapshots }.message)
  end

  def test_preserves_native_diagnostic_for_unicode_snapshot_arguments
    driver = Kitchen::Driver::Utm.new
    error = assert_raises(Kitchen::ActionFailed) do
      driver.send(:command, "/bin/sh", "-c", "printf 'UTM isn’t ready\\377' >&2; exit 1", "probe", @name)
    end
    assert error.message.valid_encoding?
    assert_includes error.message, "UTM isn’t ready"
  end
end
