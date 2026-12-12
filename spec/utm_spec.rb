require "minitest/autorun"
require "fileutils"
require "tmpdir"
require "kitchen/driver/utm"

class UtmSpec < Minitest::Test
  class FakeUtm < Kitchen::Driver::Utm
    attr_reader :events
    attr_accessor :vms

    def initialize(config = { ssh_host: "127.0.0.1", ssh_port: 2222 })
      super(config)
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

    def import_box(_, name, _folder)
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

    def check_forward_port(port)
      @events << [:check_forward_port, port]
    end
  end

  class StartLockProbe < FakeUtm
    attr_accessor :lock_path, :fail_start
    attr_reader :lock_held_at_start

    private

    def start_lock_path
      lock_path
    end

    def utmctl(*args, timeout:)
      if args.first == "start"
        File.open(lock_path, File::RDWR) do |observer|
          @lock_held_at_start = !observer.flock(File::LOCK_EX | File::LOCK_NB)
        end
        raise Kitchen::ActionFailed, "simulated UTM start failure" if fail_start
      end
      super
    end
  end

  class InstanceLockProbe < FakeUtm
    Instance = Struct.new(:name, :state_path)
    attr_accessor :instance
  end

  class DiskProbe < FakeUtm
    attr_accessor :fail_attachment, :attachment_identity

    private

    def state_file
      latest = @events.reverse.find { |event| event.first == :checkpoint }
      Struct.new(:read).new(latest.last)
    end

    def disk_images
      self
    end

    public

    def attach_blank_disk(uuid, size)
      @events << [:attach_blank_disk, uuid, size, Kitchen::Driver::UtmDiskAttachment.new(config[:kitchen_root], uuid).read]
      raise Kitchen::ActionFailed, "simulated attachment failure" if fail_attachment

      "test-drive"
    end

    def disk_image_path(_uuid, drive_id)
      File.join(config[:kitchen_root], "#{drive_id}.qcow2")
    end

    def disk_image_identity(_image)
      attachment_identity || [1, 2, 3, 4]
    end

    def resize_blank_disk(uuid, drive_id, _image, size)
      @events << [:resize_blank_disk, uuid, drive_id, size]
    end
  end

  class BootIsoProbe < FakeUtm
    attr_accessor :fail_attachment

    private

    def ensure_boot_iso(uuid, path)
      @events << [:ensure_boot_iso, uuid, path]
      raise Kitchen::ActionFailed, "simulated ISO attachment failure" if fail_attachment
    end
  end

  class SharedFolderProbe < FakeUtm
    private

    def update_shared_folder(uuid, source)
      @events << [:register_share, uuid, source]
    end
  end

  class NetworkModeProbe < FakeUtm
    def bridge_interfaces
      %w[en12 en14]
    end

    attr_accessor :network_valid

    private

    def verify_configured_network(uuid)
      @events << [:verify_configured_network, uuid]
      raise Kitchen::ActionFailed, "unexpected network" if network_valid == false
    end
  end

  class ReadinessProbe < FakeUtm
    attr_accessor :address_reports
    attr_reader :probes

    def initialize(config)
      super(config)
      @probes = []
    end

    def instance
      Struct.new(:transport).new({ port: 2222 })
    end

    private

    def utmctl(*args, timeout:)
      return address_reports.shift.to_s if args.first == "ip-address"

      super
    end

    def tcp_reachable?(host, port, timeout)
      @probes << [host, port, timeout]
      host == "192.0.2.20"
    end

    def sleep(seconds)
      super if address_reports.empty?
    end
  end

  class HaltProbe < FakeUtm
    attr_accessor :reported_state, :status_error

    private

    def utmctl(*args, timeout:)
      super
      return unless args.first == "status"

      if status_error
        error = status_error
        self.status_error = nil
        raise Kitchen::ActionFailed, error
      end

      reported_state
    end
  end

  class ReloadProbe < HaltProbe
    attr_accessor :fail_update

    private

    def command(*args, timeout: 30)
      @events << ["configuration", *args.last(4)]
      raise Kitchen::ActionFailed, "UTM rejected configuration" if fail_update
    end
  end

  class RebootProbe < FakeUtm
    attr_reader :guest_commands, :closed_connections, :connection_hosts, :guest_agent_targets
    attr_accessor :verification_failures, :addresses, :execute_delay, :cleanup_delay, :guest_boot_ids

    def initialize(config)
      super(config)
      @guest_commands = []
      @closed_connections = 0
      @connection_hosts = []
      @guest_agent_targets = []
      @guest_boot_ids = []
      @verification_failures = 0
    end

    def instance
      Struct.new(:transport).new(self)
    end

    def connection(state)
      @connection_hosts << state.fetch(:hostname)
      self
    end

    def execute(command)
      @guest_commands << Shellwords.split(command).fetch(2)
      Kernel.sleep(execute_delay) if execute_delay
      return if @guest_commands.size == 1 || verification_failures.zero?

      self.verification_failures -= 1
      raise Kitchen::Transport::TransportFailed, "guest is rebooting"
    end

    def cleanup!
      @closed_connections += 1
      Kernel.sleep(cleanup_delay) if cleanup_delay
    end

    private

    def command(*arguments, timeout:)
      @guest_agent_targets << arguments.fetch(3)
      guest_boot_ids.shift
    end

    def wait_for_ip(_uuid, _timeout)
      addresses.shift
    end

    def sleep(_seconds); end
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

  def test_boot_iso_is_checkpointed_and_verified_before_every_start
    Dir.mktmpdir do |root|
      file = File.join(root, "first boot.iso")
      File.write(file, "test data")
      file = File.realpath(file)
      driver = BootIsoProbe.new(kitchen_root: root, boot_iso: "first boot.iso", ssh_host: "127.0.0.1")
      driver.fail_attachment = true

      assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      uuid = @state.fetch(:utm_uuid)
      assert_equal file, driver.events.first.last.fetch(:utm_boot_iso)
      assert_equal [:ensure_boot_iso, uuid, file], driver.events.last
      assert_empty driver.events.select { |event| event.first == "start" }

      driver.fail_attachment = false
      driver.create(@state)
      assert_equal [[:ensure_boot_iso, uuid, file], ["start", uuid]], driver.events.last(2)
      assert_equal 1, driver.events.count { |event| event.first == :import }

      driver.destroy(@state)
      assert_equal "test data", File.read(file)
      refute @state.key?(:utm_boot_iso)
    end
  end

  def test_invalid_boot_iso_cannot_import_vm
    [false, "", "missing/path.iso"].each do |value|
      driver = BootIsoProbe.new(boot_iso: value, ssh_host: "127.0.0.1")
      error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_match(/driver.boot_iso must be a path/, error.message)
      assert_empty driver.events
    end
  end

  def test_boot_iso_configuration_cannot_change_on_existing_vm
    Dir.mktmpdir do |root|
      file = File.join(root, "another.iso")
      File.write(file, "test data")
      driver = BootIsoProbe.new(boot_iso: file, ssh_host: "127.0.0.1")
      @state[:utm_name] = "kitchen-existing"
      @state[:utm_boot_iso] = File.join(root, "previous.iso")

      error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_match(/Run kitchen destroy before changing driver.boot_iso/, error.message)
      assert_empty driver.events
    end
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

  def test_uses_forwarded_endpoint_and_persists_port_before_import
    driver = FakeUtm.new(ssh_forward_port: 23221)
    driver.create(@state)

    assert_equal 23221, driver.events.first.last[:utm_ssh_forward_port]
    assert_includes driver.events, [:check_forward_port, 23221]
    assert_equal ["127.0.0.1", 23221], @state.values_at(:hostname, :port)
    error = assert_raises(Kitchen::ActionFailed) do
      FakeUtm.new(ssh_forward_port: 23222).create(@state)
    end
    assert_match(/Run kitchen destroy before changing/, error.message)
    driver.destroy(@state)
    assert_empty @state
  end

  def test_checkpoints_headless_mode_and_requires_recreation_to_change_it
    driver = FakeUtm.new(headless: true, ssh_host: "127.0.0.1")
    driver.create(@state)

    assert_equal true, driver.events.first.last[:utm_headless]
    assert_equal true, @state[:utm_headless]
    error = assert_raises(Kitchen::ActionFailed) { FakeUtm.new.create(@state) }
    assert_match(/destroy before changing driver.headless/, error.message)
    driver.destroy(@state)
    refute @state.key?(:utm_headless)
  end

  def test_registers_a_readonly_share_before_start_and_mounts_afterward
    Dir.mktmpdir do |root|
      driver = SharedFolderProbe.new(kitchen_root: root, ssh_host: "127.0.0.1",
                                     synced_folders: [["data", "/mnt/fixtures", { create: true, readonly: true }]])
      driver.create(@state)

      uuid = @state.fetch(:utm_uuid)
      assert File.directory?(File.join(root, "data"))
      assert_equal "/mnt/fixtures", @state.fetch(:utm_shared_folder).fetch(:target)
      register = driver.events.index([:register_share, uuid, File.realpath(File.join(root, "data"))])
      assert_equal ["start", uuid], driver.events[register + 1]
      assert_equal ["exec", uuid, "--cmd", "/bin/true"], driver.events[register + 2]
      assert_equal ["exec", uuid], driver.events[register + 3].first(2)
      assert_equal ["/mnt/fixtures", "ro"], driver.events[register + 3].last(2)

      error = assert_raises(Kitchen::ActionFailed) { SharedFolderProbe.new.create(@state) }
      assert_match(/destroy before changing driver.synced_folders/, error.message)
      driver.destroy(@state)
      refute @state.key?(:utm_shared_folder)
      assert File.directory?(File.join(root, "data"))
    end
  end

  def test_rejects_multiple_active_synced_folders_before_import
    driver = SharedFolderProbe.new(synced_folders: [["fixtures", "/fixtures"], ["results", "/results"]])
    assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
    assert_empty driver.events
  end

  def test_records_host_only_mode_and_rejects_drift
    driver = NetworkModeProbe.new(network_mode: "host-only", ssh_host: "127.0.0.1")
    driver.create(@state)
    assert_equal "host-only", driver.events.first.last[:utm_network_mode]
    error = assert_raises(Kitchen::ActionFailed) { FakeUtm.new.create(@state) }
    assert_match(/destroy before changing driver.network_mode/, error.message)
    driver.destroy(@state)
    refute @state.key?(:utm_network_mode)
  end

  def test_host_only_rechecks_native_topology_before_start
    driver = NetworkModeProbe.new(network_mode: "host-only", ssh_host: "127.0.0.1")
    driver.network_valid = false
    assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
    assert_includes driver.events, [:verify_configured_network, @state[:utm_uuid]]
    refute driver.events.any? { |event| event.first == "start" }
  end

  def test_bridged_requires_an_explicit_eligible_interface
    [nil, "", false, "en99"].each do |interface|
      driver = NetworkModeProbe.new(network_mode: "bridged", bridge_interface: interface)
      error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_match(/driver.bridge_interface/, error.message)
      assert_empty driver.events
    end
  end

  def test_bridged_checkpoints_the_interface_and_rejects_changes
    driver = NetworkModeProbe.new(network_mode: "bridged", bridge_interface: "en12", ssh_host: "192.0.2.2")
    driver.create(@state)
    assert_equal "en12", driver.events.first.last[:utm_bridge_interface]
    assert_equal [[:verify_configured_network, @state[:utm_uuid]], ["start", @state[:utm_uuid]]], driver.events.last(2)

    error = assert_raises(Kitchen::ActionFailed) do
      NetworkModeProbe.new(network_mode: "bridged", bridge_interface: "en14").create(@state)
    end
    assert_match(/destroy before changing driver.bridge_interface/, error.message)
    driver.destroy(@state)
    refute @state.key?(:utm_bridge_interface)
  end

  def test_bridge_interface_is_only_for_bridged_mode_and_cannot_use_loopback_forwarding
    cases = [{ bridge_interface: "en12" },
             { network_mode: "bridged", bridge_interface: "en12", ssh_forward_port: 23221 }]
    cases.each do |options|
      driver = NetworkModeProbe.new(options)
      assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_empty driver.events
    end
  end

  def test_host_only_rejects_ssh_forwarding_before_creating_vm
    driver = FakeUtm.new(network_mode: "host-only", ssh_forward_port: 23221)
    error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
    assert_match(/cannot be combined with driver.ssh_forward_port/, error.message)
    assert_empty driver.events
  end

  def test_rejects_retargeted_synced_folder_before_touching_vm
    Dir.mktmpdir do |root|
      intended = File.join(root, "intended")
      other = File.join(root, "other")
      FileUtils.mkdir_p([intended, other])
      alias_path = File.join(root, "alias")
      File.symlink(intended, alias_path)
      driver = SharedFolderProbe.new(kitchen_root: root, ssh_host: "127.0.0.1", synced_folders: [["alias", "/fixtures"]])
      driver.create(@state)

      File.unlink(alias_path)
      File.symlink(other, alias_path)
      event_count = driver.events.size
      error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_match(/destroy before changing driver.synced_folders/, error.message)
      assert_equal event_count, driver.events.size
    end
  end

  def test_does_not_create_share_directory_after_parent_path_changes
    Dir.mktmpdir do |root|
      intended = File.join(root, "intended")
      other = File.join(root, "other")
      FileUtils.mkdir_p([intended, other])
      driver = SharedFolderProbe.new(kitchen_root: root, synced_folders: [["intended/new", "/fixtures", { create: true }]])
      folder = driver.send(:shared_folder, @state)
      File.rename(intended, File.join(root, "original"))
      File.symlink(other, intended)

      assert_raises(Kitchen::ActionFailed) { driver.send(:register_shared_folder, "ignored-uuid", folder) }
      refute File.exist?(File.join(other, "new"))
      assert_empty driver.events
    end
  end

  def test_validates_share_root_and_agent_timeout_before_import
    [{ target: "//..", timeout: 1 }, { target: "/fixtures", timeout: -1 }].each do |entry|
      driver = SharedFolderProbe.new(kitchen_root: Dir.tmpdir, ssh_host: "127.0.0.1", ip_timeout: entry[:timeout],
                                     synced_folders: [["data", entry[:target]]])
      assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_empty driver.events
    end
  end

  def test_utm_command_failure_is_valid_utf8_for_kitchen_logging
    error = assert_raises(Kitchen::ActionFailed) do
      @driver.send(:command, "/bin/sh", "-c", "printf 'UTM isn’t ready\\377' >&2; exit 1")
    end
    assert_equal Encoding::UTF_8, error.message.encoding
    assert error.message.valid_encoding?
    assert_includes error.message, "UTM isn’t ready"
  end

  def test_checkpoints_disposable_disk_before_first_boot_and_reuses_it
    Dir.mktmpdir do |root|
      driver = DiskProbe.new(kitchen_root: root, disk_size_mib: 48, ssh_host: "127.0.0.1")
      driver.create(@state)

      attach_index = driver.events.index { |event| event.first == :attach_blank_disk }
      assert_equal({ size_mib: 48, drive_id: nil }, driver.events[attach_index].last)
      assert_equal "test-drive", driver.events[attach_index + 1].last[:utm_blank_disk_id]
      assert_equal "start", driver.events[attach_index + 2].first
      stale_state = driver.events[attach_index - 1].last.dup
      driver.create(stale_state)
      assert_equal "test-drive", stale_state[:utm_blank_disk_id]
      assert_equal 1, driver.events.count { |event| event.first == :attach_blank_disk }
      assert_raises(Kitchen::ActionFailed) { DiskProbe.new(disk_size_mib: 64).create(@state) }

      driver.destroy(@state)
      refute @state.key?(:utm_blank_disk_id)
      refute @state.key?(:utm_disk_size_mib)
      assert_empty Dir.glob(File.join(root, ".kitchen", "utm-disks", "*"))
    end
  end

  def test_interrupted_attachment_cannot_add_another_disk_or_boot
    Dir.mktmpdir do |root|
      driver = DiskProbe.new(kitchen_root: root, disk_size_mib: 48, ssh_host: "127.0.0.1")
      driver.fail_attachment = true
      assert_raises(Kitchen::ActionFailed) { driver.create(@state) }

      stale_state = @state.dup
      changed_driver = DiskProbe.new(kitchen_root: root, disk_size_mib: 64, ssh_host: "127.0.0.1")
      assert_raises(Kitchen::ActionFailed) { changed_driver.create(stale_state) }
      driver.send(:checkpoint, stale_state)

      %i[create reload resume reboot].each do |action|
        error = assert_raises(Kitchen::ActionFailed) { driver.public_send(action, stale_state) }
        assert_match(/attachment was interrupted/, error.message)
      end
      assert_equal 1, driver.events.count { |event| event.first == :attach_blank_disk }
      refute driver.events.any? { |event| event.first == "start" }
    end
  end

  def test_resize_targets_the_recorded_drive_of_a_stopped_vm
    Dir.mktmpdir do |root|
      driver = DiskProbe.new(kitchen_root: root, disk_size_mib: 48, ssh_host: "127.0.0.1")
      driver.create(@state)
      uuid = @state.fetch(:utm_uuid)
      driver.resize_disk(@state, 64)
      assert_equal [:resize_blank_disk, uuid, "test-drive", 64], driver.events.last
      assert_equal 48, @state[:utm_disk_size_mib]

      error = assert_raises(Kitchen::ActionFailed) { driver.resize_disk(@state, 32) }
      assert_match(/Cannot shrink/, error.message)
      driver.attachment_identity = [1, 3, 3, 4]
      error = assert_raises(Kitchen::ActionFailed) { driver.resize_disk(@state, 80) }
      assert_match(/disk image was replaced/, error.message)
      driver.vms = [[uuid, "started", "managed"]]
      error = assert_raises(Kitchen::ActionFailed) { driver.resize_disk(@state, 80) }
      assert_match(/Shut down the UTM VM/, error.message)
      assert_equal 1, driver.events.count { |event| event.first == :resize_blank_disk }
    end
  end

  def test_resize_requires_a_completed_owned_attachment
    Dir.mktmpdir do |root|
      driver = DiskProbe.new(kitchen_root: root, ssh_host: "127.0.0.1")
      driver.create(@state)
      error = assert_raises(Kitchen::ActionFailed) { driver.resize_disk(@state, 64) }
      assert_match(/No verified Kitchen disk attachment/, error.message)
      refute driver.events.any? { |event| event.first == :resize_blank_disk }
    end
  end

  def test_rejects_sizes_that_would_overflow_utm_byte_conversion
    size = 2**43
    driver = DiskProbe.new(disk_size_mib: size, ssh_host: "127.0.0.1")
    assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
    assert_raises(Kitchen::ActionFailed) { driver.resize_disk(@state, size) }
    assert_empty driver.events
  end

  def test_rejects_changed_headless_mode_before_powering_on_existing_vm
    driver = FakeUtm.new(headless: true)
    state = { utm_uuid: "ab2900f1-9f65-4091-83ac-f86601e01773" }
    %i[create reload resume reboot].each do |action|
      error = assert_raises(Kitchen::ActionFailed) { driver.public_send(action, state) }
      assert_match(/destroy before changing driver.headless/, error.message)
    end
    assert_empty driver.events
  end

  def test_rejects_invalid_sizing_before_creating_vm
    [{ cpus: 0 }, { memory: "1536" }].each do |invalid_config|
      driver = FakeUtm.new(invalid_config)
      error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert_match(/driver\.#{invalid_config.keys.first} must be a positive integer/, error.message)
      assert_empty driver.events
      assert_empty @state
    end
  end

  def test_rejects_disk_byte_size_overflow_before_creating_vm
    driver = FakeUtm.new(disk_size_mib: Kitchen::Driver::Utm::MAX_DISK_SIZE_MIB + 1)

    error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }

    assert_match(/driver\.disk_size_mib must be an integer/, error.message)
    assert_empty driver.events
    assert_empty @state
  end

  def test_lifecycle_lock_serializes_one_instance_and_releases_on_failure
    Dir.mktmpdir do |root|
      state_dir = File.join(root, "instance-state")
      first = InstanceLockProbe.new(kitchen_root: File.join(root, "configured-root"))
      first.instance = InstanceLockProbe::Instance.new("first", File.join(state_dir, "first.yml"))
      second = InstanceLockProbe.new(kitchen_root: root)
      second.instance = InstanceLockProbe::Instance.new("second", File.join(state_dir, "second.yml"))
      path = "#{first.instance.state_path}.utm.lock"

      assert_raises(Errno::EIO) do
        first.with_instance_lifecycle do
          File.open(path, File::RDWR) do |observer|
            refute observer.flock(File::LOCK_EX | File::LOCK_NB)
          end
          assert_equal :unrelated_transition, second.with_instance_lifecycle { :unrelated_transition }
          raise Errno::EIO, "injected lifecycle failure"
        end
      end

      inode = File.stat(path).ino
      assert_equal :retried, first.with_instance_lifecycle { :retried }
      assert_equal inode, File.stat(path).ino
    end
  end

  def test_lifecycle_lock_rejects_a_symlink_without_running_the_action
    Dir.mktmpdir do |root|
      driver = InstanceLockProbe.new(kitchen_root: root)
      driver.instance = InstanceLockProbe::Instance.new("fixture", File.join(root, ".kitchen", "fixture.yml"))
      path = "#{driver.instance.state_path}.utm.lock"
      FileUtils.mkdir_p(File.dirname(path))
      target = File.join(root, "unrelated")
      File.write(target, "unchanged")
      File.symlink(target, path)

      error = assert_raises(Kitchen::ActionFailed) do
        driver.with_instance_lifecycle { flunk "Lock failure started the action" }
      end
      assert_match(/UTM lifecycle lock for fixture/, error.message)
      assert_equal "unchanged", File.read(target)
    end
  end

  def test_start_holds_shared_lock_and_failure_releases_it
    Dir.mktmpdir do |directory|
      driver = StartLockProbe.new
      driver.lock_path = File.join(directory, "shared-start.lock")
      driver.fail_start = true
      assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
      assert driver.lock_held_at_start
      File.open(driver.lock_path, File::RDWR) do |observer|
        assert observer.flock(File::LOCK_EX | File::LOCK_NB)
      end

      driver.fail_start = false
      driver.create(@state)
      assert driver.lock_held_at_start
      assert_equal "127.0.0.1", @state[:hostname]
    end
  end

  def test_suspends_and_resumes_only_the_recorded_vm
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    state = { utm_uuid: uuid, hostname: "127.0.0.1", port: 23221, last_action: "verify" }.freeze
    @driver.vms = [[uuid.upcase, "started", "renamed VM"]]
    assert_nil @driver.suspend(state)
    assert_equal [["suspend", uuid.upcase]], @driver.events

    @driver.vms.first[1] = "paused"
    assert_nil @driver.suspend(state)
    assert_nil @driver.resume(state)
    assert_equal [["suspend", uuid.upcase], ["start", uuid.upcase]], @driver.events

    @driver.vms.first[1] = "started"
    assert_nil @driver.resume(state)
    assert_equal 2, @driver.events.size
  end

  def test_resume_does_not_boot_a_stopped_or_unowned_vm
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    @driver.vms = [[uuid, "stopped", "original"]]
    assert_raises(Kitchen::ActionFailed) { @driver.resume(utm_name: "original") }
    assert_raises(Kitchen::ActionFailed) { @driver.resume(utm_uuid: uuid) }
    assert_empty @driver.events
  end

  def test_halt_requests_shutdown_and_confirms_the_existing_vm_stopped
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = HaltProbe.new(graceful_halt_timeout: 1)
    driver.vms = [[uuid, "started", "renamed VM"]]
    driver.reported_state = "stopped"
    state = { utm_uuid: uuid, last_action: "verify" }.freeze

    assert_nil driver.halt(state)
    assert_equal [["stop", uuid, "--request"], ["status", uuid]], driver.events

    driver.vms.first[1] = "stopped"
    assert_nil driver.halt(state)
    assert_equal 2, driver.events.size
  end

  def test_halt_times_out_without_forcing_a_guest_that_ignores_the_request
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = HaltProbe.new(graceful_halt_timeout: 0.1)
    driver.vms = [[uuid, "started", "original"]]
    driver.reported_state = "started"
    driver.status_error = "temporary backend error"

    error = assert_raises(Kitchen::ActionFailed) { driver.halt(utm_uuid: uuid) }
    assert_match(/did not shut down within 0.1 seconds/, error.message)
    assert_match(/temporary backend error/, error.message)
    assert_equal [["stop", uuid, "--request"]], driver.events.select { |event| event.first == "stop" }
  end

  def test_halt_can_recover_from_a_failed_status_query
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = HaltProbe.new(graceful_halt_timeout: 3)
    driver.vms = [[uuid, "stopping", "original"]]
    driver.status_error = "temporary backend error"
    driver.reported_state = "stopped"

    assert_nil driver.halt(utm_uuid: uuid)
    assert_equal [["status", uuid], ["status", uuid]], driver.events
  end

  def test_reload_applies_sizing_and_keeps_existing_vm_and_state
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = ReloadProbe.new(cpus: 3, memory: 1536, ssh_forward_port: 23221, utmctl: "/bin/sh")
    driver.vms = [[uuid, "stopped", "renamed VM"]]
    state = { utm_uuid: uuid, utm_name: "original", utm_ssh_forward_port: 23221, last_action: "verify",
              hostname: "old", port: 22 }

    driver.reload(state)

    assert_equal [:check_forward_port, 23221], driver.events[0]
    assert_equal ["configuration", uuid, "3", "1536", ""], driver.events[1]
    assert_equal ["start", uuid], driver.events[2]
    assert_equal [uuid, "verify", "127.0.0.1", 23221], state.values_at(:utm_uuid, :last_action, :hostname, :port)
  end

  def test_reload_sends_sizing_to_the_app_found_on_path
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    previous_path = ENV["PATH"]
    Dir.mktmpdir("utm-reload-app-") do |directory|
      app = File.join(File.realpath(directory), "Alternate UTM.app")
      bin = File.join(app, "Contents", "MacOS")
      executable = File.join(bin, "utmctl")
      FileUtils.mkdir_p(bin)
      File.write(executable, "#!/bin/sh\n")
      File.chmod(0o755, executable)
      ENV["PATH"] = bin
      driver = ReloadProbe.new(cpus: 3, ssh_host: "127.0.0.1", utmctl: "utmctl")
      driver.vms = [[uuid, "stopped", "original"]]

      driver.reload(utm_uuid: uuid)

      assert_equal [["configuration", uuid, "3", "", app], ["start", uuid]], driver.events
    end
  ensure
    ENV["PATH"] = previous_path
  end

  def test_reload_leaves_the_vm_stopped_if_sizing_fails
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = ReloadProbe.new(cpus: 3, ssh_host: "127.0.0.1", utmctl: "/bin/sh")
    driver.vms = [[uuid, "stopped", "original"]]
    driver.fail_update = true
    state = { utm_uuid: uuid, hostname: "old", port: 22, last_action: "verify" }

    error = assert_raises(Kitchen::ActionFailed) { driver.reload(state) }
    assert_equal "UTM rejected configuration", error.message
    assert_equal ["configuration"], driver.events.map(&:first)
    assert_equal({ utm_uuid: uuid, last_action: "verify" }, state)
  end

  def test_reboot_uses_a_guest_boot_marker_and_reconnects
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = RebootProbe.new(reboot_timeout: 1, utmctl: "/bin/sh")
    driver.vms = [[uuid, "started", "original"]]
    driver.verification_failures = 1
    driver.addresses = %w[192.0.2.10 192.0.2.10 192.0.2.20]
    old_boot = "12755e8d-42ae-41d0-83f3-0796169b13d8"
    new_boot = "cd74765a-b8ab-4cba-a795-89968ff255c0"
    driver.guest_boot_ids = [old_boot, new_boot, new_boot]
    state = { utm_uuid: uuid, hostname: "192.0.2.200", last_action: "verify" }

    assert_nil driver.reboot(state)
    submit, first_check, second_check, cleanup = driver.guest_commands
    assert_includes submit, "systemctl reboot"
    assert submit.start_with?("test \"$(cat /proc/sys/kernel/random/boot_id)\" = #{old_boot} || ")
    marker = submit[%r{/var/tmp/kitchen-utm-reboot-[a-f0-9-]+}]
    assert_includes first_check, marker
    assert_includes first_check, 'current_boot=$(cat /proc/sys/kernel/random/boot_id)'
    assert_includes first_check, 'test "$current_boot" != "$previous_boot"'
    assert_includes first_check, "test \"$previous_boot\" = #{old_boot}"
    assert_includes first_check, "test \"$current_boot\" = #{new_boot}"
    assert_equal first_check, second_check
    refute_includes first_check, "rm "
    assert_equal "rm -f -- #{marker}", cleanup
    assert_equal %w[192.0.2.10 192.0.2.10 192.0.2.20 192.0.2.20], driver.connection_hosts
    assert_equal({ utm_uuid: uuid, hostname: "192.0.2.20", last_action: "verify" }, state)
    assert_equal 4, driver.closed_connections
    assert_equal [uuid, uuid, uuid], driver.guest_agent_targets
    assert_empty driver.events
  end

  def test_reboot_refuses_discovery_when_the_guest_agent_does_not_prove_identity
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = RebootProbe.new(reboot_timeout: 1, utmctl: "/bin/sh")
    driver.vms = [[uuid, "started", "original"]]
    driver.addresses = ["192.0.2.10"]
    driver.guest_boot_ids = ["invalid"]
    state = { utm_uuid: uuid, hostname: "192.0.2.200" }

    error = assert_raises(Kitchen::ActionFailed) { driver.reboot(state) }

    assert_match(/invalid boot ID/, error.message)
    assert_empty driver.guest_commands
    assert_equal({ utm_uuid: uuid, hostname: "192.0.2.200" }, state)
  end

  def test_reboot_does_not_use_ssh_for_a_stopped_vm
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = RebootProbe.new(reboot_timeout: 1)
    driver.vms = [[uuid, "stopped", "original"]]

    assert_raises(Kitchen::ActionFailed) { driver.reboot(utm_uuid: uuid, hostname: "127.0.0.1") }
    assert_empty driver.guest_commands
  end

  def test_reboot_deadline_also_bounds_ssh_cleanup
    uuid = "ab2900f1-9f65-4091-83ac-f86601e01773"
    driver = RebootProbe.new(reboot_timeout: 0.1, ssh_host: "127.0.0.1")
    driver.vms = [[uuid, "started", "original"]]
    driver.execute_delay = 1
    driver.cleanup_delay = 1
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    error = assert_raises(Kitchen::ActionFailed) { driver.reboot(utm_uuid: uuid) }
    assert_match(/did not confirm a new guest boot/, error.message)
    assert_equal 1, driver.closed_connections
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 0.75
  end

  def test_uses_first_reachable_reported_ipv4_and_transport_port
    driver = ReadinessProbe.new(ip_timeout: 1)
    driver.address_reports = ["::1 127.0.0.1 192.0.2.10 192.0.2.10 192.0.2.20"]
    driver.create(@state)

    assert_equal "192.0.2.20", @state[:hostname]
    assert_equal [["192.0.2.10", 2222], ["192.0.2.20", 2222]], driver.probes.map { |probe| probe.first(2) }
    assert driver.probes.all? { |probe| probe.last.positive? && probe.last <= 0.5 }
  end

  def test_discovery_failure_names_the_ssh_port_and_override
    driver = ReadinessProbe.new(ip_timeout: 0.1, ssh_port: 2201)
    driver.address_reports = ["192.0.2.10"]

    error = assert_raises(Kitchen::ActionFailed) { driver.create(@state) }
    assert_match(/SSH port 2201.*driver.ssh_forward_port/, error.message)
    assert_equal 2201, driver.probes.first[1]
    assert_nil @state[:hostname]
  end

  def test_retries_when_an_address_is_reported_before_ssh_is_ready
    driver = ReadinessProbe.new(ip_timeout: 1)
    driver.address_reports = ["192.0.2.10", "192.0.2.20"]
    driver.create(@state)

    assert_equal "192.0.2.20", @state[:hostname]
    assert_equal %w[192.0.2.10 192.0.2.20], driver.probes.map(&:first)
  end
end
