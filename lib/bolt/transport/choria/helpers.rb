# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      # Polling interval between rounds, used by the polling loops of the
      # task, shell, and apply routes. A round makes one batched RPC call
      # regardless of target count, or one for each task ID through
      # bolt_tasks, so a 1-second interval balances responsiveness against
      # broker load.
      POLL_INTERVAL_SECONDS = 1

      def target_count(targets)
        count = targets.size
        "#{count} #{count == 1 ? 'target' : 'targets'}"
      end

      # Shared polling loop for the task, shell, and apply routes. Handles sleep
      # timing, round counting, RPC failure retry, and deadline enforcement.
      #
      # The block receives the remaining targets each round, and whether the
      # round is the last one, and returns:
      #   { done: {target => output_hash}, rpc_failed: bool }
      #
      # @param targets [Array, Hash] Initial targets to poll (duped internally)
      # @param timeout [Numeric] Seconds to poll. The first round that begins after them is the last.
      # @param context [String] Label for log and error messages
      # @return [Hash] with keys:
      #   - :completed [Hash{Target => Hash}] All finished target outputs, plus a poll
      #     error for each pending target after RPC_FAILURE_RETRIES failed polls in a row
      #   - :remaining [Array, Hash] Targets still pending at the deadline
      def poll_with_retries(targets, timeout, context)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        remaining = targets.dup
        completed = {}
        poll_failures = 0
        poll_round = 0

        until remaining.empty?
          sleep(POLL_INTERVAL_SECONDS)
          poll_round += 1
          logger.debug { "Poll round #{poll_round}: #{target_count(remaining)} still pending" }

          # The last round has to begin after the deadline. A round waits all of
          # rpc-timeout for a node that does not answer, and if the poll ended
          # with it, a job that finished during that wait and before the
          # deadline would count as timed out.
          last_round = Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          round = yield(remaining, last_round)

          if round[:rpc_failed]
            poll_failures += 1
            logger.warn { "#{context} poll failed (attempt #{poll_failures}/#{RPC_FAILURE_RETRIES})" }
            break if poll_failures >= RPC_FAILURE_RETRIES

            next
          end
          poll_failures = 0

          round[:done].each do |target, output|
            completed[target] = output
            remaining.delete(target)
          end

          break if last_round
        end

        if poll_failures >= RPC_FAILURE_RETRIES
          (remaining.is_a?(Hash) ? remaining.keys : remaining).each do |target|
            completed[target] = error_output(
              "RPC requests to poll #{context} on #{target.safe_name} failed persistently",
              'bolt/choria-poll-failed'
            )
          end
          remaining.clear
        end

        { completed: completed, remaining: remaining }
      end

      # Build a Bolt::Result from an output hash. Handles both success and
      # error cases based on the presence of the :error key.
      #
      # @param target [Bolt::Target] The target this result belongs to
      # @param data [Hash] Output hash with keys :stdout, :stderr, :exitcode, and
      #   optionally :error, :error_kind, and :issue_code for failures
      # @param action [String] One of 'task', 'command', or 'script'
      # @param name [String] Task/command/script name for result metadata
      # @param position [Array] Positional info for result tracking
      # @return [Bolt::Result] The constructed result
      def build_result(target, data, action:, name:, position:)
        if data[:error]
          Bolt::Result.from_exception(
            target, Bolt::Error.new(data[:error], data[:error_kind], nil, data[:issue_code]),
            action: action, position: position
          )
        elsif action == 'task'
          Bolt::Result.for_task(target, data[:stdout], data[:stderr],
                                data[:exitcode], name, position)
        elsif %w[command script].include?(action)
          # The shell agent returns stdout and stderr separately, so
          # merged_output cannot follow the order in which they were written
          Bolt::Result.for_command(
            target,
            { 'stdout' => data[:stdout], 'stderr' => data[:stderr], 'merged_output' => data[:stdout] + data[:stderr],
              'exit_code' => data[:exitcode] },
            action, name, position
          )
        else
          raise Bolt::Error.new(
            "Unknown action '#{action}' in build_result",
            'bolt/choria-unknown-action'
          )
        end
      end

      # Convert a hash of { target => output } into Results, fire callbacks,
      # and return the Results array.
      #
      # @param target_outputs [Hash{Bolt::Target => Hash}] Map of targets to output hashes
      # @param action [String] One of 'task', 'command', or 'script'
      # @param name [String] Task/command/script name for result metadata
      # @param position [Array] Positional info for result tracking
      # @param callback [Proc] Called with :node_result events
      # @return [Array<Bolt::Result>] Results for all targets in the hash
      def emit_results(target_outputs, action:, name:, position:, &callback)
        target_outputs.map do |target, data|
          result = build_result(target, data, action: action, name: name, position: position)
          callback&.call(type: :node_result, result: result)
          result
        end
      end

      # Run the body of a batch method and return a result for each target.
      # The body gets a callback that records each node_result before it
      # passes the event on. When the body raises, each target without a
      # result gets the error as its result and a node_result, like
      # Base#with_events gives it for the other transports, and each target
      # with a result keeps it.
      #
      # @param targets [Array<Bolt::Target>] The targets of the batch
      # @param result_opts [Hash] The :action and :position of the results
      # @param callback [Proc, nil] Called with :node_start and :node_result events
      # @yield [Proc] The callback the body fires its events with
      # @return [Array<Bolt::Result>] What the body returns, or a result for each target when it raises
      def with_batch_results(targets, result_opts, callback)
        results = {}
        yield(proc do |event|
          results[event[:result].target] = event[:result] if event[:type] == :node_result
          callback&.call(event)
        end)
      rescue StandardError => e
        logger.debug { "The #{result_opts[:action]} batch raised #{e.class}: #{e.message}" }
        targets.map do |target|
          next results[target] if results.key?(target)

          result = Bolt::Result.from_exception(target, e, action: result_opts[:action], position: result_opts[:position])
          callback&.call(type: :node_result, result: result)
          result
        end
      end

      # Build an output hash from command/task output.
      def output(stdout:, stderr:, exitcode:)
        { stdout: stdout || '', stderr: stderr || '', exitcode: exitcode }
      end

      # Build an error output hash. When actual output is available (e.g.
      # a command ran but failed), pass it through so the user sees it.
      def error_output(message, kind, stdout: nil, stderr: nil, exitcode: 1, issue_code: nil)
        output(stdout: stdout, stderr: stderr, exitcode: exitcode)
          .merge(error: message, error_kind: kind, issue_code: issue_code)
      end

      # Return the exit code an agent reported, defaulting to 1 with a
      # warning if the agent returned nil.
      #
      # @param exitcode [Integer, nil] The exit code from the RPC response data
      # @param target [Bolt::Target] Target for logging context
      # @param context [String] Human-readable label for the log message
      # @return [Integer] The exit code, or 1 if nil
      def exitcode_from(exitcode, target, context)
        if exitcode.nil?
          logger.warn {
            "Agent on #{target.safe_name} returned no exit code for #{context}. " \
            "Defaulting to exit code 1. This usually indicates an agent-level error."
          }
          exitcode = 1
        end
        exitcode
      end

      # The longest value that an agent's DDL accepts for an input of an action.
      # A maxlength of 0 in a DDL means no limit, like for the client
      # library's own check.
      #
      # @param agent [String] Agent name, like 'shell'
      # @param action [String] Action name, like 'start'
      # @param input [Symbol] Input name, like :command
      # @return [Numeric] The maxlength of the input, or Float::INFINITY when the DDL sets no limit
      def ddl_input_limit(agent, action, input)
        limit = MCollective::DDL.new(agent).action_interface(action)[:input][input][:maxlength]
        limit.zero? ? Float::INFINITY : limit
      end

      # Validate that a file name does not contain path traversal sequences
      # or absolute paths. Checks both POSIX and Windows conventions.
      # Raises Bolt::Error on violations.
      #
      # @param name [String] Task file name to validate
      def validate_file_name!(name)
        if name.include?("\0")
          raise Bolt::Error.new(
            "Invalid null byte in task file name: #{name.inspect}",
            'bolt/invalid-task-filename'
          )
        end

        if absolute_path?(name)
          raise Bolt::Error.new(
            "Absolute path not allowed in task file name: '#{name}'",
            'bolt/invalid-task-filename'
          )
        end

        if name.split(%r{[/\\]}).include?('..')
          raise Bolt::Error.new(
            "Path traversal detected in task file name: '#{name}'",
            'bolt/path-traversal'
          )
        end
      end

      # The user an operation runs as on a target, or nil when it runs as the
      # Choria server's user. That is the case for root, which the Choria
      # server runs as, and on Windows, where run-as has no effect, like with
      # the PowerShell shell. The call's user comes before the run-as option.
      #
      # @param target [Bolt::Target] The target the operation runs on
      # @param run_as [String, nil] The user the call names
      # @return [String, nil]
      def run_as_user(target, run_as)
        return nil if windows_target?(target)

        user = run_as || target.options['run-as']
        user unless user == 'root'
      end

      # Whether the target's tmpdir counts as set. The merged options
      # cannot show what the user set, so a value that differs from the
      # default counts as set.
      def tmpdir_set?(target)
        target.options['tmpdir'] != Bolt::Config::Transport::Choria::DEFAULTS['tmpdir']
      end

      # Whether a path is absolute on POSIX (/tmp) or on Windows (C:\temp or D:/foo).
      def absolute_path?(path)
        path.start_with?('/') || path.match?(%r{\A[A-Za-z]:[\\/]})
      end

      # Validate an environment variable key is safe for shell interpolation.
      #
      # @param key [String] Environment variable name to validate
      # @param context [String] Description for error messages
      def validate_env_key!(key, context)
        safe_pattern = /\A[A-Za-z_][A-Za-z0-9_]*\z/
        return if safe_pattern.match?(key)

        raise Bolt::Error.new(
          "Unsafe environment variable name '#{key}' in #{context}. " \
          "Names must match #{safe_pattern.source}",
          'bolt/invalid-env-var-name'
        )
      end
    end
  end
end
