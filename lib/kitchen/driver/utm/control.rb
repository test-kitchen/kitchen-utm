require "json"
require "mixlib/shellout"

module Kitchen
  module Driver
    module UtmControl
      UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
      VM_STATES = %w[stopped starting started pausing paused resuming stopping].freeze
      INVENTORY_SCRIPT = <<~APPLESCRIPT.freeze
        use framework "Foundation"
        use scripting additions

        on run argv
          set appPath to item 1 of argv
          if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
          set rows to {}
          using terms from application id "com.utmapp.UTM"
            tell application appPath
              repeat with vm in virtual machines
                set end of rows to {id of vm, status of vm as text, name of vm}
              end repeat
            end tell
          end using terms from
          set jsonData to current application's NSJSONSerialization's dataWithJSONObject:rows options:0 |error|:(missing value)
          if jsonData is missing value then error "Could not encode UTM VM inventory"
          return (current application's NSString's alloc()'s initWithData:jsonData encoding:(current application's NSUTF8StringEncoding)) as text
        end run
      APPLESCRIPT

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
        rows = JSON.parse(command("/usr/bin/osascript", "-e", INVENTORY_SCRIPT, utm_app_path))
        unless rows.is_a?(Array) && rows.all? { |row| valid_inventory_row?(row) }
          raise ActionFailed, "UTM returned an invalid VM inventory"
        end

        ids = rows.map { |uuid, _status, _name| uuid.downcase }
        raise ActionFailed, "UTM returned duplicate VM IDs" unless ids.uniq.size == ids.size

        rows
      rescue JSON::ParserError
        raise ActionFailed, "UTM returned an invalid VM inventory"
      end

      def valid_inventory_row?(row)
        return false unless row.is_a?(Array) && row.size == 3 && row.all?(String)

        uuid, status, = row
        UUID.match?(uuid) && VM_STATES.include?(status)
      end

      def utm_app_path
        tool = config[:utmctl]
        resolved = File.realpath(tool)
        resolved[%r{\A(.+\.app)/Contents/MacOS/[^/]+\z}, 1].to_s
      rescue Errno::ENOENT
        tool[%r{\A(.+\.app)/Contents/MacOS/[^/]+\z}, 1].to_s
      rescue SystemCallError => e
        raise ActionFailed, "Could not resolve the configured utmctl path: #{e.message}"
      end

      def import_vm(bundle)
        script = <<~APPLESCRIPT
          on run argv
            set bundleFile to POSIX file (item 1 of argv)
            set appPath to item 2 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            with timeout of 600 seconds
              using terms from application id "com.utmapp.UTM"
                tell application appPath
                  set importedVM to import new virtual machine from bundleFile
                  return id of importedVM
                end tell
              end using terms from
            end timeout
          end run
        APPLESCRIPT
        uuid = command("/usr/bin/osascript", "-e", script, bundle, utm_app_path, timeout: 610)
        raise ActionFailed, "UTM import did not return a VM UUID" unless UUID.match?(uuid)

        uuid
      end
    end
  end
end
