module Kitchen
  module Driver
    class UtmSettings
      def initialize(config, bridge_interfaces)
        @config = config
        @bridge_interfaces = bridge_interfaces
      end

      def validate_sizing
        %i[cpus memory].each do |setting|
          value = @config[setting]
          next if value.nil? || (value.is_a?(Integer) && value.positive?)

          raise ActionFailed, "driver.#{setting} must be a positive integer"
        end
      end

      def validate_ssh_forward(state)
        port = @config[:ssh_forward_port]
        unless port.nil? || (port.is_a?(Integer) && (1024..65_535).cover?(port))
          raise ActionFailed, "driver.ssh_forward_port must be an integer from 1024 to 65535"
        end
        if port && (@config[:ssh_host] || @config[:ssh_port])
          raise ActionFailed, "driver.ssh_forward_port supplies the SSH endpoint. Remove driver.ssh_host and driver.ssh_port."
        end
        if state[:utm_name] && state[:utm_ssh_forward_port] != port
          raise ActionFailed, "Run kitchen destroy before changing driver.ssh_forward_port"
        end

        port
      end

      def validate_network_mode(state)
        mode = @config[:network_mode]
        interface = @config[:bridge_interface]
        unless %w[inherit host-only bridged].include?(mode)
          raise ActionFailed, "driver.network_mode must be inherit, host-only or bridged"
        end
        if mode != "inherit" && @config[:ssh_forward_port]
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
        return if @bridge_interfaces.call.include?(interface)

        raise ActionFailed, "driver.bridge_interface #{interface.inspect} is unavailable for macOS vmnet bridging"
      end

      def validate_headless(state)
        headless = @config[:headless]
        unless headless == true || headless == false
          raise ActionFailed, "driver.headless must be true or false"
        end
        if (state[:utm_name] || state[:utm_uuid]) && headless != state.fetch(:utm_headless, false)
          raise ActionFailed, "Run kitchen destroy before changing driver.headless"
        end
      end

      def validate_boot_iso(state)
        value = @config[:boot_iso]
        unless value.nil?
          unless value.is_a?(String) && !value.empty? && !value.include?("\0")
            raise ActionFailed, "driver.boot_iso must be a path to a readable local ISO file"
          end

          path = File.realpath(File.expand_path(value, @config[:kitchen_root]))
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

      def timeout(setting)
        timeout = Float(@config[setting], exception: false)
        unless timeout&.finite? && timeout.positive?
          raise ActionFailed, "driver.#{setting} must be a positive, finite number of seconds"
        end

        timeout
      end
    end
  end
end
