require "fileutils"

module Kitchen
  module Driver
    module UtmSharedFolder
      MOUNT_SHARE = <<~'SH'.freeze
        set -eu
        target=$1
        access=$2
        if mountpoint -q -- "$target"; then
          source=$(findmnt -nr -o SOURCE --mountpoint "$target")
          type=$(findmnt -nr -o FSTYPE --mountpoint "$target")
          options=$(findmnt -nr -o OPTIONS --mountpoint "$target")
          case ",$options," in
            *",$access,"*) if [ "$source" = share ] && [ "$type" = 9p ]; then exit 0; fi ;;
          esac
          echo "Another filesystem or sharing mode is already mounted at $target" >&2
          exit 1
        fi
        mkdir -p -- "$target"
        mount -t 9p -o "trans=virtio,version=9p2000.L,$access" share "$target"
      SH

      private

      def shared_folder(state)
        entries = config[:synced_folders]
        raise ActionFailed, "driver.synced_folders must be a list" unless entries.is_a?(Array)

        folders = entries.filter_map { |entry| parse_shared_folder(entry) }
        raise ActionFailed, "UTM QEMU supports one active synced folder" if folders.size > 1

        folder = folders.first
        if (state[:utm_name] || state[:utm_uuid]) && folder != state[:utm_shared_folder]
          raise ActionFailed, "Run kitchen destroy before changing driver.synced_folders"
        end
        folder
      end

      def parse_shared_folder(entry)
        unless entry.is_a?(Array) && (2..3).cover?(entry.size) && entry.first(2).all?(String)
          raise ActionFailed, "Each synced_folders entry needs a host path, a guest path, and optional YAML options"
        end

        source, target, options = entry
        options = {} if options.nil?
        unless options.is_a?(Hash) && (options.keys - %i[create disabled readonly]).empty? &&
            options.values.all? { |value| value == true || value == false }
          raise ActionFailed, "UTM synced folder options are create, disabled and readonly, each true or false"
        end
        return if options[:disabled]

        target = target.sub(%r{\A/+}, "/")
        unless !source.empty? && !source.include?("\0") && target.start_with?("/") &&
            !target.include?("\0") && File.expand_path(target, "/") != "/"
          raise ActionFailed, "Provide a host folder and an absolute guest mount path other than /"
        end

        source = source.gsub("%{instance_name}", instance.name) if source.include?("%{instance_name}")
        source = canonical_share_path(File.expand_path(source, config[:kitchen_root]))
        { source: source, target: File.expand_path(target, "/"),
          readonly: options.fetch(:readonly, false), create: options.fetch(:create, false) }
      rescue SystemCallError => e
        raise ActionFailed, "Cannot resolve UTM synced folder: #{e.message}"
      end

      def canonical_share_path(source)
        missing = []
        until File.exist?(source)
          missing.unshift(File.basename(source))
          source = File.dirname(source)
        end
        resolved = File.realpath(source)
        missing.empty? ? resolved : File.join(resolved, *missing)
      end

      def register_shared_folder(uuid, folder)
        source = folder.fetch(:source)
        unless canonical_share_path(source) == source
          raise ActionFailed, "Synced folder path changed during setup: #{source}"
        end
        FileUtils.mkdir_p(source) if folder.fetch(:create)
        raise ActionFailed, "Synced folder not found: #{source}" unless File.directory?(source)

        unless File.realpath(source) == source
          raise ActionFailed, "Synced folder path changed during setup: #{source}"
        end
        update_shared_folder(uuid, source)
      rescue SystemCallError => e
        raise ActionFailed, "Cannot prepare UTM synced folder: #{e.message}"
      end

      def mount_shared_folder(uuid, folder, timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        target = folder.fetch(:target)
        access = folder.fetch(:readonly) ? "ro" : "rw"
        last_error = nil
        while (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)).positive?
          begin
            utmctl("exec", uuid, "--cmd", "/bin/true", timeout: [remaining, 5].min)
          rescue ActionFailed => e
            last_error = e.message
          else
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if remaining.positive?
              utmctl("exec", uuid, "--cmd", "/bin/sh", "-c", MOUNT_SHARE, "kitchen-utm", target, access,
                     timeout: remaining)
              return
            end
          end
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          sleep [remaining, 1].min if remaining.positive?
        end
        message = "Guest agent unavailable after #{timeout} seconds"
        raise ActionFailed, [message, last_error].compact.join(". ")
      rescue ActionFailed => e
        raise ActionFailed, "Cannot mount UTM synced folder at #{target}: #{e.message}"
      end
    end
  end
end
