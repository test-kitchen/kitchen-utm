require "digest"

module Kitchen
  module Driver
    # The path is derived locally. Never use a pathname saved in Kitchen state.
    class UtmPublicationArchive
      attr_reader :path

      def initialize(file, key)
        raise ActionFailed, "Invalid UTM release key" unless /\A[0-9a-f]{64}\z/.match?(key.to_s)

        @directory = "#{file.path}.utm-publish"
        @path = File.join(@directory, "#{key}.box")
      end

      def prepare
        Dir.mkdir(@directory, 0o700) unless File.exist?(@directory)
        raise ActionFailed, "Unrecorded UTM publication archive at #{path}" if present?
      end

      def fingerprint
        check_directory
        before = stat
        digest = File.open(path, File::RDONLY | File::NOFOLLOW) do |io|
          sha = Digest::SHA256.new
          while (chunk = io.read(1024 * 1024))
            sha << chunk
          end
          sha.hexdigest
        end
        raise ActionFailed, "UTM archive changed during hashing" unless stat == before

        before.merge(sha256: digest)
      end

      def check(record)
        raise ActionFailed, "Retained UTM archive changed" unless record.fetch(:archive) == fingerprint
      end

      # Recheck after potentially slow registry preparation or state writes.
      def check_identity(record)
        check_directory
        return if record.fetch(:archive).except(:sha256) == stat

        raise ActionFailed, "UTM archive replaced or modified before upload"
      end

      def remove(record)
        return unless present?

        check(record)
        File.unlink(path)
        Dir.rmdir(@directory) if Dir.empty?(@directory)
      end

      private

      def present?
        return false unless File.exist?(@directory) || File.symlink?(@directory)

        check_directory
        File.exist?(path) || File.symlink?(path)
      end

      def check_directory
        dir = File.lstat(@directory)
        return if dir.directory? && dir.owned? && (dir.mode & 0o7777) == 0o700

        raise ActionFailed, "UTM publication requires a private directory at #{@directory}"
      end

      def stat
        file = File.lstat(path)
        unless file.file? && file.owned? && file.nlink == 1 && (file.mode & 0o7777) == 0o600 && file.size.positive?
          raise ActionFailed, "Invalid or non-private UTM archive at #{path}"
        end

        { bytes: file.size, device: file.dev, inode: file.ino, changed: file.ctime.to_r.to_s }
      end
    end
  end
end
