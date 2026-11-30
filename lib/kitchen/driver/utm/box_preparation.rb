require "rbconfig"
require "securerandom"
require "tmpdir"
require "kitchen/box/local_archive"
require "kitchen/errors"

module Kitchen
  module Driver
    class UtmBoxPreparation
      def initialize(command)
        @command = command
      end

      def with_prepared_bundle(source, name:)
        unless File.file?(source) && File.extname(source) == ".box"
          raise Kitchen::ActionFailed, "driver.box must resolve to a readable Vagrant .box archive"
        end

        Dir.mktmpdir("kitchen-utm-") do |directory|
          metadata = Kitchen::Box::LocalArchive.new(source, provider: "utm").extract(directory) do |*args|
            @command.call(*args, timeout: 600)
          end
          validate_architecture(metadata)
          bundles = Dir.glob(File.join(directory, "*.utm")).select do |path|
            File.directory?(path) && !File.symlink?(path)
          end
          raise Kitchen::ActionFailed, "Expected one .utm bundle in the box" unless bundles.one?

          bundle = File.join(directory, "#{name}.utm")
          File.rename(bundles.first, bundle)
          plist = File.join(bundle, "config.plist")
          unless File.file?(plist) && !File.symlink?(plist)
            raise Kitchen::ActionFailed, "UTM bundle is missing a regular config.plist"
          end

          @command.call("/usr/bin/plutil", "-replace", "Information.Name", "-string", name, plist)
          @command.call("/usr/bin/plutil", "-replace", "Information.UUID", "-string", SecureRandom.uuid.upcase, plist)
          yield bundle
        end
      rescue Kitchen::Box::LocalArchive::InvalidBox, SystemCallError => e
        raise Kitchen::ActionFailed, e.message
      end

      private

      def validate_architecture(metadata)
        architecture = { "arm64" => "arm64", "aarch64" => "arm64", "x86_64" => "amd64" }.fetch(RbConfig::CONFIG.fetch("host_cpu"))
        return if metadata["architecture"] == architecture

        raise Kitchen::ActionFailed, "Expected a UTM #{architecture} box, got #{metadata['architecture'].inspect}"
      end
    end
  end
end
