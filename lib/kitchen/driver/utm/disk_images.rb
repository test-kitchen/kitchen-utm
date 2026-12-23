module Kitchen
  module Driver
    class UtmDiskImages
      def initialize(command, app_path)
        @command = command
        @app_path = app_path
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
        id = @command.call("/usr/bin/osascript", "-e", script, uuid, size_mib.to_s, @app_path.call, timeout: 120)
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
        @command.call("/usr/bin/osascript", "-e", script, uuid, drive_id, @app_path.call)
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
        @command.call("/usr/bin/osascript", "-e", script, uuid, drive_id, size_mib.to_s, image, @app_path.call, timeout: 120)
      end
    end
  end
end
