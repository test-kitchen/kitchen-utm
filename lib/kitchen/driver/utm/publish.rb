require_relative "publication"

module Kitchen
  module Driver
    module UtmPublish
      def publish(state)
        registry = publication_registry
        unless config[:publish_sealed] == true
          raise ActionFailed, "Remove build access and reset guest identities, then acknowledge the sealed image with driver.publish_sealed: true"
        end

        with_instance_lifecycle do
          publication = UtmPublication.new(state_file, state, registry)
          uuid, status = require_managed_power_vm(state)
          raise ActionFailed, "Seal and shut down the UTM guest before publishing" unless status == "stopped"

          source = UtmExportSource.new(uuid, utm_app_path, method(:command))
          raise ActionFailed, "UTM publication requires an ARM64 guest" unless source.architecture == "arm64"

          package = UtmPackage.new(package_helper, method(:command), method(:info))
          release = publication.publish(progress: method(:info)) { |archive| package.publish(source, archive) }
          info("Published #{config[:publish_box]} #{config[:publish_version]} (utm/arm64) to #{release}")
          release
        end
      end

      private

      def publication_registry
        require "kitchen/box/cinc_boxes"
        unless state_file.respond_to?(:with_publication_lock)
          raise ActionFailed, "UTM publication requires Test Kitchen with publication locking and verification checkpoints"
        end

        Kitchen::Box::CincBoxes.new(url: config[:publish_url], box: config[:publish_box],
          version: config[:publish_version], token: ENV["KITCHEN_CINC_BOXES_TOKEN"], provider: "utm", architecture: "arm64")
      rescue LoadError => e
        raise unless e.path == "kitchen/box/cinc_boxes"

        raise ActionFailed, "UTM publication requires Test Kitchen 5 with Cinc Boxes support"
      end
    end
  end
end
