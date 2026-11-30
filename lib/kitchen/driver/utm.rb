require "ipaddr"
require "securerandom"
require "time"
require "kitchen"
require "kitchen/box/source"
require "kitchen/state_file"
require_relative "utm/control"
require_relative "utm/box_preparation"

module Kitchen
  module Driver
    class Utm < Base
      include Box::Source
      include UtmControl

      default_config :utmctl, "/Applications/UTM.app/Contents/MacOS/utmctl"
      default_config :box
      default_config :box_manifest
      default_config :box_cache
      default_config :ssh_host
      default_config :ssh_port
      default_config :ip_timeout, 180

      def create(state)
        vm = managed_vm(state)
        unless vm
          if state[:utm_uuid]
            raise ActionFailed, "UTM cannot find the saved VM. Run kitchen destroy before recreating it."
          end

          prepare_identity(state)
          source = box_source("utm", state) { checkpoint(state) }
          state[:utm_uuid] = import_box(source, state.fetch(:utm_name))
          checkpoint(state)
          vm = managed_vm(state)
          raise ActionFailed, "UTM did not register the imported VM" unless vm
        end

        uuid, status = vm
        if state[:utm_uuid] != uuid
          state[:utm_uuid] = uuid
          checkpoint(state)
        end
        utmctl("start", uuid, timeout: 120) if %w[stopped paused].include?(status)
        state[:hostname] = config[:ssh_host] || wait_for_ip(uuid)
        state[:port] = config[:ssh_port] if config[:ssh_port]
      end

      def destroy(state)
        if (vm = managed_vm(state))
          uuid, status = vm
          utmctl("stop", uuid, "--force", timeout: 120) unless status == "stopped"
          utmctl("delete", uuid, timeout: 120)
        end
        release_box_source(state)
        %i[utm_uuid utm_name hostname port].each { |key| state.delete(key) }
      end

      def status(state)
        uuid = state[:utm_uuid]
        unless uuid || state[:utm_name]
          return status_report(false, "not_created", "No managed UTM VM is recorded for this instance")
        end

        vm = managed_vm(state)
        unless vm
          return status_report(false, "not_created", "UTM has no matching managed VM", uuid)
        end

        id, vm_state = vm
        live = case vm_state
               when "started" then true
               when "stopped", "paused", "starting", "stopping", "pausing", "resuming" then false
               end
        status_report(live, live.nil? ? "unknown" : vm_state, "UTM reports the VM as #{vm_state}", id)
      rescue ActionFailed => e
        status_report(nil, "unknown", e.message, uuid)
      end

      private

      def status_report(live, state, message, uuid = nil)
        { live: live, state: state, source: "driver", resource_id: uuid,
          message: message, checked_at: Time.now.utc.iso8601 }
      end

      def prepare_identity(state)
        return if state[:utm_name]

        state[:utm_name] = "kitchen-#{SecureRandom.uuid}"
        checkpoint(state)
      end

      def checkpoint(state)
        StateFile.new(config[:kitchen_root], instance.name).write(state)
      end

      def managed_vm(state)
        return unless state[:utm_uuid] || state[:utm_name]

        matches = registered_vms.select do |uuid, _, name|
          state[:utm_uuid] ? uuid.casecmp?(state[:utm_uuid]) : name == state[:utm_name]
        end
        raise ActionFailed, "UTM returned multiple matches for the Kitchen VM" if matches.length > 1

        matches.first
      end

      def import_box(source, name)
        UtmBoxPreparation.new(method(:command)).with_prepared_bundle(source, name: name) do |bundle|
          import_vm(bundle)
        end
      end

      def wait_for_ip(uuid)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Float(config[:ip_timeout])
        last_error = nil
        while (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          begin
            addresses = utmctl("ip-address", uuid, timeout: [remaining, 5].min)
            address = addresses.split.find { |candidate| usable_ipv4?(candidate) }
            return address if address
          rescue ActionFailed => e
            last_error = e.message
          end
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep [remaining, 2].min if remaining.positive?
        end
        raise ActionFailed, ["UTM did not report a guest IPv4 address. Set driver.ssh_host or check the guest agent.", last_error].compact.join(" ")
      end

      def usable_ipv4?(candidate)
        address = IPAddr.new(candidate)
        address.ipv4? && !address.loopback? && !address.link_local? && !address.to_i.zero?
      rescue IPAddr::InvalidAddressError
        false
      end
    end
  end
end
