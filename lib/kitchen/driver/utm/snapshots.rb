require "fileutils"
require "json"
require "tmpdir"

module Kitchen
  module Driver
    module UtmSnapshots
      SCRIPT = <<~APPLESCRIPT.freeze
        use framework "Foundation"
        use scripting additions

        on run argv
          set operation to item 1 of argv
          set vmID to item 2 of argv
          set snapshotArgument to item 3 of argv
          set appPath to item 4 of argv
          if appPath is "" then set appPath to POSIX path of (path to application id "com.utmapp.UTM")
          set rows to {}
          with timeout of 600 seconds
            using terms from application id "com.utmapp.UTM"
              tell application appPath
                set targetVM to virtual machine id vmID
                if operation is "save" then
                  set savedSnapshot to create snapshot targetVM named snapshotArgument
                  set rows to {my snapshotRow(savedSnapshot, appPath)}
                else if operation is "list" then
                  repeat with currentSnapshot in snapshots of targetVM
                    set end of rows to my snapshotRow(contents of currentSnapshot, appPath)
                  end repeat
                else
                  set targetSnapshot to snapshot id snapshotArgument of targetVM
                  if operation is "restore" then
                    if status of targetVM is not stopped then error "Shut down the UTM VM before restoring a snapshot"
                    if data missing of targetSnapshot then error "UTM snapshot data is missing"
                    restore targetSnapshot
                  else if operation is "delete" then
                    delete snapshot targetSnapshot
                  end if
                end if
              end tell
            end using terms from
          end timeout
          set jsonData to current application's NSJSONSerialization's dataWithJSONObject:rows options:0 |error|:(missing value)
          if jsonData is missing value then error "Could not encode UTM snapshot inventory"
          return (current application's NSString's alloc()'s initWithData:jsonData encoding:(current application's NSUTF8StringEncoding)) as text
        end run

        on snapshotRow(itemRef, appPath)
          using terms from application id "com.utmapp.UTM"
            tell application appPath
              return {id of itemRef, name of itemRef, includes running state of itemRef, data missing of itemRef}
            end tell
          end using terms from
        end snapshotRow
      APPLESCRIPT

      def list_snapshots
        uuid = require_snapshot_vm(snapshot_state_file.read).first
        snapshot_entries(run_snapshot_command("list", uuid))
      end

      def save_snapshot(name)
        unless name.is_a?(String) && !name.strip.empty? && !name.include?("\0")
          raise ActionFailed, "Supply a non-empty UTM snapshot name"
        end

        uuid = require_snapshot_vm(snapshot_state_file.read).first
        snapshots = snapshot_entries(run_snapshot_command("save", uuid, name))
        raise ActionFailed, "UTM did not return the saved snapshot" unless snapshots.one?

        snapshots.first
      end

      def restore_snapshot(snapshot_id)
        id = normalize_snapshot_id(snapshot_id)
        state_file = snapshot_state_file
        state = state_file.read
        uuid, status = require_snapshot_vm(state)
        raise ActionFailed, "Shut down the UTM VM before restoring a snapshot" unless status == "stopped"

        snapshot = find_snapshot(uuid, id)
        raise ActionFailed, "UTM snapshot #{id} data is missing" if snapshot.fetch(:data_missing)

        reset_snapshot_state(state_file, state)
        run_snapshot_command("restore", uuid, snapshot.fetch(:id))
        nil
      rescue SystemCallError, IOError => e
        raise ActionFailed, "Could not complete UTM snapshot restore: #{e.message}"
      end

      def delete_snapshot(snapshot_id)
        id = normalize_snapshot_id(snapshot_id)
        uuid = require_snapshot_vm(snapshot_state_file.read).first
        snapshot = find_snapshot(uuid, id)
        run_snapshot_command("delete", uuid, snapshot.fetch(:id))
        nil
      end

      private

      def snapshot_state_file
        StateFile.new(config[:kitchen_root], instance.name)
      end

      def require_snapshot_vm(state)
        vm = managed_vm(state) if UtmControl::UUID.match?(state[:utm_uuid].to_s)
        raise ActionFailed, "No managed UTM VM found for #{instance.name}" unless vm

        vm
      end

      def run_snapshot_command(operation, uuid, argument = "")
        command("/usr/bin/osascript", "-e", SCRIPT, operation, uuid, argument, utm_app_path, timeout: 610)
      end

      def normalize_snapshot_id(snapshot_id)
        id = snapshot_id.to_s.delete_prefix("{").delete_suffix("}")
        raise ActionFailed, "Supply a UTM snapshot UUID" unless UtmControl::UUID.match?(id)

        id
      end

      def snapshot_entries(output)
        rows = JSON.parse(output)
        unless rows.is_a?(Array) && rows.all? { |row| valid_snapshot_row?(row) }
          raise ActionFailed, "Invalid UTM snapshot inventory"
        end

        rows.map do |id, name, running, missing|
          { id: id, name: name, includes_running_state: running, data_missing: missing }
        end
      rescue JSON::ParserError
        raise ActionFailed, "Invalid UTM snapshot inventory"
      end

      def valid_snapshot_row?(row)
        row.is_a?(Array) && row.size == 4 && UtmControl::UUID.match?(row[0].to_s) &&
          row[1].is_a?(String) && row[2..3].all? { |flag| flag == true || flag == false }
      end

      def find_snapshot(uuid, snapshot_id)
        snapshots = snapshot_entries(run_snapshot_command("list", uuid))
        snapshot = snapshots.find { |entry| entry.fetch(:id).casecmp?(snapshot_id) }
        raise ActionFailed, "UTM snapshot #{snapshot_id} was not found for #{instance.name}" unless snapshot

        snapshot
      end

      def reset_snapshot_state(state_file, state)
        Dir.mktmpdir("utm-restore-", File.dirname(state_file.path)) do |directory|
          pending = StateFile.new(directory, instance.name)
          pending.write(state.except(:last_action, :hostname, :port))
          File.chmod(File.stat(state_file.path).mode & 0o777, pending.path)
          unless state_file.read == state
            raise ActionFailed, "Kitchen state changed during restore for #{instance.name}"
          end

          File.rename(pending.path, state_file.path)
        end
      end
    end
  end
end
