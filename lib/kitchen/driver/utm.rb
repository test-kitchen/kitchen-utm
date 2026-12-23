require "socket"
require "kitchen"
require "kitchen/box/source"
require "kitchen/state_file"
require_relative "utm/control"
require_relative "utm/box_preparation"
require_relative "utm/address_discovery"
require_relative "utm/guest_reboot"
require_relative "utm/instance_state"
require_relative "utm/managed_disk"
require_relative "utm/managed_vm"
require_relative "utm/settings"
require_relative "utm/export_source"
require_relative "utm/package"
require_relative "utm/publish"
require_relative "utm/shared_folder"
require_relative "utm/snapshots"

module Kitchen
  module Driver
    class Utm < Base
      include Box::Source
      include UtmControl
      include UtmPublish
      include UtmSharedFolder
      include UtmSnapshots

      default_config :utmctl, "/Applications/UTM.app/Contents/MacOS/utmctl"
      default_config :box
      default_config :box_manifest
      default_config :box_cache
      default_config :publish_url
      default_config :publish_box
      default_config :publish_version
      default_config :publish_sealed, false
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

      MAX_DISK_SIZE_MIB = UtmManagedDisk::MAX_DISK_SIZE_MIB
      INTERRUPTED_DISK_ATTACHMENT = UtmManagedDisk::INTERRUPTED_DISK_ATTACHMENT

      def with_instance_lifecycle(&block)
        instance_state.synchronize(instance, &block)
      end

      def package(state)
        package = UtmPackage.new(package_helper, method(:command), method(:info))
        uuid, = require_managed_power_vm(state)
        source = UtmExportSource.new(uuid, utm_app_path, method(:command))
        package.publish(source, File.join(config[:kitchen_root], "#{instance.name}.box"))
      end

      def create(state)
        startup = startup_settings(state, creating: true)
        uuid, status = instance_state.find_or_import(machine, state, startup) do |name|
          source = box_source("utm", state) { checkpoint(state) }
          import_box(source, name, startup.folder)
        end

        prepare_blank_disk(state, uuid, status)
        if %w[stopped paused].include?(status)
          with_start_lock { start_vm(uuid, status, startup) }
        else
          with_start_lock { ensure_boot_iso(uuid, startup.boot_iso) } if startup.boot_iso
          verify_configured_network(uuid)
        end
        connect(state, uuid, startup)
      end

      def destroy(state)
        UtmPublication.discard(state_file, state) if state[:utm_publications]
        if state[:utm_disk_size_mib] || state[:utm_blank_disk_id] || config[:disk_size_mib]
          with_start_lock do
            attachment_uuid = machine.destroy(state) || state[:utm_uuid]
            managed_disk.forget(attachment_uuid)
          end
        else
          machine.destroy(state)
        end
        release_box_source(state)
        instance_state.clear(state)
      end

      def status(state)
        machine.status(state)
      end

      def suspend(state)
        change_suspend_state(state, "suspend", from: "started", to: "paused")
      end

      def resume(state)
        settings.validate_headless(state)
        managed_disk.validate(state)
        settings.validate_network_mode(state)
        shared_folder(state)
        boot_iso = settings.validate_boot_iso(state)
        change_suspend_state(state, "start", from: "paused", to: "started") do |uuid|
          ensure_boot_iso(uuid, boot_iso) if boot_iso
        end
      end

      def halt(state)
        timeout = settings.timeout(:graceful_halt_timeout)
        uuid, deadline = with_start_lock { machine.request_halt(state, timeout) }
        machine.wait_for_halt(uuid, deadline, timeout) if uuid
      end

      def resize_disk(state, size_mib)
        disk = managed_disk
        disk.validate_resize(size_mib)
        with_start_lock do
          uuid, status = require_managed_power_vm(state)
          disk.resize(uuid, status, size_mib)
        end
      end

      def reload(state)
        startup = startup_settings(state, creating: false)
        halt(state)
        state.delete(:hostname)
        state.delete(:port)

        uuid = with_start_lock do
          id, status = require_managed_power_vm(state)
          raise ActionFailed, "UTM VM #{id} is #{status}; reload requires a stopped VM" unless status == "stopped"

          start_vm(id, status, startup) { update_vm_sizing(id, cpus: config[:cpus], memory: config[:memory]) }
          id
        end
        connect(state, uuid, startup)
      end

      def reboot(state)
        settings.validate_headless(state)
        managed_disk.validate(state)
        settings.validate_network_mode(state)
        folder = shared_folder(state)
        timeout = settings.timeout(:reboot_timeout)
        uuid, status = require_managed_power_vm(state)
        raise ActionFailed, "UTM VM #{uuid} must be running before reboot" unless status == "started"
        verify_configured_network(uuid)

        forward_port = settings.validate_ssh_forward(state)
        discover_endpoint = !(forward_port || config[:ssh_host])
        discovery_timeout = settings.timeout(:ip_timeout) if folder || discover_endpoint
        boot_id = method(:managed_guest_boot_id) if discover_endpoint
        reboot = UtmGuestReboot.new(instance.transport, boot_id: boot_id, pause: method(:sleep))
        connection_state = reboot.run(uuid, timeout) do
          endpoint = state.except(:hostname, :port)
          configure_endpoint(endpoint, uuid, forward_port, discovery_timeout)
          endpoint
        end
        state[:hostname] = connection_state.fetch(:hostname)
        state.delete(:port)
        state[:port] = connection_state[:port] if connection_state.key?(:port)
        mount_shared_folder(uuid, folder, discovery_timeout) if folder
      end

      private

      def package_helper
        UtmPackage.publisher
      end

      def settings
        UtmSettings.new(config, method(:bridge_interfaces))
      end

      def machine
        UtmManagedVM.new(method(:registered_vms), method(:utmctl))
      end

      def managed_vm(state)
        machine.find(state)
      end

      def require_managed_power_vm(state)
        machine.require_uuid(state)
      end

      def disk_images
        UtmDiskImages.new(method(:command), method(:utm_app_path))
      end

      def managed_disk
        UtmManagedDisk.new(config, disk_images)
      end

      Startup = Struct.new(:boot_iso, :folder, :forward_port, :discovery_timeout)
      private_constant :Startup

      def startup_settings(state, creating:)
        options = settings
        boot_iso = options.validate_boot_iso(state) unless creating
        options.validate_sizing
        options.validate_headless(state)
        managed_disk.validate(state, require_attached: !creating)
        boot_iso = options.validate_boot_iso(state) if creating
        options.validate_network_mode(state)
        folder = shared_folder(state)
        port = options.validate_ssh_forward(state)
        timeout = options.timeout(:ip_timeout) if folder || !(port || config[:ssh_host])
        Startup.new(boot_iso, folder, port, timeout)
      end

      def start_vm(uuid, status, startup)
        check_forward_port(startup.forward_port) if startup.forward_port && status == "stopped"
        ensure_boot_iso(uuid, startup.boot_iso) if startup.boot_iso
        yield if block_given?
        register_shared_folder(uuid, startup.folder) if startup.folder && status == "stopped"
        verify_configured_network(uuid)
        utmctl("start", uuid, timeout: 120)
      end

      def connect(state, uuid, startup)
        mount_shared_folder(uuid, startup.folder, startup.discovery_timeout) if startup.folder
        configure_endpoint(state, uuid, startup.forward_port, startup.discovery_timeout)
      end

      def prepare_blank_disk(state, uuid, status)
        return unless config[:disk_size_mib]

        with_start_lock do
          state[:utm_blank_disk_id] = managed_disk.attach(state_file.read, uuid, status)
          state.delete(:utm_disk_attachment_started)
          checkpoint(state)
        end
      end

      def configure_endpoint(state, uuid, forward_port, discovery_timeout)
        state[:hostname] = forward_port ? "127.0.0.1" : config[:ssh_host] || wait_for_ip(uuid, discovery_timeout)
        state[:port] = forward_port || config[:ssh_port] if forward_port || config[:ssh_port]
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

      def check_forward_port(port)
        TCPServer.open("127.0.0.1", port) { |_listener| }
      rescue Errno::EADDRINUSE, Errno::EACCES => e
        raise ActionFailed, "Cannot use SSH forwarding port #{port}: #{e.message}"
      end

      def instance_state
        UtmInstanceState.new(config, method(:checkpoint))
      end

      def checkpoint(state)
        state_file.write(state)
      end

      def state_file
        StateFile.new(config[:kitchen_root], instance.name)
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

      def wait_for_ip(uuid, timeout)
        port = config[:ssh_port] || instance.transport[:port] || 22
        discovery = UtmAddressDiscovery.new(method(:utmctl), method(:tcp_reachable?), method(:sleep))
        discovery.wait(uuid, port, timeout)
      end

      def tcp_reachable?(host, port, timeout)
        Socket.tcp(host, port, connect_timeout: timeout) { true }
      rescue SocketError, SystemCallError, IOError
        false
      end
    end
  end
end
