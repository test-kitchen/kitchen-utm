require "ipaddr"

module Kitchen
  module Driver
    class UtmAddressDiscovery
      def initialize(utmctl, tcp_probe, pause)
        @utmctl = utmctl
        @tcp_probe = tcp_probe
        @pause = pause
      end

      def wait(uuid, port, timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        last_error = nil
        while (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          begin
            addresses = @utmctl.call("ip-address", uuid, timeout: [remaining, 5].min)
            address = reachable_ssh_address(addresses, port, deadline)
            return address if address
          rescue ActionFailed => e
            last_error = e.message
          end
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @pause.call([remaining, 2].min) if remaining.positive?
        end
        message = "No UTM guest IPv4 address accepted a TCP connection on SSH port #{port} within #{timeout} seconds. " \
          "Check the guest agent, network and SSH service, or configure driver.ssh_forward_port or driver.ssh_host."
        raise ActionFailed, [message, last_error].compact.join(" ")
      end

      private

      def reachable_ssh_address(addresses, port, deadline)
        addresses.split.uniq.find do |candidate|
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0

          usable_ipv4?(candidate) && @tcp_probe.call(candidate, port, [remaining, 0.5].min)
        end
      end

      def usable_ipv4?(candidate)
        return false unless candidate.match?(/\A[0-9.]+\z/)

        address = IPAddr.new(candidate)
        address.ipv4? && !address.loopback? && !address.link_local? && !address.to_i.zero?
      rescue IPAddr::InvalidAddressError
        false
      end
    end
  end
end
