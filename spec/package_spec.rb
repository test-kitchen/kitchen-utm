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
    attr_reader :calls
    attr_accessor :architectures, :include_config

    def initialize(root)
      super(kitchen_root: root)
      @calls = []
      @architectures = %w[aarch64 aarch64 aarch64]
      @include_config = true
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

    def command(executable, *args, timeout:)
      if executable == "fake-tar"
        @calls << args
        return
      end

      _, _, uuid, bundle, app_path = args
      @calls << [uuid, bundle.empty? ? :check : :export, app_path]
      unless bundle.empty?
        Dir.mkdir(bundle)
        File.write(File.join(bundle, "config.plist"), "") if include_config
      end
      architectures.shift
    end

    def info(*); end
  end

  def test_packages_the_saved_vm_and_checks_it_again_before_publication
    Dir.mktmpdir do |root|
      driver = Driver.new(root)
      state = { utm_uuid: "source-uuid" }
      output = driver.package(state)

      assert_equal File.join(root, "template-linux.box"), output
      assert File.file?(output)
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
end
