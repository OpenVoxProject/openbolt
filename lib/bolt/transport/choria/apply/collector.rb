# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      module Apply
        # Waits for the runs of one job to end, and then fetches the stdout and
        # stderr of each run that ended with an exit code in pages. It reports
        # which targets timed out and which helpers may still be running, so
        # its caller knows which jobs to clean up.
        class Collector
          # @param transport [Bolt::Transport::Choria] The transport that makes the requests
          # @param message_data_bytes [Integer] The file content of one request in bytes, which is the size of one output page
          def initialize(transport, message_data_bytes:)
            @transport = transport
            @message_data_bytes = message_data_bytes
          end

          # Polls the status of the job until each run has ended or the
          # timeout has passed, and then fetches the output of each run that
          # ended with an exit code. With streaming enabled, it prints that
          # output. Every target is in exactly one of :outputs and :failures.
          #
          # @param targets [Array<Bolt::Target>] The targets whose run was started
          # @param job [String] The job
          # @param timeout [Integer] Seconds to wait for the runs, the apply timeout
          # @return [Hash] with keys:
          #   - :outputs [Hash{Bolt::Target => Hash}] The output hash of each run that ended with an exit code
          #   - :failures [Hash{Bolt::Target => Hash}] An error output hash for every other target
          #   - :timed_out [Array<Bolt::Target>] The targets in :failures whose run hit the timeout
          #   - :unknown [Array<Bolt::Target>] The targets in :failures whose helper may still be running
          def collect(targets, job, timeout)
            misses = Hash.new(0)
            polled = @transport.poll_with_retries(targets, timeout, 'openbolt_apply.status') do |remaining|
              # A reply with statuscode 1 is among the errors, since the Choria
              # server answers 1 by itself when it could not run the agent.
              response = @transport.rpc_request('openbolt_apply', remaining, 'openbolt_apply.status') do |client|
                client.status(job: job)
              end
              next { rpc_failed: true } if response[:rpc_failed]

              # A run can last an hour, so a target fails only after 3 rounds in
              # a row without a usable reply. The task and shell polls fail it at the first.
              response[:responded].each_key { |target| misses.delete(target) }
              done = response[:responded].select { |_target, status| status[:completed] == true }
              response[:errors].each do |target, error|
                misses[target] += 1
                @transport.logger.debug do
                  "No usable status for job #{job} from #{target.safe_name}, #{misses[target]} rounds in a row"
                end
                done[target] = error if misses[target] == RPC_FAILURE_RETRIES
              end
              { rpc_failed: false, done: done }
            end

            ended = {}
            failures = {}
            timed_out = polled[:remaining].dup
            unknown = []
            polled[:completed].each do |target, status|
              if status.key?(:error_kind)
                failures[target] = status
                unknown << target
              elsif status[:exitcode].is_a?(Integer)
                if status.values_at(:stdout_size, :stderr_size).all? { |stream_size| stream_size.is_a?(Integer) && stream_size >= 0 }
                  ended[target] = status
                else
                  failures[target] = @transport.error_output(
                    "The node #{target.safe_name} reported an output size that is not a whole number of bytes",
                    'bolt/choria-apply-failed'
                  )
                end
              elsif status[:timed_out] == true
                timed_out << target
              elsif status[:error].is_a?(String)
                failures[target] = @transport.error_output(status[:error], 'bolt/choria-apply-failed')
              else
                failures[target] = @transport.error_output(
                  "The node #{target.safe_name} reported a run that ended without an exit code, an error, or a timeout",
                  'bolt/choria-apply-failed'
                )
              end
            end
            timed_out.each do |target|
              failures[target] = @transport.error_output("The run timed out after #{timeout} seconds on #{target.safe_name}",
                                                         'bolt/choria-apply-timeout')
            end

            outputs, fetch_failures = fetch_output(ended, job)
            streamer = OutputStreamer.new if Bolt::Logger.stream
            outputs.each { |target, output| streamer&.print(target, output[:stdout], output[:stderr], ended: true) }
            { outputs: outputs, failures: failures.merge(fetch_failures), timed_out: timed_out, unknown: unknown }
          end

          private

          # Fetches the stdout and stderr of each run page by page, and checks
          # each page before it uses it.
          #
          # @param ended [Hash{Bolt::Target => Hash}] The status of each run that ended with an exit code
          # @param job [String] The job
          # @return [Array] The output hash of each target whose output was fetched, and an error output
          #   hash for every other target
          def fetch_output(ended, job)
            content = ended.keys.to_h { |target| [target, { 'stdout' => ''.b, 'stderr' => ''.b }] }
            failures = {}
            ended.keys.each_slice(LARGE_REPLY_BATCH_SIZE).with_index(1) do |group, round|
              { 'stdout' => :stdout_size, 'stderr' => :stderr_size }.each do |stream, size_key|
                0.step(by: @message_data_bytes) do |offset|
                  pending = group.select { |target| !failures.key?(target) && ended[target][size_key] > offset }
                  break if pending.empty?

                  @transport.logger.debug do
                    "Fetching up to #{@message_data_bytes} bytes of #{stream} at offset #{offset} for job #{job} " \
                      "from #{@transport.target_count(pending)} in output round #{round}"
                  end
                  response = @transport.rpc_request('openbolt_apply', pending, 'openbolt_apply.output',
                                                    accept_aborted: true, file_content: true) do |client|
                    client.output(job: job, stream: stream, offset: offset, max_bytes: @message_data_bytes)
                  end
                  failures.merge!(response[:errors])
                  response[:aborted].each do |target, message|
                    failures[target] = @transport.error_output(message, 'bolt/choria-apply-failed')
                  end

                  response[:responded].except(*response[:aborted].keys).each do |target, page|
                    # A page has the bytes asked for, or the rest of the stream when that is less.
                    expected = [@message_data_bytes, ended[target][size_key] - offset].min
                    # A process that the helper left running can still append to the stream,
                    # so the page is cut at the size that the status reply reported.
                    bytes = decode(page[:data])&.byteslice(0, expected)
                    problem = if bytes.nil?
                                'data that is not base64'
                              elsif bytes.bytesize != expected
                                "#{bytes.bytesize} bytes where #{expected} were expected"
                              end
                    if problem
                      failures[target] = @transport.error_output(
                        "The node #{target.safe_name} sent #{problem} for #{stream} at offset #{offset}", 'bolt/choria-apply-failed'
                      )
                    else
                      content[target][stream] << bytes
                    end
                  end
                end
              end
            end

            # The status reply showed that these runs ended, which the error of an output request does not say.
            failures = failures.to_h do |target, failure|
              [target, @transport.error_output("The run on #{target.safe_name} ended with exit code #{ended[target][:exitcode]}, " \
                                               "but its output could not be fetched: #{failure[:error]}", failure[:error_kind])]
            end

            # A page can end in the middle of a character, so a stream is tagged
            # as UTF-8 only once it is whole.
            outputs = (ended.keys - failures.keys).to_h do |target|
              [target, @transport.output(stdout: content[target]['stdout'].force_encoding(Encoding::UTF_8),
                                         stderr: content[target]['stderr'].force_encoding(Encoding::UTF_8),
                                         exitcode: ended[target][:exitcode])]
            end
            [outputs, failures]
          end

          # Returns the bytes of a base64 page, or nil when the node sent something else.
          def decode(data)
            Base64.strict_decode64(data) if data.is_a?(String)
          rescue ArgumentError
            nil
          end
        end
      end
    end
  end
end
