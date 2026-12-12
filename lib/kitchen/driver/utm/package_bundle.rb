require "find"
require "rexml/document"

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
        unless File.directory?(@bundle) && !File.symlink?(@bundle) && File.file?(plist) && !File.symlink?(plist)
          raise ActionFailed, "UTM did not export a bundle with a regular config.plist"
        end
        Find.find(@bundle) do |path|
          entry = File.lstat(path)
          unless entry.directory? || entry.file?
            raise ActionFailed, "UTM package bundle must contain only regular files and directories"
          end
        end

        xml = @command.call("/usr/bin/plutil", "-convert", "xml1", "-o", "-", plist)
        configuration = REXML::Document.new(xml).elements["plist/dict"]
        unless configuration
          raise ActionFailed, "UTM exported an invalid configuration plist"
        end
        configuration.each_recursive do |node|
          if node.name == "string" && HOST_PATH.match?(node.text.to_s.strip)
            raise ActionFailed, "Remove host paths from the UTM configuration before packaging"
          end
        end
        if value(value(configuration, "QEMU"), "AdditionalArguments")&.has_elements?
          raise ActionFailed, "Remove custom QEMU arguments before packaging"
        end

        drives = devices(configuration, "Drive")
        if drives.all? { |drive| removable?(drive) }
          raise ActionFailed, "UTM packaging requires at least one fixed drive"
        end
        drives.each { |drive| verify_drive(drive) }
        if devices(configuration, "Serial").any? { |serial| value(serial, "TCPPort") || value(serial, "Mode")&.text.to_s.match?(/\Atcp/i) }
          raise ActionFailed, "Remove UTM TCP serial ports before packaging"
        end
        devices(configuration, "Network").each_with_index do |adapter, index|
          if value(adapter, "Mode")&.text == "Bridged" || !value(adapter, "BridgeInterface")&.text.to_s.empty?
            raise ActionFailed, "Remove host bridge interfaces from the UTM template before packaging"
          end
          if value(adapter, "PortForward")&.has_elements?
            @command.call("/usr/bin/plutil", "-replace", "Network.#{index}.PortForward", "-array", plist)
          end
        end
      rescue REXML::ParseException, SystemCallError => e
        raise ActionFailed, "Unable to validate exported UTM bundle: #{e.message}"
      end

      private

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

      def verify_drive(drive)
        image = value(drive, "ImageName")
        return if removable?(drive) && image&.text.to_s.empty?

        name = image&.text
        unless image&.name == "string" && !name.to_s.strip.empty?
          raise ActionFailed, "Missing UTM drive image"
        end

        path = File.join(@bundle, "Data", name)
        unless name == File.basename(name) && !%w[. ..].include?(name) && File.file?(path) && File.size?(path)
          raise ActionFailed, "UTM package drive images must be stored inside the bundle"
        end

        header = File.binread(path, 80)
        return unless header.start_with?("QFI\xFB".b)
        version = header.byteslice(4, 4)&.unpack1("N")
        if header.bytesize < 20 || (version >= 3 && header.bytesize < 80)
          raise ActionFailed, "UTM package contains an incomplete QCOW image header"
        end

        offset, length = header.byteslice(8, 12).unpack("Q>N")
        features = header.byteslice(72, 8).unpack1("Q>") if version >= 3
        if offset != 0 || length != 0 || (features.to_i & 0x04) != 0
          raise ActionFailed, "UTM package drives cannot depend on QCOW backing files or external data"
        end
      end
    end
  end
end
