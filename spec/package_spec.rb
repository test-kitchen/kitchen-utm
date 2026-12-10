require "minitest/autorun"
require "tmpdir"
require "kitchen/driver/utm"

class UtmPackageSpec < Minitest::Test
  class Publisher
    def initialize(output, provider:, architecture:)
      @output = output
      @provider = provider
      @architecture = architecture
    end

    def publish(runner:, before_publish:)
      Dir.mktmpdir do |directory|
        files = yield directory
        runner.call("fake-tar", @provider, @architecture, *files)
        before_publish.call
        File.write(@output, "fake archive")
      end
      @output
    end
  end

  class Driver < Kitchen::Driver::Utm
    attr_reader :calls, :messages
    attr_accessor :architectures, :configuration, :drive, :include_config

    def initialize(root)
      super(kitchen_root: root)
      @calls = []
      @messages = []
      @architectures = %w[aarch64 aarch64 aarch64]
      @include_config = true
      @configuration = "<plist><dict/></plist>"
    end

    def instance
      Struct.new(:name).new("template-linux")
    end

    private

    def package_helper
      Publisher
    end

    def require_managed_power_vm(state)
      [state.fetch(:utm_uuid), "stopped"]
    end

    def utm_app_path
      "/path/to/UTM.app"
    end

    def command(executable, *args, timeout: 30)
      if executable == "/usr/bin/plutil"
        return File.read(args.last) if args.first == "-convert"

        @calls << args[0...-1]
        return
      end
      if executable == "fake-tar"
        @calls << args
        return
      end

      _, _, uuid, bundle, app_path = args
      @calls << [uuid, bundle.empty? ? :check : :export, app_path]
      unless bundle.empty?
        Dir.mkdir(bundle)
        File.write(File.join(bundle, "config.plist"), configuration) if include_config
        if drive
          data = File.join(bundle, "Data")
          Dir.mkdir(data)
          File.binwrite(File.join(data, "system.qcow2"), drive)
        end
      end
      architectures.shift
    end

    def info(message)
      @messages << message
    end
  end

  def test_packages_the_saved_vm_and_checks_it_again_before_publication
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      state = { utm_uuid: "source-uuid" }
      output = driver.package(state)

      assert_equal File.join(root, "template-linux.box"), output
      assert File.file?(output)
      assert_includes driver.messages, "Operator-installed SSH keys are preserved in this box."
      assert_equal({ utm_uuid: "source-uuid" }, state)
      assert_equal [
        ["source-uuid", :check, "/path/to/UTM.app"],
        ["source-uuid", :export, "/path/to/UTM.app"],
        ["--no-mac-metadata", "utm", "arm64", "box.utm"],
        ["source-uuid", :check, "/path/to/UTM.app"],
      ], driver.calls
    end
  end

  def test_refuses_to_publish_when_the_source_architecture_changes
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      driver.architectures = %w[aarch64 aarch64 x86_64]

      assert_raises(Kitchen::ActionFailed) { driver.package(utm_uuid: "source-uuid") }
      assert_empty Dir.children(root)
    end
  end

  def test_refuses_to_archive_an_incomplete_export
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      driver.include_config = false

      assert_raises(Kitchen::ActionFailed) { driver.package(utm_uuid: "source-uuid") }
      assert_equal %i[check export], driver.calls.map { |call| call[1] }
      assert_empty Dir.children(root)
    end
  end

  def test_clears_source_port_forwards_before_archiving
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      driver.configuration = <<~XML
        <plist><dict><key>Network</key><array>
          <dict><key>Mode</key><string>Emulated</string><key>PortForward</key><array>
            <dict><key>HostPort</key><integer>2222</integer></dict>
          </array></dict>
        </array></dict></plist>
      XML

      driver.package(utm_uuid: "source-uuid")
      assert_equal ["-replace", "Network.0.PortForward", "-array"], driver.calls[2]
      assert_equal ["--no-mac-metadata", "utm", "arm64", "box.utm"], driver.calls[3]
    end
  end

  def test_refuses_to_archive_a_host_path
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      driver.configuration = "<plist><dict><key>Example</key><string>/host/media.iso</string></dict></plist>"

      assert_raises(Kitchen::ActionFailed) { driver.package(utm_uuid: "source-uuid") }
      assert_equal %i[check export], driver.calls.map { |call| call[1] }
      assert_empty Dir.children(root)
    end
  end

  def test_refuses_to_archive_a_disk_that_uses_a_backing_file
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      driver.configuration = <<~XML
        <plist><dict><key>Drive</key><array>
          <dict><key>ImageName</key><string>system.qcow2</string></dict>
        </array></dict></plist>
      XML
      driver.drive = ("QFI\xFB".b + [3, 104, 12].pack("NQ>N")).ljust(80, "\0")

      error = assert_raises(Kitchen::ActionFailed) { driver.package(utm_uuid: "source-uuid") }
      assert_match(/backing files/, error.message)
      assert_empty Dir.children(root)
    end
  end
end
