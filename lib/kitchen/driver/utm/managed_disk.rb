require_relative "disk_attachment"
require_relative "disk_images"

module Kitchen
  module Driver
    class UtmManagedDisk
      INTERRUPTED_DISK_ATTACHMENT = "UTM disk attachment was interrupted. Run kitchen destroy before recreating it.".freeze
      MAX_DISK_SIZE_MIB = (2**63 - 1) / (1024 * 1024)

      def initialize(config, images)
        @config = config
        @images = images
      end

      def validate(state, require_attached: true)
        size = @config[:disk_size_mib]
        unless size.nil? || valid_disk_size?(size)
          raise ActionFailed, "driver.disk_size_mib must be an integer from 1 to #{MAX_DISK_SIZE_MIB} MiB"
        end
        if (state[:utm_name] || state[:utm_uuid]) && size != state[:utm_disk_size_mib]
          raise ActionFailed, "Run kitchen destroy before changing driver.disk_size_mib"
        end
        return unless require_attached && size

        record = disk_attachment(state[:utm_uuid]).read if UtmControl::UUID.match?(state[:utm_uuid].to_s)
        if record ? record[:drive_id].nil? : state[:utm_disk_attachment_started]
          raise ActionFailed, INTERRUPTED_DISK_ATTACHMENT
        end
        return if record && record[:size_mib] == size
        return if !record && state[:utm_blank_disk_id]

        raise ActionFailed, "Run kitchen create to attach the Kitchen disk before powering on the VM"
      end

      def validate_resize(size_mib)
        unless valid_disk_size?(size_mib)
          raise ActionFailed, "The disk size must be an integer from 1 to #{MAX_DISK_SIZE_MIB} MiB"
        end
      end

      def resize(uuid, status, size_mib)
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
        image = @images.disk_image_path(uuid, drive_id)
        unless @images.disk_image_identity(image) == record[:image_identity]
          raise ActionFailed, "The recorded Kitchen disk image was replaced"
        end
        @images.resize_blank_disk(uuid, drive_id, image, size_mib)
        nil
      end

      def attach(saved, uuid, status)
        size = @config[:disk_size_mib]
        unless saved[:utm_uuid] == uuid
          raise ActionFailed, "The saved UTM VM changed before attaching the Kitchen disk. Retry kitchen create."
        end
        validate(saved, require_attached: false)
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
          drive_id = @images.attach_blank_disk(uuid, size)
          image_identity = @images.disk_image_identity(@images.disk_image_path(uuid, drive_id))
        end
        attachment.write(size, drive_id, image_identity: image_identity) unless record
        drive_id
      end

      def forget(uuid)
        disk_attachment(uuid).delete if UtmControl::UUID.match?(uuid.to_s)
      end

      private

      def valid_disk_size?(size)
        size.is_a?(Integer) && (1..MAX_DISK_SIZE_MIB).cover?(size)
      end

      def disk_attachment(uuid)
        UtmDiskAttachment.new(@config[:kitchen_root], uuid)
      end
    end
  end
end
