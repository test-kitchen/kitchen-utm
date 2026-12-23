require "fileutils"
require "securerandom"

module Kitchen
  module Driver
    class UtmInstanceState
      def initialize(config, checkpoint)
        @config = config
        @checkpoint = checkpoint
      end

      def synchronize(instance)
        path = "#{instance.state_path}.utm.lock"
        begin
          FileUtils.mkdir_p(File.dirname(path))
          lock = File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600)
          unless lock.flock(File::LOCK_EX)
            raise ActionFailed, "Could not acquire the UTM lifecycle lock for #{instance.name}"
          end
        rescue SystemCallError => e
          raise ActionFailed, "Could not use the UTM lifecycle lock for #{instance.name}: #{e.message}"
        end

        # Keep the file so a waiting process always locks the same inode.
        yield
      ensure
        lock&.close
      end

      def find_or_import(machine, state, startup)
        vm = machine.find(state)
        unless vm
          if state[:utm_uuid]
            raise ActionFailed, "UTM cannot find the saved VM. Run kitchen destroy before recreating it."
          end

          prepare_identity(state, startup)
          state[:utm_uuid] = yield state.fetch(:utm_name)
          @checkpoint.call(state)
          vm = machine.find(state)
          raise ActionFailed, "UTM did not register the imported VM" unless vm
        end

        if state[:utm_uuid] != vm.first
          state[:utm_uuid] = vm.first
          @checkpoint.call(state)
        end
        vm
      end

      def clear(state)
        %i[
          utm_uuid utm_name utm_ssh_forward_port utm_network_mode utm_bridge_interface utm_headless hostname port
          utm_disk_size_mib utm_disk_attachment_started utm_blank_disk_id utm_shared_folder utm_boot_iso
        ].each { |key| state.delete(key) }
      end

      private

      def prepare_identity(state, startup)
        return if state[:utm_name]

        state[:utm_name] = "kitchen-#{SecureRandom.uuid}"
        state[:utm_ssh_forward_port] = startup.forward_port if startup.forward_port
        state[:utm_network_mode] = @config[:network_mode] if @config[:network_mode] != "inherit"
        state[:utm_bridge_interface] = @config[:bridge_interface] if @config[:network_mode] == "bridged"
        state[:utm_headless] = true if @config[:headless]
        state[:utm_disk_size_mib] = @config[:disk_size_mib] if @config[:disk_size_mib]
        state[:utm_shared_folder] = startup.folder if startup.folder
        state[:utm_boot_iso] = startup.boot_iso if startup.boot_iso
        @checkpoint.call(state)
      end
    end
  end
end
