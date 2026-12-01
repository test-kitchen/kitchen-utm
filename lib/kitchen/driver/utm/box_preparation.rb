require "json"
require "rbconfig"
require "rexml/document"
require "securerandom"
require "socket"
require "tmpdir"
require "kitchen/box/local_archive"
require "kitchen/errors"

module Kitchen
  module Driver
    class UtmBoxPreparation
      def initialize(command)
        @command = command
      end

      def with_prepared_bundle(source, name:, ssh_forward_port: nil, cpus: nil, memory: nil, headless: false,
                               shared_folder_readonly: nil, network_mode: "inherit", bridge_interface: nil)
        unless File.file?(source) && File.extname(source) == ".box"
          raise Kitchen::ActionFailed, "driver.box must resolve to a readable Vagrant .box archive"
        end

        Dir.mktmpdir("kitchen-utm-") do |directory|
          metadata = Kitchen::Box::LocalArchive.new(source, provider: "utm").extract(directory) do |*args|
            @command.call(*args, timeout: 600)
          end
          validate_architecture(metadata)
          bundles = Dir.glob(File.join(directory, "*.utm")).select do |path|
            File.directory?(path) && !File.symlink?(path)
          end
          raise Kitchen::ActionFailed, "Expected one .utm bundle in the box" unless bundles.one?

          bundle = File.join(directory, "#{name}.utm")
          File.rename(bundles.first, bundle)
          plist = File.join(bundle, "config.plist")
          unless File.file?(plist) && !File.symlink?(plist)
            raise Kitchen::ActionFailed, "UTM bundle is missing a regular config.plist"
          end

          @command.call("/usr/bin/plutil", "-replace", "Information.Name", "-string", name, plist)
          @command.call("/usr/bin/plutil", "-replace", "Information.UUID", "-string", SecureRandom.uuid.upcase, plist)
          apply_sizing(plist, cpus, memory)
          xml = @command.call("/usr/bin/plutil", "-convert", "xml1", "-o", "-", plist)
          configuration = REXML::Document.new(xml).elements["plist/dict"]
          prepare_headless(plist, configuration) if headless
          if network_mode == "inherit"
            prepare_network(plist, configuration, ssh_forward_port)
          else
            prepare_single_network(plist, configuration, network_mode, bridge_interface)
          end
          prepare_shared_folder(plist, configuration, shared_folder_readonly) unless shared_folder_readonly.nil?
          yield bundle
        end
      rescue Kitchen::Box::LocalArchive::InvalidBox, SystemCallError => e
        raise Kitchen::ActionFailed, e.message
      end

      private

      def apply_sizing(plist, cpus, memory)
        { "System.CPUCount" => cpus, "System.MemorySize" => memory }.each do |key, value|
          @command.call("/usr/bin/plutil", "-replace", key, "-integer", value.to_s, plist) if value
        end
      end

      def prepare_headless(plist, configuration)
        unless plist_value(configuration, "Backend")&.text == "QEMU"
          raise Kitchen::ActionFailed, "driver.headless requires a QEMU box"
        end

        if plist_value(configuration, "Display")
          @command.call("/usr/bin/plutil", "-replace", "Display", "-array", plist)
        end
        serials = plist_value(configuration, "Serial")
        return unless serials
        raise Kitchen::ActionFailed, "UTM bundle Serial must be an array" unless serials.name == "array"

        devices = serials.elements.to_a
        devices.each_index.reverse_each do |index|
          next unless plist_value(devices[index], "Mode")&.text == "Terminal"

          @command.call("/usr/bin/plutil", "-remove", "Serial.#{index}", plist)
        end
      end

      def prepare_network(plist, configuration, ssh_forward_port)
        configure_ssh_forward(plist, configuration, ssh_forward_port) if ssh_forward_port
        adapters = plist_value(configuration, "Network")
        return unless adapters

        raise Kitchen::ActionFailed, "UTM bundle Network must be an array" unless adapters.name == "array"

        adapters.elements.each_with_index do |_, index|
          @command.call("/usr/bin/plutil", "-replace", "Network.#{index}.MacAddress", "-string", new_mac_address, plist)
        end
      end

      def prepare_single_network(plist, configuration, mode, bridge_interface)
        adapters = plist_value(configuration, "Network")
        first_adapter = adapters.elements["dict"] if adapters&.name == "array"
        hardware = plist_value(first_adapter, "Hardware")&.text if first_adapter
        unless plist_value(configuration, "Backend")&.text == "QEMU" && hardware && !hardware.empty?
          raise Kitchen::ActionFailed, "driver.network_mode #{mode} requires a QEMU box with a network adapter"
        end

        qemu = plist_value(configuration, "QEMU")
        extra_arguments = plist_value(qemu, "AdditionalArguments") if qemu
        if extra_arguments && (extra_arguments.name != "array" || extra_arguments.has_elements?)
          raise Kitchen::ActionFailed, "driver.network_mode #{mode} requires a box without additional QEMU arguments"
        end

        adapter = { Mode: mode == "bridged" ? "Bridged" : "Host", Hardware: hardware,
                    IsolateFromHost: false, MacAddress: new_mac_address, PortForward: [] }
        adapter[:BridgeInterface] = bridge_interface if mode == "bridged"
        @command.call("/usr/bin/plutil", "-replace", "Network", "-json", JSON.generate([adapter]), plist)
      end

      def new_mac_address
        bytes = SecureRandom.random_bytes(6).bytes
        bytes[0] = (bytes[0] & 0xfc) | 0x02
        bytes.map { |byte| "%02X" % byte }.join(":")
      end

      def prepare_shared_folder(plist, configuration, readonly)
        unless plist_value(configuration, "Backend")&.text == "QEMU"
          raise Kitchen::ActionFailed, "driver.synced_folders requires a QEMU box"
        end

        unless plist_value(configuration, "Sharing")
          @command.call("/usr/bin/plutil", "-insert", "Sharing", "-dictionary", plist)
        end
        @command.call("/usr/bin/plutil", "-replace", "Sharing.DirectoryShareMode", "-string", "VirtFS", plist)
        @command.call("/usr/bin/plutil", "-replace", "Sharing.DirectoryShareReadOnly", "-bool", readonly.to_s, plist)
      end

      def configure_ssh_forward(plist, configuration, port)
        backend = plist_value(configuration, "Backend")
        adapters = plist_value(configuration, "Network")
        networks = adapters&.elements&.to_a("dict") || []
        index = networks.index do |adapter|
          plist_value(adapter, "Mode")&.text == "Emulated"
        end
        unless backend&.text == "QEMU" && index
          raise Kitchen::ActionFailed, "driver.ssh_forward_port requires a QEMU box with an Emulated VLAN adapter"
        end

        path = "Network.#{index}.PortForward"
        rule = {
          Protocol: "TCP", HostAddress: "127.0.0.1", HostPort: port,
          GuestAddress: "", GuestPort: 22,
        }
        if networks.any? { |adapter| conflicts_with_ssh_forward?(adapter, port) }
          raise Kitchen::ActionFailed, "SSH forwarding port #{port} is already configured in the UTM box"
        end

        forwards = plist_value(networks.fetch(index), "PortForward")
        count = forwards ? forwards.elements.to_a.size : 0
        @command.call("/usr/bin/plutil", "-insert", path, "-array", plist) unless forwards
        @command.call("/usr/bin/plutil", "-insert", "#{path}.#{count}", "-json", JSON.generate(rule), plist)
      end

      def conflicts_with_ssh_forward?(adapter, port)
        return false unless plist_value(adapter, "Mode")&.text == "Emulated"

        forwards = plist_value(adapter, "PortForward")
        forwards&.elements&.to_a("dict")&.any? do |rule|
          plist_value(rule, "Protocol")&.text == "TCP" &&
            plist_value(rule, "HostPort")&.text == port.to_s &&
            overlaps_loopback?(plist_value(rule, "HostAddress")&.text.to_s.strip)
        end
      end

      def overlaps_loopback?(address)
        return true if address.empty?

        # QEMU's IPv4 forwarding parser accepts legacy numeric forms such as 127.1.
        numeric = Addrinfo.getaddrinfo(address, nil, :INET, :STREAM, 0, Socket::AI_NUMERICHOST).first&.ip_address
        %w[0.0.0.0 127.0.0.1].include?(numeric)
      rescue SocketError
        false
      end

      def plist_value(dictionary, name)
        dictionary.elements.to_a("key").find { |key| key.text == name }&.next_element
      end

      def validate_architecture(metadata)
        architecture = { "arm64" => "arm64", "aarch64" => "arm64", "x86_64" => "amd64" }.fetch(RbConfig::CONFIG.fetch("host_cpu"))
        return if metadata["architecture"] == architecture

        raise Kitchen::ActionFailed, "Expected a UTM #{architecture} box, got #{metadata['architecture'].inspect}"
      end
    end
  end
end
