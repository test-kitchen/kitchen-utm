require_relative "package_bundle"

module Kitchen
  module Driver
    module UtmPackage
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

      def package(state)
        helper = package_helper
        uuid, = require_managed_power_vm(state)
        architecture = package_architecture(uuid)
        output = File.join(config[:kitchen_root], "#{instance.name}.box")
        runner = ->(tar, *args) { command(tar, "--no-mac-metadata", *args, timeout: 600) }
        verify_source = -> { verify_package_source(uuid, architecture) }

        published = helper.new(output, provider: "utm", architecture: architecture)
          .publish(runner: runner, before_publish: verify_source) do |directory|
            bundle = File.join(directory, "box.utm")
            verify_package_source(uuid, architecture, bundle)
            UtmPackageBundle.new(bundle, method(:command)).prepare
            info("Operator-installed SSH keys are preserved in this box.")

            ["box.utm"]
          end
        info("Packaged UTM box at #{published}")
        published
      end

      private

      def package_helper
        begin
          require "kitchen/box/package"
        rescue LoadError => e
          raise unless e.path == "kitchen/box/package"
        end
        if defined?(Kitchen::Box::Package)
          helper = Kitchen::Box::Package
          if helper.instance_method(:initialize).parameters.include?([:keyreq, :architecture]) &&
              helper.instance_method(:publish).parameters.include?([:key, :before_publish])
            return helper
          end
        end

        raise ActionFailed, "UTM packaging requires Test Kitchen with shared box publication. See the manual export recipe in the kitchen-utm README."
      end

      def package_architecture(uuid, bundle = "")
        reported = command("/usr/bin/osascript", "-e", EXPORT_SCRIPT, uuid, bundle, utm_app_path, timeout: 310)
        ARCHITECTURES.fetch(reported) do
          raise ActionFailed, "UTM packaging does not support the guest architecture #{reported.inspect}"
        end
      end

      def verify_package_source(uuid, architecture, bundle = "")
        return if package_architecture(uuid, bundle) == architecture

        raise ActionFailed, "UTM VM #{uuid} changed architecture during packaging"
      end
    end
  end
end
