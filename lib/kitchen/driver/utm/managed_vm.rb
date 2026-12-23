require "time"

module Kitchen
  module Driver
    class UtmManagedVM
      def initialize(inventory, utmctl)
        @inventory = inventory
        @utmctl = utmctl
      end

      def find(state)
        return unless state[:utm_uuid] || state[:utm_name]

        matches = @inventory.call.select do |uuid, _, name|
          state[:utm_uuid] ? uuid.casecmp?(state[:utm_uuid]) : name == state[:utm_name]
        end
        raise ActionFailed, "UTM returned multiple matches for the Kitchen VM" if matches.length > 1

        matches.first
      end

      def require_uuid(state)
        id = state[:utm_uuid]
        unless UtmControl::UUID.match?(id.to_s)
          raise ActionFailed, "No managed UTM VM UUID is recorded for this instance"
        end

        vm = find(utm_uuid: id)
        raise ActionFailed, "UTM has no matching managed VM for #{id}" unless vm

        vm
      end

      def status(state)
        uuid = state[:utm_uuid]
        unless uuid || state[:utm_name]
          return status_report(false, "not_created", "No managed UTM VM is recorded for this instance")
        end

        vm = find(state)
        unless vm
          return status_report(false, "not_created", "UTM has no matching managed VM", uuid)
        end

        id, vm_state = vm
        status_report(vm_state == "started", vm_state, "UTM reports the VM as #{vm_state}", id)
      rescue ActionFailed => e
        status_report(nil, "unknown", e.message, uuid)
      end

      def destroy(state)
        vm = find(state)
        return unless vm

        uuid, status = vm
        @utmctl.call("stop", uuid, "--force", timeout: 120) unless status == "stopped"
        @utmctl.call("delete", uuid, timeout: 120)
        uuid
      end

      def request_halt(state, timeout)
        id, status = require_uuid(state)
        return if status == "stopped"
        unless %w[started stopping].include?(status)
          raise ActionFailed, "UTM VM #{id} is #{status}; halt requires a running or stopping VM"
        end

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        @utmctl.call("stop", id, "--request", timeout: timeout) if status == "started"
        [id, deadline]
      end

      def wait_for_halt(uuid, deadline, timeout)
        last_error = nil
        while (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          begin
            return if @utmctl.call("status", uuid, timeout: [remaining, 5].min).downcase == "stopped"
          rescue ActionFailed => e
            last_error = e.message
          end

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep [remaining, 1].min if remaining.positive?
        end

        message = "UTM VM #{uuid} did not shut down within #{timeout} seconds. Check the guest before retrying."
        raise ActionFailed, [message, last_error].compact.join(" ")
      end

      private

      def status_report(live, state, message, uuid = nil)
        { live: live, state: state, source: "driver", resource_id: uuid,
          message: message, checked_at: Time.now.utc.iso8601 }
      end
    end
  end
end
