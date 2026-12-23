module Kitchen
  module Driver
    class UtmExportSource
      ARCHITECTURES = { "aarch64" => "arm64", "x86_64" => "amd64" }.freeze
      EXPORT_SCRIPT = <<~APPLESCRIPT.freeze
        on run argv
          set vmID to item 1 of argv
          set exportPath to item 2 of argv
          set appPath to item 3 of argv
          if exportPath is not "" then set destination to POSIX file exportPath
          if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
          using terms from application id "com.utmapp.UTM"
            tell application appPath
              set targetVM to virtual machine id vmID
              if status of targetVM is not stopped then error "Stop the UTM VM before packaging"
              if backend of targetVM is not qemu then error "Kitchen packaging requires a QEMU VM"
              set vmConfiguration to get configuration of targetVM
              repeat with vmDrive in drives of vmConfiguration
                if removable of vmDrive then
                  try
                    set mountedSource to source of vmDrive
                  on error number -1728
                    set mountedSource to missing value
                  end try
                  if mountedSource is not missing value then error "Detach the external UTM media before packaging"
                end if
              end repeat
              set guestArchitecture to architecture of vmConfiguration as text
              if exportPath is not "" then
                with timeout of 300 seconds
                  export targetVM to destination
                end timeout
              end if
              return guestArchitecture
            end tell
          end using terms from
        end run
      APPLESCRIPT

      attr_reader :architecture

      def initialize(uuid, app_path, command)
        @uuid = uuid
        @app_path = app_path
        @command = command
        @architecture = inspect_source
      end

      def export(bundle)
        verify_architecture(inspect_source(bundle))
      end

      def verify
        verify_architecture(inspect_source)
      end

      private

      def verify_architecture(current)
        return if current == architecture

        raise ActionFailed, "UTM VM #{@uuid} changed architecture during packaging"
      end

      def inspect_source(bundle = "")
        reported = @command.call("/usr/bin/osascript", "-e", EXPORT_SCRIPT, @uuid, bundle, @app_path, timeout: 310)
        ARCHITECTURES.fetch(reported) do
          raise ActionFailed, "UTM packaging does not support the guest architecture #{reported.inspect}"
        end
      end
    end
  end
end
