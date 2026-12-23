require "minitest/autorun"
require "tmpdir"
require "kitchen/driver/utm"

class UtmPublishSpec < Minitest::Test
  URL = "https://boxes.example.test"
  BOX = "example/linux"
  VERSION = "1.2.3"
  RELEASE = "#{URL}/api/v1/box/#{BOX}"

  class Registry
    attr_accessor :fail, :active, :version, :on_prepare
    attr_reader :events

    def initialize
      @version = VERSION
      @events = []
    end

    def coordinates
      [URL, BOX, version, "utm", "arm64"]
    end

    def release_key
      Digest::SHA256.hexdigest(coordinates.first(3).join("\0"))
    end

    def prepare(resume:)
      @events << [:prepare, resume]
      raise Kitchen::ActionFailed, "already active" if active && !resume

      on_prepare&.call
      active ? "active" : "unreleased"
    end

    def publish(path, active:, checksum:)
      @events << [:publish, active, checksum, File.binread(path)]
      yield "upload progress"
      raise Kitchen::ActionFailed, "download failed" if fail

      RELEASE
    end

    def verify_release(checksum, bytes)
      @events << [:verify, checksum, bytes]
      RELEASE
    end
  end

  class Driver < Kitchen::Driver::Utm
    attr_accessor :inventory, :architecture, :registry
    attr_reader :messages
    attr_writer :test_file

    def initialize(root, sealed: true, **options)
      super({ kitchen_root: root, publish_url: URL, publish_box: BOX, publish_version: VERSION,
        publish_sealed: sealed }.merge(options))
      @architecture = "aarch64"
      @messages = []
    end

    def instance
      Struct.new(:name, :state_path).new("image", File.join(config[:kitchen_root], ".kitchen", "image.yml"))
    end

    private

    def state_file
      @test_file || super
    end

    def publication_registry
      registry || super
    end

    def registered_vms
      inventory
    end

    def command(executable, *args, timeout:)
      raise "unexpected command" unless executable == "/usr/bin/osascript" && args[2] == inventory.first.first

      architecture
    end

    def utm_app_path
      ""
    end

    def package_helper
      :publisher
    end

    def info(message)
      @messages << message
    end
  end

  class Package
    attr_reader :exports

    def initialize
      @exports = 0
    end

    def publish(source, path)
      @exports += 1
      source.verify
      File.open(path, "wx", 0o600) { |file| file.write("export #{@exports}") }
    end
  end

  def setup
    @root = Dir.mktmpdir
    @file = Kitchen::StateFile.new(@root, "image")
    @state = { utm_uuid: SecureRandom.uuid, instance_session_id: SecureRandom.uuid, last_action_id: SecureRandom.uuid,
      last_action: "verify", last_error: nil, hostname: "127.0.0.1" }
    @file.write(@state)
    @package = Package.new
    @registry = Registry.new
    @driver = Driver.new(@root)
    # Exercise the publication protocol on older Core CI jobs too.
    @file.define_singleton_method(:write_atomically) { |state| write(state) } unless @file.respond_to?(:write_atomically)
    @driver.test_file = @file
    @driver.registry = @registry
    @driver.inventory = [[@state[:utm_uuid], "stopped", "renamed"]]
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_shared_client_configuration_and_compatibility
    token = ENV.delete("KITCHEN_CINC_BOXES_TOKEN")
    unless @file.respond_to?(:with_publication_lock)
      assert_match(/Test Kitchen/, assert_raises(Kitchen::ActionFailed) { Driver.new(@root).publish(@state) }.message)
      return
    end

    begin
      require "kitchen/box/cinc_boxes"
    rescue LoadError
      assert_match(/Cinc Boxes support/, assert_raises(Kitchen::ActionFailed) { Driver.new(@root).publish(@state) }.message)
      return
    end

    assert_match(/KITCHEN_CINC_BOXES_TOKEN/, assert_raises(Kitchen::ActionFailed) { Driver.new(@root).publish(@state) }.message)
    ENV["KITCHEN_CINC_BOXES_TOKEN"] = "namespace-token"
    [{ publish_url: nil }, { publish_url: "http://boxes.test" }, { publish_box: "linux" },
      { publish_version: "latest" }].each do |options|
      assert_raises(Kitchen::ActionFailed) { Driver.new(@root, **options).publish(@state) }
    end
    @driver.registry = nil
    builder = lambda do |**kwargs|
      assert_equal({ url: URL, box: BOX, version: VERSION, token: "namespace-token",
        provider: "utm", architecture: "arm64" }, kwargs)
      @registry
    end
    Kitchen::Box::CincBoxes.stub(:new, builder) { fail_upload }
    refute_includes File.read(@file.path), "namespace-token"
    refute_includes @driver.messages.join, "namespace-token"
  ensure
    ENV["KITCHEN_CINC_BOXES_TOKEN"] = token
  end

  def test_publish_does_not_overwrite_the_local_export_or_change_source_state
    local = File.join(@root, "image.box")
    File.write(local, "existing")
    assert_equal RELEASE, publish
    assert_equal "existing", File.read(local)
    assert_equal @state, @file.read
    assert_equal "stopped", @driver.inventory.first[1]
    assert_equal [[:prepare, false], [:publish, false, checksum, "export 1"]], @registry.events
    assert_includes @driver.messages, "upload progress"
    assert_equal "Published #{BOX} #{VERSION} (utm/arm64) to #{RELEASE}", @driver.messages.last
    refute File.exist?(archive)
  end

  def test_requires_explicit_sealing_and_a_verified_stopped_arm64_vm
    [false, "true", nil].each do |sealed|
      driver = Driver.new(@root, sealed: sealed)
      driver.registry = @registry
      assert_match(/publish_sealed/, assert_raises(Kitchen::ActionFailed) { driver.publish(@state) }.message)
    end
    [[:last_action, "setup"], [:last_error, "failed"], [:verification_in_progress, true],
      [:publication_cleanup_pending, true], [:last_action_id, nil], [:instance_session_id, "invalid"],
      [:utm_uuid, nil]].each do |key, value|
      @file.write(@state.merge(key => value))
      assert_raises(Kitchen::ActionFailed) { publish }
    end
    @file.write(@state)
    assert_raises(Kitchen::ActionFailed) { @driver.publish(@state.merge(last_action_id: SecureRandom.uuid)) }
    @driver.architecture = "x86_64"
    assert_raises(Kitchen::ActionFailed) { publish }
    @driver.architecture = "aarch64"
    %w[started paused stopping].each do |status|
      @driver.inventory.first[1] = status
      assert_raises(Kitchen::ActionFailed) { publish }
    end
    @driver.inventory = [[SecureRandom.uuid, "stopped", "renamed"]]
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_empty @registry.events
    assert_equal 0, @package.exports
  end

  def test_retry_after_failed_upload_reuses_private_verified_bytes
    fail_upload
    assert_equal 0o700, File.stat(File.dirname(archive)).mode & 0o777
    assert_equal 0o600, File.stat(archive).mode & 0o777
    record = @file.read.fetch(:utm_publications).first
    assert_equal @registry.coordinates, record[:destination]
    assert_equal checksum, record[:archive][:sha256]
    assert_equal 8, record[:archive][:bytes]
    assert_equal RELEASE, publish
    assert_equal [[:prepare, true], [:publish, false, checksum, "export 1"]], @registry.events
    assert_equal 1, @package.exports
    assert_equal @state, @file.read
    refute File.exist?(archive)
  end

  def test_active_release_only_resumes_its_existing_publication
    @registry.active = true
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal 0, @package.exports
    @registry.active = false
    fail_upload
    @registry.active = true
    assert_equal RELEASE, publish
    assert_equal [[:prepare, true], [:publish, true, checksum, "export 1"]], @registry.events
    assert_equal 1, @package.exports
  end

  def test_different_verification_session_or_vm_cannot_adopt_an_archive
    fail_upload
    state = @file.read
    %i[last_action_id instance_session_id utm_uuid].each do |key|
      changed = state.merge(key => SecureRandom.uuid)
      @driver.inventory.first[0] = changed[:utm_uuid]
      @file.write(changed)
      assert_match(/different verification/, assert_raises(Kitchen::ActionFailed) { publish }.message)
    end
    assert_empty @registry.events
    @registry.version = "1.2.4"
    assert_equal RELEASE, publish
    assert_equal 2, @package.exports
    assert_equal 1, @file.read[:utm_publications].size
  end

  def test_refuses_changed_missing_unrecorded_or_linked_archives
    fail_upload
    saved = @file.read
    @file.write(@state)
    assert_raises(Kitchen::ActionFailed) { publish }
    @file.write(saved)
    File.chmod(0o644, archive)
    assert_raises(Kitchen::ActionFailed) { publish }
    File.chmod(0o600, archive)
    File.binwrite(archive, "modified")
    assert_raises(Kitchen::ActionFailed) { publish }
    other = File.join(@root, "other")
    File.rename(archive, other)
    assert_raises(Kitchen::ActionFailed) { publish }
    File.symlink(other, archive)
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_raises(Kitchen::ActionFailed) { @driver.destroy(saved) }
    assert_equal "modified", File.read(other)
    assert_empty @registry.events
  end

  def test_rechecks_archive_and_verification_after_registry_preparation
    fail_upload
    saved = @file.read
    @registry.on_prepare = -> { @file.write(saved.merge(last_action_id: SecureRandom.uuid)) }
    assert_match(/state changed/, assert_raises(Kitchen::ActionFailed) { publish }.message)
    @file.write(saved)
    @registry.on_prepare = -> { File.write(archive, "unowned!") }
    assert_match(/modified/, assert_raises(Kitchen::ActionFailed) { publish }.message)
    assert_equal [[:prepare, true], [:prepare, true]], @registry.events
    assert_equal "unowned!", File.read(archive)
  end

  def test_rejects_redirected_publication_directory
    File.symlink(@root, "#{@file.path}.utm-publish")
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_empty @registry.events
    assert_equal 0, @package.exports
  end

  def test_destroy_cleans_only_its_recorded_archive
    fail_upload
    @driver.inventory = []
    state = @file.read
    @driver.destroy(state)
    refute File.exist?(archive)
    refute state.key?(:utm_publications)
  end

  def test_recovers_when_checkpoint_after_unlink_fails
    original = @file.method(:write_atomically)
    @file.stub(:write_atomically, lambda { |state|
      raise Errno::EIO unless state[:utm_publications]

      original.call(state)
    }) do
      assert_raises(Kitchen::ActionFailed) { publish }
    end
    refute File.exist?(archive)
    assert @file.read.fetch(:utm_publications).first[:released]
    assert_equal RELEASE, publish
    assert_equal [:verify, checksum, 8], @registry.events.last
    assert_equal @state, @file.read
  end

  private

  def archive
    File.join("#{@file.path}.utm-publish", "#{@registry.release_key}.box")
  end

  def checksum
    Digest::SHA256.hexdigest("export 1")
  end

  def publish
    Kitchen::Driver::UtmPackage.stub(:new, @package) { @driver.publish(@file.read) }
  end

  def fail_upload
    @registry.fail = true
    assert_match(/download failed/, assert_raises(Kitchen::ActionFailed) { publish }.message)
    refute @driver.messages.any? { |message| message.start_with?("Published ") }
    @registry.fail = false
    @registry.events.clear
  end
end
