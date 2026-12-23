require "securerandom"
require "shellwords"
require "timeout"
require "net/ssh"

module Kitchen
  module Driver
    class UtmGuestReboot
      def initialize(transport, boot_id:, pause:)
        @transport = transport
        @boot_id = boot_id
        @pause = pause
      end

      def run(uuid, timeout, &resolve_endpoint)
        marker = "/var/tmp/kitchen-utm-reboot-#{SecureRandom.uuid}"
        boot_id = "/proc/sys/kernel/random/boot_id"
        submit = "set -C; umask 077; cat #{boot_id} > #{marker} && " \
          "(sudo -n systemd-run --on-active=3s /usr/bin/systemctl reboot || { rm -- #{marker}; exit 1; })"
        verify = "test -s #{marker} && current_boot=$(cat #{boot_id}) && previous_boot=$(cat #{marker}) && " \
          "test -n \"$current_boot\" && test \"$current_boot\" != \"$previous_boot\""

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        connection_state = Timeout.timeout(timeout) do
          endpoint = resolve_endpoint.call
          if @boot_id
            expected_boot = @boot_id.call(uuid)
            submit = "test \"$(cat #{boot_id})\" = #{Shellwords.escape(expected_boot)} || " \
              "{ echo 'SSH endpoint does not match the managed UTM guest' >&2; exit 1; }; #{submit}"
          end
          execute_guest_command(endpoint, submit, deadline)
          wait_for_reboot(deadline) do
            command = verify
            if @boot_id
              current_boot = @boot_id.call(uuid)
              command += " && test \"$previous_boot\" = #{Shellwords.escape(expected_boot)}" \
                " && test \"$current_boot\" = #{Shellwords.escape(current_boot)}"
            end
            [resolve_endpoint.call, command]
          end
        end
        remove_reboot_marker(connection_state, marker)
        connection_state
      rescue Timeout::Error
        raise ActionFailed, "UTM VM #{uuid} did not confirm a new guest boot within #{timeout} seconds"
      rescue Kitchen::Transport::TransportFailed, Net::SSH::Exception, IOError, SystemCallError => e
        raise ActionFailed, "Could not request a reboot of UTM VM #{uuid}: #{e.message}"
      end

      private

      def execute_guest_command(state, command, deadline)
        @transport.connection(state).execute("/bin/sh -c #{Shellwords.escape(command)}")
      ensure
        cleanup_guest_connection(deadline)
      end

      def cleanup_guest_connection(deadline)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        cleanup_timeout = remaining.positive? ? remaining : 0.2
        Timeout.timeout(cleanup_timeout) { @transport.cleanup! }
      rescue Timeout::Error, Kitchen::Transport::TransportFailed, Net::SSH::Exception, IOError, SystemCallError
        nil
      end

      def wait_for_reboot(deadline)
        loop do
          @pause.call(2)
          begin
            state, command = yield
            execute_guest_command(state, command, deadline)
            return state
          rescue ActionFailed, Kitchen::Transport::TransportFailed, Net::SSH::Exception, IOError, SystemCallError
            # SSH may disconnect before the guest has booted.
          end
        end
      end

      def remove_reboot_marker(state, marker)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        Timeout.timeout(2) { execute_guest_command(state, "rm -f -- #{marker}", deadline) }
        nil
      rescue Timeout::Error, Kitchen::Transport::TransportFailed, Net::SSH::Exception, IOError, SystemCallError
        nil
      end
    end
  end
end
