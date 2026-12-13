# frozen_string_literal: true

require 'base64'
require 'concurrent/map'
require 'digest/sha2'
require 'json'
require 'securerandom'
require 'shellwords'
require_relative '../../bolt/node/errors'
require_relative '../../bolt/shell'
require_relative '../../bolt/transport/base'

module Bolt
  module Transport
    # Choria transport for OpenBolt. Communicates with nodes via Choria's NATS
    # pub/sub messaging infrastructure using the choria-mcorpc-support gem as
    # the client library. Extends Transport::Base directly (not Simple) because
    # Choria's pub/sub model doesn't fit the persistent connection/shell
    # abstraction that Simple assumes.
    #
    # Available capabilities depend on which agents are installed on the
    # target node:
    #
    #   bolt_tasks agent only: Only run_task works, via the bolt_tasks agent
    #     which downloads task files from an OpenVox/Puppet Server and executes
    #     them via task_wrapper. All other operations fail with an error that
    #     names the agent they need.
    #
    #   shell agent installed (>= 1.2.1): run_command, run_script, and
    #     run_task work. run_task uses the bolt_tasks agent by default.
    #     To run local tasks via the shell agent, set task-agent to 'shell'
    #     in project config or specify --choria-task-agent shell.
    #
    #   file_transfer agent installed (>= 1.0.0): upload and download work.
    #     The controller needs the agent module's client files, which carry
    #     the client library the transport uses.
    #
    #   openbolt_apply agent installed (>= 1.0.0): apply blocks, apply_prep,
    #     and get_resources work. The node needs the OpenVox agent, since the
    #     openbolt_apply agent runs on its Ruby.
    class Choria < Base
      def initialize
        super
        @config_mutex = Mutex.new
        @config_error = nil
        @client_configured = false
        # Serializes RPC calls across batch threads. See the comment on
        # rpc_request in helpers.rb for why this is necessary.
        @rpc_mutex = Mutex.new
        # Multiple batch threads write to this map concurrently when we
        # have more than one collective.
        @agent_cache = Concurrent::Map.new
        @default_collective = nil
      end

      # Task selection does not use this list, since select_implementation
      # below overrides the Base method that reads it. apply_prep reads it and
      # installs no agent on a target whose transport provides puppet-agent.
      # A node that can run an apply over Choria has the OpenVox agent
      # already, since the openbolt_apply agent runs on its Ruby.
      def provided_features
        %w[shell powershell puppet-agent]
      end

      # Override to select task implementation based on the target's OS.
      # Other transports rely on inventory features to pick the right
      # implementation, but Choria discovers the OS at runtime via the
      # os.family fact. We pass only the detected platform's feature so
      # task.select_implementation picks the correct .ps1 or .sh file.
      #
      # @param target [Bolt::Target] Target whose OS determines the implementation
      # @param task [Bolt::Task] Task with platform-specific implementations
      # @return [Hash] Selected implementation hash with 'path', 'name', 'input_method', 'files' keys
      def select_implementation(target, task)
        features = windows_target?(target) ? ['powershell'] : ['shell']
        impl = task.select_implementation(target, features)
        impl['input_method'] ||= default_input_method(impl['path'])
        impl
      end

      # Whether the task is one of OpenBolt's own helper scripts behind apply
      # blocks, apply_prep, and get_resources, which the Applicator hands over
      # as tasks. Only those take the apply route. A task of the same name
      # from a module has its file in that module and is an ordinary task.
      #
      # @param task [Bolt::Task] The task to run
      # @return [Boolean]
      def apply_helper?(task)
        libexec = File.join(Gem::Specification.find_by_name('openbolt').gem_dir, 'libexec')
        task.files.any? { |file| File.identical?(File.dirname(file['path']), libexec) }
      end

      # Groups the targets by the implementation each selects. A target
      # without a suitable implementation gets its error result instead of
      # failing the whole batch.
      #
      # @param targets [Array<Bolt::Target>] Targets to run the task on
      # @param task [Bolt::Task] Task with the implementations to select from
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc] Called with :node_result events
      # @return [Array] 2-element array:
      #   - [Hash{Hash => Array<Bolt::Target>}] Each implementation and the targets that selected it
      #   - [Array<Bolt::Result>] Error results for the targets without an implementation
      def group_by_implementation(targets, task, result_opts, &callback)
        selected = {}
        failures = {}
        targets.each do |target|
          selected[target] = select_implementation(target, task)
        rescue Bolt::NoImplementationError => e
          logger.debug { "No suitable implementation of #{task.name} for #{target.safe_name}" }
          failures[target] = error_output(e.message, e.kind)
        end
        [selected.keys.group_by { |target| selected[target] }, emit_results(failures, **result_opts, &callback)]
      end

      # Group targets by collective so each batch uses a single RPC client
      # scope. MCollective RPC calls are published to a collective-specific
      # NATS subject, so targets in different collectives must be in separate
      # batches. Most deployments have one collective, yielding one batch.
      # Bolt runs each batch in its own thread and @rpc_mutex serializes
      # the RPC calls across threads to prevent response misrouting.
      #
      # @param targets [Array<Bolt::Target>] All targets for this operation
      # @return [Array<Array<Bolt::Target>>] Targets grouped by collective
      def batches(targets)
        # Populates @default_collective from the Choria config so targets
        # without an explicit collective are grouped correctly.
        configure_client(targets.first)
        targets.group_by { |target| collective_for(target) }.values
      end

      # Override batch_task to handle multiple targets in one thread using the RPC.
      # Implementation grouping (mixed-platform support) is handled internally
      # by run_task_via_bolt_tasks and run_task_via_shell.
      #
      # @param targets [Array<Bolt::Target>] Targets in a single collective batch
      # @param task [Bolt::Task] Task to execute
      # @param arguments [Hash] Task parameter names to values
      # @param options [Hash] Execution options, supports :run_as
      # @param position [Array] Positional info for result tracking
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>] Results for all targets (successes and failures)
      def batch_task(targets, task, arguments, options = {}, position = [], &callback)
        # OpenBolt's apply helper tasks take the apply route whatever task-agent says.
        if apply_helper?(task)
          return Apply::Run.new(self).run(targets, task, targets.to_h { |target| [target, arguments] }, options, position, callback)
        end

        chosen_agent = targets.first.options['task-agent'] || 'bolt_tasks'
        result_opts = { action: 'task', name: task.name, position: position }

        # The results var here is the error results for incapable targets, to which we'll add in
        # the successful results from the capable targets as we go.
        capable, results = prepare_targets(targets, chosen_agent, result_opts, run_as: options[:run_as], &callback)

        logger.debug { "Task #{task.name} routing: agent: #{chosen_agent}, #{capable.size} capable / #{targets.size - capable.size} incapable" }

        unless capable.empty?
          arguments = unwrap_sensitive_args(arguments)

          results += case chosen_agent
                     when 'bolt_tasks'
                       run_task_via_bolt_tasks(capable, task, arguments, result_opts, &callback)
                     when 'shell'
                       run_task_via_shell(capable, task, arguments, result_opts, &callback)
                     else
                       raise Bolt::Error.new(
                         "Unsupported task-agent '#{chosen_agent}'",
                         'bolt/choria-unsupported-agent'
                       )
                     end
        end

        results
      end

      # Override batch_task_with for per-target arguments. The Applicator
      # calls it with the apply helper task and the catalogs of a batch,
      # which run as one job through the apply route. Every other task
      # comes from the run_task_with Puppet plan function (no CLI or Ruby
      # API path uses this). For those, discovery is batched upfront, but
      # execution is sequential per-target because MCollective RPC calls
      # send the same arguments to all targets. A future optimization could
      # batch the download/infra-setup/polling steps while keeping only the
      # start step per-target.
      #
      # THIS IS NOT YET READY FOR PRODUCTION FOR THOSE OTHER TASKS. The API
      # is stable, but this runs the task sequentially across targets, which
      # is very inefficient. It had to be implemented now, though, in order
      # to prevent the assert_batch_size_one from the Base interface from
      # blowing things up.
      #
      # @param targets [Array<Bolt::Target>] Targets in a single collective batch
      # @param task [Bolt::Task] Task to execute
      # @param target_mapping [Hash{Bolt::Target => Hash}] Per-target argument hashes
      # @param options [Hash] Execution options (passed through from Base)
      # @param position [Array] Positional info for result tracking
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>] Results for all targets
      def batch_task_with(targets, task, target_mapping, options = {}, position = [], &callback)
        # The apply route runs one job for all targets, each with its own arguments.
        return Apply::Run.new(self).run(targets, task, target_mapping, options, position, callback) if apply_helper?(task)

        # Pre-warm the agent cache so individual batch_task calls are cache hits.
        # A target that did not answer has no cache entry, and batch_task would
        # discover it again and wait out the timeout again, so it gets its
        # error here instead.
        configure_client(targets.first)
        discovery_failures = discover_agents(targets)
        discovered, silent = targets.partition { |target| discovered?(target) }

        silent_errors = silent.to_h { |target| [target, discovery_failures[target] || undiscovered_error(target)] }
        silent.each { |target| callback&.call(type: :node_start, target: target) }
        results = emit_results(silent_errors, action: 'task', name: task.name, position: position, &callback)
        discovered.each do |target|
          results += batch_task([target], task, target_mapping[target], options, position, &callback)
        end
        results
      end

      # Override batch_connected? to check all targets in one RPC call. Only
      # used for wait_until_available in plans.
      #
      # @param targets [Array<Bolt::Target>] Targets to check connectivity for
      # @return [Boolean] True if all targets responded to ping
      def batch_connected?(targets)
        logger.debug { "Checking connectivity for #{target_count(targets)}" }
        first_target = targets.first
        configure_client(first_target)

        # A target that denies the caller still answers, so it counts as connected.
        response = rpc_request('rpcutil', targets, 'rpcutil.ping', accept_aborted: true) do |client|
          client.ping
        end
        response[:responded].length == targets.length
      end

      # The single-target methods of the transport API. The remote transport
      # calls run_task for its run-on target.

      def run_command(target, command, options = {}, position = [])
        batch_command([target], command, options, position).first
      end

      def run_script(target, script, arguments, options = {}, position = [])
        raise_file_error(batch_script([target], script, arguments, options, position).first)
      end

      # Raises when no implementation of the task suits the target, like the
      # other transports do. A batch reports that as the target's result.
      def run_task(target, task, arguments, options = {}, position = [])
        result = batch_task([target], task, arguments, options, position).first
        # A result with an object is the task's own, whatever error the task
        # printed. A failure the transport reports has none.
        return result if result.object

        raise Bolt::NoImplementationError.new(target, task) if result.error_hash&.dig('kind') == 'bolt/no-implementation'

        raise_file_error(result)
      end

      def upload(target, source, destination, options = {})
        batch_upload([target], source, destination, options).first
      end

      # Downloads into the destination itself. A batch gives each target a
      # directory of its own under the destination.
      def download(target, source, destination, options = {})
        download_into({ target => destination }, source, [], run_as: options[:run_as]).first
      end

      def connected?(target)
        batch_connected?([target])
      end

      # Raises when a preparation step failed on the node, like the other
      # transports do, and returns the result otherwise. A batch reports
      # that failure as the target's result.
      def raise_file_error(result)
        error = result.error_hash
        raise Bolt::Node::FileError, error['msg'] if error && error['kind'] == 'puppetlabs.tasks/task_file_error'

        result
      end

      # Returns the Choria node identity for a target. Uses the transport
      # 'host' config if set, falling back to target.host, which Bolt takes
      # from the target's URI. A target that has only a name has neither.
      def choria_identity(target)
        target.options['host'] || target.host
      end

      # The distinct identities behind the targets, in target order.
      def identities_of(targets)
        targets.map { |target| choria_identity(target) }.uniq
      end

      # Returns the collective for a target, used by batches() to group
      # targets. Falls back to the default collective from the loaded config.
      def collective_for(target)
        target.options['collective'] || @default_collective
      end
    end
  end
end

require_relative 'choria/agent_discovery'
require_relative 'choria/apply/arguments'
require_relative 'choria/apply/collector'
require_relative 'choria/apply/run'
require_relative 'choria/apply/sender'
require_relative 'choria/bolt_tasks'
require_relative 'choria/client'
require_relative 'choria/command_builders'
require_relative 'choria/file_transfer'
require_relative 'choria/helpers'
require_relative 'choria/shell'
