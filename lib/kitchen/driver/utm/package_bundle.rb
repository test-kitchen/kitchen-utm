require "find"
require "rexml/document"
require_relative "package_drive"

module Kitchen
  module Driver
    class UtmPackageBundle
      HOST_PATH = %r{\A(?:/|~/|file:|\.\.[/\\]|[a-z]:[/\\]|\\\\)}i

      def initialize(bundle, command)
        @bundle = bundle
        @command = command
      end

      def prepare
        plist = File.join(@bundle, "config.plist")
        verify_files(plist)
        configuration = read_configuration(plist)
        verify_host_settings(configuration)
        verify_drives(configuration)
        prepare_network(configuration, plist)
      rescue REXML::ParseException, SystemCallError => e
        raise ActionFailed, "Unable to validate exported UTM bundle: #{e.message}"
      end

      private

      def verify_files(plist)
        unless File.directory?(@bundle) && !File.symlink?(@bundle) && File.file?(plist) && !File.symlink?(plist)
          raise ActionFailed, "UTM did not export a bundle with a regular config.plist"
        end
        Find.find(@bundle) do |path|
          entry = File.lstat(path)
          unless entry.directory? || entry.file?
            raise ActionFailed, "UTM package bundle must contain only regular files and directories"
          end
        end
      end

      def read_configuration(plist)
        xml = @command.call("/usr/bin/plutil", "-convert", "xml1", "-o", "-", plist)
        configuration = REXML::Document.new(xml).elements["plist/dict"]
        unless configuration
          raise ActionFailed, "UTM exported an invalid configuration plist"
        end
        configuration
      end

      def verify_host_settings(configuration)
        configuration.each_recursive do |node|
          if node.name == "string" && HOST_PATH.match?(node.text.to_s.strip)
            raise ActionFailed, "Remove host paths from the UTM configuration before packaging"
          end
        end
        if value(value(configuration, "QEMU"), "AdditionalArguments")&.has_elements?
          raise ActionFailed, "Remove custom QEMU arguments before packaging"
        end
        if devices(configuration, "Serial").any? { |serial| value(serial, "TCPPort") || value(serial, "Mode")&.text.to_s.match?(/\Atcp/i) }
          raise ActionFailed, "Remove UTM TCP serial ports before packaging"
        end
      end

      def verify_drives(configuration)
        drives = devices(configuration, "Drive").map do |drive|
          UtmPackageDrive.new(@bundle, value(drive, "ImageName"), removable?(drive))
        end
        if drives.all?(&:removable?)
          raise ActionFailed, "UTM packaging requires at least one fixed drive"
        end
        drives.each(&:verify)
      end

      def prepare_network(configuration, plist)
        devices(configuration, "Network").each_with_index do |adapter, index|
          if value(adapter, "Mode")&.text == "Bridged" || !value(adapter, "BridgeInterface")&.text.to_s.empty?
            raise ActionFailed, "Remove host bridge interfaces from the UTM template before packaging"
          end
          if value(adapter, "PortForward")&.has_elements?
            @command.call("/usr/bin/plutil", "-replace", "Network.#{index}.PortForward", "-array", plist)
          end
        end
      end

      def devices(configuration, key)
        value(configuration, key)&.elements&.to_a("dict") || []
      end

      def value(dictionary, key)
        dictionary&.elements&.to_a("key")&.find { |element| element.text == key }&.next_element
      end

      def removable?(drive)
        flag = value(drive, "Removable")
        return flag.name == "true" if flag

        # UTM 5 exports empty optical slots without a Removable flag.
        value(drive, "ImageType")&.text == "CD"
      end
    end
  end
end
