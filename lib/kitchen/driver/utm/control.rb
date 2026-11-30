require "mixlib/shellout"

module Kitchen
  module Driver
    module UtmControl
      UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

      private

      def command(*arguments, timeout: 30)
        process = Mixlib::ShellOut.new(*arguments, timeout: timeout)
        process.run_command
        process.error!
        process.stdout.strip
      rescue Mixlib::ShellOut::ShellCommandFailed, Mixlib::ShellOut::CommandTimeout, SystemCallError => e
        raise ActionFailed, "#{File.basename(arguments.first)} #{arguments[1]} failed: #{e.message}"
      end

      def utmctl(*arguments, timeout: 30)
        command(config[:utmctl], *arguments, timeout: timeout)
      end

      def registered_vms
        lines = utmctl("list").lines
        unless lines.shift.to_s.strip.match?(/\AUUID\s+Status\s+Name\z/)
          raise ActionFailed, "UTM returned an invalid VM inventory header"
        end

        lines.reject { |line| line.strip.empty? }.map do |line|
          uuid, status, name = line.strip.split(/\s+/, 3)
          unless UUID.match?(uuid.to_s) && status && name
            raise ActionFailed, "UTM returned an invalid VM inventory entry"
          end

          [uuid, status.downcase, name]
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
