require "fileutils"
require "ipaddr"
require "securerandom"
require "shellwords"
require "socket"
require "time"
require "timeout"
require "kitchen"
require "kitchen/box/source"
require "kitchen/state_file"
require "net/ssh"
require_relative "utm/control"
require_relative "utm/box_preparation"
require_relative "utm/disk_attachment"
require_relative "utm/export_source"
require_relative "utm/package"
require_relative "utm/shared_folder"
require_relative "utm/snapshots"

module Kitchen
  module Driver
    class Utm < Base
      include Box::Source
      include UtmControl
      include UtmSharedFolder
      include UtmSnapshots

      default_config :utmctl, "/Applications/UTM.app/Contents/MacOS/utmctl"
      default_config :box
      default_config :box_manifest
      default_config :box_cache
      default_config :ssh_host
      default_config :ssh_port
      default_config :ssh_forward_port
      default_config :network_mode, "inherit"
      default_config :bridge_interface
      default_config :cpus
      default_config :memory
      default_config :headless, false
      default_config :disk_size_mib
      default_config :boot_iso
      default_config :synced_folders, []
      default_config :ip_timeout, 180
      default_config :graceful_halt_timeout, 60
      default_config :reboot_timeout, 180

      INTERRUPTED_DISK_ATTACHMENT = "UTM disk attachment was interrupted. Run kitchen destroy before recreating it.".freeze
      MAX_DISK_SIZE_MIB = (2**63 - 1) / (1024 * 1024)

      def with_instance_lifecycle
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

      def package(state)
        package = UtmPackage.new(package_helper, method(:command), method(:info))
        uuid, = require_managed_power_vm(state)
        source = UtmExportSource.new(uuid, utm_app_path, method(:command))
        package.publish(source, File.join(config[:kitchen_root], "#{instance.name}.box"))
      end

      def create(state)
        validate_sizing
        validate_headless(state)
        validate_disk_size(state, require_attached: false)
        boot_iso = validate_boot_iso(state)
        validate_network_mode(state)
        folder = shared_folder(state)
        forward_port = validate_ssh_forward(state)
        discovery_timeout = ip_discovery_timeout if folder || !(forward_port || config[:ssh_host])
        vm = managed_vm(state)
        unless vm
          if state[:utm_uuid]
            raise ActionFailed, "UTM cannot find the saved VM. Run kitchen destroy before recreating it."
          end

          prepare_identity(state, forward_port, folder, boot_iso)
          source = box_source("utm", state) { checkpoint(state) }
          state[:utm_uuid] = import_box(source, state.fetch(:utm_name), folder)
          checkpoint(state)
          vm = managed_vm(state)
          raise ActionFailed, "UTM did not register the imported VM" unless vm
        end

        uuid, status = vm
        if state[:utm_uuid] != uuid
          state[:utm_uuid] = uuid
          checkpoint(state)
        end
        prepare_blank_disk(state, uuid, status)
        if %w[stopped paused].include?(status)
          with_start_lock do
            check_forward_port(forward_port) if forward_port && status == "stopped"
            ensure_boot_iso(uuid, boot_iso) if boot_iso
            register_shared_folder(uuid, folder) if folder && status == "stopped"
            verify_configured_network(uuid)
            utmctl("start", uuid, timeout: 120)
          end
        else
          with_start_lock { ensure_boot_iso(uuid, boot_iso) } if boot_iso
          verify_configured_network(uuid)
        end
        mount_shared_folder(uuid, folder, discovery_timeout) if folder
        configure_endpoint(state, uuid, forward_port, discovery_timeout)
      end

      def destroy(state)
        if state[:utm_disk_size_mib] || state[:utm_blank_disk_id] || config[:disk_size_mib]
          with_start_lock do
            attachment_uuid = destroy_vm(state) || state[:utm_uuid]
            disk_attachment(attachment_uuid).delete if UUID.match?(attachment_uuid.to_s)
          end
        else
          destroy_vm(state)
        end
        release_box_source(state)
        %i[utm_uuid utm_name utm_ssh_forward_port utm_network_mode utm_bridge_interface utm_headless hostname port].each { |key| state.delete(key) }
        %i[utm_disk_size_mib utm_disk_attachment_started utm_blank_disk_id utm_shared_folder utm_boot_iso].each { |key| state.delete(key) }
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
        validate_headless(state)
        validate_disk_size(state)
        validate_network_mode(state)
        shared_folder(state)
        boot_iso = validate_boot_iso(state)
        change_suspend_state(state, "start", from: "paused", to: "started") do |uuid|
          ensure_boot_iso(uuid, boot_iso) if boot_iso
        end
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

      def resize_disk(state, size_mib)
        unless valid_disk_size?(size_mib)
          raise ActionFailed, "The disk size must be an integer from 1 to #{MAX_DISK_SIZE_MIB} MiB"
        end

        with_start_lock do
          uuid, status = require_managed_power_vm(state)
          raise ActionFailed, "Shut down the UTM VM before resizing its Kitchen disk" unless status == "stopped"

          record = disk_attachment(uuid).read
          unless record && record[:drive_id]
            raise ActionFailed, "No verified Kitchen disk attachment is recorded for UTM VM #{uuid}"
          end
          if size_mib < record[:size_mib]
            raise ActionFailed, "Cannot shrink the Kitchen disk"
          end
          unless record[:image_identity]
            raise ActionFailed, "The original Kitchen disk image identity is unavailable. Recreate the VM before resizing."
          end

          drive_id = record.fetch(:drive_id)
          image = disk_image_path(uuid, drive_id)
          unless disk_image_identity(image) == record[:image_identity]
            raise ActionFailed, "The recorded Kitchen disk image was replaced"
          end
          resize_blank_disk(uuid, drive_id, image, size_mib)
          nil
        end
      end

      def reload(state)
        boot_iso = validate_boot_iso(state)
        validate_sizing
        validate_headless(state)
        validate_disk_size(state)
        validate_network_mode(state)
        folder = shared_folder(state)
        forward_port = validate_ssh_forward(state)
        discovery_timeout = ip_discovery_timeout if folder || !(forward_port || config[:ssh_host])
        halt(state)
        state.delete(:hostname)
        state.delete(:port)

        uuid = with_start_lock do
          id, status = require_managed_power_vm(state)
          raise ActionFailed, "UTM VM #{id} is #{status}; reload requires a stopped VM" unless status == "stopped"

          check_forward_port(forward_port) if forward_port
          ensure_boot_iso(id, boot_iso) if boot_iso
          update_vm_sizing(id, cpus: config[:cpus], memory: config[:memory])
          register_shared_folder(id, folder) if folder
          verify_configured_network(id)
          utmctl("start", id, timeout: 120)
          id
        end
        mount_shared_folder(uuid, folder, discovery_timeout) if folder
        configure_endpoint(state, uuid, forward_port, discovery_timeout)
      end

      def reboot(state)
        validate_headless(state)
        validate_disk_size(state)
        validate_network_mode(state)
        folder = shared_folder(state)
        timeout = Float(config[:reboot_timeout], exception: false)
        unless timeout&.finite? && timeout.positive?
          raise ActionFailed, "driver.reboot_timeout must be a positive, finite number of seconds"
        end

        uuid, status = require_managed_power_vm(state)
        raise ActionFailed, "UTM VM #{uuid} must be running before reboot" unless status == "started"
        verify_configured_network(uuid)

        forward_port = validate_ssh_forward(state)
        discover_endpoint = !(forward_port || config[:ssh_host])
        discovery_timeout = ip_discovery_timeout if folder || discover_endpoint
        marker = "/var/tmp/kitchen-utm-reboot-#{SecureRandom.uuid}"
        boot_id = "/proc/sys/kernel/random/boot_id"
        submit = "set -C; umask 077; cat #{boot_id} > #{marker} && " \
          "(sudo -n systemd-run --on-active=3s /usr/bin/systemctl reboot || { rm -- #{marker}; exit 1; })"
        verify = "test -s #{marker} && current_boot=$(cat #{boot_id}) && previous_boot=$(cat #{marker}) && " \
          "test -n \"$current_boot\" && test \"$current_boot\" != \"$previous_boot\""

        resolve_endpoint = lambda do
          connection_state = state.except(:hostname, :port)
          configure_endpoint(connection_state, uuid, forward_port, discovery_timeout)
          connection_state
        end
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        connection_state = Timeout.timeout(timeout) do
          endpoint = resolve_endpoint.call
          if discover_endpoint
            expected_boot = managed_guest_boot_id(uuid)
            submit = "test \"$(cat #{boot_id})\" = #{Shellwords.escape(expected_boot)} || " \
              "{ echo 'SSH endpoint does not match the managed UTM guest' >&2; exit 1; }; #{submit}"
          end
          execute_guest_command(endpoint, submit, deadline)
          wait_for_reboot(deadline) do
            command = verify
            if discover_endpoint
              current_boot = managed_guest_boot_id(uuid)
              command += " && test \"$previous_boot\" = #{Shellwords.escape(expected_boot)}" \
                " && test \"$current_boot\" = #{Shellwords.escape(current_boot)}"
            end
            [resolve_endpoint.call, command]
          end
        end
        state[:hostname] = connection_state.fetch(:hostname)
        state.delete(:port)
        state[:port] = connection_state[:port] if connection_state.key?(:port)
        remove_reboot_marker(connection_state, marker)
        mount_shared_folder(uuid, folder, discovery_timeout) if folder
      rescue Timeout::Error
        raise ActionFailed, "UTM VM #{uuid} did not confirm a new guest boot within #{timeout} seconds"
      rescue Kitchen::Transport::TransportFailed, Net::SSH::Exception, IOError, SystemCallError => e
        raise ActionFailed, "Could not request a reboot of UTM VM #{uuid}: #{e.message}"
      end

      private

      def package_helper
        UtmPackage.publisher
      end

      def status_report(live, state, message, uuid = nil)
        { live: live, state: state, source: "driver", resource_id: uuid,
          message: message, checked_at: Time.now.utc.iso8601 }
      end

      def execute_guest_command(state, command, deadline)
        transport = instance.transport
        transport.connection(state).execute("/bin/sh -c #{Shellwords.escape(command)}")
      ensure
        cleanup_guest_connection(transport, deadline) if transport
      end

      def cleanup_guest_connection(transport, deadline)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        cleanup_timeout = remaining.positive? ? remaining : 0.2
        Timeout.timeout(cleanup_timeout) { transport.cleanup! }
      rescue Timeout::Error, Kitchen::Transport::TransportFailed, Net::SSH::Exception, IOError, SystemCallError
        nil
      end

      def wait_for_reboot(deadline)
        loop do
          sleep 2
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
          verify_configured_network(uuid) if command == "start"
          return if status == to

          unless status == from
            raise ActionFailed, "UTM VM #{uuid} is #{status}; expected #{from} before requesting #{to}"
          end

          yield uuid if block_given?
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

      def validate_network_mode(state)
        mode = config[:network_mode]
        interface = config[:bridge_interface]
        unless %w[inherit host-only bridged].include?(mode)
          raise ActionFailed, "driver.network_mode must be inherit, host-only or bridged"
        end
        if mode != "inherit" && config[:ssh_forward_port]
          raise ActionFailed, "driver.network_mode #{mode} cannot be combined with driver.ssh_forward_port"
        end
        if mode != "bridged" && !interface.nil?
          raise ActionFailed, "driver.bridge_interface requires driver.network_mode bridged"
        end
        if state[:utm_name] || state[:utm_uuid]
          if mode != state.fetch(:utm_network_mode, "inherit")
            raise ActionFailed, "Run kitchen destroy before changing driver.network_mode"
          end
          if interface != state[:utm_bridge_interface]
            raise ActionFailed, "Run kitchen destroy before changing driver.bridge_interface"
          end
        end
        return unless mode == "bridged"

        unless interface.is_a?(String) && !interface.empty?
          raise ActionFailed, "driver.bridge_interface must name an explicit macOS bridge interface"
        end
        return if bridge_interfaces.include?(interface)

        raise ActionFailed, "driver.bridge_interface #{interface.inspect} is unavailable for macOS vmnet bridging"
      end

      def validate_headless(state)
        headless = config[:headless]
        unless headless == true || headless == false
          raise ActionFailed, "driver.headless must be true or false"
        end
        if (state[:utm_name] || state[:utm_uuid]) && headless != state.fetch(:utm_headless, false)
          raise ActionFailed, "Run kitchen destroy before changing driver.headless"
        end
      end

      def validate_boot_iso(state)
        value = config[:boot_iso]
        unless value.nil?
          unless value.is_a?(String) && !value.empty? && !value.include?("\0")
            raise ActionFailed, "driver.boot_iso must be a path to a readable local ISO file"
          end

          path = File.realpath(File.expand_path(value, config[:kitchen_root]))
          unless File.file?(path) && File.readable?(path)
            raise ActionFailed, "driver.boot_iso must be a path to a readable local ISO file"
          end
        end
        if (state[:utm_name] || state[:utm_uuid]) && path != state[:utm_boot_iso]
          raise ActionFailed, "Run kitchen destroy before changing driver.boot_iso"
        end

        path
      rescue SystemCallError, ArgumentError
        raise ActionFailed, "driver.boot_iso must be a path to a readable local ISO file"
      end

      def validate_disk_size(state, require_attached: true)
        size = config[:disk_size_mib]
        unless size.nil? || valid_disk_size?(size)
          raise ActionFailed, "driver.disk_size_mib must be an integer from 1 to #{MAX_DISK_SIZE_MIB} MiB"
        end
        if (state[:utm_name] || state[:utm_uuid]) && size != state[:utm_disk_size_mib]
          raise ActionFailed, "Run kitchen destroy before changing driver.disk_size_mib"
        end
        return unless require_attached && size

        record = disk_attachment(state[:utm_uuid]).read if UUID.match?(state[:utm_uuid].to_s)
        if record ? record[:drive_id].nil? : state[:utm_disk_attachment_started]
          raise ActionFailed, INTERRUPTED_DISK_ATTACHMENT
        end
        return if record && record[:size_mib] == size
        return if !record && state[:utm_blank_disk_id]

        raise ActionFailed, "Run kitchen create to attach the Kitchen disk before powering on the VM"
      end

      def valid_disk_size?(size)
        size.is_a?(Integer) && (1..MAX_DISK_SIZE_MIB).cover?(size)
      end

      def prepare_blank_disk(state, uuid, status)
        size = config[:disk_size_mib]
        return unless size

        with_start_lock do
          saved = state_file.read
          unless saved[:utm_uuid] == uuid
            raise ActionFailed, "The saved UTM VM changed before attaching the Kitchen disk. Retry kitchen create."
          end
          validate_disk_size(saved, require_attached: false)
          attachment = disk_attachment(uuid)
          if (record = attachment.read)
            raise ActionFailed, INTERRUPTED_DISK_ATTACHMENT unless record[:drive_id]
            unless record[:size_mib] == size
              raise ActionFailed, "Run kitchen destroy before changing driver.disk_size_mib"
            end
          end
          if !record && saved[:utm_disk_attachment_started]
            raise ActionFailed, INTERRUPTED_DISK_ATTACHMENT
          end
          drive_id = record ? record[:drive_id] : saved[:utm_blank_disk_id]
          image_identity = nil
          unless drive_id
            unless status == "stopped"
              raise ActionFailed, "UTM VM #{uuid} must be stopped before attaching the Kitchen disk"
            end

            attachment.write(size, nil)
            drive_id = attach_blank_disk(uuid, size)
            image_identity = disk_image_identity(disk_image_path(uuid, drive_id))
          end
          attachment.write(size, drive_id, image_identity: image_identity) unless record
          state[:utm_blank_disk_id] = drive_id
          state.delete(:utm_disk_attachment_started)
          checkpoint(state)
        end
      end

      def disk_attachment(uuid)
        UtmDiskAttachment.new(config[:kitchen_root], uuid)
      end

      def destroy_vm(state)
        vm = managed_vm(state)
        return unless vm

        uuid, status = vm
        utmctl("stop", uuid, "--force", timeout: 120) unless status == "stopped"
        utmctl("delete", uuid, timeout: 120)
        uuid
      end

      def check_forward_port(port)
        TCPServer.open("127.0.0.1", port) { |_listener| }
      rescue Errno::EADDRINUSE, Errno::EACCES => e
        raise ActionFailed, "Cannot use SSH forwarding port #{port}: #{e.message}"
      end

      def prepare_identity(state, forward_port, folder, boot_iso)
        return if state[:utm_name]

        state[:utm_name] = "kitchen-#{SecureRandom.uuid}"
        state[:utm_ssh_forward_port] = forward_port if forward_port
        state[:utm_network_mode] = config[:network_mode] if config[:network_mode] != "inherit"
        state[:utm_bridge_interface] = config[:bridge_interface] if config[:network_mode] == "bridged"
        state[:utm_headless] = true if config[:headless]
        state[:utm_disk_size_mib] = config[:disk_size_mib] if config[:disk_size_mib]
        state[:utm_shared_folder] = folder if folder
        state[:utm_boot_iso] = boot_iso if boot_iso
        checkpoint(state)
      end

      def checkpoint(state)
        state_file.write(state)
      end

      def state_file
        StateFile.new(config[:kitchen_root], instance.name)
      end

      def managed_vm(state)
        return unless state[:utm_uuid] || state[:utm_name]

        matches = registered_vms.select do |uuid, _, name|
          state[:utm_uuid] ? uuid.casecmp?(state[:utm_uuid]) : name == state[:utm_name]
        end
        raise ActionFailed, "UTM returned multiple matches for the Kitchen VM" if matches.length > 1

        matches.first
      end

      def import_box(source, name, folder)
        preparation = UtmBoxPreparation.new(method(:command))
        preparation.with_prepared_bundle(source, name: name, ssh_forward_port: config[:ssh_forward_port],
                                         cpus: config[:cpus], memory: config[:memory], headless: config[:headless],
                                         network_mode: config[:network_mode], bridge_interface: config[:bridge_interface],
                                         shared_folder_readonly: folder&.fetch(:readonly)) do |bundle|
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
