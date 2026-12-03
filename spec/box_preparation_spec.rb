require "digest"
require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "kitchen/driver/utm/box_preparation"

class BoxPreparationSpec < Minitest::Test
  def setup
    @directory = Dir.mktmpdir
    @architecture = RbConfig::CONFIG.fetch("host_cpu") == "x86_64" ? "amd64" : "arm64"
    @commands = []
    @preparation = Kitchen::Driver::UtmBoxPreparation.new(method(:run_command))
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def test_prepares_identity_and_cleans_up_after_import_failure
    archive = build_box
    digest = Digest::SHA256.file(archive).hexdigest
    staged = nil

    assert_raises(IOError) do
      @preparation.with_prepared_bundle(archive, name: "kitchen-test") do |bundle|
        staged = bundle
        assert_equal "kitchen-test.utm", File.basename(bundle)
        config = File.read(File.join(bundle, "config.plist"))
        assert_includes config, "kitchen-test"
        assert_match(/[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}/, config)
        raise IOError, "simulated import failure"
      end
    end

    refute File.exist?(File.dirname(staged))
    assert_equal digest, Digest::SHA256.file(archive).hexdigest
  end

  def test_rejects_wrong_architecture
    archive = build_box(architecture: @architecture == "arm64" ? "amd64" : "arm64")
    error = assert_raises(Kitchen::ActionFailed) do
      @preparation.with_prepared_bundle(archive, name: "kitchen-test") { flunk "unexpected bundle" }
    end
    assert_match(/Expected a UTM #{@architecture} box/, error.message)
  end

  def test_assigns_fresh_unicast_addresses_to_each_adapter
    archive = build_box(network: true)
    original = Digest::SHA256.file(archive).hexdigest
    addresses = %w[kitchen-one kitchen-two].flat_map do |name|
      @preparation.with_prepared_bundle(archive, name: name) do |bundle|
        config = REXML::Document.new(File.read(File.join(bundle, "config.plist")))
        config.elements.to_a("plist/dict/array/dict/key").select { |key| key.text == "MacAddress" }.map do |key|
          key.next_element.text
        end.tap do |values|
          assert_equal 2, values.size
        end
      end
    end

    assert_equal 4, addresses.uniq.size
    addresses.each { |address| assert_match(/\A[0-9A-F][26AE](?::[0-9A-F]{2}){5}\z/, address) }
    assert_equal original, Digest::SHA256.file(archive).hexdigest
  end

  def test_adds_loopback_forward_to_emulated_adapter
    @preparation.with_prepared_bundle(build_box(network: true), name: "kitchen-test", ssh_forward_port: 23221) do
      command = @commands.find { |args| args[2] == "Network.1.PortForward.0" }
      assert_equal ["-insert", "Network.1.PortForward.0", "-json"], command[1..3]
      assert_equal({ "Protocol" => "TCP", "HostAddress" => "127.0.0.1", "HostPort" => 23221,
                     "GuestAddress" => "", "GuestPort" => 22 }, JSON.parse(command[4]))
    end
  end

  def test_requires_emulated_adapter_for_forwarding
    error = assert_raises(Kitchen::ActionFailed) do
      @preparation.with_prepared_bundle(build_box, name: "kitchen-test", ssh_forward_port: 23221) { flunk }
    end
    assert_match(/requires a QEMU box with an Emulated VLAN adapter/, error.message)
  end

  def test_host_only_replaces_inherited_adapters_and_forwards
    archive = build_box(network: true, existing_forwards: { "Emulated" => "127.0.0.1" })
    @preparation.with_prepared_bundle(archive, name: "host-only", network_mode: "host-only") do
      command = @commands.find { |args| args[2] == "Network" && args[3] == "-json" }
      assert_equal ["-replace", "Network", "-json"], command[1..3]
      adapters = JSON.parse(command.fetch(4))
      assert_equal 1, adapters.size
      adapter = adapters.first
      assert_match(/\A[0-9A-F][26AE](?::[0-9A-F]{2}){5}\z/, adapter.delete("MacAddress"))
      assert_equal({ "Mode" => "Host", "Hardware" => "virtio-net-pci", "IsolateFromHost" => false,
                     "PortForward" => [] }, adapter)
    end
  end

  def test_bridged_saves_one_adapter_with_the_explicit_interface
    archive = build_box(network: true, existing_forwards: { "Emulated" => "127.0.0.1" })
    @preparation.with_prepared_bundle(archive, name: "bridge", network_mode: "bridged", bridge_interface: "en12") do
      command = @commands.find { |args| args[2] == "Network" && args[3] == "-json" }
      adapters = JSON.parse(command.fetch(4))
      assert_equal 1, adapters.size
      adapter = adapters.first
      assert_match(/\A[0-9A-F][26AE](?::[0-9A-F]{2}){5}\z/, adapter.delete("MacAddress"))
      assert_equal({ "Mode" => "Bridged", "Hardware" => "virtio-net-pci", "IsolateFromHost" => false,
                     "PortForward" => [], "BridgeInterface" => "en12" }, adapter)
    end
  end

  def test_host_only_rejects_custom_qemu_arguments_before_import
    archive = build_box(network: true, qemu_arguments: true)
    error = assert_raises(Kitchen::ActionFailed) do
      @preparation.with_prepared_bundle(archive, name: "host-only", network_mode: "host-only") { flunk }
    end
    assert_match(/without additional QEMU arguments/, error.message)
  end

  def test_ignores_inactive_rules_and_rules_on_a_different_host_address
    archive = build_box(network: true, existing_forwards: { "Shared" => "127.0.0.1", "Emulated" => "192.0.2.2" })
    @preparation.with_prepared_bundle(archive, name: "kitchen-test", ssh_forward_port: 23221) do
      assert @commands.any? { |args| args[2] == "Network.1.PortForward.1" }
    end
  end

  def test_rejects_active_loopback_and_wildcard_rules
    ["", "0.0.0.0", "127.0.0.1", "127.1", "0x7f000001", "0"].each do |address|
      archive = build_box(network: true, existing_forwards: { "Emulated" => address })
      error = assert_raises(Kitchen::ActionFailed) do
        @preparation.with_prepared_bundle(archive, name: "kitchen-test", ssh_forward_port: 23221) { flunk }
      end
      assert_match(/already configured/, error.message)
    end
  end

  def test_applies_only_requested_sizing
    @preparation.with_prepared_bundle(build_box, name: "kitchen-test", cpus: 3) do
      sizing = @commands.select { |args| args.first == "/usr/bin/plutil" && args[3] == "-integer" }
      assert_equal [["System.CPUCount", "-integer", "3"]], sizing.map { |args| args[2..4] }
    end
  end

  def test_applies_memory_in_mebibytes
    @preparation.with_prepared_bundle(build_box, name: "kitchen-test", memory: 1536) do
      sizing = @commands.select { |args| args.first == "/usr/bin/plutil" && args[3] == "-integer" }
      assert_equal [["System.MemorySize", "-integer", "1536"]], sizing.map { |args| args[2..4] }
    end
  end

  def test_headless_removes_displays_and_only_builtin_serial_terminals
    archive = build_box(display_devices: true)
    @preparation.with_prepared_bundle(archive, name: "kitchen-console") do
      refute @commands.any? { |args| args[1] == "-remove" || args[2] == "Display" }
    end

    @commands.clear
    @preparation.with_prepared_bundle(archive, name: "kitchen-headless", headless: true) do
      display_commands = @commands.select { |args| args[2] == "Display" }
      assert_equal [["-replace", "Display", "-array"]], display_commands.map { |args| args[1..3] }
      serial_commands = @commands.select { |args| args[1] == "-remove" }
      assert_equal ["Serial.2", "Serial.0"], serial_commands.map { |args| args[2] }
    end
  end

  def test_headless_rejects_apple_boxes
    error = assert_raises(Kitchen::ActionFailed) do
      @preparation.with_prepared_bundle(build_box(backend: "Apple"), name: "kitchen-test", headless: true) { flunk }
    end
    assert_match(/headless requires a QEMU box/, error.message)
  end

  def test_requires_exactly_one_bundle
    [[], %w[one.utm two.utm]].each do |bundles|
      archive = build_box(bundles: bundles)
      error = assert_raises(Kitchen::ActionFailed) do
        @preparation.with_prepared_bundle(archive, name: "kitchen-test") { flunk "unexpected bundle" }
      end
      assert_match(/Expected one .utm bundle/, error.message)
    end
  end

  private

  def build_box(architecture: @architecture, bundles: ["box.utm"], network: false, existing_forwards: {},
                backend: "QEMU", display_devices: false, qemu_arguments: false)
    fixture = Dir.mktmpdir("fixture-", @directory)
    File.write(File.join(fixture, "metadata.json"), JSON.generate(provider: "utm", architecture: architecture))
    if network
      adapters = %w[Shared Emulated].map do |mode|
        address = existing_forwards[mode]
        rule = if address
                 "<dict><key>Protocol</key><string>TCP</string><key>HostPort</key><integer>23221</integer>" \
                   "<key>HostAddress</key><string>#{address}</string></dict>"
               end
        "<dict><key>Mode</key><string>#{mode}</string><key>Hardware</key><string>virtio-net-pci</string><key>MacAddress</key>" \
          "<string>00:11:22:33:44:55</string><key>PortForward</key><array>#{rule}</array></dict>"
      end
      network_config = "<key>Network</key><array>#{adapters.join}</array>"
    end
    if display_devices
      serials = %w[Terminal Ptty Terminal].map { |mode| "<dict><key>Mode</key><string>#{mode}</string></dict>" }
      display_config = "<key>Display</key><array><dict/></array><key>Serial</key><array>#{serials.join}</array>"
    end
    if qemu_arguments
      qemu_config = "<key>QEMU</key><dict><key>AdditionalArguments</key><array><dict/></array></dict>"
    end
    bundles.each do |name|
      bundle = File.join(fixture, name)
      FileUtils.mkdir_p(bundle)
      File.write(File.join(bundle, "config.plist"), <<~PLIST)
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Information</key><dict>
        <key>Name</key><string>original</string>
        <key>UUID</key><string>original</string>
        </dict>
        <key>Backend</key><string>#{backend}</string>
        <key>System</key><dict><key>CPUCount</key><integer>2</integer><key>MemorySize</key><integer>2048</integer></dict>
        #{network_config}
        #{display_config}
        #{qemu_config}
        </dict></plist>
      PLIST
    end
    archive = "#{fixture}.box"
    run_command("/usr/bin/tar", "-cf", archive, "-C", fixture, ".")
    archive
  end

  def run_command(*args, timeout: nil)
    @commands << args
    if args.first == "/usr/bin/plutil" && !RUBY_PLATFORM.include?("darwin")
      return File.read(args.last) if args[1] == "-convert"
      return if args[1] == "-remove" || args[2] == "Display"
      return if args[2] == "Network" && args[3] == "-json"
      return if args[1] == "-insert"
      return if args[3] == "-integer"

      _, _, key, _, value, path = args
      config = REXML::Document.new(File.read(path))
      element = if key.start_with?("Network.")
                  adapters = config.elements.to_a("plist/dict/array/dict")
                  adapters.fetch(key.split(".")[1].to_i).elements.to_a("key").find do |field|
                    field.text == "MacAddress"
                  end.next_element
                else
                  config.elements.to_a("plist/dict/dict/key").find do |field|
                    field.text == key.delete_prefix("Information.")
                  end.next_element
                end
      element.text = value
      File.open(path, "w") { |file| config.write(file) }
      return
    end

    output, error, status = Open3.capture3(*args)
    raise error unless status.success?

    output
  end
end
