require "fileutils"
require "json"
require "tempfile"

module Kitchen
  module Driver
    class UtmDiskAttachment
      def initialize(root, uuid)
        @directory = File.join(root, ".kitchen", "utm-disks")
        @path = File.join(@directory, "#{uuid.downcase}.json")
      end

      def read
        record = JSON.parse(File.read(@path), symbolize_names: true)
        size, id = record.values_at(:size_mib, :drive_id) if record.is_a?(Hash)
        unless size.is_a?(Integer) && size.positive? && record.key?(:drive_id) &&
            (id.nil? || (id.is_a?(String) && !id.empty?))
          raise ActionFailed, "Invalid UTM disk attachment record. Run kitchen destroy before recreating the VM."
        end

        record
      rescue Errno::ENOENT
        nil
      rescue JSON::ParserError, SystemCallError => e
        raise ActionFailed, "Cannot read UTM disk attachment state: #{e.message}"
      end

      def write(size_mib, drive_id)
        FileUtils.mkdir_p(@directory)
        Tempfile.create("attachment-", @directory) do |file|
          file.write(JSON.generate(size_mib: size_mib, drive_id: drive_id))
          file.flush
          file.fsync
          File.rename(file.path, @path)
        end
      rescue SystemCallError => e
        raise ActionFailed, "Cannot save UTM disk attachment state: #{e.message}"
      end

      def delete
        File.unlink(@path)
      rescue Errno::ENOENT
        nil
      rescue SystemCallError => e
        raise ActionFailed, "Cannot remove UTM disk attachment state: #{e.message}"
      end
    end
  end
end
