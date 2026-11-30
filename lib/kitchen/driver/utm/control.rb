require "etc"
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
        unless tool.is_a?(String) && !tool.empty? && !tool.include?("\0")
          raise ActionFailed, "Could not resolve the configured utmctl path: expected a non-empty executable path"
        end

        candidates = if tool.include?(File::SEPARATOR)
                       [tool]
                     else
                       search_path = ENV.fetch("PATH", "/usr/bin:/bin")
                       search_path = "." if search_path.empty?
                       search_path.split(File::PATH_SEPARATOR, -1).map do |directory|
                         File.join(directory.empty? ? "." : directory, tool)
                       end
                     end
        executable = candidates.find { |path| File.file?(path) && File.executable?(path) }
        unless executable
          raise ActionFailed, "Could not resolve the configured utmctl path: #{tool.inspect} is not an executable file"
        end

        resolved = File.realpath(executable)
        resolved[%r{\A(.+\.app)/Contents/MacOS/[^/]+\z}, 1].to_s
      rescue SystemCallError, ArgumentError => e
        raise ActionFailed, "Could not resolve the configured utmctl path: #{e.message}"
      end

      def update_vm_sizing(uuid, cpus:, memory:)
        return unless cpus || memory

        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set cpuOverride to item 2 of argv
            set memoryOverride to item 3 of argv
            set appPath to item 4 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                set targetVM to virtual machine id vmID
                if cpuOverride is "" then
                  set overrides to {memory:(memoryOverride as integer)}
                else if memoryOverride is "" then
                  set overrides to {cpu cores:(cpuOverride as integer)}
                else
                  set overrides to {cpu cores:(cpuOverride as integer), memory:(memoryOverride as integer)}
                end if
                update configuration of targetVM with overrides
              end tell
            end using terms from
          end run
        APPLESCRIPT
        command("/usr/bin/osascript", "-e", script, uuid, cpus.to_s, memory.to_s, utm_app_path)
      end

      def update_shared_folder(uuid, source)
        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set shareTarget to POSIX file (item 2 of argv)
            set appPath to item 3 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                launch
                set targetVM to virtual machine id vmID
                if status of targetVM is not stopped then error "UTM synced folder setup requires a stopped VM"
                update registry of targetVM with {shareTarget}
              end tell
            end using terms from
          end run
        APPLESCRIPT
        command("/usr/bin/osascript", "-e", script, uuid, source, utm_app_path)
      end

      def bridge_interfaces
        require_relative "bridge_interfaces"
        UtmBridgeInterfaces.list
      rescue LoadError => e
        raise ActionFailed, "Cannot list macOS vmnet bridge interfaces: #{e.message}"
      end

      def verify_configured_network(uuid)
        network_mode = config[:network_mode]
        return if network_mode == "inherit"

        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set appPath to item 2 of argv
            set expectedMode to item 3 of argv
            set expectedInterface to item 4 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                launch
                set targetVM to virtual machine id vmID
                if backend of targetVM is not qemu then return false
                set vmConfig to get configuration of targetVM
                set adapters to get network interfaces of vmConfig
                if (count of adapters) is not 1 then return false
                set adapter to first item of adapters
                if isolate from host of adapter then return false
                if expectedMode is "bridged" then
                  if mode of adapter is not bridged then return false
                  considering case
                    if host interface of adapter is not expectedInterface then return false
                  end considering
                  if (count of port forwards of adapter) is not 0 then return false
                else if mode of adapter is not host then
                  return false
                end if
                set customArguments to get qemu additional arguments of vmConfig
                return (count of customArguments) is 0
              end tell
            end using terms from
          end run
        APPLESCRIPT
        return if command("/usr/bin/osascript", "-e", script, uuid, utm_app_path, network_mode, config[:bridge_interface].to_s) == "true"

        raise ActionFailed, "UTM VM #{uuid} no longer has the expected #{network_mode} configuration. Run kitchen destroy before recreating it."
      end

      def ensure_boot_iso(uuid, path)
        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set expectedPath to item 2 of argv
            set mediaFile to POSIX file expectedPath
            set appPath to item 3 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                launch
                set targetVM to virtual machine id vmID
                if backend of targetVM is not qemu then error "driver.boot_iso requires a QEMU box"
                set vmConfig to get configuration of targetVM
                set existingDrives to get drives of vmConfig
                set matchingIDs to my matchingISOIDs(existingDrives, expectedPath)
                if (count of matchingIDs) is 1 then return
                if (count of matchingIDs) is greater than 1 then error "The boot ISO is attached to more than one UTM drive"
                if status of targetVM is not stopped then error "The UTM VM must be stopped to attach its boot ISO"
                if (count of existingDrives) is 0 then error "Cannot verify the existing UTM drive inventory"

                set driveRecords to {}
                repeat with existingDrive in existingDrives
                  set end of driveRecords to {id:(id of existingDrive)}
                end repeat
                set originalCount to count of driveRecords
                -- UTM 5.0.9 provides VirtIO SCSI on arm64 virt machines. NoCloud can see that ISO during early boot.
                if architecture of vmConfig is "aarch64" and machine of vmConfig starts with "virt" then
                  set end of driveRecords to {removable:true, interface:SCSI, source:mediaFile}
                else
                  set end of driveRecords to {removable:true, source:mediaFile}
                end if
                update configuration of targetVM with {drives:driveRecords}

                set vmConfig to get configuration of targetVM
                set updatedDrives to get drives of vmConfig
                if (count of updatedDrives) is not (originalCount + 1) then error "Cannot verify the new removable UTM drive"
                repeat with driveIndex from 1 to originalCount
                  if id of item driveIndex of updatedDrives is not id of item driveIndex of driveRecords then error "UTM changed an existing drive"
                end repeat
                set attachedIDs to my matchingISOIDs(updatedDrives, expectedPath)
                set newDriveID to id of last item of updatedDrives
                if (count of attachedIDs) is not 1 then error "Cannot verify exactly one UTM boot ISO source"
                if (item 1 of attachedIDs) is not newDriveID then error "The UTM boot ISO does not match the new drive"
              end tell
            end using terms from
          end run

          on matchingISOIDs(configuredDrives, expectedPath)
            set matchingIDs to {}
            using terms from application id "com.utmapp.UTM"
              repeat with configuredDrive in configuredDrives
                if removable of configuredDrive then
                  set currentSource to missing value
                  try
                    set currentSource to source of configuredDrive
                  on error errorMessage number errorNumber
                    if errorNumber is not -1728 then error errorMessage number errorNumber
                  end try
                  if currentSource is not missing value then
                    considering case
                      if POSIX path of currentSource is expectedPath then set end of matchingIDs to id of configuredDrive
                    end considering
                  end if
                end if
              end repeat
            end using terms from
            return matchingIDs
          end matchingISOIDs
        APPLESCRIPT
        command("/usr/bin/osascript", "-e", script, uuid, path, utm_app_path, timeout: 120)
      end

      def attach_blank_disk(uuid, size_mib)
        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set diskSize to item 2 of argv as integer
            set appPath to item 3 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                set targetVM to virtual machine id vmID
                if backend of targetVM is not qemu then error "driver.disk_size_mib requires a QEMU box"
                set vmConfig to get configuration of targetVM
                set existingDrives to get drives of vmConfig
                if (count of existingDrives) is 0 then error "Cannot verify the existing UTM drive inventory"
                set driveRecords to {}
                repeat with existingDrive in existingDrives
                  set end of driveRecords to {id:(id of existingDrive)}
                end repeat
                set originalCount to count of driveRecords
                set end of driveRecords to {guest size:diskSize, interface:VirtIO}
                update configuration of targetVM with {drives:driveRecords}
                set vmConfig to get configuration of targetVM
                set attachedDrives to get drives of vmConfig
                if (count of attachedDrives) is not (originalCount + 1) then error "Cannot verify the new UTM drive"
                repeat with driveIndex from 1 to originalCount
                  if id of item driveIndex of attachedDrives is not id of item driveIndex of driveRecords then error "UTM changed an existing drive"
                end repeat
                return id of last item of attachedDrives
              end tell
            end using terms from
          end run
        APPLESCRIPT
        id = command("/usr/bin/osascript", "-e", script, uuid, size_mib.to_s, utm_app_path, timeout: 120)
        raise ActionFailed, "UTM did not return a drive ID" if id.empty?

        id
      end

      def disk_image_path(uuid, drive_id)
        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set diskID to item 2 of argv
            set appPath to item 3 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                set vmConfig to get configuration of virtual machine id vmID
                repeat with existingDrive in (get drives of vmConfig)
                  considering case
                    if id of existingDrive is diskID and not removable of existingDrive then return POSIX path of (source of existingDrive)
                  end considering
                end repeat
                error "Could not find the recorded Kitchen disk in UTM"
              end tell
            end using terms from
          end run
        APPLESCRIPT
        command("/usr/bin/osascript", "-e", script, uuid, drive_id, utm_app_path)
      end

      def disk_image_identity(image)
        stat = File.lstat(image)
        return unless stat.file?

        [stat.dev, stat.ino, stat.birthtime.to_i, stat.birthtime.nsec]
      rescue Errno::ENOENT, Errno::EACCES, Errno::EPERM, NotImplementedError
        nil
      end

      def resize_blank_disk(uuid, drive_id, image, size_mib)
        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set diskID to item 2 of argv
            set diskSize to item 3 of argv as integer
            set expectedImage to item 4 of argv
            set appPath to item 5 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                launch
                set targetVM to virtual machine id vmID
                if backend of targetVM is not qemu then error "Disk growth requires a QEMU VM"
                if status of targetVM is not stopped then error "Shut down the UTM VM before resizing its Kitchen disk"
                set vmConfig to get configuration of targetVM
                set existingDrives to get drives of vmConfig
                set driveRecords to {}
                set matchedDrives to 0
                repeat with existingDrive in existingDrives
                  set existingID to id of existingDrive
                  considering case
                    if existingID is diskID then
                      if removable of existingDrive then error "The recorded Kitchen disk became removable"
                      if POSIX path of (source of existingDrive) is not expectedImage then error "The recorded Kitchen disk image was replaced"
                      set end of driveRecords to {id:existingID, guest size:diskSize}
                      set matchedDrives to matchedDrives + 1
                    else
                      set end of driveRecords to {id:existingID}
                    end if
                  end considering
                end repeat
                if matchedDrives is not 1 then error "Could not verify the recorded Kitchen disk in UTM"
                update configuration of targetVM with {drives:driveRecords}
              end tell
            end using terms from
          end run
        APPLESCRIPT
        command("/usr/bin/osascript", "-e", script, uuid, drive_id, size_mib.to_s, image, utm_app_path, timeout: 120)
      end

      def managed_guest_boot_id(uuid)
        script = <<~APPLESCRIPT
          on run argv
            set vmID to item 1 of argv
            set appPath to item 2 of argv
            if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                set bootFile to open file (virtual machine id vmID) at "/proc/sys/kernel/random/boot_id" for reading
                return read bootFile for length 37 closing true
              end tell
            end using terms from
          end run
        APPLESCRIPT
        boot_id = command("/usr/bin/osascript", "-e", script, uuid, utm_app_path, timeout: 5)
        return boot_id if UUID.match?(boot_id)

        raise ActionFailed, "UTM guest agent returned an invalid boot ID for VM #{uuid}"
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
