# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      module Apply
        # Runs one apply helper task on the targets of one batch as one job. It puts
        # the helper, the plugins, and the arguments into the job directory on
        # each node, starts the runs, collects their results, and removes the
        # job directories it may remove.
        class Run
          # @param transport [Bolt::Transport::Choria] The transport that makes the requests
          def initialize(transport)
            @transport = transport
          end

          # Runs the task on the targets and returns a result per target.
          #
          # @param targets [Array<Bolt::Target>] The targets of one batch
          # @param task [Bolt::Task] One of the apply helper tasks
          # @param arguments_by_target [Hash{Bolt::Target => Hash}] The task arguments of each target
          # @param options [Hash] Execution options, supports :run_as
          # @param position [Array] Positional info for result tracking
          # @param callback [Proc, nil] Called with :node_start and :node_result events
          # @return [Array<Bolt::Result>] A result for each target
          def run(targets, task, arguments_by_target, options, position, callback)
            result_opts = { action: 'task', name: task.name, position: position }
            hint = 'Running an apply block, apply_prep, or get_resources over Choria needs the OpenVox agent and the ' \
                   'openbolt_apply Choria agent on the target.'
            capable, results = @transport.prepare_targets(targets, 'openbolt_apply', result_opts, hint: hint, &callback)
            return results if capable.empty?

            tmpdir_results = @transport.tmpdir_errors(capable, result_opts, &callback)
            return results + tmpdir_results if tmpdir_results.any?

            job = SecureRandom.hex(8)
            @transport.logger.debug { "Running #{task.name} as job #{job} on #{@transport.target_count(capable)}" }

            first_target = capable.first
            user = capable.filter_map { |target| @transport.run_as_user(target, options[:run_as]) }.first
            helper_path = @transport.select_implementation(first_target, task)['path']
            if @transport.select_interpreter(helper_path, first_target.options['interpreters'])
              Bolt::Logger.warn_once('choria_apply_options',
                                     'An interpreters entry for .rb files has no effect on an apply block, apply_prep, or ' \
                                     'get_resources over the Choria transport. The openbolt_apply Choria agent runs them with ' \
                                     'the Ruby of the OpenVox agent.')
            end
            if user
              Bolt::Logger.warn_once('choria_apply_run_as',
                                     'Run-as has no effect on an apply block, apply_prep, or get_resources over the Choria ' \
                                     'transport. The openbolt_apply Choria agent runs them as the user of the Choria server, ' \
                                     "which is root, and not as '#{user}'.")
            end
            apply_timeout = first_target.options['apply-timeout']
            run_inputs = { job: job, timeout: apply_timeout }
            # The default, /tmp, is not a directory on a Windows node, so it
            # stays out of the request.
            run_inputs[:tmpdir] = first_target.options['tmpdir'] if @transport.tmpdir_set?(first_target)
            message_data_bytes = first_target.options['message-data-size'] * 1024
            sender = Sender.new(@transport, message_data_bytes: message_data_bytes,
                                            upload_batch_size: first_target.options['upload-batch-size'])
            pending = capable
            failures = {}
            outputs = {}
            timed_out = []
            # The targets whose helper may still be running.
            unknown = []
            begin
              helper = File.binread(helper_path)
              files = Arguments.new(@transport, arguments_by_target.slice(*capable))
              # The helper and the plugins are the same for every target. The
              # arguments go once to each group of targets that share them. An
              # apply block has one group per target, so the pending targets go
              # into a set once.
              failures.merge!(sender.put(pending, job, 'helper', helper))
              pending -= failures.keys
              failures.merge!(sender.put(pending, job, 'plugins', files.plugins))
              pending -= failures.keys
              sendable = pending.to_set
              files.each_group do |json, group|
                failures.merge!(sender.put(group.select { |target| sendable.include?(target) }, job, 'arguments', json))
              end
              pending -= failures.keys

              # Set before the run request. If it were set after, an error raised
              # by the request or the collector would leave it empty, and the
              # cleanup in the ensure would stop helpers that are still running.
              unknown = pending
              # A target whose run request fails stays unknown, since the request
              # may have arrived and started the helper. The Choria server answers
              # statuscode 1 by itself when the agent's reply was unreadable.
              run_failures = {}
              unless pending.empty?
                @transport.logger.debug { "Starting job #{job} on #{@transport.target_count(pending)}" }
                response = @transport.rpc_request('openbolt_apply', pending, 'openbolt_apply.run') do |client|
                  client.run(**run_inputs)
                end
                run_failures = response[:errors]
              end
              failures.merge!(run_failures)
              pending -= run_failures.keys

              collected = Collector.new(@transport, message_data_bytes: message_data_bytes).collect(pending, job, apply_timeout)
              failures.merge!(collected[:failures])
              outputs = collected[:outputs]
              timed_out = collected[:timed_out]
              unknown = run_failures.keys + collected[:unknown]
            ensure
              cleanup(capable - unknown, timed_out, job)
              unknown.each do |target|
                @transport.logger.warn do
                  "No answer shows whether the run on #{target.safe_name} has ended, so its job directory " \
                    "#{job_directory(target, job)} stays on the node. The run's arguments in it, which can contain a catalog, " \
                    'are removed when the run ends. If the run never started or ended without a result, they stay until ' \
                    'someone removes the directory.'
                end
              end
            end

            results + @transport.emit_results(capable.to_h { |target| [target, failures[target] || outputs[target]] },
                                              **result_opts, &callback)
          end

          private

          # Removes the job directory on each target whose cleanup option is
          # on, and on each target whose run timed out whatever its option
          # says, since the cleanup action stops a helper that is still
          # running. A target where that fails gets a warning.
          #
          # @param known [Array<Bolt::Target>] The targets whose run is known not to go on
          # @param timed_out [Array<Bolt::Target>] The targets among them whose run timed out
          # @param job [String] The job
          def cleanup(known, timed_out, job)
            targets, kept = known.partition { |target| target.options['cleanup'] || timed_out.include?(target) }
            kept.map { |target| job_directory(target, job) }.uniq.each do |directory|
              Bolt::Logger.warn('skip_cleanup', "Skipping cleanup of tmpdir #{directory}")
            end
            return if targets.empty?

            @transport.logger.debug { "Removing the directory of job #{job} on #{@transport.target_count(targets)}" }
            response = @transport.rpc_request('openbolt_apply', targets, 'openbolt_apply.cleanup') { |client| client.cleanup(job: job) }
            response[:errors].each do |target, error|
              @transport.logger.warn do
                "The job directory #{job_directory(target, job)} on #{target.safe_name} could not be removed: #{error[:error]}"
              end
            end
          end

          # The job directory on the node, as the openbolt_apply agent names it.
          def job_directory(target, job)
            if @transport.windows_target?(target)
              "%ALLUSERSPROFILE%\\PuppetLabs\\choria\\openbolt_apply-jobs\\#{job}"
            else
              "/opt/puppetlabs/mcollective/openbolt_apply-jobs/#{job}"
            end
          end
        end
      end
    end
  end
end
