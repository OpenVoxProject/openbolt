# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      module Apply
        # Puts one file into the job directory of a set of targets through the
        # put action of the openbolt_apply agent, in chunks. The agent checks
        # the SHA-256 digest of the whole file when the last chunk arrives.
        class Sender
          # @param transport [Bolt::Transport::Choria] The transport that sends the requests
          # @param message_data_bytes [Integer] The file content per request in bytes
          # @param upload_batch_size [Integer] The number of targets one request is published to at a time
          def initialize(transport, message_data_bytes:, upload_batch_size:)
            @transport = transport
            @message_data_bytes = message_data_bytes
            @upload_batch_size = upload_batch_size
          end

          # Sends the file to the targets one chunk at a time. A target that
          # fails a chunk gets no later ones.
          #
          # @param targets [Array<Bolt::Target>] The targets to send the file to
          # @param job [String] The job, 16 hex characters
          # @param name [String] The job file, which is helper, plugins, or arguments
          # @param bytes [String] The content of the file
          # @return [Hash{Bolt::Target => Hash}] The error output of each target that failed, empty when all got the file
          def put(targets, job, name, bytes)
            return {} if targets.empty?

            size = bytes.bytesize
            digest = Digest::SHA256.hexdigest(bytes)
            @transport.logger.debug { "Sending the #{name} file of job #{job} to #{@transport.target_count(targets)}, #{size} bytes" }

            failures = {}
            pending = targets
            offset = 0
            loop do
              chunk = bytes.byteslice(offset, @message_data_bytes)
              final = offset + chunk.bytesize >= size
              request = { job: job, name: name, offset: offset, data: Base64.strict_encode64(chunk) }
              if final
                request[:final] = true
                request[:sha256] = digest
              end
              response = @transport.rpc_request('openbolt_apply', pending, 'openbolt_apply.put',
                                                accept_aborted: true, file_content: true) do |client|
                # The gem publishes the request to this many nodes at a time
                # and waits 1 second between the batches unless the pause is 0.
                client.batch_size = @upload_batch_size
                client.batch_sleep_time = 0
                client.put(**request)
              end

              failures.merge!(response[:errors])
              response[:aborted].each do |target, message|
                # The agent answers a checksum mismatch with its own digest.
                digest_on_node = response[:responded][target][:sha256]
                kind = digest_on_node.is_a?(String) && digest_on_node != digest ? 'bolt/choria-checksum-mismatch' : 'bolt/choria-apply-failed'
                failures[target] = @transport.error_output(message, kind)
              end
              pending -= failures.keys
              break if final || pending.empty?

              offset += chunk.bytesize
            end
            failures
          end
        end
      end
    end
  end
end
