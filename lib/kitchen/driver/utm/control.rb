require "etc"
require "mixlib/shellout"

module Kitchen
  module Driver
    module UtmControl
      UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

      private

      def with_start_lock
        flags = File::RDWR | File::CREAT | File::NOFOLLOW
        File.open(start_lock_path, flags, 0o600) do |lock|
          unless lock.flock(File::LOCK_EX)
            raise ActionFailed, "Could not acquire the UTM startup lock"
          end

          yield
        end
      rescue SystemCallError => e
        raise ActionFailed, "Could not use the UTM startup lock: #{e.message}"
      end

      def start_lock_path
        File.join(Etc.systmpdir, "kitchen-utm-start-#{Process.uid}.lock")
      end

      def command(*arguments, timeout: 30)
        process = Mixlib::ShellOut.new(*arguments, timeout: timeout)
        process.run_command
        if process.error?
          [process.stdout, process.stderr].each { |stream| stream.force_encoding(Encoding::UTF_8).scrub! }
        end
        process.error!
        process.stdout.strip
      rescue Mixlib::ShellOut::ShellCommandFailed, Mixlib::ShellOut::CommandTimeout, SystemCallError => e
        detail = e.message.dup.force_encoding(Encoding::UTF_8).scrub
        raise ActionFailed, "#{File.basename(arguments.first)} #{arguments[1]} failed: #{detail}"
      end

      def utmctl(*arguments, timeout: 30)
        command(config[:utmctl], *arguments, timeout: timeout)
      end

      def registered_vms
        utmctl("list").lines.filter_map do |line|
          uuid, status, name = line.strip.split(/\s+/, 3)
          [uuid, status.downcase, name] if UUID.match?(uuid.to_s) && status && name
        end
      end

      def import_vm(bundle)
        script = <<~APPLESCRIPT
          on run argv
            set bundleFile to POSIX file (item 1 of argv)
            with timeout of 600 seconds
              tell application id "com.utmapp.UTM"
                set importedVM to import new virtual machine from bundleFile
                return id of importedVM
              end tell
            end timeout
          end run
        APPLESCRIPT
        uuid = command("/usr/bin/osascript", "-e", script, bundle, timeout: 610)
        raise ActionFailed, "UTM import did not return a VM UUID" unless UUID.match?(uuid)

        uuid
      end
    end
  end
end
