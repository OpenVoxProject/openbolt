# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      # Terminal shell job statuses that indicate the process has finished.
      SHELL_DONE_STATUSES = %w[stopped failed].freeze

      # The shell agent names each job with SecureRandom.uuid. A handle is
      # checked against this before it goes into a command, since 1 command
      # that removes job directories goes to every target of its group.
      SHELL_HANDLE_PATTERN = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      # The start of a generated tmpdir name, which a UUID follows.
      TMPDIR_NAME_PREFIX = 'bolt-choria-'

      # Job directories removed per shell.run call. 40 Windows paths stay
      # well inside the shell DDL's 10,240-character command limit after
      # the PowerShell wrapper's UTF-16LE base64 encoding.
      SHELL_JOB_DIR_BATCH_SIZE = 40

      # Targets per shell.statuses call. Every target answers for each
      # handle of its call, so 1 call for a large batch of finished jobs
      # would make each reply grow with the batch, past the broker's 1 MiB
      # limit at a few thousand targets.
      SHELL_STATUSES_BATCH_SIZE = 200

      # The most output in bytes that the replies of 1 stream round may add up
      # to. Every round, 1 each second, fetches the whole output so far again,
      # so with more than this the broker would be busy with it until the jobs
      # end.
      STREAM_ROUND_MAX_BYTES = 4 * BROKER_MESSAGE_BYTES

      # Bytes of file content per upload command, for a file that does not
      # fit in 1 command. The shell DDL caps a command at 10,240 characters
      # and the content goes in as base64. On Windows the PowerShell wrapper
      # then encodes the whole command as UTF-16LE base64 again, so its
      # chunks are smaller.
      POSIX_UPLOAD_CHUNK_BYTES = 6_000
      WINDOWS_UPLOAD_CHUNK_BYTES = 2_000

      # Run a command on targets via the shell agent. The targets of each
      # platform (POSIX or Windows) get the command in the syntax of that
      # platform, and the commands of all platforms are polled together. The
      # targets of a platform whose command is longer than the shell agent's
      # start action accepts get an error before anything starts.
      #
      # @param targets [Array<Bolt::Target>] Targets in a single collective batch
      # @param command [String] Shell command to execute
      # @param options [Hash] Execution options - supports :env_vars for environment variables and :run_as
      # @param position [Array] Positional info for result tracking
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>] Results for all targets
      def batch_command(targets, command, options = {}, position = [], &callback)
        result_opts = { action: 'command', name: command, position: position }
        with_batch_results(targets, result_opts, callback) do |recorder|
          shell_targets, results = prepare_targets(targets, 'shell', result_opts, &recorder)
          next results if shell_targets.empty?

          logger.debug { "Running command via shell agent on #{target_count(shell_targets)}" }

          timeout = shell_targets.first.options['command-timeout']
          env_vars = options[:env_vars]
          # The agent's shell expands the command before /usr/bin/env sets the
          # variables, so on POSIX a command with shell metacharacters runs in a
          # shell of its own that sees them, like it does with the SSH
          # transport. The characters are the ones Ruby's Process.spawn runs a
          # command through a shell for, with the backtick as \x60. A command
          # without any has nothing for a shell to expand, so it runs straight
          # from /usr/bin/env and shell.kill still reaches it
          needs_shell = command.match?(/[*?{}\[\]<>()~&|\\$;'\x60"\n#]/)
          start_limit = ddl_input_limit('shell', 'start', :command)

          # Every platform's command is built before the first start. If a later
          # platform's command raised after an earlier one had started, that
          # command would run with nobody polling it.
          commands = shell_targets.group_by { |target| windows_target?(target) }.values.filter_map do |platform_targets|
            first_target = platform_targets.first
            user = run_as_user(first_target, options[:run_as])
            # With sudo in front, the command runs in a shell of its own, like
            # with the Bash shell, so every command of the line runs as the user.
            platform_command = command
            if !windows_target?(first_target) && (user || (env_vars&.any? && needs_shell))
              platform_command = "sh -c #{Shellwords.shellescape(command)}"
            end
            platform_command = prepend_env_vars(first_target, platform_command, env_vars, 'run_command env_vars')
            # powershell.exe turns the exit code of a failing native program into 1
            platform_command = Bolt::Shell::Powershell::Snippets.exit_on_failure(platform_command) if windows_target?(first_target)
            start_command = prepend_run_as(first_target, platform_command, user)
            start_length = shell_agent_command(first_target, start_command).length
            next [platform_targets, start_command] if start_length <= start_limit

            # The client library would refuse the start with an error that
            # names neither this length nor a way out.
            error = error_output(
              "The command is #{start_length} characters long as the shell agent receives it" \
              "#{', encoded for powershell.exe' if windows_target?(first_target)}, and the shell agent accepts " \
              "#{start_limit}. Run it as a script instead.",
              'bolt/choria-command-too-long'
            )
            results += emit_results(platform_targets.to_h { |target| [target, error] }, **result_opts, &recorder)
            nil
          end
          results + start_and_poll(commands, timeout, result_opts, &recorder)
        end
      end

      # Run a script on targets via the shell agent. The targets of each
      # platform (POSIX or Windows) get a tmpdir, paths, and commands in the
      # syntax of that platform, and the scripts of all platforms are polled
      # together.
      #
      # @param targets [Array<Bolt::Target>] Targets in a single collective batch
      # @param script [String] Local path to the script file
      # @param arguments [Array<String>] Command-line arguments to pass to the script
      # @param options [Hash] Execution options, supports :script_interpreter, :env_vars, :pwsh_params, and :run_as
      # @param position [Array] Positional info for result tracking
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>] Results for all targets
      def batch_script(targets, script, arguments, options = {}, position = [], &callback)
        result_opts = { action: 'script', name: script, position: position }
        with_batch_results(targets, result_opts, callback) do |recorder|
          shell_targets, results = prepare_targets(targets, 'shell', result_opts, &recorder)
          next results if shell_targets.empty?

          tmpdir_results = tmpdir_errors(shell_targets, result_opts, &recorder)
          next results + tmpdir_results if tmpdir_results.any?

          logger.debug { "Running script via shell agent on #{target_count(shell_targets)}" }

          arguments = unwrap_sensitive_args(arguments)
          pwsh_params = unwrap_sensitive_args(options[:pwsh_params])
          timeout = shell_targets.first.options['command-timeout']
          interpreter = select_interpreter(script, shell_targets.first.options['interpreters']) if options[:script_interpreter]
          script_content = File.binread(script)

          # Every platform's paths and command are built before the first shell
          # agent call, so a rejected env var name fails before the script
          # reaches the nodes
          jobs = shell_targets.group_by { |target| windows_target?(target) }.values.filter_map do |platform_targets|
            first_target = platform_targets.first
            Bolt::Shell::Powershell.validate_extensions(first_target, File.extname(script)) if windows_target?(first_target)
            tmpdir = generate_tmpdir_path(first_target)
            remote_path = join_path(first_target, tmpdir, File.basename(script))
            command = build_script_command(first_target, remote_path, arguments, interpreter, options[:env_vars], pwsh_params)
            { targets: platform_targets, command: command, tmpdir: tmpdir,
              executable_content: script_content, executable_path: remote_path,
              run_as: run_as_user(first_target, options[:run_as]) }
          rescue Bolt::Node::FileError => e
            error = error_output(e.message, e.kind, issue_code: e.issue_code)
            results += emit_results(platform_targets.to_h { |target| [target, error] }, **result_opts, &recorder)
            nil
          end

          results + run_shell_jobs(jobs, timeout, result_opts, &recorder)
        end
      end

      # Stage the job of each platform, start every job, and poll them
      # together. Each job gets its tmpdir, its executable, and a run file
      # with its command, and starts the run file. A job with a run-as user
      # gives the user its tmpdir before the start and starts its run file
      # through sudo. Each tmpdir is removed from every target of its job.
      #
      # @param jobs [Array<Hash>] One job for each platform, with :targets, :command, :tmpdir, the
      #   :executable_content and :executable_path of the file to stage, and :run_as, the user from run_as_user
      # @param timeout [Numeric] Maximum seconds to wait for the jobs
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_result events
      # @return [Array<Bolt::Result>] Results for the targets of the jobs
      def run_shell_jobs(jobs, timeout, result_opts, &callback)
        results = []

        # Every platform is staged before the first start, like in
        # run_task_via_shell. If a platform started before the next one was
        # staged, its script would run during that staging, and the command
        # timeout, which starts with the polling, would give it that much
        # more time.
        starts = jobs.map do |job|
          active_targets = job[:targets]
          first_target = active_targets.first
          tmpdir = job[:tmpdir]
          run_file = run_file_path(first_target, tmpdir)

          # Create a temp directory with restricted permissions
          failures = shell_run(active_targets, make_tmpdir_command(first_target, tmpdir), description: "make tmpdir #{tmpdir}")
          results += emit_results(failures, **result_opts, &callback)
          active_targets -= failures.keys

          # Upload the script file and make it executable
          if active_targets.any?
            active_targets, stage_results = stage_executable(active_targets, job[:executable_content], job[:executable_path],
                                                             result_opts, &callback)
            results += stage_results
          end

          if active_targets.any?
            active_targets, run_file_results = stage_run_file(active_targets, job[:command], run_file, result_opts, &callback)
            results += run_file_results
          end

          active_targets, chown_results = chown_tmpdir(active_targets, job[:run_as], tmpdir, result_opts, &callback)
          results += chown_results

          [active_targets, prepend_run_as(first_target, run_file_command(first_target, run_file), job[:run_as])]
        end

        results + start_and_poll(starts, timeout, result_opts, &callback)
      ensure
        jobs.each { |job| cleanup_tmpdir(job[:targets], job[:tmpdir]) }
      end

      # Start each group of targets with its command and poll every started
      # job in one loop.
      #
      # @param starts [Array<Array>] Pairs of the targets of one platform and the command to start on them,
      #   where the targets can be empty
      # @param timeout [Numeric] Maximum seconds to wait for the jobs
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_result events
      # @return [Array<Bolt::Result>] Results for the targets of every pair
      def start_and_poll(starts, timeout, result_opts, &callback)
        results = []
        pending = {}
        starts.each do |start_targets, start_command|
          next if start_targets.empty?

          started, start_failures = shell_start(start_targets, start_command)
          results += emit_results(start_failures, **result_opts, &callback)
          pending.merge!(started)
        end
        results + emit_results(wait_for_shell_results(pending, timeout), **result_opts, &callback)
      end

      # Error results for the targets when the tmpdir option of their batch,
      # which every target of a batch shares, is not an absolute path.
      #
      # @param targets [Array<Bolt::Target>] The capable targets of one batch
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_result events
      # @return [Array<Bolt::Result>] An error result for each target, empty when the tmpdir is absolute
      def tmpdir_errors(targets, result_opts, &callback)
        tmpdir = targets.first.options['tmpdir']
        return [] if tmpdir_base(targets.first)

        error = error_output("Choria tmpdir must be an absolute path, got '#{tmpdir}'", 'bolt/validation-error')
        emit_results(targets.to_h { |target| [target, error] }, **result_opts, &callback)
      end

      # Generate a unique remote tmpdir path for batch operations.
      #
      # @param target [Bolt::Target] Target whose platform and tmpdir config determine the base path
      # @return [String] Absolute path to a unique temporary directory
      def generate_tmpdir_path(target)
        join_path(target, tmpdir_base(target), "#{TMPDIR_NAME_PREFIX}#{SecureRandom.uuid}")
      end

      # The directory that the tmpdirs of a target go into, which is
      # C:\Windows\Temp on a Windows target with the default /tmp.
      #
      # @param target [Bolt::Target] Target whose platform and tmpdir config determine the base
      # @return [String, nil] The base, or nil when the tmpdir option is not an absolute path
      def tmpdir_base(target)
        base = target.options['tmpdir']
        return nil unless base && absolute_path?(base)

        base == '/tmp' && windows_target?(target) ? 'C:\Windows\Temp' : base
      end

      # Whether a path is a tmpdir that the transport builds for the target,
      # which is its absolute tmpdir base joined with 1 generated name.
      # cleanup_dir_command builds a recursive removal only for a path that
      # passes, so this must never accept anything else. If it accepted a
      # path built from an empty or wrong value, for example /bolt-choria-x
      # from a nil tmpdir, the removal would delete a directory that this run
      # did not create on every target of the cleanup.
      #
      # @param target [Bolt::Target] Target whose platform and tmpdir config decide the paths
      # @param path [String, nil] The path to check. nil is not a tmpdir.
      # @return [Boolean]
      def transport_tmpdir?(target, path)
        base = tmpdir_base(target)
        name = path.to_s.rpartition(%r{[/\\]}).last
        !base.nil? && name.match?(/\A#{TMPDIR_NAME_PREFIX}[A-Za-z0-9_-]+\z/o) && path == join_path(target, base, name)
      end

      # Give the user the tmpdir on the targets of one platform, once
      # everything is staged in it, emitting a result for each target where
      # that fails. The error is the Bash shell's for a failed chown.
      # Returns the targets unchanged without a user. Raises for a path that
      # is not a tmpdir that the transport built for the targets.
      #
      # @param targets [Array<Bolt::Target>] Targets that have everything staged in the tmpdir
      # @param user [String, nil] The user the job runs as, from run_as_user
      # @param tmpdir [String] Absolute path to the tmpdir on the remote node
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_result events
      # @return [Array] 2-element array:
      #   - [Array<Bolt::Target>] Targets where the user owns the tmpdir
      #   - [Array<Bolt::Result>] Error results for the other targets
      def chown_tmpdir(targets, user, tmpdir, result_opts, &callback)
        return [targets, []] if user.nil? || targets.empty?

        failures = shell_run(targets, chown_tmpdir_command(targets.first, user, tmpdir), description: "change owner of '#{tmpdir}' to #{user}")
        [targets - failures.keys, emit_results(failures, **result_opts, &callback)]
      end

      # Clean up a remote tmpdir on targets, logging per-target failures.
      # Used in the ensure blocks of run_shell_jobs and run_task_via_shell.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform to clean up on
      # @param tmpdir [String] Absolute path to the temporary directory to remove
      def cleanup_tmpdir(targets, tmpdir)
        unless targets.first.options['cleanup']
          Bolt::Logger.warn('skip_cleanup', "Skipping cleanup of tmpdir #{tmpdir}")
          return
        end

        unless transport_tmpdir?(targets.first, tmpdir)
          logger.warn { "Refusing to delete unexpected tmpdir path: #{tmpdir}" }
          return
        end

        begin
          failures = shell_run(targets, cleanup_dir_command(targets.first, tmpdir), description: "remove #{tmpdir}")
          failures.each do |target, failure|
            logger.warn { "Cleanup failed on #{target.safe_name}. Task data may remain in #{tmpdir}. #{failure[:error]}" }
          end
        rescue StandardError => e
          logger.warn { "Cleanup of #{tmpdir} failed on all targets: #{e.message}" }
        end
      end

      # Run a task via the shell agent. Groups targets by implementation and
      # each implementation's targets by platform to support mixed-platform
      # batches. Starts all groups before polling so tasks execute
      # concurrently on nodes across groups.
      #
      # @param targets [Array<Bolt::Target>] Targets that have the shell agent
      # @param task [Bolt::Task] Task to execute
      # @param arguments_by_target [Hash{Bolt::Target => Hash}] Task parameter names to values for each target
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param run_as [String, nil] The user the call names
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>] Results for all targets
      def run_task_via_shell(targets, task, arguments_by_target, result_opts, run_as:, &callback)
        logger.debug { "Running task #{task.name} via shell agent on #{target_count(targets)}" }
        tmpdir_results = tmpdir_errors(targets, result_opts, &callback)
        return tmpdir_results if tmpdir_results.any?

        groups, results = group_by_implementation(targets, task, result_opts, &callback)
        cleanup_entries = []

        # Each platform of an implementation gets its own tmpdir, paths, and
        # commands, because the platforms need different base paths (e.g.,
        # /tmp vs C:\Windows\Temp) and command syntax.
        begin
          # Every implementation must be uploaded, every command built, and
          # every run file staged before the first start. Reading a task file
          # or building a command can raise, for example for a parameter name
          # that cannot be an environment variable. If a later implementation
          # raised after an earlier one started, those tasks would run with
          # nobody polling them while the ensure removes the tmpdirs.
          starts = groups.flat_map do |implementation, impl_targets|
            impl_targets.group_by { |target| windows_target?(target) }.values.map do |platform_targets|
              first_target = platform_targets.first
              tmpdir = generate_tmpdir_path(first_target)
              user = run_as_user(first_target, run_as)
              cleanup_entries << { targets: platform_targets, tmpdir: tmpdir }
              ready_targets, upload_results = upload_task(platform_targets, task, implementation, tmpdir, arguments_by_target,
                                                          result_opts, &callback)
              results += upload_results
              ready_targets, chown_results = chown_tmpdir(ready_targets, user, tmpdir, result_opts, &callback)
              results += chown_results
              # Each node runs the run file it was given, so one start reaches
              # every target of a platform of an implementation
              start_command = run_file_command(first_target, run_file_path(first_target, tmpdir))
              [ready_targets, prepend_run_as(first_target, start_command, user)]
            end
          end

          # One shell.list request covers every handle, where bolt_tasks needs
          # one request per task_id.
          results += start_and_poll(starts, targets.first.options['task-timeout'], result_opts, &callback)
        ensure
          cleanup_entries.each { |entry| cleanup_tmpdir(entry[:targets], entry[:tmpdir]) }
        end

        results
      end

      # Upload task files for the targets of one platform that share an
      # implementation, build the command of each group of targets with
      # equal arguments, and then upload each command to the run file of its
      # targets. The task files go to all of the targets. Nothing is started.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform sharing the same implementation
      # @param task [Bolt::Task] Task being executed
      # @param implementation [Hash] Task implementation with 'path', 'name', 'input_method', 'files' keys
      # @param tmpdir [String] Remote tmpdir path to create, which the caller cleans up
      # @param arguments_by_target [Hash{Bolt::Target => Hash}] Task parameter names to values for each target
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array] 2-element array:
      #   - [Array<Bolt::Target>] Targets that have their run file and are ready to start
      #   - [Array<Bolt::Result>] Error results for the targets that failed a step
      def upload_task(targets, task, implementation, tmpdir, arguments_by_target, result_opts, &callback)
        executable = implementation['path']
        input_method = implementation['input_method']
        extra_files = implementation['files']
        first_target = targets.first

        executable_content = File.binread(executable)
        extra_file_contents = {}
        extra_files.each do |file|
          validate_file_name!(file['name'])
          extra_file_contents[file['name']] = File.binread(file['path'])
        end

        failed_results = []
        active_targets = targets
        task_dir = tmpdir

        # Create the tmpdir
        failures = shell_run(active_targets, make_tmpdir_command(first_target, tmpdir), description: "make tmpdir #{tmpdir}")
        failed_results += emit_results(failures, **result_opts, &callback)
        active_targets -= failures.keys

        # Tasks with extra files get a module-layout directory tree in
        # tmpdir, and _installdir is set so the task can find them.
        # Simple tasks go directly in tmpdir with no _installdir.
        if active_targets.any? && extra_files.any?
          task_dir = join_path(first_target, tmpdir, task.tasks_dir)

          # Create subdirectories for the task and its dependencies
          extra_dirs = extra_files.map { |file| join_path(first_target, tmpdir, File.dirname(file['name'])) }.uniq
          all_dirs = [task_dir] + extra_dirs
          failures = shell_run(active_targets, make_dir_command(first_target, *all_dirs),
                               description: "create subdirectories in '#{tmpdir}'")
          failed_results += emit_results(failures, **result_opts, &callback)
          active_targets -= failures.keys

          # Upload each dependency file to its module-relative path
          extra_files.each do |file|
            break if active_targets.empty?

            failures = upload_file_content(active_targets, extra_file_contents[file['name']],
                                           join_path(first_target, tmpdir, file['name']))
            failed_results += emit_results(failures, **result_opts, &callback)
            active_targets -= failures.keys
          end
        end

        # Upload the main task executable and make it executable
        if active_targets.any?
          remote_task_path = join_path(first_target, task_dir, File.basename(executable))
          active_targets, stage_results = stage_executable(active_targets, executable_content, remote_task_path,
                                                           result_opts, &callback)
          failed_results += stage_results
        end

        # Each group of targets with equal arguments gets its own command in
        # the run file. A target belongs to one group, so all groups use the
        # same run file path.
        run_file = run_file_path(first_target, tmpdir)
        # build_task_command pipes the task input into the task for these methods
        pipeline = Bolt::Task::STDIN_METHODS.include?(input_method)
        ready_targets = active_targets.group_by { |target| arguments_by_target[target] }.flat_map do |arguments, arguments_targets|
          arguments = arguments.merge('_installdir' => tmpdir) if extra_files.any?
          command = build_task_command(first_target, tmpdir, remote_task_path, arguments, input_method, first_target.options['interpreters'])
          staged_targets, run_file_results = stage_run_file(arguments_targets, command, run_file, result_opts,
                                                            pipeline: pipeline, &callback)
          failed_results += run_file_results
          staged_targets
        end

        [ready_targets, failed_results]
      end

      # Upload an executable to the same path on the targets and make it
      # executable (no-op on Windows), emitting a result for each target
      # that fails a step.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform to stage the executable on, at least 1
      # @param content [String] Raw file content (binary-safe)
      # @param remote_path [String] Absolute path on the remote node
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_result events
      # @return [Array] 2-element array:
      #   - [Array<Bolt::Target>] Targets that have the executable in place
      #   - [Array<Bolt::Result>] Error results for the targets that failed a step
      def stage_executable(targets, content, remote_path, result_opts, &callback)
        failures = upload_file_content(targets, content, remote_path)
        results = emit_results(failures, **result_opts, &callback)
        targets -= failures.keys

        chmod_cmd = make_executable_command(targets.first, remote_path) if targets.any?
        if chmod_cmd
          failures = shell_run(targets, chmod_cmd, description: "make file '#{remote_path}' executable")
          results += emit_results(failures, **result_opts, &callback)
          targets -= failures.keys
        end

        [targets, results]
      end

      # Upload a job's command to its run file, emitting a result for each
      # target that fails. The command goes to the nodes through shell.run,
      # which removes its own job directory when the upload finishes, so the
      # values in it are not kept the way a shell.start command is.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform to upload the run file to, at least 1
      # @param command [String] The command the run file contains
      # @param run_file [String] Absolute path to the run file on the remote node
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param pipeline [Boolean] Whether the command is a pipeline, default is false
      # @param callback [Proc] Called with :node_result events
      # @return [Array] 2-element array:
      #   - [Array<Bolt::Target>] Targets that have the run file
      #   - [Array<Bolt::Result>] Error results for the targets that failed the upload
      def stage_run_file(targets, command, run_file, result_opts, pipeline: false, &callback)
        content = run_file_content(targets.first, command, pipeline: pipeline)
        failures = upload_file_content(targets, content, run_file)
        [targets - failures.keys, emit_results(failures, **result_opts, &callback)]
      end

      # Execute a synchronous command on targets via the shell.run RPC action.
      # Used for internal prep/cleanup (mkdir, chmod, etc.) that completes quickly.
      # Returns only failures since successes don't need to be reported. A
      # command that exits non-zero gets the file error the other transports
      # report for a failed preparation step, "Could not" followed by the
      # description and the command's stderr. A target that didn't answer the
      # call keeps the error of the call.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform to run the command on
      # @param command [String] Shell command to execute
      # @param description [String] What the command does, as the words that follow "Could not" in
      #   the error, like "make tmpdir /tmp/x". It also names the call in logs and RPC errors.
      # @return [Hash{Bolt::Target => Hash}] Failures only; empty hash means all succeeded
      def shell_run(targets, command, description:)
        command = shell_agent_command(targets.first, command)
        response = rpc_request('shell', targets, description) do |client|
          client.run(command: command)
        end

        # Check that the exit code is 0 for each successful RPC response,
        # treating nonzero exit codes as failures.
        failures = response[:errors]
        response[:responded].each do |target, data|
          data ||= {}
          exitcode = exitcode_from(data[:exitcode], target, description)
          next if exitcode.zero?

          failures[target] = error_output("Could not #{description}: #{data[:stderr]}", 'puppetlabs.tasks/task_file_error',
                                          stdout: data[:stdout], stderr: data[:stderr], exitcode: exitcode)
        end

        failures
      end

      # Upload file content to the same path on multiple targets via base64,
      # in chunks that each fit in 1 shell.run command. The first chunk
      # replaces the file and the rest add to it. A target that fails a
      # chunk gets no later ones.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform to upload to
      # @param content [String] Raw file content (binary-safe)
      # @param destination [String] Absolute path on the remote node
      # @return [Hash{Bolt::Target => Hash}] Failures only; empty hash means all succeeded
      def upload_file_content(targets, content, destination)
        logger.debug { "Uploading #{content.bytesize} bytes to #{destination} on #{target_count(targets)}" }
        chunk_size = windows_target?(targets.first) ? WINDOWS_UPLOAD_CHUNK_BYTES : POSIX_UPLOAD_CHUNK_BYTES
        # A file whose whole upload command fits the shell agent's limit goes
        # in 1 request. The chunk sizes leave room for a long path, which most
        # files do not need.
        limit = ddl_input_limit('shell', 'run', :command)
        if content.bytesize.between?(chunk_size + 1, limit)
          whole = upload_file_command(targets.first, Base64.strict_encode64(content), destination)
          chunk_size = content.bytesize if shell_agent_command(targets.first, whole).length <= limit
        end
        chunks = (0...content.bytesize).step(chunk_size).map { |offset| content.byteslice(offset, chunk_size) }
        chunks = [''] if chunks.empty?

        failures = {}
        remaining = targets
        chunks.each_with_index do |chunk, index|
          break if remaining.empty?

          command = upload_file_command(remaining.first, Base64.strict_encode64(chunk), destination,
                                        append: index.positive?)
          chunk_failures = shell_run(remaining, command, description: "copy file to #{destination}")
          failures.merge!(chunk_failures)
          remaining -= chunk_failures.keys
        end
        failures
      end

      # Start an async command on targets via the shell.start RPC action.
      # Returns handles for polling with wait_for_shell_results.
      #
      # @param targets [Array<Bolt::Target>] Targets of one platform to start the command on
      # @param command [String] Shell command to execute
      # @return [Array] Two-element array:
      #   - pending [Hash] Targets mapped to { handle: uuid_string }
      #   - failures [Hash] Targets mapped to error output hashes
      def shell_start(targets, command)
        command = shell_agent_command(targets.first, command)
        response = rpc_request('shell', targets, 'shell.start') do |client|
          client.start(command: command)
        end
        failures = response[:errors]

        pending, no_handle = response[:responded].partition { |_target, data| data&.dig(:handle) }.map(&:to_h)
        pending.each { |target, data| logger.debug { "Started command on #{target.safe_name}, handle: #{data[:handle]}" } }

        no_handle.each_key do |target|
          failures[target] = error_output("shell.start on #{target.safe_name} returned success but no handle",
                                          'bolt/choria-missing-handle')
        end

        [pending, failures]
      end

      # Wait for async shell handles to complete, fetch their output via
      # shell_statuses, kill timed-out processes, and then remove the job
      # directories the shell agent keeps for the jobs that finished.
      #
      # With streaming enabled, the output of a job is printed when it ends,
      # and in each round while at most LARGE_REPLY_BATCH_SIZE jobs run.
      # Streaming must never cause a failure, so a stream round fails no
      # target and never counts as a failed poll. When one has a problem,
      # shell_list takes over for the rest of the poll. The last round is
      # never a stream round, since shell_list could not take over from it.
      #
      # @param pending [Hash{Bolt::Target => Hash}] Targets to poll, each mapped to { handle: uuid_string }
      # @param timeout [Numeric] Maximum seconds to wait before killing remaining processes
      # @return [Hash{Bolt::Target => Hash}] Output hash for every target (success and error)
      def wait_for_shell_results(pending, timeout)
        finished_jobs = {}
        streamer = OutputStreamer.new if Bolt::Logger.stream
        live = !streamer.nil?
        if live && pending.size > LARGE_REPLY_BATCH_SIZE
          Bolt::Logger.warn_once('choria_stream_live_limit',
                                 "Live output over the Choria transport starts once at most #{LARGE_REPLY_BATCH_SIZE} targets of a " \
                                 'batch are still running. Until then, the output of a target is printed when its command has ended.')
        end
        poll_result = poll_with_retries(pending, timeout, 'shell.list') do |remaining, last_round|
          if live && !last_round && remaining.size <= LARGE_REPLY_BATCH_SIZE
            round, problem = shell_stream_round(remaining, streamer)
            finished_jobs.merge!(remaining.slice(*round[:done].keys))
            if problem
              logger.warn { "Live output stopped, since #{problem}. The rest of the output is printed as each target finishes." }
              live = false
            end
            next round
          end

          finished, failed, rpc_failed = shell_list(remaining)
          next { rpc_failed: true } if rpc_failed

          finished_jobs.merge!(finished)
          done = failed
          unless finished.empty?
            logger.debug { "Fetching output from #{target_count(finished)}" }
            outputs = shell_statuses(finished)
            outputs.each { |target, output| streamer&.print(target, output[:stdout], output[:stderr], ended: true) }
            done.merge!(outputs)
          end

          { rpc_failed: false, done: done }
        end
        pending.each_key { |target| streamer&.print_unfinished(target) }

        remaining_errors = {}
        unless poll_result[:remaining].empty?
          kill_timed_out_processes(poll_result[:remaining])
          poll_result[:remaining].each_key do |target|
            # The kill is a TERM to 1 process. When that process is a shell or
            # sudo in front of the command, the command does not always get
            # the TERM.
            remaining_errors[target] = error_output(
              "Command timed out after #{timeout} seconds on #{target.safe_name}. " \
              'The shell agent cannot always stop a command, so it may still be running.',
              'bolt/choria-command-timeout'
            )
          end
        end

        results = poll_result[:completed].merge(remaining_errors)
        # The noexec hint is only for the result, like with the Bash shell, so
        # it is added after all output has been printed.
        results.each do |target, output|
          output[:stderr] += Bolt::Shell::Bash::NOEXEC_HINT if output[:exitcode] == 126 && !windows_target?(target)
        end
        # A job that timed out, or whose node stopped answering, may still be
        # running, so its directory stays
        remove_job_dirs(finished_jobs)
        results
      end

      # One round of the shell.list RPC action to check which handles have
      # completed. Targets not yet done are omitted from the return value.
      #
      # @param remaining [Hash{Bolt::Target => Hash}] Targets still pending, each mapped to
      #   { handle: uuid_string }
      # @return [Array] 3-element array:
      #   - finished [Hash{Bolt::Target => Hash}] Targets whose process finished, mapped to
      #     { handle: uuid_string }
      #   - failed [Hash{Bolt::Target => Hash}] Targets whose poll failed, mapped to error hashes
      #   - rpc_failed [Boolean] True when the entire RPC call failed
      def shell_list(remaining)
        response = rpc_request('shell', remaining.keys, 'shell.list') do |client|
          client.list
        end
        return [{}, {}, true] if response[:rpc_failed]

        finished = {}
        failed = response[:errors]
        logger.debug { "shell.list: #{target_count(response[:responded])} responded, #{target_count(failed)} failed" } unless failed.empty?

        response[:responded].each do |target, data|
          if data.nil?
            failed[target] = error_output("shell.list on #{target.safe_name} returned success but no data",
                                          'bolt/choria-missing-data')
            next
          end

          handle = remaining[target][:handle]
          job = data.dig(:jobs, handle)

          unless job
            logger.debug {
              job_handles = data[:jobs]&.keys || []
              "shell.list on #{target.safe_name}: handle #{handle} not found, " \
              "available handles: #{job_handles.inspect}"
            }
            failed[target] = error_output(
              "Handle #{handle} not found in shell.list on #{target.safe_name}. " \
              "The process may have been cleaned up or the agent may have restarted.",
              'bolt/choria-handle-not-found'
            )
            next
          end

          status = job['status']&.to_s
          logger.debug { "shell.list on #{target.safe_name}: handle #{handle} status: #{status}" }
          finished[target] = remaining[target] if SHELL_DONE_STATUSES.include?(status)
        end

        [finished, failed, false]
      end

      # One round of shell.statuses in place of shell.list, which prints the
      # new output of every job. The reply for a finished job has all of its
      # output, so no second request fetches it.
      #
      # @param remaining [Hash{Bolt::Target => Hash}] Targets still pending, each mapped to
      #   { handle: uuid_string }
      # @param streamer [OutputStreamer] Prints the output
      # @return [Array] 2-element array:
      #   - round [Hash] The round for poll_with_retries, { rpc_failed: false, done: {target => output_hash} },
      #     where done has every target whose process finished. A request that fails is reported in problem
      #     and not in rpc_failed.
      #   - problem [String, nil] Why the next round must not be a stream round, as the words that follow
      #     "since", or nil when it can be one
      def shell_stream_round(remaining, streamer)
        response = shell_statuses_request(remaining)
        done = {}
        unanswered = response[:errors]
        output_bytes = 0

        response[:responded].each do |target, data|
          handle = remaining[target][:handle]
          job = data&.dig(:statuses, handle)
          status = job&.dig('status')&.to_s
          logger.debug { "Handle #{handle} on #{target.safe_name} has the status #{status} in the shell.statuses reply" }
          if job.nil? || status == 'error'
            unanswered[target] = shell_job_output(target, handle, data)
            next
          end

          output_bytes += job['stdout'].bytesize + job['stderr'].bytesize
          # The agent reads the exit code before the status, so a job that
          # stops in between has none yet. The next round asks for it again.
          ended = status == 'failed' || (status == 'stopped' && !job['exitcode'].nil?)
          streamer.print(target, job['stdout'], job['stderr'], ended: ended)
          done[target] = shell_job_output(target, handle, data) if ended
        end

        problem = if unanswered.any?
                    "the output so far could not be fetched from #{target_count(unanswered)} (#{unanswered.values.first[:error]})"
                  elsif output_bytes > STREAM_ROUND_MAX_BYTES && done.size < remaining.size
                    "the targets have printed more than #{STREAM_ROUND_MAX_BYTES / 1024 / 1024} MiB so far, which would be " \
                      'fetched again every second'
                  end
        [{ rpc_failed: false, done: done }, problem]
      end

      # Fetch stdout/stderr/exitcode from completed targets via the
      # shell.statuses RPC action, SHELL_STATUSES_BATCH_SIZE targets per call.
      #
      # @param targets [Hash{Bolt::Target => Hash}] Completed targets mapped to { handle: uuid_string }
      # @return [Hash{Bolt::Target => Hash}] Output hash for each target
      def shell_statuses(targets)
        targets.each_slice(SHELL_STATUSES_BATCH_SIZE).with_object({}) do |batch, results|
          results.merge!(shell_statuses_batch(batch.to_h))
        end
      end

      # The shell.statuses request for the jobs of the given targets.
      #
      # @param targets [Hash{Bolt::Target => Hash}] Targets mapped to { handle: uuid_string }
      # @return [Hash] The return value of rpc_request
      def shell_statuses_request(targets)
        logger.debug { "Fetching shell.statuses for #{target_count(targets)}" }
        rpc_request('shell', targets.keys, 'shell.statuses') do |client|
          client.statuses(handles: targets.values.map { |state| state[:handle] })
        end
      end

      # One shell.statuses call for the given targets.
      #
      # @param targets [Hash{Bolt::Target => Hash}] Completed targets mapped to { handle: uuid_string }
      # @return [Hash{Bolt::Target => Hash}] Output hash for each target
      def shell_statuses_batch(targets)
        results = {}
        response = shell_statuses_request(targets)

        response[:errors].each do |target, fail_output|
          results[target] = fail_output
        end

        response[:responded].each do |target, data|
          results[target] = shell_job_output(target, targets[target][:handle], data)
        end

        results
      rescue StandardError => e
        raise if e.is_a?(Bolt::Error)

        logger.warn { "shell.statuses RPC call failed: #{e.class}: #{e.message}" }
        targets.each_key do |target|
          results[target] ||= error_output(
            "Fetching output from #{target.safe_name} failed: #{e.class}: #{e.message}",
            'bolt/choria-result-processing-error'
          )
        end
        results
      end

      # The output hash of a finished job from the reply to shell.statuses.
      #
      # @param target [Bolt::Target] The target that answered
      # @param handle [String] The handle of the job
      # @param data [Hash, nil] The data of the reply
      # @return [Hash] Output hash from output() or error_output()
      def shell_job_output(target, handle, data)
        statuses = data&.dig(:statuses)
        unless statuses
          return error_output(
            "shell.statuses on #{target.safe_name} returned no data",
            'bolt/choria-missing-data'
          )
        end

        status_data = statuses[handle]
        unless status_data
          return error_output(
            "shell.statuses on #{target.safe_name} did not include handle #{handle}",
            'bolt/choria-missing-data'
          )
        end

        status = status_data['status']&.to_s
        stdout = status_data['stdout']
        stderr = status_data['stderr']
        error_msg = status_data['error']

        if status == 'error'
          error_output(
            "Handle #{handle} not found on #{target.safe_name}: #{error_msg}",
            'bolt/choria-handle-not-found'
          )
        elsif status == 'failed'
          error_output(
            "Process failed on #{target.safe_name}: #{stderr}",
            'bolt/choria-process-failed',
            stdout: stdout, stderr: stderr
          )
        else
          exitcode = exitcode_from(status_data['exitcode'], target, 'shell.statuses')
          output(stdout: stdout, stderr: stderr, exitcode: exitcode)
        end
      end

      # Kill processes on timed-out targets. Sequential because each target
      # has a unique handle, requiring a separate shell.kill RPC call per target.
      # A future batched kill action (like shell.statuses) would eliminate this.
      #
      # @param targets [Hash{Bolt::Target => Hash}] Timed-out targets mapped to { handle: uuid_string }
      def kill_timed_out_processes(targets)
        logger.debug { "Killing timed-out processes on #{target_count(targets)}" }
        targets.each do |target, state|
          response = rpc_request('shell', target, 'shell.kill') do |client|
            client.kill(handle: state[:handle])
          end
          response[:errors].each_value do |output|
            logger.warn { "Failed to kill process on #{target.safe_name}: #{output[:error]}" }
          end
        end
      end

      # Remove the job directories of the given handles on the targets whose
      # cleanup option is on. The shell agent's start action keeps a
      # directory per job, with the command and its output, and shell.list
      # returns every one of them, so without this each node's list reply
      # grows with every job OpenBolt ever started there. A node with a
      # custom plugin.shell.state_path keeps its directories, since the
      # client cannot read that setting.
      #
      # @param finished [Hash{Bolt::Target => Hash}] Targets whose job finished, mapped to { handle: uuid_string }
      def remove_job_dirs(finished)
        cleanup_jobs = finished.select { |target, _state| target.options['cleanup'] }
        jobs, unexpected = cleanup_jobs.partition { |_target, state| SHELL_HANDLE_PATTERN.match?(state[:handle].to_s) }
        unexpected.each do |target, state|
          logger.warn { "Not removing the shell job directory on #{target.safe_name} for unexpected handle #{state[:handle].inspect}" }
        end

        jobs.group_by { |target, _state| windows_target?(target) }.each_value do |platform_jobs|
          platform_jobs.each_slice(SHELL_JOB_DIR_BATCH_SIZE) do |batch|
            targets = batch.map(&:first)
            command = remove_job_dirs_command(targets.first, batch.map { |_target, state| state[:handle] })
            shell_run(targets, command, description: 'remove the shell job directories').each do |target, failure|
              logger.warn { "Removing the shell job directory failed on #{target.safe_name}: #{failure[:error]}" }
            end
          end
        end
      rescue StandardError => e
        logger.warn { "Removing shell job directories failed: #{e.message}" }
      end
    end
  end
end
