require "ipaddr"
require "securerandom"
require "socket"
require "time"
require "kitchen"
require "kitchen/box/source"
require "kitchen/state_file"
require_relative "utm/control"
require_relative "utm/box_preparation"
require_relative "utm/snapshots"

module Kitchen
  module Driver
    class Utm < Base
      include Box::Source
      include UtmControl
      include UtmSnapshots

      default_config :utmctl, "/Applications/UTM.app/Contents/MacOS/utmctl"
      default_config :box
      default_config :box_manifest
      default_config :box_cache
      default_config :ssh_host
      default_config :ssh_port
      default_config :ssh_forward_port
      default_config :cpus
      default_config :memory
      default_config :ip_timeout, 180
      default_config :graceful_halt_timeout, 60

      def create(state)
        validate_sizing
        forward_port = validate_ssh_forward(state)
        discovery_timeout = ip_discovery_timeout unless forward_port || config[:ssh_host]
        vm = managed_vm(state)
        unless vm
          if state[:utm_uuid]
            raise ActionFailed, "UTM cannot find the saved VM. Run kitchen destroy before recreating it."
          end

          prepare_identity(state, forward_port)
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
        if %w[stopped paused].include?(status)
          with_start_lock do
            check_forward_port(forward_port) if forward_port && status == "stopped"
            utmctl("start", uuid, timeout: 120)
          end
        end
        configure_endpoint(state, uuid, forward_port, discovery_timeout)
      end

      def destroy(state)
        if (vm = managed_vm(state))
          uuid, status = vm
          utmctl("stop", uuid, "--force", timeout: 120) unless status == "stopped"
          utmctl("delete", uuid, timeout: 120)
        end
        release_box_source(state)
        %i[utm_uuid utm_name utm_ssh_forward_port hostname port].each { |key| state.delete(key) }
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
        status_report(vm_state == "started", vm_state, "UTM reports the VM as #{vm_state}", id)
      rescue ActionFailed => e
        status_report(nil, "unknown", e.message, uuid)
      end

      def suspend(state)
        change_suspend_state(state, "suspend", from: "started", to: "paused")
      end

      def resume(state)
        change_suspend_state(state, "start", from: "paused", to: "started")
      end

      def halt(state)
        timeout = Float(config[:graceful_halt_timeout], exception: false)
        unless timeout&.finite? && timeout.positive?
          raise ActionFailed, "driver.graceful_halt_timeout must be a positive, finite number of seconds"
        end

        uuid, deadline = with_start_lock do
          id, status = require_managed_power_vm(state)
          return if status == "stopped"
          unless %w[started stopping].include?(status)
            raise ActionFailed, "UTM VM #{id} is #{status}; halt requires a running or stopping VM"
          end

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          utmctl("stop", id, "--request", timeout: timeout) if status == "started"
          [id, deadline]
        end

        wait_for_halt(uuid, deadline, timeout)
      end

      def reload(state)
        validate_sizing
        forward_port = validate_ssh_forward(state)
        discovery_timeout = ip_discovery_timeout unless forward_port || config[:ssh_host]
        halt(state)
        state.delete(:hostname)
        state.delete(:port)

        uuid = with_start_lock do
          id, status = require_managed_power_vm(state)
          raise ActionFailed, "UTM VM #{id} is #{status}; reload requires a stopped VM" unless status == "stopped"

          check_forward_port(forward_port) if forward_port
          update_vm_sizing(id, cpus: config[:cpus], memory: config[:memory])
          utmctl("start", id, timeout: 120)
          id
        end
        configure_endpoint(state, uuid, forward_port, discovery_timeout)
      end

      private

      def status_report(live, state, message, uuid = nil)
        { live: live, state: state, source: "driver", resource_id: uuid,
          message: message, checked_at: Time.now.utc.iso8601 }
      end

      def configure_endpoint(state, uuid, forward_port, discovery_timeout)
        state[:hostname] = forward_port ? "127.0.0.1" : config[:ssh_host] || wait_for_ip(uuid, discovery_timeout)
        state[:port] = forward_port || config[:ssh_port] if forward_port || config[:ssh_port]
      end

      def require_managed_power_vm(state)
        id = state[:utm_uuid]
        unless UtmControl::UUID.match?(id.to_s)
          raise ActionFailed, "No managed UTM VM UUID is recorded for this instance"
        end

        vm = managed_vm(utm_uuid: id)
        raise ActionFailed, "UTM has no matching managed VM for #{id}" unless vm

        vm
      end

      def change_suspend_state(state, command, from:, to:)
        with_start_lock do
          uuid, status = require_managed_power_vm(state)
          return if status == to

          unless status == from
            raise ActionFailed, "UTM VM #{uuid} is #{status}; expected #{from} before requesting #{to}"
          end

          utmctl(command, uuid, timeout: 120)
          nil
        end
      end

      def wait_for_halt(uuid, deadline, timeout)
        last_error = nil
        while (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          begin
            return if utmctl("status", uuid, timeout: [remaining, 5].min).downcase == "stopped"
          rescue ActionFailed => e
            last_error = e.message
          end

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep [remaining, 1].min if remaining.positive?
        end

        message = "UTM VM #{uuid} did not shut down within #{timeout} seconds. Check the guest before retrying."
        raise ActionFailed, [message, last_error].compact.join(" ")
      end

      def validate_sizing
        %i[cpus memory].each do |setting|
          value = config[setting]
          next if value.nil? || (value.is_a?(Integer) && value.positive?)

          raise ActionFailed, "driver.#{setting} must be a positive integer"
        end
      end

      def validate_ssh_forward(state)
        port = config[:ssh_forward_port]
        unless port.nil? || (port.is_a?(Integer) && (1024..65_535).cover?(port))
          raise ActionFailed, "driver.ssh_forward_port must be an integer from 1024 to 65535"
        end
        if port && (config[:ssh_host] || config[:ssh_port])
          raise ActionFailed, "driver.ssh_forward_port supplies the SSH endpoint. Remove driver.ssh_host and driver.ssh_port."
        end
        if state[:utm_name] && state[:utm_ssh_forward_port] != port
          raise ActionFailed, "Run kitchen destroy before changing driver.ssh_forward_port"
        end

        port
      end

      def check_forward_port(port)
        TCPServer.open("127.0.0.1", port) { |_listener| }
      rescue Errno::EADDRINUSE, Errno::EACCES => e
        raise ActionFailed, "Cannot use SSH forwarding port #{port}: #{e.message}"
      end

      def prepare_identity(state, forward_port)
        return if state[:utm_name]

        state[:utm_name] = "kitchen-#{SecureRandom.uuid}"
        state[:utm_ssh_forward_port] = forward_port if forward_port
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
        preparation = UtmBoxPreparation.new(method(:command))
        preparation.with_prepared_bundle(source, name: name, ssh_forward_port: config[:ssh_forward_port],
                                         cpus: config[:cpus], memory: config[:memory]) do |bundle|
          import_vm(bundle)
        end
      end

      def ip_discovery_timeout
        timeout = Float(config[:ip_timeout], exception: false)
        unless timeout&.finite? && timeout.positive?
          raise ActionFailed, "driver.ip_timeout must be a positive, finite number of seconds"
        end

        timeout
      end

      def wait_for_ip(uuid, timeout)
        port = config[:ssh_port] || instance.transport[:port] || 22
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        last_error = nil
        while (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          begin
            addresses = utmctl("ip-address", uuid, timeout: [remaining, 5].min)
            address = reachable_ssh_address(addresses, port, deadline)
            return address if address
          rescue ActionFailed => e
            last_error = e.message
          end
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep [remaining, 2].min if remaining.positive?
        end
        message = "No UTM guest IPv4 address accepted a TCP connection on SSH port #{port} within #{timeout} seconds. " \
          "Check the guest agent, network and SSH service, or configure driver.ssh_forward_port or driver.ssh_host."
        raise ActionFailed, [message, last_error].compact.join(" ")
      end

      def reachable_ssh_address(addresses, port, deadline)
        addresses.split.uniq.find do |candidate|
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if remaining <= 0

          usable_ipv4?(candidate) && tcp_reachable?(candidate, port, [remaining, 0.5].min)
        end
      end

      def tcp_reachable?(host, port, timeout)
        Socket.tcp(host, port, connect_timeout: timeout) { true }
      rescue SocketError, SystemCallError, IOError
        false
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
