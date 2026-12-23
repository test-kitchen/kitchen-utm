module Kitchen
  module Driver
    class UtmPackageDrive
      def initialize(bundle, image, removable)
        @bundle = bundle
        @image = image
        @removable = removable
      end

      def removable?
        @removable
      end

      def verify
        return if removable? && @image&.text.to_s.empty?

        name = @image&.text
        unless @image&.name == "string" && !name.to_s.strip.empty?
          raise ActionFailed, "Missing UTM drive image"
        end

        path = File.join(@bundle, "Data", name)
        unless name == File.basename(name) && !%w[. ..].include?(name) && File.file?(path) && File.size?(path)
          raise ActionFailed, "UTM package drive images must be stored inside the bundle"
        end

        verify_header(path)
      end

      private

      def verify_header(path)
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
