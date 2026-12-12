require_relative "publication_archive"

module Kitchen
  module Driver
    class UtmPublication
      SOURCE = %i[utm_uuid instance_session_id last_action_id].freeze

      def self.discard(file, state)
        state.fetch(:utm_publications).each do |record|
          unless record.values_at(:utm_uuid, :instance_session_id) == state.values_at(:utm_uuid, :instance_session_id)
            raise ActionFailed, "UTM archive belongs to a different instance"
          end

          UtmPublicationArchive.new(file, record.fetch(:key)).remove(record)
        end
        state.delete(:utm_publications)
      rescue SystemCallError, IOError => e
        raise ActionFailed, "Cannot discard UTM publication archive: #{e.message}"
      end

      def initialize(file, state, registry)
        @file = file
        @state = file.read
        unless @state == state && SOURCE.all? { |key| UtmControl::UUID.match?(state[key].to_s) } &&
            state[:last_action] == "verify" && state[:last_error].nil? &&
            !state[:verification_in_progress] && !state[:publication_cleanup_pending]
          raise ActionFailed, "Run kitchen verify successfully before publishing this UTM instance"
        end

        @registry = registry
        @identity = state.slice(*SOURCE).merge(destination: registry.coordinates, key: registry.release_key)
        @archive = UtmPublicationArchive.new(file, registry.release_key)
        @records = @state.fetch(:utm_publications, [])
      end

      def publish(progress:)
        pending = @records.find { |record| record[:key] == @registry.release_key }
        if pending && pending.slice(*@identity.keys) != @identity
          raise ActionFailed, "A different verification owns this UTM release. Choose a new publish_version."
        end

        if pending && pending[:released]
          # A previous attempt verified the download, then failed during local cleanup.
          receipt = pending.fetch(:archive)
          release = @registry.verify_release(receipt.fetch(:sha256), receipt.fetch(:bytes))
        else
          pending ? @archive.check(pending) : @archive.prepare
          status = @registry.prepare(resume: !!pending)
          pending ||= retain { yield @archive.path }
          release = upload(pending, status, progress)
        end

        check_state
        @archive.remove(pending)
        checkpoint(remaining_records)
        release
      rescue SystemCallError, IOError => e
        raise ActionFailed, "Cannot access UTM publication archive: #{e.message}"
      end

      private

      def retain
        yield
        record = @identity.merge(archive: @archive.fingerprint)
        checkpoint(@records + [record])
        record
      end

      def upload(record, status, progress)
        check_state
        @archive.check_identity(record)
        release = @registry.publish(@archive.path, active: status == "active",
          checksum: record.fetch(:archive).fetch(:sha256), &progress)
        checkpoint(remaining_records + [record.merge(released: true)])
        release
      end

      def remaining_records
        @records.reject { |record| record[:key] == @registry.release_key }
      end

      def check_state
        raise ActionFailed, "UTM state changed during publication" unless @file.read == @state
      end

      def checkpoint(records)
        check_state
        @records = records
        @state[:utm_publications] = records
        @state.delete(:utm_publications) if records.empty?
        @file.write_atomically(@state)
      end
    end
  end
end
