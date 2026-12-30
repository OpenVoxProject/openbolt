# frozen_string_literal: true

require 'bolt/inventory'
require 'bolt/transport/choria'
require 'mcollective'
require 'tempfile'

module BoltSpec
  # Shared helper methods for Choria transport specs.
  module Choria
    # Write a minimal Choria config file to a Tempfile. Returns the Tempfile
    # object (call .path to get the path).
    #
    # Default config suppresses log output. Pass overrides as key-value pairs
    # matching Choria config file syntax.
    #
    #   write_choria_config(main_collective: 'production')
    def write_choria_config(**overrides)
      defaults = { logger_type: 'console', loglevel: 'error' }
      config = defaults.merge(overrides)

      file = Tempfile.new(['choria-test', '.conf'])
      config.each { |key, value| file.puts("#{key} = #{value}") }
      file.flush
      file
    end

    # Build a real MCollective::RPC::Result matching the format the
    # RPC client returns. The Result class delegates [] to an internal
    # hash, so code accessing result[:sender], result[:data], etc. works.
    def make_rpc_result(sender:, statuscode: 0, statusmsg: 'OK', data: {})
      identity = sender.is_a?(Bolt::Target) ? transport.choria_identity(sender) : sender
      MCollective::RPC::Result.new('test', 'test',
                                   sender: identity, statuscode: statuscode, statusmsg: statusmsg, data: data)
    end

    # Stub agent discovery for one or more targets. Accumulates across
    # calls so different targets can have different agent lists. Calling
    # again for the same target replaces that target's entry. Instance
    # variables are cleared between `it` blocks.
    #
    # Accepts Bolt::Target objects or host strings, single or as an array.
    # Agents can be strings (version defaults to '1.2.1') or [name, version]
    # pairs for version-specific scenarios.
    #
    #   stub_agents(target, %w[rpcutil shell])
    #   stub_agents(target2, %w[rpcutil bolt_tasks])
    #   stub_agents([target, target2], %w[rpcutil bolt_tasks])
    #   stub_agents(target, [['shell', '1.1.0']], os_family: 'windows')
    def stub_agents(targets, agents, os_family: 'RedHat')
      targets = [targets].flatten

      agent_data = agents.map do |agent|
        name, version = agent.is_a?(Array) ? agent : [agent, '1.2.1']
        { 'agent' => name, 'name' => name, 'version' => version }
      end

      @stub_inventory_results ||= []
      @stub_fact_results ||= []

      # Replace existing entries for these targets (supports re-stubbing)
      new_senders = targets.map { |target| transport.choria_identity(target) }
      @stub_inventory_results.reject! { |result| new_senders.include?(result[:sender]) }
      @stub_fact_results.reject! { |result| new_senders.include?(result[:sender]) }

      targets.each do |target|
        @stub_inventory_results << make_rpc_result(sender: target, data: { agents: agent_data })
        @stub_fact_results << make_rpc_result(sender: target, data: { value: os_family })
      end

      allow(mock_rpc_client).to receive_messages(agent_inventory: @stub_inventory_results, get_fact: @stub_fact_results)
    end

    # --- bolt_tasks result builders ---

    def make_download_result(sender, downloads: 1)
      make_rpc_result(sender: sender, data: { downloads: downloads })
    end

    def make_task_run_result(sender, task_id: 'test-task-id')
      make_rpc_result(sender: sender, data: { task_id: task_id })
    end

    def make_task_status_result(sender, stdout: '{"result":"ok"}', stderr: '', exitcode: 0, completed: true)
      make_rpc_result(sender: sender, data: {
                        completed: completed, exitcode: exitcode, stdout: stdout, stderr: stderr
                      })
    end

    # --- bolt_tasks stub helpers ---

    # Answers every bolt_tasks action as nodes that download and start the
    # task, and returns the list that records each request with its action
    # and the identities it went to. Each run_no_wait request answers with a
    # task id of its own, task-1 for the first. task_status reports the task
    # as completed on every node it asks, unless a block is given, which gets
    # the request and its identities and returns the replies.
    #
    #   requests = stub_bolt_tasks_job
    #   stub_bolt_tasks_job { |_request, identities| identities.map { |identity| make_task_status_result(identity, completed: false) } }
    def stub_bolt_tasks_job
      requests = []
      starts = 0
      %i[download run_no_wait task_status].each do |action|
        allow(mock_rpc_client).to receive(action) do |**request|
          identities = mock_rpc_client.options[:filter]['identity'].dup
          requests << request.merge(action: action, identities: identities)
          case action
          when :download
            identities.map { |identity| make_download_result(identity) }
          when :run_no_wait
            starts += 1
            identities.map { |identity| make_task_run_result(identity, task_id: "task-#{starts}") }
          else
            block_given? ? yield(request, identities) : identities.map { |identity| make_task_status_result(identity) }
          end
        end
      end
      requests
    end

    # --- shell agent result builders ---

    def make_shell_run_result(sender, stdout: '', stderr: '', exitcode: 0)
      make_rpc_result(sender: sender, data: { stdout: stdout, stderr: stderr, exitcode: exitcode })
    end

    def make_shell_start_result(sender, handle: 'test-handle-uuid')
      make_rpc_result(sender: sender, data: { handle: handle })
    end

    def make_shell_list_result(sender, handle, status: 'stopped')
      make_rpc_result(sender: sender, data: {
                        jobs: { handle => { 'id' => handle, 'status' => status } }
                      })
    end

    def make_shell_statuses_result(sender, handle, stdout: '', stderr: '', exitcode: 0, status: 'stopped')
      make_rpc_result(sender: sender, data: {
                        statuses: { handle => { 'status' => status, 'stdout' => stdout, 'stderr' => stderr, 'exitcode' => exitcode } }
                      })
    end

    # --- openbolt_apply result builders ---

    def make_apply_status_result(sender, completed: true, exitcode: 0, timed_out: false, error: nil, stdout_size: 0, stderr_size: 0)
      make_rpc_result(sender: sender, data: {
                        completed: completed, exitcode: exitcode, timed_out: timed_out, error: error,
                        stdout_size: stdout_size, stderr_size: stderr_size, runtime: 1.5
                      })
    end

    # A page of a stream as the output action answers it. size is the size of the whole stream.
    def make_apply_output_result(sender, page, size:, data: Base64.strict_encode64(page))
      make_rpc_result(sender: sender, data: { data: data, bytes: page.bytesize, size: size })
    end

    # An apply helper task as the Applicator builds it, with one file at path.
    def make_apply_helper_task(name, path)
      file_name = "#{name.split('::').last}.rb"
      Bolt::Task.new(name, { 'supports_noop' => true, 'input_method' => 'stdin',
                             'implementations' => [{ 'name' => file_name }, { 'name' => file_name, 'remote' => true }] },
                     [{ 'name' => file_name, 'path' => path }])
    end

    # --- openbolt_apply stub helpers ---

    # Answers every openbolt_apply action as the nodes of a job whose helpers
    # ran and ended, and returns the list that records each request with its
    # action and the identities it went to. helpers gives each target's
    # :stdout, :stderr, and :exitcode, and in :replies the reply of an action
    # that replaces the usual one, where nil is no reply. A target that is not
    # in helpers does not answer.
    #
    #   requests = stub_apply_job(target => { stdout: '{}' }, target2 => { replies: { run: nil } })
    def stub_apply_job(helpers)
      requests = []
      allow(mock_rpc_client).to receive(:batch_size=)
      allow(mock_rpc_client).to receive(:batch_sleep_time=)
      %i[put run status output cleanup].each do |action|
        allow(mock_rpc_client).to receive(action) do |**request|
          identities = mock_rpc_client.options[:filter]['identity'].dup
          requests << request.merge(action: action, identities: identities)
          helpers.filter_map do |each_target, helper|
            next unless identities.include?(transport.choria_identity(each_target))

            replies = helper.fetch(:replies, {})
            next replies[action] if replies.key?(action)

            stdout = helper.fetch(:stdout, '')
            stderr = helper.fetch(:stderr, '')
            case action
            when :status
              make_apply_status_result(each_target, exitcode: helper.fetch(:exitcode, 0),
                                                    stdout_size: stdout.bytesize, stderr_size: stderr.bytesize)
            when :output
              stream = request[:stream] == 'stdout' ? stdout : stderr
              make_apply_output_result(each_target, stream.byteslice(request[:offset], request[:max_bytes]), size: stream.bytesize)
            else
              make_rpc_result(sender: each_target)
            end
          end
        end
      end
      requests
    end

    # --- Shell agent stub helpers ---
    # Accept a hash of { target => options }.
    #
    #   stub_shell_start(target => { handle: 'h1' })
    #   stub_shell_start(target => { handle: 'h1' }, target2 => { handle: 'h2' })
    #
    # For single-target convenience with defaults, pass keyword args:
    #   stub_shell_start(stdout: 'ok')
    #   stub_shell_start  # uses target with all defaults

    def stub_shell_run(targets = nil, **kwargs)
      results = normalize_shell_targets(targets, kwargs).map do |sender, opts|
        make_shell_run_result(sender, stdout: '', stderr: '', exitcode: 0, **opts)
      end
      allow(mock_rpc_client).to receive(:run).and_return(results)
    end

    def stub_shell_start(targets = nil, **kwargs)
      results = normalize_shell_targets(targets, kwargs).map do |sender, opts|
        make_shell_start_result(sender, handle: 'test-handle-uuid', **opts)
      end
      allow(mock_rpc_client).to receive(:start).and_return(results)
    end

    def stub_shell_list(targets = nil, **kwargs)
      results = normalize_shell_targets(targets, kwargs).map do |sender, opts|
        handle = opts.delete(:handle) || 'test-handle-uuid'
        make_shell_list_result(sender, handle, status: 'stopped', **opts)
      end
      allow(mock_rpc_client).to receive(:list).and_return(results)
    end

    def stub_shell_status(targets = nil, **kwargs)
      results = normalize_shell_targets(targets, kwargs).map do |sender, opts|
        handle = opts.delete(:handle) || 'test-handle-uuid'
        make_shell_statuses_result(sender, handle,
                                   stdout: '', stderr: '', exitcode: 0, status: 'stopped', **opts)
      end
      allow(mock_rpc_client).to receive(:statuses).and_return(results)
    end

    def stub_shell_kill
      allow(mock_rpc_client).to receive(:kill)
    end

    # Answers shell.run with exit code 0 from every node it goes to, and
    # returns the list that records each command with the identities it went to.
    #
    #   runs = record_shell_runs
    def record_shell_runs
      runs = []
      allow(mock_rpc_client).to receive(:run) do |args|
        identities = mock_rpc_client.options[:filter]['identity'].dup
        runs << [args[:command], identities]
        identities.map { |identity| make_shell_run_result(identity) }
      end
      runs
    end

    # Answers shell.start with its handle from every node it goes to, and
    # returns the list that records each command with the identities it went to.
    #
    #   starts = record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2')
    def record_shell_starts(handles)
      starts = []
      allow(mock_rpc_client).to receive(:start) do |args|
        identities = mock_rpc_client.options[:filter]['identity'].dup
        starts << [args[:command], identities]
        identities.map { |identity| make_shell_start_result(identity, handle: handles[identity]) }
      end
      starts
    end

    # Answers shell.start and the poll requests as nodes whose jobs go through
    # the given states, one for each second, and stay in the last one. Returns
    # the list that records each poll request with the identities it went to.
    # The clock moves with every sleep, and by the 30 seconds of rpc-timeout
    # with every poll request that a node does not answer.
    #
    # A state has the :stdout, :stderr, :status, and :exitcode of the job. A
    # job without an :exitcode runs. :replies has the reply to an action that
    # replaces the usual one, where nil is no reply and :failed fails the
    # request.
    #
    #   polls = stub_shell_jobs(target => [{ stdout: "one\n" }, { stdout: "one\ntwo", exitcode: 0 }], target2 => [{ replies: { list: nil } }])
    def stub_shell_jobs(states)
      polls = []
      now = 0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
      allow(transport).to receive(:sleep) { |seconds| now += seconds }
      handles = states.each_key.with_index(1).to_h { |each_target, number| [each_target, format('%08d-0000-4000-8000-000000000000', number)] }
      allow(mock_rpc_client).to receive(:start) do
        handles.map { |each_target, handle| make_shell_start_result(each_target, handle: handle) }
      end
      %i[list statuses].each do |action|
        allow(mock_rpc_client).to receive(action) do |**request|
          identities = mock_rpc_client.options[:filter]['identity'].dup
          polls << [action, identities]
          replies = states.filter_map do |each_target, target_states|
            next unless identities.include?(transport.choria_identity(each_target))

            state = target_states[now - 1] || target_states.last
            replaced = state.fetch(:replies, {})
            raise StandardError, 'broker went away' if replaced[action] == :failed
            next replaced[action] if replaced.key?(action)

            status = state.fetch(:status) { state[:exitcode] ? 'stopped' : 'running' }
            handle = handles[each_target]
            if action == :list
              next make_shell_list_result(each_target, handle, status: status)
            end

            # The agent has an entry for every handle of the request.
            statuses = request[:handles].to_h { |other| [other, { 'status' => 'error', 'error' => 'No such file or directory' }] }
            job = { 'status' => status, 'stdout' => state.fetch(:stdout, ''), 'stderr' => state.fetch(:stderr, '') }
            job['exitcode'] = state[:exitcode] if status == 'stopped'
            statuses[handle] = job
            make_rpc_result(sender: each_target, data: { statuses: statuses })
          end
          now += 30 if replies.size < identities.size
          replies
        end
      end
      allow(mock_rpc_client).to receive(:kill) { mock_rpc_client.options[:filter]['identity'].map { |identity| make_rpc_result(sender: identity) } }
      polls
    end

    # Rebuild the files that shell.run upload commands wrote, from the
    # commands in the order they ran. Returns a hash of path to content.
    #
    #   uploaded_files(run_commands)['/tmp/bolt-choria-test-uuid/bolt_run.sh']
    def uploaded_files(commands)
      commands.each_with_object({}) do |command, files|
        if command.start_with?('powershell.exe ')
          script = Base64.decode64(command.split.last).force_encoding('UTF-16LE').encode('UTF-8')
          script = script.delete_prefix("$ProgressPreference = 'SilentlyContinue'\n")
          if (write = script.match(/\A\[IO\.File\]::WriteAllBytes\('(.*)', \[Convert\]::FromBase64String\('(.*)'\)\)\z/))
            files[write[1].gsub("''", "'")] = Base64.decode64(write[2])
          elsif (append = script.match(/FromBase64String\('(.*?)'\); \$stream = \[IO\.File\]::Open\('(.*)', 'Append', 'Write'\)/))
            files[append[2].gsub("''", "'")] += Base64.decode64(append[1])
          end
        elsif (upload = command.match(/\Aprintf '%s' (\S+) \| base64 -d (>>?) (.+)\z/))
          content = Base64.decode64(Shellwords.split(upload[1]).first)
          path = Shellwords.split(upload[3]).first
          upload[2] == '>>' ? files[path] += content : files[path] = content
        end
      end
    end

    private

    # Normalize arguments into a hash of { target => options }.
    # If a target-keyed hash is given, use it directly.
    # If only keyword args are given, wrap as { target => kwargs }.
    def normalize_shell_targets(targets, kwargs)
      if targets.is_a?(Hash)
        targets
      else
        { target => kwargs }
      end
    end
  end
end

# Base setup for any Choria transport spec. Provides transport, inventory,
# targets, and the mock RPC client. Resets MCollective singleton state
# between tests so each test starts with a clean config.
RSpec.shared_context 'choria transport' do
  include BoltSpec::Choria

  let(:transport) { Bolt::Transport::Choria.new }
  let(:inventory) { Bolt::Inventory.empty }
  let(:target) { inventory.get_target('choria://node1.example.com') }
  let(:target2) { inventory.get_target('choria://node2.example.com') }

  # Use a plain double rather than instance_double because the real
  # MCollective::RPC::Client dispatches agent actions via method_missing,
  # so methods like :agent_inventory, :ping, :run, etc. are not actually
  # defined on the class and instance_double would reject them.
  let(:mock_rpc_client) do
    mock_options = { filter: { 'identity' => [] } }
    double('MCollective::RPC::Client').tap do |client|
      allow(client).to receive(:identity_filter)
      allow(client).to receive(:discover) { |**flags| mock_options[:filter]['identity'] = flags[:nodes] || [] }
      allow(client).to receive(:timeout=)
      allow(client).to receive(:options).and_return(mock_options)
    end
  end

  before(:each) do
    # Reset MCollective singleton state so each test starts clean.
    @choria_config_file = write_choria_config
    mc_config = MCollective::Config.instance
    mc_config.set_config_defaults(@choria_config_file.path)
    mc_config.instance_variable_set(:@configured, false)
    MCollective::PluginManager.clear

    # Point targets at the temp config so configure_client uses it
    # instead of auto-detecting from the filesystem.
    inventory.set_config(target, 'transport', 'choria')
    inventory.set_config(target, %w[choria config-file], @choria_config_file.path)
    inventory.set_config(target2, 'transport', 'choria')
    inventory.set_config(target2, %w[choria config-file], @choria_config_file.path)

    # Stub the RPC client constructor. This is the only MCollective
    # stub we need -- it prevents the real client from connecting to
    # NATS via TCP during construction.
    allow(MCollective::RPC::Client).to receive(:new).and_return(mock_rpc_client)

    # Stub sleep so polling loops don't actually wait.
    allow(transport).to receive(:sleep)

    # Default OS detection stub. Tests that need a different OS family
    # (e.g. Windows) can override via stub_agents with os_family: param.
    allow(mock_rpc_client).to receive(:get_fact).and_return([
                                                              make_rpc_result(sender: target, data: { value: 'RedHat' }),
                                                              make_rpc_result(sender: target2, data: { value: 'RedHat' })
                                                            ])
  end

  after(:each) do
    @choria_config_file&.close!
  end
end

# Configures the client for multi-target tests.
RSpec.shared_context 'choria multi-target' do
  before(:each) do
    transport.configure_client(target)
  end
end

# Task object and metadata for task execution tests.
RSpec.shared_context 'choria task' do
  let(:task_name) { 'mymod::mytask' }
  let(:task_executable) { '/path/to/mymod/tasks/mytask.sh' }
  let(:task_content) { "#!/bin/bash\necho '{\"result\": \"ok\"}'" }
  let(:task) do
    Bolt::Task.new(
      task_name,
      { 'input_method' => 'both' },
      [{ 'name' => 'mytask.sh', 'path' => task_executable }]
    )
  end

  # Task with only a Linux (shell) implementation.
  let(:linux_only_task) do
    Bolt::Task.new(
      'mymod::linuxtask',
      {
        'input_method' => 'both',
        'implementations' => [
          { 'name' => 'linuxtask.sh', 'requirements' => ['shell'] }
        ]
      },
      [{ 'name' => 'linuxtask.sh', 'path' => '/path/to/linuxtask.sh' }]
    )
  end

  # Task with only a Windows (PowerShell) implementation.
  let(:windows_only_task) do
    Bolt::Task.new(
      'mymod::wintask',
      {
        'input_method' => 'both',
        'implementations' => [
          { 'name' => 'wintask.ps1', 'requirements' => ['powershell'] }
        ]
      },
      [{ 'name' => 'wintask.ps1', 'path' => '/path/to/wintask.ps1' }]
    )
  end

  # Task with implementations for both platforms.
  let(:cross_platform_task) do
    Bolt::Task.new(
      'mymod::crosstask',
      {
        'input_method' => 'both',
        'implementations' => [
          { 'name' => 'crosstask.ps1', 'requirements' => ['powershell'] },
          { 'name' => 'crosstask.sh', 'requirements' => ['shell'] }
        ]
      },
      [
        { 'name' => 'crosstask.ps1', 'path' => '/path/to/crosstask.ps1' },
        { 'name' => 'crosstask.sh', 'path' => '/path/to/crosstask.sh' }
      ]
    )
  end
end

# File system stubs for task executables. Stubs SHA256, File.size,
# File.binread, File.basename, and SecureRandom.uuid so both
# bolt_tasks (download manifest) and shell (file upload) paths work.
RSpec.shared_context 'choria task file stubs' do
  before(:each) do
    mock_digest = instance_double(Digest::SHA256, hexdigest: Digest::SHA256.hexdigest(task_content))
    allow(Digest::SHA256).to receive(:file).and_call_original
    allow(Digest::SHA256).to receive(:file).with(task_executable).and_return(mock_digest)
    allow(File).to receive(:size).and_call_original
    allow(File).to receive(:size).with(task_executable).and_return(task_content.bytesize)
    allow(File).to receive(:binread).and_call_original
    allow(File).to receive(:binread).with(task_executable).and_return(task_content)
    allow(File).to receive(:basename).and_call_original
    allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
  end
end

# The script and the file system stubs for script execution tests.
RSpec.shared_context 'choria script file stubs' do
  let(:script_path) { '/tmp/test_script.sh' }
  let(:script_content) { "#!/bin/bash\necho hello" }

  before(:each) do
    allow(File).to receive(:binread).and_call_original
    allow(File).to receive(:binread).with(script_path).and_return(script_content)
    allow(File).to receive(:basename).and_call_original
    allow(File).to receive(:basename).with(script_path).and_return(File.basename(script_path))
    allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
  end
end
