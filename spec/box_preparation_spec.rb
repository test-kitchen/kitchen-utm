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

  def build_box(architecture: @architecture, bundles: ["box.utm"])
    fixture = Dir.mktmpdir("fixture-", @directory)
    File.write(File.join(fixture, "metadata.json"), JSON.generate(provider: "utm", architecture: architecture))
    bundles.each do |name|
      bundle = File.join(fixture, name)
      FileUtils.mkdir_p(bundle)
      File.write(File.join(bundle, "config.plist"), <<~PLIST)
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Information</key><dict>
        <key>Name</key><string>original</string>
        <key>UUID</key><string>original</string>
        </dict></dict></plist>
      PLIST
    end
    archive = "#{fixture}.box"
    run_command("/usr/bin/tar", "-cf", archive, "-C", fixture, ".")
    archive
  end

  def run_command(*args, timeout: nil)
    if args.first == "/usr/bin/plutil" && !RUBY_PLATFORM.include?("darwin")
      _, _, key, _, value, path = args
      field = key.delete_prefix("Information.")
      config = File.read(path)
      File.write(path, config.sub("<key>#{field}</key><string>original</string>",
                                  "<key>#{field}</key><string>#{value}</string>"))
      return
    end

    output, error, status = Open3.capture3(*args)
    raise error unless status.success?

    output
  end
end
