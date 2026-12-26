# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      # Ends each error and warning about what the bolt_tasks route cannot do.
      SHELL_AGENT_HINT = 'Set task-agent to shell, or pass --choria-task-agent shell, to run the task through the shell agent.'

      # Run a task via the bolt_tasks agent. Groups targets by implementation
      # to support mixed-platform batches. Starts all groups before polling any
      # of them so tasks execute concurrently on nodes across implementations.
      #
      # @param targets [Array<Bolt::Target>] Targets that have the bolt_tasks agent
      # @param task [Bolt::Task] Task to execute
      # @param arguments_by_target [Hash{Bolt::Target => Hash}] Task parameter names to values for each target
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param run_as [String, nil] The user the call names
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>] Results for all targets
      def run_task_via_bolt_tasks(targets, task, arguments_by_target, result_opts, run_as:, &callback)
        logger.debug { "Running task #{task.name} via bolt_tasks agent on #{target_count(targets)}" }
        groups, results = group_by_implementation(targets, task, result_opts, &callback)

        if tmpdir_set?(targets.first) || !targets.first.options['cleanup']
          Bolt::Logger.warn_once('choria_bolt_tasks_options',
                                 'The tmpdir and cleanup options have no effect on a task that runs through the bolt_tasks ' \
                                 "agent. #{SHELL_AGENT_HINT}")
        end
        if targets.any? { |target| run_as_user(target, run_as) } &&
           (targets.first.options['run-as-command'] || targets.first.options['sudo-executable'])
          Bolt::Logger.warn_once('choria_bolt_tasks_run_as_options',
                                 'The run-as-command and sudo-executable options have no effect on a task that runs through the ' \
                                 "bolt_tasks agent, which switches to the run-as user itself. #{SHELL_AGENT_HINT}")
        end

        # The file list of every implementation is built before the first
        # request, since building it checks the file names and reads the
        # files. If a later implementation raised after an earlier one
        # started, those tasks would run with nobody polling them.
        environment = targets.first.options['puppet-environment']
        file_specs = groups.keys.to_h do |implementation|
          impl_files = [{ 'name' => File.basename(implementation['name']), 'path' => implementation['path'] }] +
                       implementation['files']
          [implementation, impl_files.map { |file| task_file_spec(file, task.module_name, environment) }.to_json]
        end

        # A target whose task the bolt_tasks agent cannot run as asked gets
        # its error before the first request too, and gets no request.
        refusals = bolt_tasks_refusals(groups, task, file_specs, arguments_by_target, targets.first.options['interpreters'], run_as)
        refused = refusals.transform_values { |refusal| error_output("#{refusal} #{SHELL_AGENT_HINT}", 'bolt/choria-unsupported-task') }
        results += emit_results(refused, **result_opts, &callback)

        # Start all implementation groups. Each implementation gets one
        # download and one run_no_wait for each group of targets with equal
        # arguments that run as the same user. Tasks begin executing on nodes
        # as soon as run_no_wait returns.
        task_ids = {}
        groups.each do |implementation, impl_targets|
          runnable = impl_targets - refused.keys
          next if runnable.empty?

          started_ids, start_results = download_and_start_task(runnable, task, implementation, file_specs[implementation],
                                                               arguments_by_target, result_opts, run_as: run_as, &callback)
          results += start_results
          task_ids.merge!(started_ids)
        end

        # Poll all started targets in one loop. Tasks are already running
        # concurrently on nodes, so wall time is dominated by the longest
        # task, not the sum.
        timeout = targets.first.options['task-timeout']
        results + emit_results(poll_task_status(task_ids, task, timeout), **result_opts, &callback)
      end

      # The reason why the bolt_tasks agent cannot run the task as asked, for
      # each target where it cannot. The file list limit comes from the
      # download, which is the first request that contains the list. A task
      # with extra files that takes its input on stdin or as PowerShell
      # parameters must not be refused, although the agent sets _installdir
      # only in the environment. A task that finds its files from its own
      # path runs without it, and the tasks that use a task helper do that.
      #
      # @param groups [Hash{Hash => Array<Bolt::Target>}] Each implementation and the targets that selected it
      # @param task [Bolt::Task] Task being executed
      # @param file_specs [Hash{Hash => String}] The file specs of each implementation, as JSON
      # @param arguments_by_target [Hash{Bolt::Target => Hash}] Task parameter names to values for each target
      # @param interpreters [Hash, nil] The interpreters option of the batch
      # @param run_as [String, nil] The user the call names
      # @return [Hash{Bolt::Target => String}] The reason for each target that the agent cannot run the task on
      def bolt_tasks_refusals(groups, task, file_specs, arguments_by_target, interpreters, run_as)
        files_limit = ddl_input_limit('bolt_tasks', 'download', :files)
        input_limit = ddl_input_limit('bolt_tasks', 'run_no_wait', :input)
        run_as_limit = ddl_input_limit('bolt_tasks', 'run_no_wait', :run_as)
        refusals = groups.each_with_object({}) do |(implementation, impl_targets), found|
          checked_targets = impl_targets
          if select_interpreter(implementation['path'], interpreters)
            # A task like this starts without the entry on the shell agent's
            # route and over WinRM too, so the entry is no reason to refuse it.
            checked_targets, refused_targets = impl_targets.partition do |target|
              runs_in_powershell?(target, implementation['path'], implementation['input_method'])
            end
            refusal = "The interpreters option has an entry for #{File.extname(implementation['path'])} files, " \
                      "which the bolt_tasks agent cannot apply to task #{task.name}."
            refused_targets.each { |target| found[target] = refusal }
          end

          file_list = file_specs[implementation]
          if file_list.size > files_limit
            refusal = "The file list of task #{task.name} is #{file_list.size} characters long as JSON, " \
                      "and the bolt_tasks agent accepts #{files_limit}."
            checked_targets.each { |target| found[target] = refusal }
            next
          end

          checked_targets.group_by { |target| arguments_by_target[target] }.each do |arguments, arguments_targets|
            input = arguments.to_json
            refusal = if input.size > input_limit
                        "The arguments of task #{task.name} are #{input.size} characters long as JSON, " \
                          "and the bolt_tasks agent accepts #{input_limit}."
                      elsif implementation['input_method'] == 'environment'
                        # The agent puts value.to_s into the environment, and the
                        # other transports put a value that is not a String there as JSON.
                        # A nil value passes. The agent gives it an empty string,
                        # which a shell task reads as a parameter that was not given.
                        unlike_json = arguments.filter_map do |name, value|
                          next if value.nil? || value.is_a?(String) || JSON.parse(value.to_s) == value

                          name
                        rescue JSON::ParserError
                          name
                        end
                        if unlike_json.any?
                          "Task #{task.name} takes its input from the environment only, where the bolt_tasks agent does " \
                            "not pass these parameters as JSON: #{unlike_json.join(', ')}."
                        end
                      end
            arguments_targets.each { |target| found[target] = refusal } if refusal
          end
        end
        groups.values.flatten.each do |target|
          user = run_as_user(target, run_as)
          next unless user && user.size > run_as_limit

          refusals[target] = "The run-as user '#{user}' is #{user.size} characters long, and the bolt_tasks agent accepts #{run_as_limit}."
        end
        refusals
      end

      # Download task files from the server for one implementation group via
      # bolt_tasks.download, and start the task via bolt_tasks.run_no_wait
      # once for each group of targets with equal arguments that run as the
      # same user.
      #
      # @param targets [Array<Bolt::Target>] Targets sharing the same implementation
      # @param task [Bolt::Task] Task being executed
      # @param implementation [Hash] Task implementation with 'path', 'name', 'input_method', 'files' keys
      # @param file_specs_json [String] The file specs of the implementation's files, as JSON
      # @param arguments_by_target [Hash{Bolt::Target => Hash}] Task parameter names to values for each target
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param run_as [String, nil] The user the call names
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array] 2-element array:
      #   - [Hash{Bolt::Target => String}] The task ID of each target that started, empty when none did
      #   - [Array<Bolt::Result>] Error results for the targets that failed the download or did not start
      def download_and_start_task(targets, task, implementation, file_specs_json, arguments_by_target, result_opts, run_as:, &callback)
        environment = targets.first.options['puppet-environment']
        input_method = implementation['input_method']

        # Download task files
        logger.debug { "Downloading task #{task.name} files via bolt_tasks to #{target_count(targets)}" }
        response = rpc_request('bolt_tasks', targets, 'bolt_tasks.download', accept_aborted: true) do |client|
          client.download(task: task.name, files: file_specs_json, environment: environment)
        end
        # A download that fails reaches the client as an RPC error with
        # statuscode 5, since the agent's download raises after its retries,
        # and rpc_request puts it under :errors. A statuscode 1 reply stays
        # under :responded here, since the call accepts aborted replies, so it
        # moves to the errors too, instead of letting run_no_wait fail with a
        # confusing "task not available" error.
        dl_errors = with_server_hint(response[:errors], environment)
        response[:aborted].each do |target, statusmsg|
          dl_errors[target] = error_output(
            "bolt_tasks.download on #{target.safe_name} failed to download task files: #{statusmsg}",
            'bolt/choria-download-failed'
          )
        end
        failed_results = emit_results(dl_errors, **result_opts, &callback)
        remaining = response[:responded].keys - dl_errors.keys

        # Start task execution. A run_no_wait request sends the same input
        # and user to all of its targets.
        task_ids = {}
        start_groups = remaining.group_by { |target| [arguments_by_target[target], run_as_user(target, run_as)] }
        start_groups.each do |(arguments, user), start_targets|
          started_ids, start_results = start_task(start_targets, task, input_method, file_specs_json, arguments,
                                                  result_opts, run_as: user, &callback)
          task_ids.merge!(started_ids)
          failed_results += start_results
        end

        [task_ids, failed_results]
      end

      # Start the task via bolt_tasks.run_no_wait on targets that share the
      # same arguments and user, emitting a result for each target that did
      # not start.
      #
      # @param targets [Array<Bolt::Target>] Targets that downloaded the task files
      # @param task [Bolt::Task] Task being executed
      # @param input_method [String] The implementation's input method
      # @param file_specs_json [String] The file specs of the download, as JSON
      # @param arguments [Hash] Task parameter names to values, for every target
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param run_as [String, nil] The user the task runs as on every target, or nil for the Choria server's user
      # @param callback [Proc] Called with :node_result events
      # @return [Array] 2-element array:
      #   - [Hash{Bolt::Target => String}] The task ID of each target that started
      #   - [Array<Bolt::Result>] Error results for the targets that did not start
      def start_task(targets, task, input_method, file_specs_json, arguments, result_opts, run_as:, &callback)
        logger.debug { "Starting task #{task.name} on #{target_count(targets)}#{" as #{run_as}" if run_as}" }
        response = rpc_request('bolt_tasks', targets, 'bolt_tasks.run_no_wait', accept_aborted: true) do |client|
          client.run_no_wait(task: task.name, input_method: input_method,
                             files: file_specs_json, input: arguments.to_json, **(run_as ? { run_as: run_as } : {}))
        end
        # A reply with statuscode 1 lands in :responded like a download
        # failure does, so it is moved to the errors the same way. Otherwise
        # the target would be polled for a task that never ran, or its reply
        # without a task_id would stand in for the whole group.
        start_errors = with_server_hint(response[:errors], targets.first.options['puppet-environment'])
        response[:aborted].each do |target, statusmsg|
          start_errors[target] = error_output(
            "bolt_tasks.run_no_wait on #{target.safe_name} failed to start the task: #{statusmsg}",
            'bolt/choria-task-start-failed'
          )
        end
        failed_results = emit_results(start_errors, **result_opts, &callback)
        started = response[:responded].except(*start_errors.keys)

        # Extract the shared task_id (all targets get the same one from
        # the single run_no_wait call that fanned out to all of them)
        task_id = started.values.first&.dig(:task_id)
        unless task_id
          no_id_errors = started.each_with_object({}) do |(target, _), errors|
            errors[target] = error_output(
              "bolt_tasks.run_no_wait on #{target.safe_name} succeeded but returned no task_id",
              'bolt/choria-missing-task-id'
            )
          end
          return [{}, failed_results + emit_results(no_id_errors, **result_opts, &callback)]
        end

        logger.debug { "Started task #{task.name} on #{target_count(started)}, task_id: #{task_id}" }
        [started.transform_values { task_id }, failed_results]
      end

      # Add what the bolt_tasks agent needs from the OpenVox server to each
      # RPC error of a download or a run_no_wait. The agent's download raises
      # when the server cannot serve a file, and its run_no_wait raises when
      # the downloaded files differ from the task's, and both reach the
      # client as an RPC error. The agent answers with an RPC error for other
      # causes too, like a task that it could not spawn, so the sentence is a
      # condition that stays true for every one of them.
      #
      # @param errors [Hash{Bolt::Target => Hash}] The error output hashes that rpc_request returned
      # @param environment [String] The Puppet environment the agent downloads the task from
      # @return [Hash{Bolt::Target => Hash}] New error output hashes, with the sentence on each RPC error
      def with_server_hint(errors, environment)
        errors.transform_values do |error|
          next error unless error[:error_kind] == 'bolt/choria-rpc-error'

          error.merge(error: "#{error[:error]}. If the task is missing from the '#{environment}' environment on the OpenVox server, or " \
                             "its files differ there, add or update it there, since the bolt_tasks agent downloads a task from the " \
                             "server. #{SHELL_AGENT_HINT}")
        end
      end

      # Poll bolt_tasks.task_status until all targets complete or timeout.
      # With streaming enabled, each round prints what the tasks have added
      # to their output.
      #
      # @param task_ids [Hash{Bolt::Target => String}] The task ID of each target that started
      # @param task [Bolt::Task] Task being polled (used for error messages)
      # @param timeout [Numeric] Maximum seconds to wait for all targets
      # @return [Hash{Bolt::Target => Hash}] Output hash for every target (success and error)
      def poll_task_status(task_ids, task, timeout)
        streamer = OutputStreamer.new if Bolt::Logger.stream
        poll_result = poll_with_retries(task_ids, timeout, 'bolt_tasks.task_status') do |remaining|
          task_status_round(remaining, streamer)
        end
        task_ids.each_key { |target| streamer&.print_unfinished(target) }

        remaining_errors = poll_result[:remaining].each_key.with_object({}) do |target, errors|
          errors[target] = error_output("Task #{task.name} timed out after #{timeout} seconds on #{target.safe_name}. " \
                                        'The bolt_tasks agent cannot stop a task, so it may still be running.',
                                        'bolt/choria-task-timeout')
        end

        poll_result[:completed].merge(remaining_errors)
      end

      # One round of bolt_tasks.task_status, with one request per task ID to
      # the targets that still run it. The round fails as a whole when one
      # of its requests fails, and the next round asks for every task ID
      # again.
      #
      # @param remaining [Hash{Bolt::Target => String}] Targets still running, mapped to their task ID
      # @param streamer [OutputStreamer, nil] Prints the output, or nil when streaming is disabled
      # @return [Hash] The round for poll_with_retries, { rpc_failed: true } or
      #   { rpc_failed: false, done: {target => output_hash} }
      def task_status_round(remaining, streamer)
        done = {}
        remaining.keys.group_by { |target| remaining[target] }.each do |task_id, id_targets|
          logger.debug { "Fetching the status of task #{task_id} from #{target_count(id_targets)}" }
          # The agent answers statuscode 1 for a task that ran and failed,
          # with the exit code and output in the data.
          response = rpc_request('bolt_tasks', id_targets, 'bolt_tasks.task_status', accept_aborted: true) do |client|
            client.task_status(task_id: task_id)
          end
          return { rpc_failed: true } if response[:rpc_failed]

          done.merge!(response[:errors])
          response[:responded].each do |target, data|
            if data.nil?
              done[target] = error_output(
                "bolt_tasks.task_status on #{target.safe_name} returned success but no data",
                'bolt/choria-missing-data'
              )
              next
            end
            # The Choria server answers by itself, without the agent's data,
            # when it refuses the call or cannot run the agent. The agent's
            # own replies always contain the completed field.
            if data[:completed].nil? && response[:aborted].key?(target)
              done[target] = error_output("The task status could not be fetched from #{target.safe_name}: #{response[:aborted][target]}",
                                          'bolt/choria-rpc-error')
              next
            end
            streamer&.print(target, printable_task_stdout(data), data[:stderr], ended: data[:completed])
            next unless data[:completed]

            done[target] = extract_task_output(data, target)
          end
        end

        { rpc_failed: false, done: done }
      end

      # Extract stdout, stderr, and exitcode from a bolt_tasks task_status response.
      #
      # @param data [Hash] Task_status response data with :stdout, :stderr, :exitcode keys
      # @param target [Bolt::Target] Target for logging and stdout unwrapping context
      # @return [Hash] Output hash from output() or error_output()
      def extract_task_output(data, target)
        exitcode = exitcode_from(data[:exitcode], target, 'task')
        output(stdout: unwrap_bolt_tasks_stdout(data[:stdout]),
               stderr: data[:stderr], exitcode: exitcode)
      end

      # The stdout of a task to print when it is streamed. The agent returns
      # text as {"_output": text} and a JSON object as that object, which it
      # recognizes only once the object is complete. So stdout that starts
      # like an object waits until the task has completed. Otherwise the start
      # of an object would be printed as text, and then the whole object.
      # Stdout that is only whitespace waits too, since an object can still
      # follow it.
      #
      # @param data [Hash] Task_status response data with :stdout and :completed keys
      # @return [String] The text or the JSON object the task has printed, or an empty string when it has to wait
      def printable_task_stdout(data)
        # A wrapper error is a JSON string and not output of the task.
        return '' if data[:stdout].start_with?('"')

        stdout = unwrap_bolt_tasks_stdout(data[:stdout])
        object = Bolt::Result.parse_hash(stdout)
        stdout = object['_output'] if object&.keys == ['_output'] && object['_output'].is_a?(String)
        data[:completed] || !stdout.match?(/\A\s*(\{|\z)/) ? stdout : ''
      end

      # Build a file spec hash for the bolt_tasks download action. Computes
      # the server's file_content URI from the file's module-relative path,
      # the way the server does it for the task metadata it serves.
      #
      # @param file [Hash] With 'name' (module-relative path) and 'path' (local absolute path)
      # @param module_name [String] Task's module name (used for simple task files)
      # @param environment [String] Puppet environment name for the URI params
      # @return [Hash] File spec with 'filename', 'sha256', 'size_bytes', and 'uri' keys
      def task_file_spec(file, module_name, environment)
        file_name = file['name']
        validate_file_name!(file_name)
        file_path = file['path']

        parts = file_name.split('/', 3)
        path = if parts.length == 3
                 mod, subdir, rest = parts
                 case subdir
                 when 'files'
                   "/puppet/v3/file_content/modules/#{mod}/#{rest}"
                 when 'lib'
                   # The plugins mount serves the lib directories of every module as one tree
                   "/puppet/v3/file_content/plugins/#{rest}"
                 when 'scripts'
                   "/puppet/v3/file_content/scripts/#{mod}/#{rest}"
                 else
                   "/puppet/v3/file_content/tasks/#{mod}/#{rest}"
                 end
               else
                 "/puppet/v3/file_content/tasks/#{module_name}/#{file_name}"
               end

        {
          'filename' => file_name,
          'sha256' => Digest::SHA256.file(file_path).hexdigest,
          'size_bytes' => File.size(file_path),
          'uri' => {
            'path' => path,
            'params' => { 'environment' => environment }
          }
        }
      end

      # Turn the stdout of a bolt_tasks task_status reply into what the task
      # printed, for Result.for_task.
      #
      # Normally, create_task_stdout returns a Hash and reply_task_status
      # calls .to_json on it, producing a single JSON string like:
      #   '{"_output":"hello world"}'
      #
      # But for wrapper errors, create_task_stdout returns an already
      # JSON-encoded String. reply_task_status still calls .to_json on
      # it, encoding it a second time. The result is a JSON string whose
      # value is itself a JSON string:
      #   '"{\\"_error\\":{\\"kind\\":\\"choria.tasks/wrapper-error\\",...}}"'
      #
      # We parse one layer of JSON. In the normal case, that produces a
      # Hash and we return the original string. In the double-encoded
      # case, it produces a String (the inner JSON), which we return so
      # Result.for_task can parse it.
      #
      # For a task that exits non-zero without an _error of its own,
      # create_task_stdout adds one of kind choria.tasks/task-error. We take
      # it out and return what the task printed, so Result.for_task reports
      # the failure the way it does for the other transports.
      #
      # @param agent_stdout [String, nil] JSON-encoded stdout from the bolt_tasks agent
      # @return [String, nil] The text or JSON the task printed, for Result.for_task
      def unwrap_bolt_tasks_stdout(agent_stdout)
        return agent_stdout unless agent_stdout.is_a?(String)

        parsed = begin
          JSON.parse(agent_stdout)
        rescue JSON::ParserError
          return agent_stdout
        end

        # Double-encoded case: parsed is a String (the inner JSON), return it.
        return parsed if parsed.is_a?(String)

        # A Hash without the agent's error is the normal case and returns the original JSON string
        agent_error = parsed.is_a?(Hash) && parsed['_error'].is_a?(Hash) && parsed['_error']['kind'] == 'choria.tasks/task-error'
        return agent_stdout unless agent_error

        # The agent puts output that isn't a JSON object under _output
        printed = parsed.except('_error')
        printed.keys == ['_output'] && printed['_output'].is_a?(String) ? printed['_output'] : printed.to_json
      end
    end
  end
end
