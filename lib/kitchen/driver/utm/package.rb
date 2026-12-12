require_relative "package_bundle"

module Kitchen
  module Driver
    class UtmPackage
      def self.publisher
        begin
          require "kitchen/box/package"
        rescue LoadError => e
          raise unless e.path == "kitchen/box/package"
        end
        if defined?(Kitchen::Box::Package)
          helper = Kitchen::Box::Package
          if helper.instance_method(:initialize).parameters.include?([:keyreq, :architecture]) &&
              helper.instance_method(:publish).parameters.include?([:key, :before_publish])
            return helper
          end
        end

        raise ActionFailed, "UTM packaging requires Test Kitchen with shared box publication. See the manual export recipe in the kitchen-utm README."
      end

      def initialize(publisher, command, log)
        @publisher = publisher
        @command = command
        @log = log
      end

      def publish(source, output)
        publisher = @publisher.new(output, provider: "utm", architecture: source.architecture)
        published = publisher.publish(runner: method(:archive), before_publish: source.method(:verify)) do |directory|
          bundle = File.join(directory, "box.utm")
          source.export(bundle)
          UtmPackageBundle.new(bundle, @command).prepare
          @log.call("Operator-installed SSH keys are preserved in this box.")
          ["box.utm"]
        end
        @log.call("Packaged UTM box at #{published}")
        published
      end

      private

      def archive(tar, *args)
        @command.call(tar, "--no-mac-metadata", *args, timeout: 600)
      end
    end
  end
end
