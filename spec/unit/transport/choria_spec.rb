# frozen_string_literal: true

require 'spec_helper'
require 'bolt/applicator'
require 'bolt/executor'
require 'bolt_spec/choria'
require 'bolt_spec/sensitive'

describe Bolt::Transport::Choria do
  include_context 'choria transport'
  include_context 'choria task'
  include BoltSpec::Sensitive

  # The only implementation needs the shell feature, which a Windows target lacks
  let(:shell_only_task) do
    Bolt::Task.new(task_name, { 'input_method' => 'both', 'implementations' => [{ 'name' => 'mytask.sh', 'requirements' => ['shell'] }] },
                   [{ 'name' => 'mytask.sh', 'path' => task_executable }])
  end
  let(:no_implementation_for_target2) do
    { 'kind' => 'bolt/no-implementation', 'msg' => 'No suitable implementation of mymod::mytask for choria://node2.example.com' }
  end
  let(:hostless) do
    Bolt::Target.from_hash(
      { 'name' => 'hostless', 'config' => { 'transport' => 'choria', 'choria' => { 'config-file' => @choria_config_file.path } } },
      inventory
    )
  end
  # A .ps1 task whose metadata sets no input method
  let(:ps1_task) { Bolt::Task.new('mymod::pstask', {}, [{ 'name' => 'pstask.ps1', 'path' => '/path/to/pstask.ps1' }]) }

  describe '#configure_client mcollective-certname' do
    before(:each) do
      ENV.delete('MCOLLECTIVE_CERTNAME')
    end

    after(:each) do
      ENV.delete('MCOLLECTIVE_CERTNAME')
    end

    it 'sets MCOLLECTIVE_CERTNAME when mcollective-certname option is provided' do
      inventory.set_config(target, %w[choria mcollective-certname], 'primary.example.com')
      transport.configure_client(target)
      expect(ENV['MCOLLECTIVE_CERTNAME']).to eq('primary.example.com')
    end

    it 'does not set MCOLLECTIVE_CERTNAME when mcollective-certname is not provided' do
      transport.configure_client(target)
      expect(ENV.key?('MCOLLECTIVE_CERTNAME')).to be false
    end
  end

  describe '#provided_features' do
    it 'includes shell, powershell, and puppet-agent' do
      expect(transport.provided_features).to eq(%w[shell powershell puppet-agent])
    end
  end

  describe '#select_implementation' do
    before(:each) do
      transport.configure_client(target)
    end

    it 'selects the shell implementation for a Linux target' do
      stub_agents(target, %w[rpcutil shell], os_family: 'RedHat')
      transport.discover_agents([target])

      impl = transport.select_implementation(target, cross_platform_task)
      expect(impl['name']).to eq('crosstask.sh')
    end

    it 'selects the powershell implementation for a Windows target' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      transport.discover_agents([target])

      impl = transport.select_implementation(target, cross_platform_task)
      expect(impl['name']).to eq('crosstask.ps1')
    end

    it 'raises when a Linux target runs a Windows-only task' do
      stub_agents(target, %w[rpcutil shell], os_family: 'RedHat')
      transport.discover_agents([target])

      expect {
        transport.select_implementation(target, windows_only_task)
      }.to raise_error(Bolt::Error, /No suitable implementation/)
    end

    it 'raises when a Windows target runs a Linux-only task' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      transport.discover_agents([target])

      expect {
        transport.select_implementation(target, linux_only_task)
      }.to raise_error(Bolt::Error, /No suitable implementation/)
    end

    it 'gives a .ps1 implementation without an input method both on a Linux target' do
      stub_agents(target, %w[rpcutil shell], os_family: 'RedHat')
      transport.discover_agents([target])

      expect(transport.select_implementation(target, ps1_task)['input_method']).to eq('both')
    end

    it 'keeps the input method that the metadata of a .ps1 task sets on a Windows target' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      transport.discover_agents([target])
      stdin_task = Bolt::Task.new('mymod::pstask', { 'input_method' => 'stdin' }, ps1_task.files)

      expect(transport.select_implementation(target, stdin_task)['input_method']).to eq('stdin')
    end

    it 'gives an implementation that is not a .ps1 and has no input method both on a Windows target' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      transport.discover_agents([target])
      ruby_task = Bolt::Task.new('mymod::rubytask', {}, [{ 'name' => 'rubytask.rb', 'path' => '/path/to/rubytask.rb' }])

      expect(transport.select_implementation(target, ruby_task)['input_method']).to eq('both')
    end
  end

  describe '#batch_connected?' do
    include_context 'choria multi-target'

    it 'returns true when all targets respond to ping' do
      r1 = make_rpc_result(sender: target)
      r2 = make_rpc_result(sender: target2)
      allow(mock_rpc_client).to receive(:ping).and_return([r1, r2])

      expect(transport.batch_connected?([target, target2])).to be true
    end

    it 'returns true when a target answers the ping with statuscode 1' do
      r1 = make_rpc_result(sender: target)
      r2 = make_rpc_result(sender: target2, statuscode: 1,
                           statusmsg: 'You are not authorized to call this agent or action', data: {})
      allow(mock_rpc_client).to receive(:ping).and_return([r1, r2])

      expect(transport.batch_connected?([target, target2])).to be true
    end

    it 'returns false when some targets do not respond' do
      r1 = make_rpc_result(sender: target)
      allow(mock_rpc_client).to receive(:ping).and_return([r1])

      expect(transport.batch_connected?([target, target2])).to be false
    end

    it 'returns false on error' do
      allow(mock_rpc_client).to receive(:ping).and_raise(StandardError, 'NATS timeout')
      expect(transport.batch_connected?([target, target2])).to be false
    end

    it 're-raises Bolt::Error instead of returning false' do
      allow(mock_rpc_client).to receive(:ping).and_raise(
        Bolt::Error.new('Config problem', 'bolt/choria-config-failed')
      )
      expect { transport.batch_connected?([target, target2]) }.to raise_error(
        Bolt::Error, 'Config problem'
      )
    end

    it 'ignores responses from unexpected senders' do
      r1 = make_rpc_result(sender: target)
      r2 = make_rpc_result(sender: target2)
      rogue = make_rpc_result(sender: 'rogue.example.com')
      allow(mock_rpc_client).to receive(:ping).and_return([r1, r2, rogue])

      expect(transport.batch_connected?([target, target2])).to be true
    end

    it 'returns false when expected target is missing despite extra senders' do
      r1 = make_rpc_result(sender: target)
      rogue = make_rpc_result(sender: 'rogue.example.com')
      allow(mock_rpc_client).to receive(:ping).and_return([r1, rogue])

      expect(transport.batch_connected?([target, target2])).to be false
    end

    it 'does not disconnect the shared NATS connection' do
      allow(mock_rpc_client).to receive(:ping).and_return([])
      expect(mock_rpc_client).not_to receive(:disconnect)
      transport.batch_connected?([target])
    end

    it 'raises for a target without a host and sends no ping' do
      expect(mock_rpc_client).not_to receive(:ping)

      expect { transport.batch_connected?([hostless]) }.to raise_error(Bolt::ValidationError, 'Target hostless does not have a host')
    end
  end

  describe '#connected?' do
    it 'returns true when the target responds to ping' do
      allow(mock_rpc_client).to receive(:ping).and_return([make_rpc_result(sender: target)])

      expect(transport.connected?(target)).to be true
    end

    it 'returns false when the target does not respond' do
      allow(mock_rpc_client).to receive(:ping).and_return([])

      expect(transport.connected?(target)).to be false
    end
  end

  describe '#batches' do
    include_context 'choria multi-target'

    it 'groups all targets into one batch when they share the same collective' do
      batches = transport.batches([target, target2])
      expect(batches.length).to eq(1)
      expect(batches.first).to contain_exactly(target, target2)
    end

    it 'groups targets into separate batches by collective' do
      inventory.set_config(target, %w[choria collective], 'production')
      inventory.set_config(target2, %w[choria collective], 'staging')

      batches = transport.batches([target, target2])
      expect(batches.length).to eq(2)
      collectives = batches.map { |batch| batch.first.options['collective'] }.sort
      expect(collectives).to eq(%w[production staging])
    end

    it 'uses default collective for targets without explicit collective' do
      inventory.set_config(target, %w[choria collective], 'production')

      batches = transport.batches([target, target2])
      expect(batches.length).to eq(2)
      collectives = batches.map { |batch| batch.first.options['collective'] }
      expect(collectives).to contain_exactly(nil, 'production')
    end

    it 'gives a target without a host a batch of its own' do
      batches = transport.batches([target, hostless, target2])
      expect(batches).to contain_exactly([target, target2], [hostless])
    end

    it 'gives a target whose option is invalid a batch of its own, also when it comes first' do
      inventory.set_config(target2, %w[choria task-agent], 'bogus')

      expect(transport.batches([target, target2])).to contain_exactly([target], [target2])
      expect(transport.batches([target2, target])).to contain_exactly([target], [target2])
    end

    it 'returns the validation error of a target whose option is invalid as its result from Bolt::Executor#run_command, ' \
       'and runs the command on the other target' do
      inventory.set_config(target2, %w[choria task-agent], 'bogus')
      stub_agents(target, %w[rpcutil shell])
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'node1')
      executor = Bolt::Executor.new
      executor.transports['choria'] = Concurrent::Delay.new { transport }

      [[target, target2], [target2, target]].each do |targets|
        results = executor.run_command(targets, 'hostname')

        expect(results.map(&:target)).to contain_exactly(target, target2)
        expect(results.find(target.name).value).to include('stdout' => 'node1', 'exit_code' => 0)
        expect(results.find(target2.name).error_hash).to include(
          'kind' => 'bolt/validation-error', 'msg' => "task-agent must be one of bolt_tasks, shell, got 'bogus'"
        )
      end
    end

    it 'puts targets of 1 collective into separate batches when they differ in an option a batch reads from its first target' do
      values = { 'apply-timeout' => 10, 'broker-timeout' => 10, 'cleanup' => false, 'command-timeout' => 10, 'extensions' => ['py'],
                 'file-transfer-timeout' => 10, 'interpreters' => { '.rb' => '/usr/bin/ruby' }, 'message-data-size' => 10,
                 'puppet-environment' => 'staging', 'rpc-timeout' => 10, 'run-as' => 'deploy', 'run-as-command' => %w[sudo -nu],
                 'sudo-executable' => '/usr/local/bin/sudo', 'task-agent' => 'shell', 'task-timeout' => 10, 'tmpdir' => '/var/tmp',
                 'upload-batch-size' => 10 }

      values.each do |option, value|
        other = inventory.get_target("choria://#{option}.example.com")
        inventory.set_config(other, ['choria', option], value)

        expect(transport.batches([target, other])).to eq([[target], [other]]), option
      end
    end

    it 'keeps targets in 1 batch when they differ only in options that are read for each target' do
      inventory.set_config(target, %w[choria command-timeout], 10)
      inventory.set_config(target2, %w[choria command-timeout], 10)
      inventory.set_config(target, %w[choria host], 'a.example.com')
      inventory.set_config(target2, %w[choria host], 'b.example.com')

      expect(transport.batches([target, target2])).to eq([[target, target2]])
    end
  end

  describe 'with a Choria client config that cannot be loaded' do
    let(:config_error) do
      { 'kind' => 'bolt/choria-config-not-found', 'msg' => 'Choria config file not found or not readable: /missing/client.conf' }
    end

    before(:each) do
      inventory.set_config(target, %w[choria config-file], '/missing/client.conf')
      inventory.set_config(target2, %w[choria config-file], '/missing/client.conf')
    end

    it 'gives every target of a command the config error as its result and a node_result' do
      events = []

      results = transport.batch_command([target, target2], 'hostname', {}) { |event| events << event }

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include(config_error))
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'returns the config error of every target from Bolt::Executor#run_command instead of raising it' do
      executor = Bolt::Executor.new
      executor.transports['choria'] = Concurrent::Delay.new { transport }

      results = executor.run_command([target, target2], 'hostname')

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include(config_error))
    end

    it 'returns the config error of every target from Bolt::Executor#run_command when the config names a plugin that the gem does not contain' do
      inventory.set_config(target, %w[choria config-file], @choria_config_file.path)
      inventory.set_config(target2, %w[choria config-file], @choria_config_file.path)
      load_error = 'cannot load such file -- mcollective/connector/activemq.rb'
      allow(MCollective::Config.instance).to receive(:loadconfig).and_raise(LoadError, load_error)
      executor = Bolt::Executor.new
      executor.transports['choria'] = Concurrent::Delay.new { transport }

      results = executor.run_command([target, target2], 'hostname')

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(
        include('kind' => 'bolt/choria-config-failed', 'msg' => "Choria client configuration failed: LoadError: #{load_error}")
      )
    end

    it 'gives a target without a host a batch of its own, apart from the 1 batch of the other targets' do
      expect(transport.batches([target, hostless, target2])).to contain_exactly([target, target2], [hostless])
    end
  end

  describe '#batch_task' do
    include_context 'choria task file stubs'

    describe 'single target' do
      context 'default agent routing' do
        it 'defaults to bolt_tasks when bolt_tasks agent is present' do
          stub_agents(target, %w[rpcutil bolt_tasks shell])

          expect(transport).to receive(:run_task_via_bolt_tasks).and_return(
            [Bolt::Result.for_task(target, '{"result":"ok"}', '', 0, task_name, [])]
          )
          expect(transport).not_to receive(:run_task_via_shell)

          transport.batch_task([target], task, {})
        end

        it 'returns error when bolt_tasks not available' do
          stub_agents(target, %w[rpcutil shell])

          expect(transport).not_to receive(:run_task_via_bolt_tasks)
          expect(transport).not_to receive(:run_task_via_shell)

          result = transport.batch_task([target], task, {}).first
          expect(result.ok?).to be false
          expect(result.error_hash['msg']).to match(/bolt_tasks.*not available/)
        end

        it 'returns error when neither agent is available' do
          stub_agents(target, %w[rpcutil])

          result = transport.batch_task([target], task, {}).first
          expect(result.ok?).to be false
          expect(result.error_hash['msg']).to match(/bolt_tasks.*not available/)
        end

        it 'starts a .ps1 task without an input method with the powershell input method on a Windows target' do
          stub_agents(target, %w[rpcutil bolt_tasks], os_family: 'windows')
          allow(Digest::SHA256).to receive(:file).with('/path/to/pstask.ps1').and_return(instance_double(Digest::SHA256, hexdigest: 'abc123'))
          allow(File).to receive(:size).with('/path/to/pstask.ps1').and_return(8)
          requests = stub_bolt_tasks_job

          transport.batch_task([target], ps1_task, {})

          expect(requests.find { |request| request[:action] == :run_no_wait }).to include(input_method: 'powershell')
        end
      end

      context 'with forced task-agent' do
        it 'uses only bolt_tasks when forced' do
          stub_agents(target, %w[rpcutil bolt_tasks shell])
          inventory.set_config(target, %w[choria task-agent], 'bolt_tasks')

          expect(transport).to receive(:run_task_via_bolt_tasks).and_return(
            [Bolt::Result.for_task(target, '{}', '', 0, task_name, [])]
          )
          expect(transport).not_to receive(:run_task_via_shell)

          transport.batch_task([target], task, {})
        end

        it 'uses only shell when forced' do
          stub_agents(target, %w[rpcutil bolt_tasks shell])
          inventory.set_config(target, %w[choria task-agent], 'shell')

          expect(transport).not_to receive(:run_task_via_bolt_tasks)
          expect(transport).to receive(:run_task_via_shell).and_return(
            [Bolt::Result.for_task(target, '{}', '', 0, task_name, [])]
          )

          transport.batch_task([target], task, {})
        end

        it 'passes a powershell input_method task its arguments as named parameters via the shell agent' do
          stub_agents(target, %w[rpcutil shell], os_family: 'windows')
          inventory.set_config(target, %w[choria task-agent], 'shell')
          powershell_task = Bolt::Task.new('mymod::wintask', { 'input_method' => 'powershell' },
                                           [{ 'name' => 'wintask.ps1', 'path' => '/path/to/wintask.ps1' }])
          allow(File).to receive(:binread).with('/path/to/wintask.ps1').and_return('param($name) Write-Output $name')
          run_commands = []
          allow(mock_rpc_client).to receive(:run) do |args|
            run_commands << args[:command]
            [make_shell_run_result(target)]
          end
          allow(mock_rpc_client).to receive_messages(
            start: [make_shell_start_result(target, handle: 'h1')],
            list: [make_shell_list_result(target, 'h1')],
            statuses: [make_shell_statuses_result(target, 'h1', stdout: '{"result":"ok"}')]
          )

          result = transport.batch_task([target], powershell_task, { 'name' => 'value' }).first

          run_file = uploaded_files(run_commands)['C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1']
          expect(result.value).to eq('result' => 'ok')
          expect(run_file).to include('& "C:\Windows\Temp\bolt-choria-test-uuid\wintask.ps1" @taskArgs')
          expect(JSON.parse(Base64.decode64(run_file[/FromBase64String\('([^']*)'\)/, 1]))).to eq('name' => 'value')
        end

        it 'passes a .ps1 task without an input method its arguments as named parameters on a Windows target via the shell agent' do
          stub_agents(target, %w[rpcutil shell], os_family: 'windows')
          inventory.set_config(target, %w[choria task-agent], 'shell')
          allow(File).to receive(:binread).with('/path/to/pstask.ps1').and_return('param($name) Write-Output $name')
          run_commands = []
          allow(mock_rpc_client).to receive(:run) do |args|
            run_commands << args[:command]
            [make_shell_run_result(target)]
          end
          allow(mock_rpc_client).to receive_messages(
            start: [make_shell_start_result(target, handle: 'h1')],
            list: [make_shell_list_result(target, 'h1')],
            statuses: [make_shell_statuses_result(target, 'h1', stdout: '{"result":"ok"}')]
          )

          transport.batch_task([target], ps1_task, { 'name' => 'value' })

          expect(uploaded_files(run_commands)['C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1'])
            .to include('& "C:\Windows\Temp\bolt-choria-test-uuid\pstask.ps1" @taskArgs')
        end

        it 'returns error when forced agent is not available on target' do
          stub_agents(target, %w[rpcutil bolt_tasks])
          inventory.set_config(target, %w[choria task-agent], 'shell')

          result = transport.batch_task([target], task, {}).first
          expect(result.ok?).to be false
          expect(result.error_hash['msg']).to match(/shell.*not available/)
        end

        it 'reports an invalid forced agent value as the result of the target' do
          stub_agents(target, %w[rpcutil bolt_tasks shell invalid_agent])
          inventory.set_config(target, %w[choria task-agent], 'invalid_agent')

          result = transport.batch_task([target], task, {}).first

          expect(result.error_hash).to include('kind' => 'bolt/validation-error', 'msg' => /task-agent must be/)
        end
      end
    end

    describe 'multi-target' do
      include_context 'choria multi-target'

      it 'downloads and runs task on multiple targets via bolt_tasks' do
        stub_agents([target, target2], %w[rpcutil bolt_tasks])

        allow(mock_rpc_client).to receive_messages(
          download: [make_download_result(target), make_download_result(target2)],
          run_no_wait: [make_task_run_result(target), make_task_run_result(target2)],
          task_status: [make_task_status_result(target), make_task_status_result(target2)]
        )

        expect(transport).to receive(:run_task_via_bolt_tasks).and_call_original
        expect(transport).not_to receive(:run_task_via_shell)

        events = []
        callback = proc { |event| events << event }

        results = transport.batch_task([target, target2], task, {}, {}, [], &callback)
        expect(results.length).to eq(2)
        results.each { |result| expect(result.value).to eq('result' => 'ok') }

        started_targets = events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }
        finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
        expect(started_targets).to contain_exactly(target, target2)
        expect(finished_targets).to contain_exactly(target, target2)
      end

      it 'handles partial failure: one target has no agents' do
        # Only node1 responds to discovery and node2 is unreachable
        stub_agents(target, %w[rpcutil bolt_tasks])

        allow(mock_rpc_client).to receive_messages(
          download: [make_download_result(target)],
          run_no_wait: [make_task_run_result(target)],
          task_status: [make_task_status_result(target)]
        )

        results = transport.batch_task([target, target2], task, {})
        expect(results.length).to eq(2)

        ok_results = results.select(&:ok?)
        error_results = results.reject(&:ok?)
        expect(ok_results.length).to eq(1)
        expect(ok_results.first.target).to eq(target)
        expect(error_results.length).to eq(1)
        expect(error_results.first.target).to eq(target2)
        expect(error_results.first.error_hash).to include(
          'msg' => 'No response from choria://node2.example.com for rpcutil.agent_inventory',
          'kind' => 'bolt/choria-no-response'
        )
      end

      it 'uses shell agent for all targets when task-agent is shell' do
        inventory.set_config(target, %w[choria task-agent], 'shell')
        inventory.set_config(target2, %w[choria task-agent], 'shell')
        stub_agents([target, target2], %w[rpcutil shell])

        allow(mock_rpc_client).to receive_messages(
          run: [make_shell_run_result(target), make_shell_run_result(target2)],
          start: [make_shell_start_result(target, handle: 'h1'), make_shell_start_result(target2, handle: 'h2')],
          list: [make_shell_list_result(target, 'h1'), make_shell_list_result(target2, 'h2')],
          statuses: [
            make_shell_statuses_result(target, 'h1', stdout: '{"result":"ok"}'),
            make_shell_statuses_result(target2, 'h2', stdout: '{"result":"ok"}')
          ]
        )

        expect(transport).to receive(:run_task_via_shell).and_call_original
        expect(transport).not_to receive(:run_task_via_bolt_tasks)

        events = []
        callback = proc { |event| events << event }
        results = transport.batch_task([target, target2], task, {}, {}, [], &callback)

        expect(results.length).to eq(2)
        results.each { |result| expect(result.value).to eq('result' => 'ok') }

        started_targets = events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }
        finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
        expect(started_targets).to contain_exactly(target, target2)
        expect(finished_targets).to contain_exactly(target, target2)
      end

      it 'fails only the target without a matching implementation and runs the task on the others via bolt_tasks' do
        stub_agents(target, %w[rpcutil bolt_tasks])
        stub_agents(target2, %w[rpcutil bolt_tasks], os_family: 'windows')
        allow(mock_rpc_client).to receive_messages(download: [make_download_result(target)],
                                                   run_no_wait: [make_task_run_result(target)],
                                                   task_status: [make_task_status_result(target)])
        events = []
        callback = proc { |event| events << event }

        results = transport.batch_task([target2, target], shell_only_task, {}, {}, [], &callback)

        expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
        expect(results.find { |result| result.target == target2 }.error_hash).to include(no_implementation_for_target2)
        finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
        expect(finished_targets).to contain_exactly(target, target2)
      end

      it 'fails only the target without a matching implementation and runs the task on the others via the shell agent' do
        inventory.set_config(target, %w[choria task-agent], 'shell')
        inventory.set_config(target2, %w[choria task-agent], 'shell')
        stub_agents(target, %w[rpcutil shell])
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
        allow(mock_rpc_client).to receive_messages(
          run: [make_shell_run_result(target)],
          start: [make_shell_start_result(target, handle: 'h1')],
          list: [make_shell_list_result(target, 'h1')],
          statuses: [make_shell_statuses_result(target, 'h1', stdout: '{"result":"ok"}')]
        )

        events = []
        callback = proc { |event| events << event }

        results = transport.batch_task([target2, target], shell_only_task, {}, {}, [], &callback)

        expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
        expect(results.find { |result| result.target == target2 }.error_hash).to include(no_implementation_for_target2)
        finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
        expect(finished_targets).to contain_exactly(target, target2)
      end

      %w[bolt_tasks shell].each do |agent|
        it 'fails only the Windows target when it does not accept the extension of the task file, with the refusal of the PowerShell shell, ' \
           "and runs the task on the other via the #{agent} agent" do
          [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria task-agent], agent) }
          stub_agents(target, ['rpcutil', agent])
          stub_agents(target2, ['rpcutil', agent], os_family: 'windows')
          requests = stub_bolt_tasks_job
          runs = record_shell_runs
          record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2')
          stub_shell_list({ target => { handle: 'h1' } })
          stub_shell_status({ target => { handle: 'h1', stdout: '{"result":"ok"}' } })

          results = transport.batch_task([target2, target], task, {})

          expect(results.find { |result| result.target == target2 }.error_hash).to include(
            'kind' => 'puppetlabs.tasks/task_file_error', 'issue_code' => 'FILETYPE_ERROR',
            'msg' => "File extension .sh is not enabled, to run it please add to 'choria: extensions'"
          )
          expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
          expect((requests.map { |request| request[:identities] } + runs.map(&:last)).uniq).to eq([['node1.example.com']])
        end
      end

      it 'fails every target and runs nothing via bolt_tasks when none has a matching implementation' do
        stub_agents([target, target2], %w[rpcutil bolt_tasks], os_family: 'windows')
        expect(mock_rpc_client).not_to receive(:download)
        expect(mock_rpc_client).not_to receive(:run_no_wait)

        results = transport.batch_task([target, target2], shell_only_task, {})

        expect(results.map(&:target)).to contain_exactly(target, target2)
        expect(results.map { |result| result.error_hash['kind'] }).to eq(['bolt/no-implementation'] * 2)
      end

      it 'fails every target and runs nothing via the shell agent when none has a matching implementation' do
        inventory.set_config(target, %w[choria task-agent], 'shell')
        inventory.set_config(target2, %w[choria task-agent], 'shell')
        stub_agents([target, target2], %w[rpcutil shell], os_family: 'windows')
        expect(mock_rpc_client).not_to receive(:run)
        expect(mock_rpc_client).not_to receive(:start)

        results = transport.batch_task([target, target2], shell_only_task, {})

        expect(results.map(&:target)).to contain_exactly(target, target2)
        expect(results.map { |result| result.error_hash['kind'] }).to eq(['bolt/no-implementation'] * 2)
      end
    end
  end

  describe '#run_task' do
    include_context 'choria task file stubs'

    it 'runs the task on the target and returns its result' do
      stub_agents(target, %w[rpcutil bolt_tasks])
      allow(mock_rpc_client).to receive_messages(download: [make_download_result(target)],
                                                 run_no_wait: [make_task_run_result(target)],
                                                 task_status: [make_task_status_result(target)])

      result = transport.run_task(target, task, {})

      expect(result.target).to eq(target)
      expect(result.value).to eq('result' => 'ok')
      expect([result.action, result.object]).to eq(['task', task_name])
    end

    it 'raises when no implementation of the task suits the target, and runs nothing' do
      stub_agents(target, %w[rpcutil bolt_tasks], os_family: 'windows')
      expect(mock_rpc_client).not_to receive(:download)
      expect(mock_rpc_client).not_to receive(:run_no_wait)

      expect { transport.run_task(target, shell_only_task, {}) }
        .to raise_error(Bolt::NoImplementationError, 'No suitable implementation of mymod::mytask for choria://node1.example.com')
    end

    it 'returns the result of a task that printed an error of a kind the transport raises for' do
      stub_agents(target, %w[rpcutil bolt_tasks])
      %w[bolt/no-implementation puppetlabs.tasks/task_file_error].each do |kind|
        task_error = { 'kind' => kind, 'msg' => 'printed by the task', 'details' => {} }
        allow(mock_rpc_client).to receive_messages(
          download: [make_download_result(target)], run_no_wait: [make_task_run_result(target)],
          task_status: [make_task_status_result(target, exitcode: 1, stdout: { '_error' => task_error }.to_json)]
        )

        expect(transport.run_task(target, task, {}).error_hash).to eq(task_error)
      end
    end

    it 'returns the error of a target without the task agent as its result' do
      stub_agents(target, %w[rpcutil shell])

      result = transport.run_task(target, task, {})

      expect(result.error_hash).to include('kind' => 'bolt/choria-agent-not-available')
    end

    it 'raises when the node cannot make the tmpdir for a task the shell agent runs' do
      stub_agents(target, %w[rpcutil shell])
      inventory.set_config(target, %w[choria task-agent], 'shell')
      stub_shell_run(stderr: 'no space', exitcode: 1)
      expect(mock_rpc_client).not_to receive(:start)

      expect { transport.run_task(target, task, {}) }
        .to raise_error(Bolt::Node::FileError, 'Could not make tmpdir /tmp/bolt-choria-test-uuid: no space')
    end

    it 'runs a remote task for the remote transport, with the remote target in its input' do
      stub_agents(target, %w[rpcutil bolt_tasks])
      remote_task = Bolt::Task.new(task_name, { 'input_method' => 'both', 'remote' => true },
                                   [{ 'name' => 'mytask.sh', 'path' => task_executable }])
      device = Bolt::Target.from_hash({ 'uri' => 'device.example.com',
                                        'config' => { 'transport' => 'remote', 'remote' => { 'run-on' => target.name } } }, inventory)
      task_input = nil
      allow(mock_rpc_client).to receive(:run_no_wait) do |args|
        task_input = JSON.parse(args[:input])
        [make_task_run_result(target)]
      end
      allow(mock_rpc_client).to receive_messages(download: [make_download_result(target)],
                                                 task_status: [make_task_status_result(target)])
      executor = Bolt::Executor.new
      executor.transports['choria'] = Concurrent::Delay.new { transport }

      result = executor.transports['remote'].value.run_task(device, remote_task, { 'message' => 'hello' })

      expect(result.target).to eq(device)
      expect(result.value).to eq('result' => 'ok')
      expect(task_input).to include('message' => 'hello')
      expect(task_input['_target']).to include('name' => 'device.example.com')
    end
  end

  describe '#batch_task_with' do
    include_context 'choria multi-target'
    include_context 'choria task file stubs'

    it 'downloads the task to both targets in 1 request, starts it on each with its own arguments, and polls after both starts' do
      stub_agents([target, target2], %w[rpcutil bolt_tasks])
      requests = stub_bolt_tasks_job
      target_mapping = { target => { 'param' => 'value1' }, target2 => { 'param' => 'value2' } }
      events = []
      callback = proc { |event| events << event }

      results = transport.batch_task_with([target, target2], task, target_mapping, {}, [], &callback)

      expect(requests.map { |request| [request[:action], request[:identities]] })
        .to eq([[:download, %w[node1.example.com node2.example.com]],
                [:run_no_wait, ['node1.example.com']], [:run_no_wait, ['node2.example.com']],
                [:task_status, ['node1.example.com']], [:task_status, ['node2.example.com']]])
      expect(requests.filter_map { |request| JSON.parse(request[:input]) if request[:action] == :run_no_wait })
        .to eq([{ 'param' => 'value1' }, { 'param' => 'value2' }])
      expect(results.map(&:value)).to eq([{ 'result' => 'ok' }] * 2)
      started_targets = events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }
      finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
      expect(started_targets).to contain_exactly(target, target2)
      expect(finished_targets).to contain_exactly(target, target2)
    end

    it 'starts the task in 1 request to both targets when they were given equal arguments in separate objects' do
      stub_agents([target, target2], %w[rpcutil bolt_tasks])
      requests = stub_bolt_tasks_job
      target_mapping = { target => { 'param' => 'same' }, target2 => { 'param' => 'same' } }

      transport.batch_task_with([target, target2], task, target_mapping, {}, [])

      expect(requests.filter_map { |request| request[:identities] if request[:action] == :run_no_wait })
        .to eq([%w[node1.example.com node2.example.com]])
    end

    it 'starts the task separately on targets whose Sensitive arguments differ, each with its own unwrapped value' do
      stub_agents([target, target2], %w[rpcutil bolt_tasks])
      requests = stub_bolt_tasks_job
      target_mapping = { target => { 'password' => make_sensitive('first') }, target2 => { 'password' => make_sensitive('second') } }

      transport.batch_task_with([target, target2], task, target_mapping, {}, [])

      expect(requests.filter_map { |request| [request[:identities], JSON.parse(request[:input])] if request[:action] == :run_no_wait })
        .to eq([[['node1.example.com'], { 'password' => 'first' }], [['node2.example.com'], { 'password' => 'second' }]])
    end

    it 'reports a target that did not answer discovery once, without discovering it again' do
      stub_agents([target], %w[rpcutil bolt_tasks])
      allow(mock_rpc_client).to receive_messages(download: [make_download_result(target)],
                                                 run_no_wait: [make_task_run_result(target)],
                                                 task_status: [make_task_status_result(target)])
      expect(mock_rpc_client).to receive(:agent_inventory).once.and_return(@stub_inventory_results)
      target_mapping = { target => { 'param' => 'value1' }, target2 => { 'param' => 'value2' } }

      results = transport.batch_task_with([target, target2], task, target_mapping, {}, [])

      expect(results.length).to eq(2)
      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      expect(results.find { |result| result.target == target2 }.error_hash['msg'])
        .to eq('No response from choria://node2.example.com for rpcutil.agent_inventory')
    end

    it 'reports why discovery failed for every target when the client cannot make the discovery call' do
      allow(MCollective::RPC::Client).to receive(:new).and_raise(StandardError, 'The Choria client cannot be run as root')

      results = transport.batch_task_with([target, target2], task, { target => {}, target2 => {} }, {}, [])

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include('kind' => 'bolt/choria-rpc-failed', 'msg' => /The Choria client cannot be run as root/))
    end

    it 'reports every target as not discovered when none answered, without running the task' do
      allow(mock_rpc_client).to receive_messages(agent_inventory: [], get_fact: [])
      expect(mock_rpc_client).not_to receive(:download)
      expect(mock_rpc_client).not_to receive(:run_no_wait)
      events = []
      callback = proc { |event| events << event }

      results = transport.batch_task_with([target, target2], task, { target => {}, target2 => {} }, {}, [], &callback)

      expect(results.map { |result| result.error_hash['kind'] }).to eq(['bolt/choria-no-response'] * 2)
      expect(results.map(&:action).uniq).to eq(['task'])
      expect(events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }).to contain_exactly(target, target2)
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'runs the task on the other targets when the first has no matching implementation' do
      stub_agents(target, %w[rpcutil bolt_tasks])
      stub_agents(target2, %w[rpcutil bolt_tasks], os_family: 'windows')
      allow(mock_rpc_client).to receive_messages(download: [make_download_result(target)],
                                                 run_no_wait: [make_task_run_result(target)],
                                                 task_status: [make_task_status_result(target)])

      results = transport.batch_task_with([target2, target], shell_only_task, { target => {}, target2 => {} }, {}, [])

      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      expect(results.find { |result| result.target == target2 }.error_hash).to include(no_implementation_for_target2)
    end

    it 'keeps the result of a target that ran before one without a matching implementation' do
      stub_agents(target, %w[rpcutil bolt_tasks])
      stub_agents(target2, %w[rpcutil bolt_tasks], os_family: 'windows')
      allow(mock_rpc_client).to receive_messages(download: [make_download_result(target)],
                                                 run_no_wait: [make_task_run_result(target)],
                                                 task_status: [make_task_status_result(target)])

      results = transport.batch_task_with([target, target2], shell_only_task, { target => {}, target2 => {} }, {}, [])

      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      expect(results.find { |result| result.target == target2 }.error_hash).to include(no_implementation_for_target2)
    end
  end

  describe 'the apply helper tasks' do
    let(:applicator) { Bolt::Applicator.new(inventory, nil, nil, nil, nil, nil, nil, 2, {}) }
    let(:catalog_task) { applicator.catalog_apply_task }
    let(:helper_path) { catalog_task.files.first['path'] }
    let(:helper_arguments) { { 'catalog' => { 'name' => 'node1' }, 'plugins' => Base64.encode64('tarball') } }

    before(:each) do
      allow(File).to receive(:binread).and_call_original
      allow(File).to receive(:binread).with(helper_path).and_return('helper')
    end

    it "take the apply route through batch_task whatever task-agent says, and a module's task of the same name does not" do
      stub_agents(target, %w[rpcutil openbolt_apply])
      inventory.set_config(target, %w[choria task-agent], 'shell')
      stub_apply_job(target => { stdout: '{"status":"ok"}' })

      values = [catalog_task, applicator.custom_facts_task, applicator.query_resources_task].map do |task|
        transport.batch_task([target], task, helper_arguments).first.value
      end
      module_task = make_apply_helper_task('apply_helpers::apply_catalog', '/modules/apply_helpers/tasks/apply_catalog.rb')
      other = transport.batch_task([target], module_task, helper_arguments).first

      expect(values).to eq([{ 'status' => 'ok' }] * 3)
      expect(other.error_hash['msg']).to eq("The 'shell' agent is not available on choria://node1.example.com.")
    end

    it 'take the apply route when their path reaches the helper script through a symlink', unless: Bolt::Util.windows? do
      stub_agents(target, %w[rpcutil openbolt_apply])
      stub_apply_job(target => { stdout: '{"status":"ok"}' })

      Dir.mktmpdir do |dir|
        File.symlink(File.dirname(helper_path), File.join(dir, 'libexec'))
        linked_task = make_apply_helper_task('apply_helpers::apply_catalog', File.join(dir, 'libexec', 'apply_catalog.rb'))

        expect(transport.batch_task([target], linked_task, helper_arguments).first.value).to eq('status' => 'ok')
      end
    end

    it "take the apply route through batch_task_with as 1 job with each target's own arguments" do
      stub_agents([target, target2], %w[rpcutil openbolt_apply])
      requests = stub_apply_job(target => { stdout: '{}' }, target2 => { stdout: '{}' })
      mapping = { target => helper_arguments, target2 => helper_arguments.merge('catalog' => { 'name' => 'node2' }) }

      transport.batch_task_with([target, target2], catalog_task, mapping)

      expect(requests.select { |request| request[:action] == :run }.map { |request| request[:identities] })
        .to eq([%w[node1.example.com node2.example.com]])
      sent = requests.select { |request| request[:action] == :put && request[:name] == 'arguments' }
                     .map { |request| [JSON.parse(Base64.strict_decode64(request[:data]))['catalog'], request[:identities]] }
      expect(sent).to eq([[{ 'name' => 'node1' }, ['node1.example.com']], [{ 'name' => 'node2' }, ['node2.example.com']]])
    end

    it 'take the apply route through run_task as the remote transport calls it for a target proxied through Choria' do
      stub_agents(target, %w[rpcutil openbolt_apply])
      stub_apply_job(target => { stdout: '{"status":"ok"}' })
      proxied_target = inventory.get_target('remote://device.example.com')
      arguments = helper_arguments.merge('_target' => proxied_target.to_h.compact)

      expect(transport.run_task(target, catalog_task.remote_instance, arguments).value).to eq('status' => 'ok')
    end
  end
end
