# frozen_string_literal: true

require 'spec_helper'
require 'bolt_spec/choria'
require 'bolt_spec/sensitive'

describe 'Bolt::Transport::Choria bolt_tasks' do
  include_context 'choria transport'
  include_context 'choria task'
  include BoltSpec::Sensitive

  # The error the agent adds to the stdout of a task that exits 1 without an error of its own
  let(:agent_error) { { 'kind' => 'choria.tasks/task-error', 'msg' => 'The task errored with a code 1', 'details' => { 'exitcode' => 1 } } }
  # Ends each error and warning about what the bolt_tasks route cannot do
  let(:hint) { 'Set task-agent to shell, or pass --choria-task-agent shell, to run the task through the shell agent.' }

  # A Linux target and a Windows target, which run the 2 implementations of cross_platform_task, and both the 1 file of ruby_task
  shared_context 'a Linux and a Windows target for cross_platform_task' do
    let(:ruby_task) { Bolt::Task.new(task_name, { 'input_method' => 'both' }, [{ 'name' => 'mytask.rb', 'path' => '/path/to/mytask.rb' }]) }

    before(:each) do
      stub_agents(target, %w[rpcutil bolt_tasks])
      stub_agents(target2, %w[rpcutil bolt_tasks], os_family: 'windows')
      %w[/path/to/crosstask.sh /path/to/crosstask.ps1 /path/to/mytask.rb].each do |path|
        allow(Digest::SHA256).to receive(:file).with(path).and_return(instance_double(Digest::SHA256, hexdigest: 'abc123'))
        allow(File).to receive(:size).with(path).and_return(8)
      end
    end
  end

  describe '#unwrap_bolt_tasks_stdout' do
    before(:each) do
      transport.configure_client(target)
    end

    it 'passes through JSON hash stdout unchanged' do
      raw = '{"_output":"hello world"}'
      expect(transport.unwrap_bolt_tasks_stdout(raw)).to eq(raw)
    end

    it 'passes through non-JSON content unchanged' do
      expect(transport.unwrap_bolt_tasks_stdout('plain text')).to eq('plain text')
    end

    it 'unwraps double-encoded wrapper error' do
      inner = '{"_error":{"kind":"choria.tasks/wrapper-error","msg":"wrapper failed"}}'
      double_encoded = inner.to_json
      expect(transport.unwrap_bolt_tasks_stdout(double_encoded)).to eq(inner)
    end

    it 'returns nil unchanged' do
      expect(transport.unwrap_bolt_tasks_stdout(nil)).to be_nil
    end

    it 'returns empty string unchanged' do
      expect(transport.unwrap_bolt_tasks_stdout('')).to eq('')
    end

    it 'returns integer unchanged' do
      expect(transport.unwrap_bolt_tasks_stdout(42)).to eq(42)
    end

    context 'with the error the agent adds to a task that exits non-zero' do
      it 'returns the text the task printed' do
        raw = { '_output' => "task failed\n", '_error' => agent_error }.to_json
        expect(transport.unwrap_bolt_tasks_stdout(raw)).to eq("task failed\n")
      end

      it 'returns the JSON object the task printed' do
        raw = { 'status' => 'broken', '_output' => 'details', '_error' => agent_error }.to_json
        expect(JSON.parse(transport.unwrap_bolt_tasks_stdout(raw))).to eq('status' => 'broken', '_output' => 'details')
      end

      it 'returns an _output that is not text as JSON' do
        raw = { '_output' => 5, '_error' => agent_error }.to_json
        expect(transport.unwrap_bolt_tasks_stdout(raw)).to eq('{"_output":5}')
      end
    end

    it 'passes through an error the task itself printed' do
      raw = '{"_output":"task failed","_error":{"kind":"mytask/failed","msg":"no"}}'
      expect(transport.unwrap_bolt_tasks_stdout(raw)).to eq(raw)
    end

    it 'passes through an _error that is not a hash' do
      raw = '{"_error":"choria.tasks/task-error"}'
      expect(transport.unwrap_bolt_tasks_stdout(raw)).to eq(raw)
    end
  end

  describe '#task_file_spec' do
    let(:file_content) { '#!/bin/bash' }
    let(:file_path) { '/path/to/file' }
    let(:expected_sha256) { Digest::SHA256.hexdigest(file_content) }
    let(:expected_size) { file_content.bytesize }

    before(:each) do
      transport.configure_client(target)
      mock_digest = instance_double(Digest::SHA256, hexdigest: expected_sha256)
      allow(Digest::SHA256).to receive(:file).and_call_original
      allow(Digest::SHA256).to receive(:file).with(file_path).and_return(mock_digest)
      allow(File).to receive(:size).and_call_original
      allow(File).to receive(:size).with(file_path).and_return(expected_size)
    end

    def expect_file_spec(spec, filename:, uri_path:, environment: 'production')
      expect(spec['filename']).to eq(filename)
      expect(spec['uri']['path']).to eq(uri_path)
      expect(spec['uri']['params']).to eq({ 'environment' => environment })
      expect(spec['sha256']).to eq(expected_sha256)
      expect(spec['size_bytes']).to eq(expected_size)
    end

    it 'builds a file spec for a simple task file' do
      spec = transport.task_file_spec(
        { 'name' => 'mytask.sh', 'path' => file_path },
        'mymod', 'production'
      )

      expect_file_spec(spec,
                       filename: 'mytask.sh',
                       uri_path: '/puppet/v3/file_content/tasks/mymod/mytask.sh')
    end

    it 'uses the modules mount for files/ directory dependencies' do
      spec = transport.task_file_spec(
        { 'name' => 'ruby_task_support/files/task_support.rb', 'path' => file_path },
        'mymod', 'production'
      )

      expect_file_spec(spec,
                       filename: 'ruby_task_support/files/task_support.rb',
                       uri_path: '/puppet/v3/file_content/modules/ruby_task_support/task_support.rb')
    end

    it 'uses the plugins mount, which has no module name, for lib/ directory dependencies' do
      spec = transport.task_file_spec(
        { 'name' => 'mymod/lib/puppet/util/support.rb', 'path' => file_path },
        'mymod', 'production'
      )

      expect_file_spec(spec,
                       filename: 'mymod/lib/puppet/util/support.rb',
                       uri_path: '/puppet/v3/file_content/plugins/puppet/util/support.rb')
    end

    it 'uses the scripts mount for scripts/ directory dependencies' do
      spec = transport.task_file_spec(
        { 'name' => 'mymod/scripts/helpers/setup.sh', 'path' => file_path },
        'othermod', 'production'
      )

      expect_file_spec(spec,
                       filename: 'mymod/scripts/helpers/setup.sh',
                       uri_path: '/puppet/v3/file_content/scripts/mymod/helpers/setup.sh')
    end

    it 'uses the tasks mount for other subdirectories' do
      spec = transport.task_file_spec(
        { 'name' => 'mymod/tasks/thing.sh', 'path' => file_path },
        'mymod', 'production'
      )

      expect_file_spec(spec,
                       filename: 'mymod/tasks/thing.sh',
                       uri_path: '/puppet/v3/file_content/tasks/mymod/thing.sh')
    end

    it 'uses a custom environment in the URI params' do
      spec = transport.task_file_spec(
        { 'name' => 'mytask.sh', 'path' => file_path },
        'mymod', 'staging'
      )

      expect_file_spec(spec,
                       filename: 'mytask.sh',
                       uri_path: '/puppet/v3/file_content/tasks/mymod/mytask.sh',
                       environment: 'staging')
    end
  end

  describe '#run_task_via_bolt_tasks' do
    include_context 'choria task file stubs'
    include_context 'a Linux and a Windows target for cross_platform_task'

    it 'downloads and starts the task once per implementation and asks for both task ids in the same rounds' do
      rounds = 0
      allow(transport).to receive(:sleep) { rounds += 1 }
      polled = []
      requests = stub_bolt_tasks_job do |request, identities|
        polled << [rounds, request[:task_id], identities]
        identities.map { |identity| make_task_status_result(identity, completed: rounds >= 2) }
      end

      results = transport.batch_task([target, target2], cross_platform_task, {})

      expect(requests.filter_map { |request| [request[:action], request[:identities]] unless request[:action] == :task_status })
        .to eq([[:download, ['node1.example.com']], [:run_no_wait, ['node1.example.com']],
                [:download, ['node2.example.com']], [:run_no_wait, ['node2.example.com']]])
      expect(polled).to eq([[1, 'task-1', ['node1.example.com']], [1, 'task-2', ['node2.example.com']],
                            [2, 'task-1', ['node1.example.com']], [2, 'task-2', ['node2.example.com']]])
      expect(results.to_h { |result| [result.target.host, result.value] })
        .to eq('node1.example.com' => { 'result' => 'ok' }, 'node2.example.com' => { 'result' => 'ok' })
    end

    it 'sends no request and gives every target the error when a file of a later implementation has a refused name' do
      traversal = 'mymod/files/../secret'
      task = Bolt::Task.new(
        'mymod::crosstask',
        { 'input_method' => 'both', 'implementations' => [
          { 'name' => 'crosstask.sh', 'requirements' => ['shell'] },
          { 'name' => 'crosstask.ps1', 'requirements' => ['powershell'], 'files' => [traversal] }
        ] },
        cross_platform_task.files + [{ 'name' => traversal, 'path' => '/path/to/secret' }]
      )
      expect(mock_rpc_client).not_to receive(:download)
      expect(mock_rpc_client).not_to receive(:run_no_wait)

      results = transport.batch_task([target, target2], task, {})

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include('kind' => 'bolt/path-traversal'))
    end

    it 'gives the targets of an implementation that has an interpreters entry the error before the first request, and runs the others' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria interpreters], { '.ps1' => 'pwsh' }) }
      requests = stub_bolt_tasks_job
      requests_before_result = {}

      results = transport.batch_task([target, target2], cross_platform_task, {}) do |event|
        requests_before_result[event[:result].target] = requests.length if event[:type] == :node_result
      end

      expect(results.find { |result| result.target == target2 }.error_hash).to include(
        'kind' => 'bolt/choria-unsupported-task',
        'msg' => "The interpreters option has an entry for .ps1 files, which the bolt_tasks agent cannot apply to task mymod::crosstask. #{hint}"
      )
      expect(requests_before_result[target2]).to eq(0)
      expect(requests.map { |request| request[:identities] }.uniq).to eq([['node1.example.com']])
      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
    end

    { 'no input method' => [{}, 'powershell'],
      'the environment input method' => [{ 'input_method' => 'environment' }, 'environment'] }.each do |description, (metadata, input_method)|
      it "downloads and starts a .ps1 task with #{description} on a Windows target with an interpreters entry for .ps1 files" do
        inventory.set_config(target2, %w[choria interpreters], { '.ps1' => 'pwsh' })
        ps1_task = Bolt::Task.new('mymod::crosstask', metadata, [{ 'name' => 'crosstask.ps1', 'path' => '/path/to/crosstask.ps1' }])
        requests = stub_bolt_tasks_job

        result = transport.batch_task([target2], ps1_task, {}).first

        expect(result.value).to eq('result' => 'ok')
        expect(requests.filter_map { |request| request[:action] unless request[:action] == :task_status }).to eq(%i[download run_no_wait])
        expect(requests.find { |request| request[:action] == :run_no_wait }).to include(input_method: input_method)
      end
    end

    it 'refuses a .ps1 task with the powershell input method on a POSIX target with an interpreters entry for .ps1 files' do
      inventory.set_config(target, %w[choria interpreters], { '.ps1' => 'pwsh' })
      ps1_task = Bolt::Task.new('mymod::crosstask', { 'input_method' => 'powershell' },
                                [{ 'name' => 'crosstask.ps1', 'path' => '/path/to/crosstask.ps1' }])
      expect(mock_rpc_client).not_to receive(:download)

      result = transport.batch_task([target], ps1_task, {}).first

      expect(result.error_hash).to include(
        'kind' => 'bolt/choria-unsupported-task',
        'msg' => "The interpreters option has an entry for .ps1 files, which the bolt_tasks agent cannot apply to task mymod::crosstask. #{hint}"
      )
    end

    it 'starts the task as the run-as user on the Linux target, and in a request of its own without the user on the Windows target' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria run-as], 'deploy') }
      requests = stub_bolt_tasks_job

      results = transport.batch_task([target, target2], ruby_task, {})

      starts = requests.select { |request| request[:action] == :run_no_wait }
      expect(starts.map { |request| request.slice(:identities, :run_as) })
        .to contain_exactly({ identities: ['node1.example.com'], run_as: 'deploy' }, { identities: ['node2.example.com'] })
      expect(results.map(&:value)).to all(eq('result' => 'ok'))
    end

    it 'starts the task as the user of the call' do
      requests = stub_bolt_tasks_job

      transport.batch_task([target], task, {}, { run_as: 'deploy' })

      expect(requests.find { |request| request[:action] == :run_no_wait }).to include(run_as: 'deploy')
    end

    it 'starts the task as a run-as user of the length that the agent accepts' do
      user = 'u' * 32
      inventory.set_config(target, %w[choria run-as], user)
      requests = stub_bolt_tasks_job

      transport.batch_task([target], task, {})

      expect(requests.find { |request| request[:action] == :run_no_wait }).to include(run_as: user)
    end

    it 'gives the Linux target of a run-as user longer than the agent accepts the error before the first request, and runs the Windows target' do
      user = 'u' * 33
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria run-as], user) }
      requests = stub_bolt_tasks_job

      results = transport.batch_task([target, target2], cross_platform_task, {})

      expect(results.find { |result| result.target == target }.error_hash).to include(
        'kind' => 'bolt/choria-unsupported-task',
        'msg' => "The run-as user '#{user}' is 33 characters long, and the bolt_tasks agent accepts 32. #{hint}"
      )
      expect(requests.map { |request| request[:identities] }.uniq).to eq([['node2.example.com']])
      expect(results.find { |result| result.target == target2 }.value).to eq('result' => 'ok')
    end

    it 'starts the task without the run_as input for the run-as user root, which the Choria server runs as' do
      requests = stub_bolt_tasks_job

      transport.batch_task([target], task, {}, { run_as: 'root' })

      expect(requests.find { |request| request[:action] == :run_no_wait }).not_to include(:run_as)
    end

    { 'run-as-command' => %w[doas -u], 'sudo-executable' => '/usr/local/bin/sudo' }.each do |option, value|
      it "warns once that run-as-command and sudo-executable have no effect, and runs the task, when #{option} is set for a user" do
        inventory.set_config(target, %w[choria run-as], 'deploy')
        inventory.set_config(target, ['choria', option], value)
        stub_bolt_tasks_job
        expect(Bolt::Logger).to receive(:warn_once).with(
          'choria_bolt_tasks_run_as_options',
          'The run-as-command and sudo-executable options have no effect on a task that runs through the bolt_tasks agent, ' \
          "which switches to the run-as user itself. #{hint}"
        )

        expect(transport.batch_task([target], task, {}).first.value).to eq('result' => 'ok')
      end
    end

    it 'warns about run-as-command for the Linux target of a batch that has its Windows target first' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria run-as-command], %w[doas -u]) }
      stub_bolt_tasks_job
      expect(Bolt::Logger).to receive(:warn_once).with('choria_bolt_tasks_run_as_options', /run-as-command/)

      transport.batch_task([target2, target], cross_platform_task, {}, { run_as: 'deploy' })
    end

    it 'does not warn about run-as-command without a user' do
      inventory.set_config(target, %w[choria run-as-command], %w[doas -u])
      stub_bolt_tasks_job
      expect(Bolt::Logger).not_to receive(:warn_once)

      transport.batch_task([target], task, {})
    end

    it 'does not warn about run-as-command for a Windows target, where run-as has no effect' do
      inventory.set_config(target2, %w[choria run-as-command], %w[doas -u])
      stub_bolt_tasks_job
      expect(Bolt::Logger).not_to receive(:warn_once)

      expect(transport.batch_task([target2], ruby_task, {}, { run_as: 'deploy' }).first.value).to eq('result' => 'ok')
    end

    { 'tmpdir' => '/var/tmp', 'cleanup' => false }.each do |option, value|
      it "warns once that tmpdir and cleanup have no effect, and runs the task, when #{option} is #{value}" do
        inventory.set_config(target, ['choria', option], value)
        stub_bolt_tasks_job
        expect(Bolt::Logger).to receive(:warn_once).with(
          'choria_bolt_tasks_options',
          "The tmpdir and cleanup options have no effect on a task that runs through the bolt_tasks agent. #{hint}"
        )

        expect(transport.batch_task([target], task, {}).first.value).to eq('result' => 'ok')
      end
    end

    it 'does not warn about tmpdir and cleanup when both have their defaults' do
      stub_bolt_tasks_job
      expect(Bolt::Logger).not_to receive(:warn_once)

      transport.batch_task([target], task, {})
    end

    context 'with input that the agent cannot take' do
      def stub_task_file(path)
        allow(Digest::SHA256).to receive(:file).with(path).and_return(instance_double(Digest::SHA256, hexdigest: 'abc123'))
        allow(File).to receive(:size).with(path).and_return(8)
      end

      it 'gives the targets of an implementation whose file list is longer than the agent accepts the error, and runs the others' do
        long_name = "mymod/files/#{'a' * 2000}"
        long_task = Bolt::Task.new(
          'mymod::crosstask',
          { 'input_method' => 'both', 'implementations' => [
            { 'name' => 'crosstask.sh', 'requirements' => ['shell'] },
            { 'name' => 'crosstask.ps1', 'requirements' => ['powershell'], 'files' => [long_name] }
          ] },
          cross_platform_task.files + [{ 'name' => long_name, 'path' => '/path/to/long' }]
        )
        stub_task_file('/path/to/long')
        requests = stub_bolt_tasks_job

        results = transport.batch_task([target, target2], long_task, {})

        # 166 characters for the file spec of crosstask.ps1, 154 plus twice the 2000 of the name for the long file, and 3 for the array
        expect(results.find { |result| result.target == target2 }.error_hash).to include(
          'kind' => 'bolt/choria-unsupported-task',
          'msg' => "The file list of task mymod::crosstask is 4323 characters long as JSON, and the bolt_tasks agent accepts 4000. #{hint}"
        )
        expect(requests.map { |request| request[:identities] }.uniq).to eq([['node1.example.com']])
        expect(results.find { |result| result.target == target }.ok?).to be true
      end

      it 'gives the targets whose arguments are longer as JSON than the agent accepts the error, and runs the targets with other arguments' do
        requests = stub_bolt_tasks_job

        results = transport.batch_task_with([target, target2], ruby_task, target => { 'data' => 'x' * 102_390 }, target2 => { 'data' => 'small' })

        expect(results.find { |result| result.target == target }.error_hash).to include(
          'kind' => 'bolt/choria-unsupported-task',
          'msg' => "The arguments of task mymod::mytask are 102401 characters long as JSON, and the bolt_tasks agent accepts 102400. #{hint}"
        )
        expect(requests.map { |request| request[:identities] }.uniq).to eq([['node2.example.com']])
        expect(results.find { |result| result.target == target2 }.ok?).to be true
      end

      it 'runs a task that takes its input on stdin only and has extra files, like the tasks that use a task helper' do
        stdin_task = Bolt::Task.new(task_name, { 'input_method' => 'stdin', 'files' => ['mymod/files/helper.sh'] },
                                    task.files + [{ 'name' => 'mymod/files/helper.sh', 'path' => '/path/to/helper.sh' }])
        stub_task_file('/path/to/helper.sh')
        requests = stub_bolt_tasks_job

        result = transport.batch_task([target], stdin_task, {}).first

        expect(result.value).to eq('result' => 'ok')
        expect(requests.find { |request| request[:action] == :run_no_wait }).to include(input_method: 'stdin')
      end

      it 'gives the targets with arguments that the agent does not pass as JSON the error when the task takes its input from ' \
         'the environment only, names those arguments, and runs the targets with other arguments' do
        environment_task = Bolt::Task.new(task_name, { 'input_method' => 'environment' }, ruby_task.files)
        requests = stub_bolt_tasks_job
        arguments = { 'name' => 'web', 'ports' => [80, 443], 'tags' => { 'role' => 'web' }, 'owner' => nil, 'mirrors' => ['a', nil] }

        results = transport.batch_task_with([target, target2], environment_task, target => arguments, target2 => { 'name' => 'db' })

        expect(results.find { |result| result.target == target }.error_hash).to include(
          'kind' => 'bolt/choria-unsupported-task',
          'msg' => 'Task mymod::mytask takes its input from the environment only, where the bolt_tasks agent does not pass these ' \
                   "parameters as JSON: tags, mirrors. #{hint}"
        )
        expect(requests.map { |request| request[:identities] }.uniq).to eq([['node2.example.com']])
        expect(results.find { |result| result.target == target2 }.ok?).to be true
      end

      it 'sends a task that takes its input from the environment only with an undef argument to the agent' do
        environment_task = Bolt::Task.new(task_name, { 'input_method' => 'environment' }, task.files)
        requests = stub_bolt_tasks_job

        result = transport.batch_task([target], environment_task, { 'owner' => nil }).first

        expect(result.value).to eq('result' => 'ok')
        expect(requests.find { |request| request[:action] == :run_no_wait }).to include(input_method: 'environment')
      end

      it 'runs a task that takes its input from the environment and stdin with a hash, an array, and undef in its arguments' do
        stub_bolt_tasks_job

        result = transport.batch_task([target], task, { 'ports' => [80], 'tags' => { 'role' => 'web' }, 'owner' => nil }).first

        expect(result.value).to eq('result' => 'ok')
      end
    end
  end

  describe '#download_and_start_task' do
    include_context 'choria task file stubs'

    before(:each) do
      stub_agents([target, target2], %w[rpcutil bolt_tasks])
      allow(mock_rpc_client).to receive_messages(
        download: [make_download_result(target), make_download_result(target2)],
        run_no_wait: [make_task_run_result(target), make_task_run_result(target2)],
        task_status: [make_task_status_result(target, stdout: '{"result":"success"}'),
                      make_task_status_result(target2, stdout: '{"result":"success"}')]
      )
    end

    it 'sends the correct download arguments' do
      expect(mock_rpc_client).to receive(:download).with(hash_including(
                                                           task: task_name,
                                                           environment: 'production'
                                                         ))

      transport.batch_task([target], task, { 'param1' => 'value1' })
    end

    it 'sends the correct run_no_wait arguments' do
      expect(mock_rpc_client).to receive(:run_no_wait).with(hash_including(
                                                              task: task_name,
                                                              input_method: 'both'
                                                            ))

      transport.batch_task([target], task, { 'param1' => 'value1' })
    end

    it 'unwraps Sensitive values in task arguments' do
      expect(mock_rpc_client).to receive(:run_no_wait).with(
        hash_including(input: include('"s3cret"'))
      ).and_return([make_task_run_result(target)])

      transport.batch_task([target], task, { 'password' => make_sensitive('s3cret') })
    end

    it 'uses configured puppet-environment for file URIs' do
      inventory.set_config(target, %w[choria puppet-environment], 'staging')

      expect(mock_rpc_client).to receive(:download).with(hash_including(
                                                           environment: 'staging'
                                                         )).and_return([make_download_result(target)])

      transport.batch_task([target], task, {})
    end

    it 'builds correct file spec URIs in the download request' do
      expect(mock_rpc_client).to receive(:download) do |args|
        files = JSON.parse(args[:files])
        expect(files.length).to eq(1)
        expect(files.first['filename']).to eq('mytask.sh')
        expect(files.first['uri']['path']).to eq('/puppet/v3/file_content/tasks/mymod/mytask.sh')
        expect(files.first).to have_key('sha256')
        expect(files.first).to have_key('size_bytes')
        [make_download_result(target)]
      end

      transport.batch_task([target], task, {})
    end

    it 'uses bare filename for primary executable even when name has slashes' do
      slashed_task = Bolt::Task.new(
        task_name,
        { 'input_method' => 'both' },
        [{ 'name' => 'mymod/tasks/mytask.sh', 'path' => task_executable }]
      )

      expect(mock_rpc_client).to receive(:download) do |args|
        files = JSON.parse(args[:files])
        expect(files.first['filename']).to eq('mytask.sh')
        expect(files.first['uri']['path']).to eq('/puppet/v3/file_content/tasks/mymod/mytask.sh')
        [make_download_result(target)]
      end

      transport.batch_task([target], slashed_task, {})
    end

    it 'includes dependency files with correct mounts in the download request' do
      dep_path1 = '/path/to/ruby_task_support/files/task_support.rb'
      dep_path2 = '/path/to/mymod/lib/puppet/util/support.rb'
      multi_file_task = Bolt::Task.new(
        task_name,
        { 'input_method' => 'both',
          'files' => ['ruby_task_support/files/task_support.rb', 'mymod/lib/puppet/util/support.rb'] },
        [{ 'name' => 'mytask.sh', 'path' => task_executable },
         { 'name' => 'ruby_task_support/files/task_support.rb', 'path' => dep_path1 },
         { 'name' => 'mymod/lib/puppet/util/support.rb', 'path' => dep_path2 }]
      )

      mock_digest = instance_double(Digest::SHA256, hexdigest: 'abc123')
      allow(Digest::SHA256).to receive(:file).with(dep_path1).and_return(mock_digest)
      allow(Digest::SHA256).to receive(:file).with(dep_path2).and_return(mock_digest)
      allow(File).to receive(:size).with(dep_path1).and_return(8)
      allow(File).to receive(:size).with(dep_path2).and_return(8)

      expect(mock_rpc_client).to receive(:download) do |args|
        files = JSON.parse(args[:files])
        expect(files.length).to eq(3)
        expect(files[0]['uri']['path']).to eq('/puppet/v3/file_content/tasks/mymod/mytask.sh')
        expect(files[1]['uri']['path']).to eq('/puppet/v3/file_content/modules/ruby_task_support/task_support.rb')
        expect(files[2]['uri']['path']).to eq('/puppet/v3/file_content/plugins/puppet/util/support.rb')
        [make_download_result(target)]
      end

      transport.batch_task([target], multi_file_task, {})
    end

    describe 'error handling' do
      it 'returns error when download fails with non-zero statuscode' do
        failed_dl = make_rpc_result(sender: target, statuscode: 5, statusmsg: 'Download error')
        allow(mock_rpc_client).to receive(:download).and_return([failed_dl])

        result = transport.batch_task([target], task, {}).first
        expect(result.ok?).to be false
        expect(result.error_hash['msg']).to match(/bolt_tasks\.download on .+ returned RPC error: Download error/)
      end

      it 'catches download failure reported via statuscode 1 (reply.fail!)' do
        # A statuscode 1 download reply stays under :responded, since the
        # call accepts aborted replies, so download_and_start_task moves it
        # to the errors.
        dl_result = make_rpc_result(
          sender: target, statuscode: 1,
          statusmsg: 'Could not download task files from puppet server',
          data: { downloads: 0 }
        )
        allow(mock_rpc_client).to receive(:download).and_return([dl_result])

        result = transport.batch_task([target], task, {}).first
        expect(result.ok?).to be false
        expect(result.error_hash['msg']).to match(/failed to download task files: Could not download task files from puppet server/)
      end

      it 'returns error without the sentence about the OpenVox server when download returns no response' do
        allow(mock_rpc_client).to receive(:download).and_return([])

        result = transport.batch_task([target], task, {}).first
        expect(result.ok?).to be false
        expect(result.error_hash['msg']).to eq('No response from choria://node1.example.com for bolt_tasks.download')
      end

      context 'with an error that the agent raised' do
        let(:server_hint) do
          "If the task is missing from the 'staging' environment on the OpenVox server, or its files differ there, add or update " \
            "it there, since the bolt_tasks agent downloads a task from the server. #{hint}"
        end

        before(:each) { inventory.set_config(target, %w[choria puppet-environment], 'staging') }

        it 'says on a failed download that the task has to be on the OpenVox server with the same files' do
          failed_dl = make_rpc_result(sender: target, statuscode: 5, statusmsg: 'Could not download task file: RuntimeError: 404')
          allow(mock_rpc_client).to receive(:download).and_return([failed_dl])

          expect(transport.batch_task([target], task, {}).first.error_hash).to include(
            'kind' => 'bolt/choria-rpc-error',
            'msg' => 'bolt_tasks.download on choria://node1.example.com returned RPC error: Could not download task file: ' \
                     "RuntimeError: 404 (code 5). #{server_hint}"
          )
        end

        it 'says on a run_no_wait error that the task has to be on the OpenVox server with the same files' do
          mismatch = 'Task mymod::mytask is not available or does not match the specification, please download it'
          allow(mock_rpc_client).to receive(:run_no_wait).and_return([make_rpc_result(sender: target, statuscode: 5, statusmsg: mismatch)])

          expect(transport.batch_task([target], task, {}).first.error_hash).to include(
            'kind' => 'bolt/choria-rpc-error',
            'msg' => "bolt_tasks.run_no_wait on choria://node1.example.com returned RPC error: #{mismatch} (code 5). #{server_hint}"
          )
        end
      end

      it 'returns error when run_no_wait returns no response' do
        allow(mock_rpc_client).to receive(:run_no_wait).and_return([])

        result = transport.batch_task([target], task, {}).first
        expect(result.ok?).to be false
        expect(result.error_hash['msg']).to match(/No response from .+ for bolt_tasks\.run_no_wait/)
      end

      it 'returns error when run_no_wait returns non-zero statuscode' do
        failed_run = make_rpc_result(sender: target, statuscode: 5, statusmsg: 'Agent rejected task')
        allow(mock_rpc_client).to receive(:run_no_wait).and_return([failed_run])

        result = transport.batch_task([target], task, {}).first
        expect(result.ok?).to be false
        expect(result.error_hash['msg']).to match(/bolt_tasks\.run_no_wait on .+ returned RPC error: Agent rejected task/)
      end

      it 'returns error when run_no_wait returns success but no task_id' do
        nil_id_result = make_rpc_result(sender: target, data: { task_id: nil })
        allow(mock_rpc_client).to receive(:run_no_wait).and_return([nil_id_result])

        result = transport.batch_task([target], task, {}).first
        expect(result.ok?).to be false
        expect(result.error_hash['msg']).to match(/succeeded but returned no task_id/)
      end

      it 'returns error results for all targets when download raises' do
        stub_agents([target, target2], %w[rpcutil bolt_tasks])
        allow(mock_rpc_client).to receive(:download).and_raise(StandardError, 'connection reset')

        results = transport.batch_task([target, target2], task, {})
        expect(results.length).to eq(2)
        results.each do |result|
          expect(result.ok?).to be false
          expect(result.error_hash['msg']).to match(/bolt_tasks\.download failed on .+: connection reset/)
        end
      end

      it 'returns error results for all targets when run_no_wait raises' do
        stub_agents([target, target2], %w[rpcutil bolt_tasks])
        allow(mock_rpc_client).to receive(:download).and_return([
                                                                  make_download_result(target), make_download_result(target2)
                                                                ])
        allow(mock_rpc_client).to receive(:run_no_wait).and_raise(StandardError, 'broker disconnected')

        results = transport.batch_task([target, target2], task, {})
        expect(results.length).to eq(2)
        results.each do |result|
          expect(result.ok?).to be false
          expect(result.error_hash['msg']).to match(/bolt_tasks\.run_no_wait failed on .+: broker disconnected/)
        end
      end

      it 'handles partial download failure across targets' do
        stub_agents([target, target2], %w[rpcutil bolt_tasks])
        dl2 = make_rpc_result(sender: target2, statuscode: 5, statusmsg: 'Puppet server unreachable')
        allow(mock_rpc_client).to receive_messages(
          download: [make_download_result(target), dl2],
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
        expect(error_results.first.error_hash['msg']).to match(/bolt_tasks\.download on .+ returned RPC error: Puppet server unreachable/)
      end

      # rpc_request files a statuscode 1 reply under :responded, and such
      # a reply to run_no_wait carries no task_id.
      it 'reports a target whose run_no_wait failed with statuscode 1 and polls the rest with the task_id that another target answered' do
        stub_agents([target, target2], %w[rpcutil bolt_tasks])
        refused = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'Could not spawn task mymod::mytask', data: {})
        polled = nil
        allow(mock_rpc_client).to receive_messages(
          download: [make_download_result(target), make_download_result(target2)],
          run_no_wait: [refused, make_task_run_result(target2)]
        )
        allow(mock_rpc_client).to receive(:task_status) do
          polled = mock_rpc_client.options[:filter]['identity'].dup
          [make_task_status_result(target2)]
        end

        results = transport.batch_task([target, target2], task, {})

        refused_result = results.find { |result| result.target == target }
        expect(refused_result.ok?).to be false
        expect(refused_result.error_hash['kind']).to eq('bolt/choria-task-start-failed')
        expect(refused_result.error_hash['msg'])
          .to match(/bolt_tasks\.run_no_wait on .+ failed to start the task: Could not spawn task mymod::mytask/)
        expect(results.find { |result| result.target == target2 }.ok?).to be true
        expect(polled).to eq(['node2.example.com'])
      end

      it 'reports a lone target whose run_no_wait failed with statuscode 1 and polls nothing' do
        refused = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'Could not spawn task mymod::mytask', data: {})
        allow(mock_rpc_client).to receive(:run_no_wait).and_return([refused])
        allow(mock_rpc_client).to receive(:task_status) { raise 'polled a task that never started' }

        results = transport.batch_task([target], task, {})

        expect(results.length).to eq(1)
        expect(results.first.error_hash['kind']).to eq('bolt/choria-task-start-failed')
        expect(results.first.error_hash['msg']).to include('failed to start the task: Could not spawn task mymod::mytask')
      end
    end
  end

  describe '#poll_task_status' do
    include_context 'choria task file stubs'

    before(:each) do
      stub_agents(target, %w[rpcutil bolt_tasks])
      allow(mock_rpc_client).to receive_messages(
        download: [make_download_result(target)],
        run_no_wait: [make_task_run_result(target)]
      )
    end

    it 'returns task output on successful completion' do
      allow(mock_rpc_client).to receive(:task_status).and_return([
                                                                   make_task_status_result(target, stdout: '{"result":"success"}')
                                                                 ])

      result = transport.batch_task([target], task, {}).first
      expect(result.ok?).to be true
      expect(result.value).to eq('result' => 'success')
    end

    it 'handles JSON hash stdout' do
      allow(mock_rpc_client).to receive(:task_status).and_return([
                                                                   make_task_status_result(target, stdout: '{"msg":"hello"}')
                                                                 ])

      result = transport.batch_task([target], task, {}).first
      expect(result.value).to eq('msg' => 'hello')
    end

    it 'handles double-encoded string stdout from wrapper errors' do
      inner_json = '{"_error":{"msg":"wrapper failed","kind":"choria/wrapper_failed","details":{}}}'
      allow(mock_rpc_client).to receive(:task_status).and_return([
                                                                   make_task_status_result(target, stdout: inner_json.to_json)
                                                                 ])

      result = transport.batch_task([target], task, {}).first
      expect(result.value).to include('_error' => a_hash_including('msg' => 'wrapper failed',
                                                                   'kind' => 'choria/wrapper_failed'))
    end

    it 'handles plain text stdout wrapped in _output' do
      allow(mock_rpc_client).to receive(:task_status).and_return([
                                                                   make_task_status_result(target, stdout: '{"_output":"hello world"}')
                                                                 ])

      result = transport.batch_task([target], task, {}).first
      expect(result.value).to eq('_output' => 'hello world')
    end

    it 'handles empty stdout' do
      allow(mock_rpc_client).to receive(:task_status).and_return([
                                                                   make_task_status_result(target, stdout: '')
                                                                 ])

      result = transport.batch_task([target], task, {}).first
      expect(result.value).to eq('_output' => '')
    end

    # The reply of the agent for a task that exited 1 after it printed the given text
    def failed_task_status(printed)
      make_rpc_result(
        sender: target,
        statuscode: 1,
        statusmsg: 'choria.tasks/task-error: The task errored with a code 1',
        data: {
          completed: true, exitcode: 1,
          stdout: { '_output' => printed, '_error' => agent_error }.to_json,
          stderr: 'something went wrong'
        }
      )
    end

    it 'reports a task that exits non-zero with its output and the error the other transports report' do
      allow(mock_rpc_client).to receive(:task_status).and_return([failed_task_status('task failed')])

      result = transport.batch_task([target], task, {}).first

      expect(result.value).to eq(
        '_output' => 'task failed',
        '_error' => { 'kind' => 'puppetlabs.tasks/task-error', 'issue_code' => 'TASK_ERROR',
                      'msg' => 'The task failed with exit code 1', 'details' => { 'exit_code' => 1 } }
      )
    end

    it 'reports a task that exits non-zero without output with its stderr, like the other transports do' do
      allow(mock_rpc_client).to receive(:task_status).and_return([failed_task_status('')])

      result = transport.batch_task([target], task, {}).first

      expect(result.error_hash).to include(
        'kind' => 'puppetlabs.tasks/task-error',
        'msg' => "The task failed with exit code 1 and no stdout, but stderr contained:\nsomething went wrong"
      )
    end

    it 'defaults nil exitcode to 1' do
      allow(mock_rpc_client).to receive(:task_status).and_return([
                                                                   make_task_status_result(target, exitcode: nil, stdout: '{"_output":"task ran"}')
                                                                 ])

      result = transport.batch_task([target], task, {}).first
      expect(result.value['_error']['details']['exit_code']).to eq(1)
    end

    it 'returns error on task timeout' do
      never_done = make_task_status_result(target, completed: false, exitcode: nil, stdout: '', stderr: '')
      allow(mock_rpc_client).to receive(:task_status).and_return([never_done])
      inventory.set_config(target, %w[choria task-timeout], 1)

      result = transport.batch_task([target], task, {}).first
      expect(result.ok?).to be false
      expect(result.error_hash['msg']).to match(/timed out/)
    end

    it 'returns error when task_status returns non-zero statuscode' do
      status_result = make_rpc_result(sender: target, statuscode: 4, statusmsg: 'Authorization denied for bolt_tasks')
      allow(mock_rpc_client).to receive(:task_status).and_return([status_result])

      result = transport.batch_task([target], task, {}).first
      expect(result.ok?).to be false
      expect(result.error_hash['kind']).to eq('bolt/choria-rpc-error')
      expect(result.error_hash['msg']).to match(/Authorization denied/)
    end

    it "fails a target whose status request the Choria server refuses by itself with the reply's message in that round, " \
       'while the other target completes' do
      stub_agents([target, target2], %w[rpcutil bolt_tasks])
      now = 0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
      allow(transport).to receive(:sleep) { |seconds| now += seconds }
      refused = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'You are not authorized to call this agent or action', data: {})
      polled = []
      stub_bolt_tasks_job do |_request, identities|
        polled << identities
        identities.map { |identity| identity == 'node1.example.com' ? refused : make_task_status_result(identity, completed: now >= 2) }
      end

      results = transport.batch_task([target, target2], task, {}).to_h { |result| [result.target, result] }

      expect(results[target].error_hash).to include(
        'kind' => 'bolt/choria-rpc-error',
        'msg' => 'The task status could not be fetched from choria://node1.example.com: You are not authorized to call this agent or action'
      )
      expect(results[target2].value).to eq('result' => 'ok')
      expect(polled).to eq([%w[node1.example.com node2.example.com], %w[node2.example.com]])
    end

    it 'keeps polling a target whose agent answers statuscode 1 before the task wrapper has started, and returns its output' do
      # The agent answers 1 until the wrapper has started, with the data of a task that has not completed.
      not_started = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'Task failed without any error details',
                                    data: { completed: false, exitcode: nil, stdout: '', stderr: '' })
      replies = [[not_started], [make_task_status_result(target)]]
      allow(mock_rpc_client).to receive(:task_status) { replies.size > 1 ? replies.shift : replies.first }

      result = transport.batch_task([target], task, {}).first

      expect(result.value).to eq('result' => 'ok')
    end

    it 'fails all targets after 3 consecutive poll RPC failures' do
      allow(mock_rpc_client).to receive(:task_status)
        .and_raise(StandardError, 'NATS connection lost')

      result = transport.batch_task([target], task, {}).first
      expect(result.ok?).to be false
      expect(result.error_hash['kind']).to eq('bolt/choria-poll-failed')
      expect(result.error_hash['msg']).to match(/failed persistently/)
    end

    it 'recovers after transient poll failures and completes successfully' do
      call_count = 0
      allow(mock_rpc_client).to receive(:task_status) do
        call_count += 1
        raise StandardError, 'transient NATS error' if call_count <= 2

        [make_task_status_result(target)]
      end

      result = transport.batch_task([target], task, {}).first
      expect(result.ok?).to be true
      expect(result.value).to eq('result' => 'ok')
    end

    context 'with targets that have different task ids' do
      # Each implementation gets a run_no_wait request and a task id of its own
      include_context 'a Linux and a Windows target for cross_platform_task'

      it 'asks in each round for every task id that has a running target, and no longer for one whose target is done' do
        rounds = 0
        allow(transport).to receive(:sleep) { rounds += 1 }
        polled = []
        stub_bolt_tasks_job do |request, identities|
          polled << [rounds, request[:task_id], identities]
          identities.map { |identity| make_task_status_result(identity, completed: identity == 'node1.example.com' || rounds >= 2) }
        end

        results = transport.batch_task([target, target2], cross_platform_task, {})

        expect(polled).to eq([[1, 'task-1', ['node1.example.com']], [1, 'task-2', ['node2.example.com']],
                              [2, 'task-2', ['node2.example.com']]])
        expect(results.map(&:value)).to eq([{ 'result' => 'ok' }] * 2)
      end

      it 'counts a round in which 1 status request fails as a failed poll and asks for every task id again in the next round' do
        rounds = 0
        allow(transport).to receive(:sleep) { rounds += 1 }
        polled = []
        stub_bolt_tasks_job do |request, identities|
          polled << [rounds, request[:task_id]]
          raise StandardError, 'NATS connection lost' if rounds == 1 && request[:task_id] == 'task-2'

          identities.map { |identity| make_task_status_result(identity) }
        end

        results = transport.batch_task([target, target2], cross_platform_task, {})

        expect(polled).to eq([[1, 'task-1'], [1, 'task-2'], [2, 'task-1'], [2, 'task-2']])
        expect(results.map(&:value)).to eq([{ 'result' => 'ok' }] * 2)
      end

      it 'times out the targets of every task id after 1 task-timeout, and says that the tasks may still be running' do
        [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria task-timeout], 3) }
        now = 0
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
        allow(transport).to receive(:sleep) { |seconds| now += seconds }
        polled = []
        stub_bolt_tasks_job do |request, identities|
          polled << [now, request[:task_id]]
          identities.map { |identity| make_task_status_result(identity, completed: false) }
        end

        results = transport.batch_task([target, target2], cross_platform_task, {})

        expect(polled).to eq([[1, 'task-1'], [1, 'task-2'], [2, 'task-1'], [2, 'task-2'], [3, 'task-1'], [3, 'task-2']])
        may_still_run = 'The bolt_tasks agent cannot stop a task, so it may still be running.'
        expect(results.map(&:error_hash))
          .to match([include('kind' => 'bolt/choria-task-timeout',
                             'msg' => "Task mymod::crosstask timed out after 3 seconds on choria://node1.example.com. #{may_still_run}"),
                     include('kind' => 'bolt/choria-task-timeout',
                             'msg' => "Task mymod::crosstask timed out after 3 seconds on choria://node2.example.com. #{may_still_run}")])
      end
    end
  end

  describe 'streaming' do
    let(:printed) { [] }

    before(:each) do
      allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text }
    end

    context 'with 1 task id' do
      include_context 'choria task file stubs'

      before(:each) do
        stub_agents(target, %w[rpcutil bolt_tasks])
      end

      # Runs a task that answers the status requests with the given replies,
      # where nil is no reply, and expects the requests and the result of a
      # run without streaming.
      def stream_task(*replies)
        without, with = [false, true].map do |stream|
          Bolt::Logger.stream = stream
          remaining = replies.dup
          requests = stub_bolt_tasks_job { [remaining.shift].compact }
          [transport.batch_task([target], task, {}).first.value, requests]
        end
        expect(with).to eq(without)
      end

      it 'prints the complete lines that a task adds to its output in each round and the rest when it has completed' do
        stream_task(make_task_status_result(target, stdout: { '_output' => "one\ntw" }.to_json, completed: false),
                    make_task_status_result(target, stdout: { '_output' => "one\ntwo\n" }.to_json, stderr: "oops\n", completed: false),
                    make_task_status_result(target, stdout: { '_output' => "one\ntwo\nthree" }.to_json, stderr: "oops\n"))

        expect(printed).to eq(['[choria://node1.example.com] out: one',
                               '[choria://node1.example.com] out: two', '[choria://node1.example.com] err: oops',
                               '[choria://node1.example.com] out: three'])
      end

      it 'prints the unfinished last line of a task at its timeout, like a prompt, and when its target stops answering' do
        inventory.set_config(target, %w[choria task-timeout], 2)
        now = 0
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
        allow(transport).to receive(:sleep) { |seconds| now += seconds }
        waiting = make_task_status_result(target, stdout: { '_output' => "step 1\nPassword: " }.to_json, completed: false)

        stream_task(waiting, waiting)
        stream_task(waiting, nil)

        expect(printed).to eq(['[choria://node1.example.com] out: step 1', '[choria://node1.example.com] out: Password: '] * 2)
      end

      it 'prints a JSON object once, when the task has completed' do
        stream_task(make_task_status_result(target, stdout: { '_output' => "{\n\"status\":" }.to_json, completed: false),
                    make_task_status_result(target, stdout: '{"status":"ok"}', stderr: "almost done\n", completed: false),
                    make_task_status_result(target, stdout: '{"status":"ok"}', stderr: "almost done\n"))

        expect(printed).to eq(['[choria://node1.example.com] err: almost done', '[choria://node1.example.com] out: {"status":"ok"}'])
      end

      it 'prints all of a JSON object when the task had printed only an empty line in an earlier round' do
        stream_task(make_task_status_result(target, stdout: { '_output' => "\n" }.to_json, completed: false),
                    make_task_status_result(target, stdout: '{"status":"ok"}'))

        expect(printed).to eq(['[choria://node1.example.com] out: {"status":"ok"}'])
      end

      it 'prints a JSON object whose _output is not text as the object' do
        stream_task(make_task_status_result(target, stdout: '{"_output":5}'))

        expect(printed).to eq(['[choria://node1.example.com] out: {"_output":5}'])
      end

      it 'prints the text of a task that failed without the error that the agent adds' do
        stream_task(make_task_status_result(target, stdout: { '_output' => "it broke\n", '_error' => agent_error }.to_json, exitcode: 1))

        expect(printed).to eq(['[choria://node1.example.com] out: it broke'])
      end

      it 'does not print the error of a task wrapper that failed' do
        wrapper_error = { '_error' => { 'kind' => 'choria.tasks/wrapper-error', 'msg' => 'The task wrapper failed to run' } }

        stream_task(make_task_status_result(target, stdout: wrapper_error.to_json.to_json))

        expect(printed).to be_empty
      end
    end

    context 'with targets that have different task ids' do
      include_context 'a Linux and a Windows target for cross_platform_task'

      it 'prints nothing twice when a round is repeated because 1 of its requests failed' do
        Bolt::Logger.stream = true
        failed = false
        stub_bolt_tasks_job do |request, identities|
          if request[:task_id] == 'task-2' && !failed
            failed = true
            raise StandardError, 'NATS connection lost'
          end

          identities.map { |identity| make_task_status_result(identity) }
        end

        transport.batch_task([target, target2], cross_platform_task, {})

        expect(printed).to eq(['[choria://node1.example.com] out: {"result":"ok"}', '[choria://node2.example.com] out: {"result":"ok"}'])
      end
    end
  end
end
