# frozen_string_literal: true

require 'spec_helper'
require 'bolt_spec/choria'
require 'bolt_spec/sensitive'

describe Bolt::Transport::Choria do
  include_context 'choria transport'
  include_context 'choria task'
  include BoltSpec::Sensitive

  # The words the Bash shell puts in front of a command to run it as deploy
  let(:sudo) { 'sudo -S -H -u deploy -p \[sudo\]\ Bolt\ needs\ to\ run\ as\ another\ user,\ password:\ ' }

  # What the shell agent of a Windows target gets for a command
  def windows_command(command)
    transport.powershell_cmd(Bolt::Shell::Powershell::Snippets.exit_on_failure(command))
  end

  describe '#generate_tmpdir_path' do
    it 'generates a path under the target tmpdir with a uuid suffix' do
      allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
      path = transport.generate_tmpdir_path(target)
      expect(path).to eq('/tmp/bolt-choria-test-uuid')
    end

    it 'respects custom tmpdir from target options' do
      inventory.set_config(target, %w[choria tmpdir], '/var/tmp')
      allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
      path = transport.generate_tmpdir_path(target)
      expect(path).to eq('/var/tmp/bolt-choria-test-uuid')
    end

    context 'on Windows targets' do
      before(:each) do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        transport.configure_client(target)
        transport.discover_agents([target])
      end

      it 'uses C:\Windows\Temp when default tmpdir is /tmp on a Windows target' do
        allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
        path = transport.generate_tmpdir_path(target)
        expect(path).to eq('C:\Windows\Temp\bolt-choria-test-uuid')
      end

      it 'respects custom tmpdir on Windows targets' do
        inventory.set_config(target, 'choria', 'tmpdir' => 'D:\bolt\tmp')
        allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
        path = transport.generate_tmpdir_path(target)
        expect(path).to eq('D:\bolt\tmp\bolt-choria-test-uuid')
      end
    end
  end

  describe '#batch_command' do
    include_context 'choria multi-target'

    it 'executes a command and returns stdout, stderr, merged_output, exit_code' do
      stub_agents([target, target2], %w[rpcutil shell])
      stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_status({ target => { handle: 'h1', stdout: 'hello', stderr: 'warn' },
                          target2 => { handle: 'h2', stdout: 'hello', stderr: 'warn' } })

      events = []
      callback = proc { |event| events << event }

      results = transport.batch_command([target, target2], 'echo hello', {}, [], &callback)
      expect(results.length).to eq(2)
      results.each { |result| expect(result.value).to eq('stdout' => 'hello', 'stderr' => 'warn', 'merged_output' => 'hellowarn', 'exit_code' => 0) }

      started_targets = events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }
      finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
      expect(started_targets).to contain_exactly(target, target2)
      expect(finished_targets).to contain_exactly(target, target2)
    end

    it 'fetches the output in groups of SHELL_STATUSES_BATCH_SIZE' do
      stub_const('Bolt::Transport::Choria::SHELL_STATUSES_BATCH_SIZE', 1)
      stub_agents([target, target2], %w[rpcutil shell])
      stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      calls = []
      allow(mock_rpc_client).to receive(:statuses) do |args|
        calls << [mock_rpc_client.options[:filter]['identity'].dup, args[:handles]]
        [make_shell_statuses_result(target, 'h1', stdout: 'one'), make_shell_statuses_result(target2, 'h2', stdout: 'two')]
      end

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(calls).to eq([[%w[node1.example.com], ['h1']], [%w[node2.example.com], ['h2']]])
      expect(results.map { |result| result.value['stdout'] }).to contain_exactly('one', 'two')
    end

    it 'fails only the targets of a shell.statuses group whose call fails' do
      stub_const('Bolt::Transport::Choria::SHELL_STATUSES_BATCH_SIZE', 1)
      stub_agents([target, target2], %w[rpcutil shell])
      stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      allow(mock_rpc_client).to receive(:statuses) do
        raise StandardError, 'broker went away' if mock_rpc_client.options[:filter]['identity'] == %w[node2.example.com]

        [make_shell_statuses_result(target, 'h1', stdout: 'one')]
      end

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(results.find { |result| result.target == target }.value['stdout']).to eq('one')
      expect(results.find { |result| result.target == target2 }.error_hash['kind']).to eq('bolt/choria-rpc-failed')
    end

    it 'fails only the targets of a shell.statuses group whose reply it cannot read' do
      stub_const('Bolt::Transport::Choria::SHELL_STATUSES_BATCH_SIZE', 1)
      stub_agents([target, target2], %w[rpcutil shell])
      stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      allow(mock_rpc_client).to receive(:statuses) do
        if mock_rpc_client.options[:filter]['identity'] == %w[node2.example.com]
          [make_rpc_result(sender: target2, data: 'not a hash')]
        else
          [make_shell_statuses_result(target, 'h1', stdout: 'one')]
        end
      end

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(results.find { |result| result.target == target }.value['stdout']).to eq('one')
      expect(results.find { |result| result.target == target2 }.error_hash['kind']).to eq('bolt/choria-result-processing-error')
    end

    it 'returns non-zero exit codes without raising' do
      stub_agents(target, %w[rpcutil shell])
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: '', stderr: 'fail', exitcode: 42)
      stub_shell_kill

      result = transport.batch_command([target], 'exit 42').first
      expect(result.value['exit_code']).to eq(42)
    end

    it 'ends stderr and merged_output of a POSIX target whose command exits with 126 with the noexec hint of the Bash shell' do
      stub_agents(target, %w[rpcutil shell])
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'out', stderr: 'Permission denied', exitcode: 126)

      result = transport.batch_command([target], '/tmp/script.sh').first

      expect(result.value).to include('stderr' => "Permission denied#{Bolt::Shell::Bash::NOEXEC_HINT}",
                                      'merged_output' => "outPermission denied#{Bolt::Shell::Bash::NOEXEC_HINT}")
    end

    it 'adds no noexec hint for a Windows target whose command exits with 126 in a batch with a POSIX target' do
      stub_agents(target, %w[rpcutil shell])
      stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
      stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_status({ target => { handle: 'h1', stderr: 'Access denied', exitcode: 126 },
                          target2 => { handle: 'h2', stderr: 'Access denied', exitcode: 126 } })

      results = transport.batch_command([target, target2], 'C:\script.exe')

      expect(results.find { |result| result.target == target2 }.value['stderr']).to eq('Access denied')
    end

    it 'returns error when shell agent is not available' do
      stub_agents(target, %w[rpcutil bolt_tasks])

      result = transport.batch_command([target], 'echo hello').first
      expect(result.ok?).to be false
      expect(result.error_hash['msg']).to match(/shell.*agent.*not available/)
    end

    it 'asks the targets without the shell agent again in the next command' do
      stub_agents([target, target2], %w[rpcutil])
      first_results = transport.batch_command([target, target2], 'hostname')

      # target has the shell agent now and target2 does not answer
      allow(mock_rpc_client).to receive(:agent_inventory)
        .and_return([make_rpc_result(sender: target, data: { agents: [{ 'agent' => 'shell', 'version' => '1.2.1' }] })])
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'node1')

      results = transport.batch_command([target, target2], 'hostname')

      expect(first_results.map { |result| result.error_hash['kind'] }).to eq(['bolt/choria-agent-not-available'] * 2)
      expect(results.find { |result| result.target == target }.value['stdout']).to eq('node1')
      expect(results.find { |result| result.target == target2 }.error_hash['msg'])
        .to eq('No response from choria://node2.example.com for rpcutil.agent_inventory')
    end

    it 'keeps the platform of a Windows target that is asked again for its agents, and does not ask for the platform again' do
      stub_agents(target, %w[rpcutil], os_family: 'windows')
      transport.batch_command([target], 'hostname')

      allow(mock_rpc_client).to receive(:agent_inventory)
        .and_return([make_rpc_result(sender: target, data: { agents: [{ 'agent' => 'shell', 'version' => '1.2.1' }] })])
      expect(mock_rpc_client).not_to receive(:get_fact)
      started = nil
      allow(mock_rpc_client).to receive(:start) do |args|
        started = args[:command]
        [make_shell_start_result(target)]
      end
      stub_shell_list
      stub_shell_status(stdout: 'node1')

      transport.batch_command([target], 'hostname')

      expect(started).to start_with('powershell.exe -NoProfile -NonInteractive -EncodedCommand ')
    end

    it 'fires error for targets without shell agent' do
      stub_agents(target, %w[rpcutil shell])
      stub_agents(target2, %w[rpcutil])

      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_list({ target => { handle: 'h1' } })
      stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

      results = transport.batch_command([target, target2], 'echo hello')
      expect(results.length).to eq(2)

      ok_results = results.select(&:ok?)
      error_results = results.reject(&:ok?)
      expect(ok_results.length).to eq(1)
      expect(ok_results.first.target).to eq(target)
      expect(error_results.length).to eq(1)
      expect(error_results.first.target).to eq(target2)
      expect(error_results.first.error_hash['msg']).to match(/shell.*agent.*not available/)
    end

    it 'gives every target the error and 1 node_result when the transport refuses an env var name' do
      stub_agents([target, target2], %w[rpcutil shell])
      expect(mock_rpc_client).not_to receive(:start)
      events = []

      options = { env_vars: { 'BAD;NAME' => '1' } }

      results = transport.batch_command([target, target2], 'hostname', options, ['plan.pp', 7]) { |event| events << event }

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash))
        .to all(include('kind' => 'bolt/invalid-env-var-name', 'details' => { 'file' => 'plan.pp', 'line' => 7 }))
      expect(results.map(&:action).uniq).to eq(['command'])
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'keeps the result of a target without the agent and gives the error to the other when the transport refuses an env var name' do
      stub_agents(target, %w[rpcutil shell])
      stub_agents(target2, %w[rpcutil])
      events = []

      results = transport.batch_command([target, target2], 'hostname', { env_vars: { 'BAD;NAME' => '1' } }) { |event| events << event }

      expect(results.to_h { |result| [result.target, result.error_hash['kind']] })
        .to eq(target => 'bolt/invalid-env-var-name', target2 => 'bolt/choria-agent-not-available')
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'returns timeout error when command exceeds command-timeout' do
      stub_agents(target, %w[rpcutil shell])
      stub_shell_start
      stub_shell_kill

      # shell.list always reports the process as still running
      list_data = {
        jobs: { 'test-handle-uuid' => { 'id' => 'test-handle-uuid', 'status' => 'running' } }
      }
      allow(mock_rpc_client).to receive(:list).and_return(
        [make_rpc_result(sender: target, data: list_data)]
      )

      # Force immediate timeout via monotonic clock
      allow(Process).to receive(:clock_gettime).and_return(0, 0, 100)
      inventory.set_config(target, %w[choria command-timeout], 1)

      results = transport.batch_command([target], 'sleep 999', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['kind']).to eq('bolt/choria-command-timeout')
      expect(results.first.error_hash['msg']).to eq('Command timed out after 1 seconds on choria://node1.example.com. ' \
                                                    'The shell agent cannot always stop a command, so it may still be running.')
    end

    describe 'Windows targets' do
      it 'runs the command in a powershell.exe that exits with the exit code of a failing native program' do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')

        captured_cmd = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          captured_cmd = args[:command]
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end
        stub_shell_list
        stub_shell_status(stdout: 'ok')

        transport.batch_command([target], 'hostname', {})
        expect(captured_cmd).to start_with('powershell.exe -NoProfile -NonInteractive -EncodedCommand ')
        script = Base64.decode64(captured_cmd.split.last).force_encoding('UTF-16LE').encode('UTF-8')
        expect(script).to eq("$ProgressPreference = 'SilentlyContinue'\n" \
                             "hostname\r\nif (!$?) { if($LASTEXITCODE) { exit $LASTEXITCODE } else { exit 1 } }")
      end

      it 'starts the command on each platform of a batch in the form of that platform and returns both results' do
        stub_agents(target, %w[rpcutil shell])
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
        starts = record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2')
        stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'posix' }, target2 => { handle: 'h2', stdout: 'windows' } })

        results = transport.batch_command([target2, target], 'hostname', {})

        expect(starts).to contain_exactly(['hostname', ['node1.example.com']],
                                          [windows_command('hostname'), ['node2.example.com']])
        expect(results.to_h { |result| [result.target, result.value['stdout']] }).to eq(target => 'posix', target2 => 'windows')
      end

      it 'starts the command on no platform when the command of a later platform cannot be built' do
        stub_agents(target, %w[rpcutil shell])
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
        expect(mock_rpc_client).not_to receive(:start)

        # The Windows target comes first, and only the POSIX command refuses the NUL character
        results = transport.batch_command([target2, target], 'hostname', { env_vars: { 'VALUE' => "a\0b" } })

        expect(results.map(&:target)).to contain_exactly(target, target2)
        expect(results.map(&:error_hash)).to all(include('msg' => 'NUL character', 'details' => include('class' => 'ArgumentError')))
      end
    end

    describe 'the length limit of the start action' do
      it 'fails a POSIX target whose command is 1 character too long with both lengths and starts nothing' do
        stub_agents(target, %w[rpcutil shell])
        expect(mock_rpc_client).not_to receive(:start)

        result = transport.batch_command([target], 'x' * 10_241).first

        expect(result.error_hash).to include(
          'kind' => 'bolt/choria-command-too-long',
          'msg' => 'The command is 10241 characters long as the shell agent receives it, and the shell agent accepts 10240. ' \
                   'Run it as a script instead.'
        )
      end

      it 'starts a command of exactly the length that the start action accepts' do
        stub_agents(target, %w[rpcutil shell])
        command = 'x' * 10_240
        starts = record_shell_starts('node1.example.com' => 'h1')
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'ok' } })

        result = transport.batch_command([target], command).first

        expect(result.value['stdout']).to eq('ok')
        expect(starts).to eq([[command, ['node1.example.com']]])
      end

      it 'fails a Windows target by the length of its encoded command and starts the command on a POSIX target' do
        stub_agents(target, %w[rpcutil shell])
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
        command = 'x' * 4_000
        starts = record_shell_starts('node1.example.com' => 'h1')
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'posix' } })

        results = transport.batch_command([target2, target], command)

        expect(results.find { |result| result.target == target2 }.error_hash).to include(
          'kind' => 'bolt/choria-command-too-long',
          'msg' => "The command is #{windows_command(command).length} characters long as the shell agent receives it, " \
                   'encoded for powershell.exe, and the shell agent accepts 10240. Run it as a script instead.'
        )
        expect(results.find { |result| result.target == target }.value['stdout']).to eq('posix')
        expect(starts).to eq([[command, ['node1.example.com']]])
      end

      it 'counts the words that run the command as another user toward the limit' do
        stub_agents(target, %w[rpcutil shell])
        expect(mock_rpc_client).not_to receive(:start)
        # Under the limit alone, and over it with sudo and sh -c in front
        command = 'x' * 10_200

        result = transport.batch_command([target], command, { run_as: 'deploy' }).first

        expect(result.error_hash).to include(
          'kind' => 'bolt/choria-command-too-long',
          'msg' => "The command is #{"#{sudo} sh -c #{command}".length} characters long as the shell agent receives it, and the " \
                   'shell agent accepts 10240. Run it as a script instead.'
        )
      end
    end

    describe 'env_vars' do
      before(:each) do
        stub_agents(target, %w[rpcutil shell])
        stub_shell_start
        stub_shell_list
        stub_shell_status(stdout: 'ok')
        stub_shell_kill
      end

      it 'passes env_vars to a command without shell metacharacters straight from /usr/bin/env' do
        expect(mock_rpc_client).to receive(:start) do |args|
          expect(args[:command]).to eq('/usr/bin/env MY_VAR=hello mycommand')
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end

        transport.batch_command([target], 'mycommand', { env_vars: { 'MY_VAR' => 'hello' } })
      end

      it 'runs a command with shell metacharacters in a shell of its own inside /usr/bin/env' do
        expect(mock_rpc_client).to receive(:start) do |args|
          expect(args[:command]).to eq('/usr/bin/env MY_VAR=hello sh -c echo\ \$MY_VAR')
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end

        transport.batch_command([target], 'echo $MY_VAR', { env_vars: { 'MY_VAR' => 'hello' } })
      end

      it 'starts a command without shell metacharacters as the job process itself, so shell.kill reaches it' do
        skip 'Needs a POSIX shell' if Bolt::Util.windows?

        captured_cmd = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          captured_cmd = args[:command]
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end

        Dir.mktmpdir do |dir|
          script = File.join(dir, 'job.sh')
          File.write(script, "#!/bin/sh\necho $$ > pid\nprintenv MY_VAR > var\n")
          File.chmod(0o755, script)

          transport.batch_command([target], script, { env_vars: { 'MY_VAR' => 'hello' } })
          # The shell agent starts the command string the way Process.spawn does
          pid = Process.spawn(captured_cmd, chdir: dir)
          Process.wait(pid)

          expect(File.read(File.join(dir, 'pid')).to_i).to eq(pid)
          expect(File.read(File.join(dir, 'var'))).to eq("hello\n")
        end
      end

      it 'builds a command whose own expansions and compound parts see the variables' do
        skip 'Needs a POSIX shell' if Bolt::Util.windows?

        captured_cmd = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          captured_cmd = args[:command]
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end

        transport.batch_command([target], 'echo "$MY_VAR" && printenv MY_VAR', { env_vars: { 'MY_VAR' => 'hello world' } })
        # The shell agent starts the command string the way Process.spawn does
        expect(IO.popen(captured_cmd, &:read)).to eq("hello world\nhello world\n")
      end

      it 'sets the variables in PowerShell before the unchanged command on Windows targets' do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        captured_cmd = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          captured_cmd = args[:command]
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end

        transport.batch_command([target], '$greeting = $env:MY_VAR; Write-Output $greeting',
                                { env_vars: { 'MY_VAR' => 'hello' } })
        expect(captured_cmd).to eq(windows_command("$env:MY_VAR = 'hello'; $greeting = $env:MY_VAR; Write-Output $greeting"))
      end

      it 'accepts values that are not strings on Windows targets' do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        captured_cmd = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          captured_cmd = args[:command]
          [make_rpc_result(sender: target, data: { handle: 'test-handle-uuid' })]
        end

        transport.batch_command([target], 'mycommand', { env_vars: { 'COUNT' => 5, 'FLAG' => true, 'EMPTY' => nil } })
        expect(captured_cmd).to eq(windows_command("$env:COUNT = '5'; $env:FLAG = 'true'; $env:EMPTY = ''; mycommand"))
      end
    end

    describe 'run_as' do
      let(:command_output) { { 'stdout' => 'ok', 'stderr' => '', 'merged_output' => 'ok', 'exit_code' => 0 } }
      let!(:starts) { record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2') }

      before(:each) do
        stub_agents([target, target2], %w[rpcutil shell])
        stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'ok' }, target2 => { handle: 'h2', stdout: 'ok' } })
      end

      it 'runs the command through sudo as the user, in a shell of its own like the Bash shell' do
        result = transport.batch_command([target], 'hostname', { run_as: 'deploy' }).first

        expect(starts).to eq([["#{sudo} sh -c hostname", ['node1.example.com']]])
        expect(result.value).to eq(command_output)
      end

      it "runs the command as the user of the target's run-as option" do
        inventory.set_config(target, %w[choria run-as], 'deploy')

        transport.batch_command([target], 'hostname', {})

        expect(starts.first.first).to eq("#{sudo} sh -c hostname")
      end

      it "runs the command unchanged for root on the call over another user in the target's run-as option" do
        inventory.set_config(target, %w[choria run-as], 'deploy')

        result = transport.batch_command([target], 'hostname', { run_as: 'root' }).first

        expect(starts.first.first).to eq('hostname')
        expect(result.value).to eq(command_output)
      end

      it 'puts the env vars inside sudo and the shell, like the Bash shell' do
        transport.batch_command([target], 'echo $MY_VAR', { run_as: 'deploy', env_vars: { 'MY_VAR' => 'hello' } })

        expect(starts.first.first).to eq("#{sudo} /usr/bin/env MY_VAR=hello sh -c echo\\ \\$MY_VAR")
      end

      it 'puts run-as-command and the user in place of sudo' do
        inventory.set_config(target, %w[choria run-as-command], %w[sudo -nkSEu])

        transport.batch_command([target], 'hostname', { run_as: 'deploy' })

        expect(starts.first.first).to eq('sudo -nkSEu deploy sh -c hostname')
      end

      it 'puts sudo-executable in place of sudo' do
        inventory.set_config(target, %w[choria sudo-executable], '/usr/local/bin/sudo')

        transport.batch_command([target], 'hostname', { run_as: 'deploy' })

        expect(starts.first.first).to eq("/usr/local/bin/#{sudo} sh -c hostname")
      end

      it 'runs the command on a Windows target without sudo, since run-as has no effect there, like with the PowerShell shell' do
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')

        transport.batch_command([target, target2], 'hostname', { run_as: 'deploy' })

        expect(starts).to contain_exactly(["#{sudo} sh -c hostname", ['node1.example.com']],
                                          [windows_command('hostname'), ['node2.example.com']])
      end
    end

    describe 'error messages' do
      it 'reports agent discovery as failed for every target when it raises before finishing' do
        allow(mock_rpc_client).to receive(:agent_inventory)
          .and_return([make_rpc_result(sender: target, data: { agents: [{ 'agent' => 'shell' }] })])
        allow(transport).to receive(:filter_agents).and_raise(StandardError, 'boom')

        results = transport.batch_command([target, target2], 'hostname', {})

        expect(results.map { |result| [result.error_hash['kind'], result.error_hash['msg']] }).to contain_exactly(
          ['bolt/choria-agent-not-available', 'No agent information available for choria://node1.example.com (agent discovery failed)'],
          ['bolt/choria-agent-not-available', 'No agent information available for choria://node2.example.com (agent discovery failed)']
        )
      end

      it 'includes the actual error from shell.start in the error message' do
        stub_agents(target, %w[rpcutil shell])

        start_result = make_rpc_result(sender: target, statuscode: 5,
                                       statusmsg: 'Unknown action start for agent shell')
        allow(mock_rpc_client).to receive(:start).and_return([start_result])

        results = transport.batch_command([target], 'hostname', {})
        expect(results.length).to eq(1)
        expect(results.first.ok?).to be false
        expect(results.first.error_hash['msg']).to include('Unknown action start for agent shell')
      end

      it 'reports a shell.start reply with statuscode 1 as an RPC error with its status message, without polling' do
        stub_agents(target, %w[rpcutil shell])
        refused = make_rpc_result(sender: target, statuscode: 1,
                                  statusmsg: 'You are not authorized to call this agent or action', data: {})
        allow(mock_rpc_client).to receive(:start).and_return([refused])
        expect(mock_rpc_client).not_to receive(:list)

        results = transport.batch_command([target], 'hostname', {})
        expect(results.length).to eq(1)
        expect(results.first.error_hash['kind']).to eq('bolt/choria-rpc-error')
        expect(results.first.error_hash['msg'])
          .to eq('shell.start on choria://node1.example.com returned RPC error: You are not authorized to call this agent or action (code 1)')
      end

      it 'returns error results for all targets when start raises, without polling' do
        stub_agents(target, %w[rpcutil shell])

        allow(mock_rpc_client).to receive(:start).and_raise(StandardError, 'NATS broker down')
        expect(mock_rpc_client).not_to receive(:list)
        expect(transport).not_to receive(:sleep)

        results = transport.batch_command([target], 'hostname', {})
        expect(results.length).to eq(1)
        expect(results.first.ok?).to be false
        expect(results.first.error_hash['kind']).to eq('bolt/choria-rpc-failed')
        expect(results.first.error_hash['msg']).to match(/NATS broker down/)
      end
    end

    it 'reports why discovery failed when the client cannot make the discovery call' do
      allow(MCollective::RPC::Client).to receive(:new).and_raise(StandardError, 'The Choria client cannot be run as root')

      results = transport.batch_command([target, target2], 'hostname')

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include('kind' => 'bolt/choria-rpc-failed', 'msg' => /The Choria client cannot be run as root/))
    end

    it 'reports the RPC error of a node that answered discovery with one' do
      refused = make_rpc_result(sender: target, statuscode: 1,
                                statusmsg: 'You are not authorized to call this agent or action', data: {})
      allow(mock_rpc_client).to receive(:agent_inventory).and_return([refused])

      result = transport.batch_command([target], 'hostname').first

      expect(result.error_hash).to include('kind' => 'bolt/choria-rpc-error', 'msg' => /You are not authorized to call this agent or action/)
    end
  end

  describe '#run_command' do
    it 'runs the command on the target and returns its result' do
      stub_agents(target, %w[rpcutil shell])
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'hello')

      result = transport.run_command(target, 'hostname')

      expect(result.target).to eq(target)
      expect(result.value).to include('stdout' => 'hello', 'exit_code' => 0)
      expect([result.action, result.object]).to eq(%w[command hostname])
    end

    it 'passes its options to the batch, so the command gets its env vars' do
      stub_agents(target, %w[rpcutil shell])
      stub_shell_list
      stub_shell_status
      expect(mock_rpc_client).to receive(:start) do |args|
        expect(args[:command]).to eq('/usr/bin/env MY_VAR=hello mycommand')
        [make_shell_start_result(target)]
      end

      transport.run_command(target, 'mycommand', { env_vars: { 'MY_VAR' => 'hello' } })
    end

    it 'returns the error of a target without the shell agent as its result' do
      stub_agents(target, %w[rpcutil])

      result = transport.run_command(target, 'hostname')

      expect(result.error_hash).to include('kind' => 'bolt/choria-agent-not-available')
    end
  end

  describe '#batch_script' do
    include_context 'choria multi-target'
    include_context 'choria script file stubs'

    it 'uploads script, makes executable, and runs it on multiple targets' do
      stub_agents([target, target2], %w[rpcutil shell])
      stub_shell_run({ target => {}, target2 => {} })
      stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_status({ target => { handle: 'h1', stdout: 'hello' },
                          target2 => { handle: 'h2', stdout: 'hello' } })

      events = []
      callback = proc { |event| events << event }

      results = transport.batch_script([target, target2], script_path, [], {}, [], &callback)
      expect(results.length).to eq(2)
      results.each { |result| expect(result.value).to eq('stdout' => 'hello', 'stderr' => '', 'merged_output' => 'hello', 'exit_code' => 0) }

      starts = events.select { |event| event[:type] == :node_start }
      finishes = events.select { |event| event[:type] == :node_result }
      expect(starts.length).to eq(2)
      expect(finishes.length).to eq(2)
    end

    it 'gives the user the tmpdir once the script and its run file are staged, and starts the run file through sudo' do
      stub_agents(target, %w[rpcutil shell])
      runs = record_shell_runs
      starts = record_shell_starts('node1.example.com' => 'h1')
      stub_shell_list({ target => { handle: 'h1' } })
      stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

      result = transport.batch_script([target], script_path, [], { run_as: 'deploy' }, []).first

      expect(result.value).to include('stdout' => 'hello')
      expect(uploaded_files(runs.map(&:first)).keys).to eq(%w[/tmp/bolt-choria-test-uuid/test_script.sh /tmp/bolt-choria-test-uuid/bolt_run.sh])
      expect(runs.map(&:first).last(2)).to eq(['chown -R -- deploy /tmp/bolt-choria-test-uuid', 'rm -rf -- /tmp/bolt-choria-test-uuid'])
      expect(starts).to eq([["#{sudo} sh /tmp/bolt-choria-test-uuid/bolt_run.sh", ['node1.example.com']]])
    end

    it "fails a target where the tmpdir cannot be given to the user, with the Bash shell's error, and starts nothing there" do
      stub_agents(target, %w[rpcutil shell])
      runs = []
      allow(mock_rpc_client).to receive(:run) do |args|
        identities = mock_rpc_client.options[:filter]['identity'].dup
        runs << [args[:command], identities]
        failing = args[:command].start_with?('chown')
        identities.map do |identity|
          make_shell_run_result(identity, stderr: failing ? "chown: invalid user: 'deploy'" : '', exitcode: failing ? 1 : 0)
        end
      end
      expect(mock_rpc_client).not_to receive(:start)

      result = transport.batch_script([target], script_path, [], { run_as: 'deploy' }, []).first

      expect(result.error_hash).to include('kind' => 'puppetlabs.tasks/task_file_error',
                                           'msg' => "Could not change owner of '/tmp/bolt-choria-test-uuid' to deploy: " \
                                                    "chown: invalid user: 'deploy'")
      expect(runs.last).to eq(['rm -rf -- /tmp/bolt-choria-test-uuid', ['node1.example.com']])
    end

    it 'gives every target an error result and sends the shell agent nothing when the tmpdir is not an absolute path' do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target, %w[choria tmpdir], 'reltmp')
      inventory.set_config(target2, %w[choria tmpdir], 'reltmp')
      expect(mock_rpc_client).not_to receive(:run)
      expect(mock_rpc_client).not_to receive(:start)
      events = []

      results = transport.batch_script([target, target2], script_path, [], {}, []) { |event| events << event }

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash))
        .to all(include('kind' => 'bolt/validation-error', 'msg' => "Choria tmpdir must be an absolute path, got 'reltmp'"))
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'gives every target an error result and sends the shell agent nothing when the tmpdir option is nil' do
      stub_agents([target, target2], %w[rpcutil shell])
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria tmpdir], nil) }
      expect(mock_rpc_client).not_to receive(:run)
      expect(mock_rpc_client).not_to receive(:start)

      results = transport.batch_script([target, target2], script_path, [], {}, [])

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash))
        .to all(include('kind' => 'bolt/validation-error', 'msg' => "Choria tmpdir must be an absolute path, got ''"))
    end

    it 'keeps the result of a target without the agent and gives the error to the other when the tmpdir is not an absolute path' do
      stub_agents(target, %w[rpcutil shell])
      stub_agents(target2, %w[rpcutil])
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria tmpdir], 'reltmp') }

      results = transport.batch_script([target, target2], script_path, [], {}, [])

      expect(results.to_h { |result| [result.target, result.error_hash['kind']] })
        .to eq(target => 'bolt/validation-error', target2 => 'bolt/choria-agent-not-available')
    end

    describe 'command building' do
      let(:run_commands) { [] }

      before(:each) do
        stub_agents(target, %w[rpcutil shell])
        allow(mock_rpc_client).to receive(:run) do |args|
          run_commands << args[:command]
          [make_shell_run_result(target)]
        end
        stub_shell_start
        stub_shell_list
        stub_shell_status(stdout: 'hello')
        stub_shell_kill
      end

      # The command the script runs with, which reaches the node in the run file
      def script_command
        uploaded_files(run_commands)['/tmp/bolt-choria-test-uuid/bolt_run.sh'].delete_prefix("rm -f -- \"$0\"\nexec ").chomp
      end

      it 'escapes script arguments' do
        transport.batch_script([target], script_path, ['arg with spaces'], {}, [])
        expect(script_command).to include("arg\\ with\\ spaces")
      end

      it 'escapes the user and the tmpdir in the chown command' do
        inventory.set_config(target, %w[choria tmpdir], '/tmp/my dir')

        transport.batch_script([target], script_path, [], { run_as: 'al ice' }, [])
        expect(run_commands).to include('chown -R -- al\ ice /tmp/my\ dir/bolt-choria-test-uuid')
      end

      it 'prepends interpreter when script_interpreter option is set' do
        inventory.set_config(target, %w[choria interpreters .sh], '/usr/local/bin/bash')

        transport.batch_script([target], script_path, [], { script_interpreter: true }, [])
        expect(script_command).to match(%r{/usr/local/bin/bash\s.*/test_script\.sh})
      end

      it 'does not prepend interpreter when script_interpreter option is not set' do
        inventory.set_config(target, %w[choria interpreters .sh], '/usr/local/bin/bash')

        transport.batch_script([target], script_path, [], {}, [])
        expect(script_command).to eq('/tmp/bolt-choria-test-uuid/test_script.sh')
      end

      it 'passes env_vars to the script via /usr/bin/env' do
        transport.batch_script([target], script_path, ['arg'], { env_vars: { 'MY_VAR' => 'hello world' } }, [])
        expect(script_command).to eq('/usr/bin/env MY_VAR=hello\ world /tmp/bolt-choria-test-uuid/test_script.sh arg')
      end

      it 'starts only a command that runs the run file, which contains the arguments and env vars' do
        started = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          started = args[:command]
          [make_shell_start_result(target)]
        end

        transport.batch_script([target], script_path, ['s3cret'], { env_vars: { 'TOKEN' => 'hunter2' } }, [])

        expect(started).to eq('sh /tmp/bolt-choria-test-uuid/bolt_run.sh')
        expect(uploaded_files(run_commands)['/tmp/bolt-choria-test-uuid/bolt_run.sh'])
          .to eq("rm -f -- \"$0\"\nexec /usr/bin/env TOKEN=hunter2 /tmp/bolt-choria-test-uuid/test_script.sh s3cret\n")
      end

      it 'rejects an unsafe env var name before any shell agent call' do
        expect(mock_rpc_client).not_to receive(:run)
        expect(mock_rpc_client).not_to receive(:start)

        result = transport.batch_script([target], script_path, [], { env_vars: { 'MY-VAR' => '1' } }, []).first

        expect(result.error_hash).to include('kind' => 'bolt/invalid-env-var-name', 'msg' => /Unsafe environment variable name 'MY-VAR'/)
      end
    end

    describe 'infrastructure step failures' do
      before(:each) do
        stub_agents([target, target2], %w[rpcutil shell])
      end

      it 'excludes target that fails mkdir and continues with remaining' do
        run_calls = 0
        allow(mock_rpc_client).to receive(:run) do
          run_calls += 1
          if run_calls == 1
            [
              make_rpc_result(sender: target, data: { stdout: '', stderr: '', exitcode: 0 }),
              make_rpc_result(sender: target2, data: { stdout: '', stderr: 'permission denied', exitcode: 1 })
            ]
          else
            [make_rpc_result(sender: target, data: { stdout: '', stderr: '', exitcode: 0 })]
          end
        end

        stub_shell_start({ target => { handle: 'h1' } })
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

        events = []
        results = transport.batch_script([target, target2], script_path, [], {}, [], &proc { |event| events << event })

        expect(results.length).to eq(2)

        ok_results = results.select(&:ok?)
        error_results = results.reject(&:ok?)
        expect(ok_results.length).to eq(1)
        expect(ok_results.first.target).to eq(target)
        expect(error_results.length).to eq(1)
        expect(error_results.first.target).to eq(target2)
        expect(error_results.first.error_hash).to include(
          'kind' => 'puppetlabs.tasks/task_file_error',
          'msg' => 'Could not make tmpdir /tmp/bolt-choria-test-uuid: permission denied'
        )

        started_targets = events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }
        finished_targets = events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }
        expect(started_targets).to contain_exactly(target, target2)
        expect(finished_targets).to contain_exactly(target, target2)
      end

      it 'excludes a target that fails the upload and starts the script on the rest' do
        allow(mock_rpc_client).to receive(:run) do |args|
          failing = args[:command].include?('base64 -d') ? ['node2.example.com'] : []
          mock_rpc_client.options[:filter]['identity'].map do |name|
            exitcode = failing.include?(name) ? 1 : 0
            make_shell_run_result(name, stderr: exitcode.zero? ? '' : 'disk full', exitcode: exitcode)
          end
        end
        started = nil
        allow(mock_rpc_client).to receive(:start) do
          started = mock_rpc_client.options[:filter]['identity'].dup
          [make_shell_start_result(target, handle: 'h1')]
        end
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

        results = transport.batch_script([target, target2], script_path, [], {})

        expect(results.length).to eq(2)
        expect(results.find { |result| result.target == target }.value['stdout']).to eq('hello')
        failed = results.find { |result| result.target == target2 }
        expect(failed.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
        expect(failed.error_hash['msg']).to eq('Could not copy file to /tmp/bolt-choria-test-uuid/test_script.sh: disk full')
        expect(started).to eq(['node1.example.com'])
      end

      it 'excludes a target that fails the chmod and starts the script on the rest' do
        allow(mock_rpc_client).to receive(:run) do |args|
          failing = args[:command].start_with?('chmod u+x') ? ['node2.example.com'] : []
          mock_rpc_client.options[:filter]['identity'].map do |name|
            exitcode = failing.include?(name) ? 1 : 0
            make_shell_run_result(name, stderr: exitcode.zero? ? '' : 'read-only file system', exitcode: exitcode)
          end
        end
        started = nil
        allow(mock_rpc_client).to receive(:start) do
          started = mock_rpc_client.options[:filter]['identity'].dup
          [make_shell_start_result(target, handle: 'h1')]
        end
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

        results = transport.batch_script([target, target2], script_path, [], {})

        expect(results.length).to eq(2)
        expect(results.find { |result| result.target == target }.value['stdout']).to eq('hello')
        failed = results.find { |result| result.target == target2 }
        expect(failed.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
        expect(failed.error_hash['msg']).to eq("Could not make file '/tmp/bolt-choria-test-uuid/test_script.sh' executable: read-only file system")
        expect(started).to eq(['node1.example.com'])
      end

      it 'excludes a target that fails the run file upload and starts the script on the rest' do
        allow(mock_rpc_client).to receive(:run) do |args|
          failing = args[:command].end_with?('/bolt_run.sh') ? ['node2.example.com'] : []
          mock_rpc_client.options[:filter]['identity'].map do |name|
            exitcode = failing.include?(name) ? 1 : 0
            make_shell_run_result(name, stderr: exitcode.zero? ? '' : 'disk full', exitcode: exitcode)
          end
        end
        started = nil
        allow(mock_rpc_client).to receive(:start) do
          started = mock_rpc_client.options[:filter]['identity'].dup
          [make_shell_start_result(target, handle: 'h1')]
        end
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

        results = transport.batch_script([target, target2], script_path, [], {})

        expect(results.find { |result| result.target == target }.value['stdout']).to eq('hello')
        failed = results.find { |result| result.target == target2 }
        expect(failed.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
        expect(failed.error_hash['msg']).to eq('Could not copy file to /tmp/bolt-choria-test-uuid/bolt_run.sh: disk full')
        expect(started).to eq(['node1.example.com'])
      end

      it 'returns all errors when all targets fail infrastructure setup' do
        stub_shell_run({ target => { stderr: 'no space', exitcode: 1 },
                         target2 => { stderr: 'no space', exitcode: 1 } })

        results = transport.batch_script([target, target2], script_path, [], {})
        expect(results.length).to eq(2)
        results.each do |result|
          expect(result.ok?).to be false
          expect(result.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
        end
      end

      it 'keeps the error of the call for a target that does not answer the mkdir' do
        stub_shell_run({ target => { stderr: 'no space', exitcode: 1 } })

        results = transport.batch_script([target, target2], script_path, [], {})

        expect(results.to_h { |result| [result.target, result.error_hash['kind']] })
          .to eq(target => 'puppetlabs.tasks/task_file_error', target2 => 'bolt/choria-no-response')
      end

      it 'removes a generated tmpdir also from a target that did not answer the mkdir' do
        runs = []
        allow(mock_rpc_client).to receive(:run) do |args|
          identities = mock_rpc_client.options[:filter]['identity'].dup
          runs << [args[:command], identities]
          answering = args[:command].start_with?('mkdir') ? identities - ['node2.example.com'] : identities
          answering.map { |identity| make_shell_run_result(identity) }
        end
        stub_shell_start({ target => { handle: 'h1' } })
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

        results = transport.batch_script([target, target2], script_path, [], {})

        expect(results.find { |result| result.target == target2 }.error_hash)
          .to include('kind' => 'bolt/choria-no-response',
                      'msg' => 'No response from choria://node2.example.com for make tmpdir /tmp/bolt-choria-test-uuid')
        expect(runs.last).to eq(['rm -rf -- /tmp/bolt-choria-test-uuid', %w[node1.example.com node2.example.com]])
      end

      it 'removes the tmpdir when the upload of the script is interrupted' do
        commands = []
        allow(mock_rpc_client).to receive(:run) do |args|
          commands << args[:command]
          raise Interrupt if args[:command].include?('base64 -d')

          [make_shell_run_result(target)]
        end

        expect { transport.batch_script([target], script_path, [], {}) }.to raise_error(Interrupt)
        expect(commands.last).to eq('rm -rf -- /tmp/bolt-choria-test-uuid')
      end
    end

    context 'on a Windows target' do
      let(:script_path) { '/tmp/test_script.rb' }

      before(:each) do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      end

      it 'creates the tmpdir, uploads the script and the run file and removes the tmpdir without a chmod' do
        run_commands = []
        allow(mock_rpc_client).to receive(:run) do |args|
          run_commands << args[:command]
          [make_rpc_result(sender: target, data: { exitcode: 0 })]
        end
        start_script = nil
        allow(mock_rpc_client).to receive(:start) do |args|
          start_script = Base64.decode64(args[:command].split.last).force_encoding('UTF-16LE').encode('UTF-8')
          [make_shell_start_result(target, handle: 'h1')]
        end
        stub_shell_list({ target => { handle: 'h1' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' } })

        results = transport.batch_script([target], script_path, ['x y'], {}, [])

        expect(results.first.value['stdout']).to eq('hello')
        scripts = run_commands.map { |command| Base64.decode64(command.split.last).force_encoding('UTF-16LE').encode('UTF-8') }
        expect(scripts).to match([
                                   "$ProgressPreference = 'SilentlyContinue'\n" \
                                   "#{transport.make_tmpdir_command(target, 'C:\Windows\Temp\bolt-choria-test-uuid')}",
                                   a_string_starting_with("$ProgressPreference = 'SilentlyContinue'\n" \
                                                          "[IO.File]::WriteAllBytes('C:\\Windows\\Temp\\bolt-choria-test-uuid\\test_script.rb', "),
                                   a_string_starting_with("$ProgressPreference = 'SilentlyContinue'\n" \
                                                          "[IO.File]::WriteAllBytes('C:\\Windows\\Temp\\bolt-choria-test-uuid\\bolt_run.ps1', "),
                                   "$ProgressPreference = 'SilentlyContinue'\n" \
                                   "Remove-Item -LiteralPath 'C:\\Windows\\Temp\\bolt-choria-test-uuid' -Recurse -Force"
                                 ])
        process = Bolt::Shell::Powershell.execute_process('ruby.exe', ['-S', '"C:\Windows\Temp\bolt-choria-test-uuid\test_script.rb"', '"x y"'])
        expect(uploaded_files(run_commands)['C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1'])
          .to eq(Bolt::Shell::Powershell::Snippets.exit_on_failure(process))
        expect(start_script).to eq("$ProgressPreference = 'SilentlyContinue'\n" \
                                   "$boltRunFile = 'C:\\Windows\\Temp\\bolt-choria-test-uuid\\bolt_run.ps1'; " \
                                   '$boltRunScript = [IO.File]::ReadAllText($boltRunFile); ' \
                                   'Remove-Item -LiteralPath $boltRunFile -Force; & ([ScriptBlock]::Create($boltRunScript))')
      end
    end

    context 'on a POSIX and a Windows target' do
      let(:script_path) { '/tmp/test_script.rb' }

      before(:each) do
        stub_agents(target, %w[rpcutil shell])
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
        stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' }, target2 => { handle: 'h2', stdout: 'hello' } })
      end

      it 'stages the script into a path of its own platform on each platform' do
        runs = record_shell_runs
        stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })

        results = transport.batch_script([target2, target], script_path, [], {}, [])

        uploads = runs.group_by(&:last).transform_values { |commands| uploaded_files(commands.map(&:first)).keys }
        expect(uploads).to eq(%w[node1.example.com] => %w[/tmp/bolt-choria-test-uuid/test_script.rb /tmp/bolt-choria-test-uuid/bolt_run.sh],
                              %w[node2.example.com] => ['C:\Windows\Temp\bolt-choria-test-uuid\test_script.rb',
                                                        'C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1'])
        expect(results.map(&:value)).to all(include('stdout' => 'hello'))
      end

      it 'gives the user the tmpdir and starts the script through sudo only on the POSIX target of a batch that has its Windows target first' do
        runs = record_shell_runs
        starts = record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2')

        transport.batch_script([target2, target], script_path, [], { run_as: 'deploy' }, [])

        windows_scripts = runs.filter_map do |command, identities|
          Base64.decode64(command.split.last).force_encoding('UTF-16LE').encode('UTF-8') if identities == ['node2.example.com']
        end
        expect(runs).to include(['chown -R -- deploy /tmp/bolt-choria-test-uuid', ['node1.example.com']])
        expect(windows_scripts.grep(/chown/)).to be_empty
        expect(starts).to contain_exactly(
          ["#{sudo} sh /tmp/bolt-choria-test-uuid/bolt_run.sh", ['node1.example.com']],
          [transport.powershell_cmd(transport.run_file_command(target2, 'C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1')),
           ['node2.example.com']]
        )
      end

      it 'fails a POSIX target where the tmpdir for the user cannot be made, and runs the script on the Windows target of the batch' do
        stub_shell_run({ target => { stderr: 'no space', exitcode: 1 }, target2 => {} })
        stub_shell_start({ target2 => { handle: 'h2' } })

        results = transport.batch_script([target, target2], script_path, [], { run_as: 'deploy' }, [])

        expect(results.find { |result| result.target == target }.error_hash['msg'])
          .to eq('Could not make tmpdir /tmp/bolt-choria-test-uuid: no space')
        expect(results.find { |result| result.target == target2 }.value).to include('stdout' => 'hello')
      end

      it 'uploads the run file of every platform before it starts the script on any' do
        handles = { 'node1.example.com' => 'h1', 'node2.example.com' => 'h2' }
        calls = []
        allow(mock_rpc_client).to receive(:run) do |args|
          calls << [:run, args[:command]]
          mock_rpc_client.options[:filter]['identity'].map { |identity| make_shell_run_result(identity) }
        end
        allow(mock_rpc_client).to receive(:start) do
          calls << [:start]
          mock_rpc_client.options[:filter]['identity'].map { |identity| make_shell_start_result(identity, handle: handles[identity]) }
        end

        transport.batch_script([target2, target], script_path, [], {}, [])

        before_first_start = calls.take_while { |call| call.first == :run }.map(&:last)
        expect(uploaded_files(before_first_start).keys)
          .to include('/tmp/bolt-choria-test-uuid/bolt_run.sh', 'C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1')
      end

      context 'with a script whose extension Windows targets do not accept by default' do
        let(:script_path) { '/tmp/test_script.py' }
        let!(:runs) { record_shell_runs }

        before(:each) { record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2') }

        it 'gives the Windows target the refusal of the PowerShell shell, sends it nothing, and runs the script on the POSIX target' do
          events = []

          results = transport.batch_script([target2, target], script_path, [], {}, ['plan.pp', 7]) { |event| events << event }

          expect(results.find { |result| result.target == target2 }.error_hash).to eq(
            'kind' => 'puppetlabs.tasks/task_file_error', 'issue_code' => 'FILETYPE_ERROR', 'details' => { 'file' => 'plan.pp', 'line' => 7 },
            'msg' => "File extension .py is not enabled, to run it please add to 'choria: extensions'"
          )
          expect(results.find { |result| result.target == target }.value).to include('stdout' => 'hello')
          expect(runs.map(&:last).uniq).to eq([['node1.example.com']])
          expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
        end

        it 'runs the script on both targets when the extensions option contains its extension' do
          [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria extensions], ['py']) }

          results = transport.batch_script([target2, target], script_path, [], {}, [])

          expect(results.map(&:value)).to all(include('stdout' => 'hello'))
          expect(runs.map(&:last).uniq).to contain_exactly(['node1.example.com'], ['node2.example.com'])
        end
      end
    end

    context 'with a PowerShell script and pwsh_params' do
      let(:script_path) { '/tmp/test_script.ps1' }

      it 'passes the hash as named parameters on a Windows target and runs the script without them on a POSIX target' do
        stub_agents(target, %w[rpcutil shell])
        stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
        run_commands = []
        allow(mock_rpc_client).to receive(:run) do |args|
          run_commands << args[:command]
          mock_rpc_client.options[:filter]['identity'].map { |identity| make_shell_run_result(identity) }
        end
        stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        stub_shell_status({ target => { handle: 'h1', stdout: 'hello' }, target2 => { handle: 'h2', stdout: 'hello' } })
        options = { pwsh_params: { 'Name' => 'value', 'Password' => make_sensitive('s3cret') }, env_vars: { 'MY_VAR' => 'v' } }

        transport.batch_script([target, target2], script_path, [], options, [])

        files = uploaded_files(run_commands)
        windows_run_file = files['C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1']
        expect(windows_run_file).to include("\n$env:MY_VAR = 'v'; $private:tempArgs = ")
        expect(windows_run_file).to include('& "C:\Windows\Temp\bolt-choria-test-uuid\test_script.ps1" @taskArgs')
        expect(JSON.parse(Base64.decode64(windows_run_file[/FromBase64String\('([^']*)'\)/, 1])))
          .to eq('Name' => 'value', 'Password' => 's3cret')
        expect(files['/tmp/bolt-choria-test-uuid/bolt_run.sh'])
          .to eq("rm -f -- \"$0\"\nexec /usr/bin/env MY_VAR=v /tmp/bolt-choria-test-uuid/test_script.ps1\n")
      end
    end
  end

  describe '#run_script' do
    include_context 'choria script file stubs'

    it 'runs the script on the target with its arguments and returns its result' do
      stub_agents(target, %w[rpcutil shell])
      run_commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        run_commands << args[:command]
        [make_shell_run_result(target)]
      end
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'hello')

      result = transport.run_script(target, script_path, ['arg with spaces'])

      expect(result.target).to eq(target)
      expect(result.value).to include('stdout' => 'hello', 'exit_code' => 0)
      expect([result.action, result.object]).to eq(['script', script_path])
      expect(uploaded_files(run_commands)['/tmp/bolt-choria-test-uuid/bolt_run.sh']).to include('arg\ with\ spaces')
    end

    it 'raises when the node cannot make the tmpdir, like the other transports do, and starts nothing' do
      stub_agents(target, %w[rpcutil shell])
      inventory.set_config(target, %w[choria tmpdir], '/missing')
      stub_shell_run(stderr: "mkdir: cannot create directory '/missing/bolt-choria-test-uuid': No such file or directory\n", exitcode: 1)
      expect(mock_rpc_client).not_to receive(:start)

      expect { transport.run_script(target, script_path, []) }
        .to raise_error(Bolt::Node::FileError, %r{\ACould not make tmpdir /missing/bolt-choria-test-uuid: mkdir: cannot create directory})
    end

    it 'raises when the node cannot make the script executable, like the other transports do' do
      stub_agents(target, %w[rpcutil shell])
      allow(mock_rpc_client).to receive(:run) do |args|
        exitcode = args[:command].start_with?('chmod u+x') ? 1 : 0
        [make_shell_run_result(target, stderr: exitcode.zero? ? '' : 'read-only file system', exitcode: exitcode)]
      end
      expect(mock_rpc_client).not_to receive(:start)

      expect { transport.run_script(target, script_path, []) }
        .to raise_error(Bolt::Node::FileError, "Could not make file '/tmp/bolt-choria-test-uuid/test_script.sh' executable: read-only file system")
    end

    it 'raises the refusal of the PowerShell shell, with its issue code, for a script whose extension a Windows target does not accept' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')

      expect { transport.run_script(target, script_path, []) }.to raise_error(Bolt::Node::FileError) { |error|
        expect(error.message).to eq("File extension .sh is not enabled, to run it please add to 'choria: extensions'")
        expect(error.issue_code).to eq('FILETYPE_ERROR')
      }
    end
  end

  describe '#run_task_via_shell' do
    before(:each) do
      inventory.set_config(target, %w[choria task-agent], 'shell')
      stub_agents(target, %w[rpcutil shell])
      stub_shell_run
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: '{"result":"ok"}')
      stub_shell_kill

      allow(File).to receive(:binread).and_call_original
      allow(File).to receive(:binread).with(task_executable).and_return(task_content)
      allow(File).to receive(:basename).and_call_original
      allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
    end

    it 'uploads task file, makes executable, and runs it' do
      result = transport.batch_task([target], task, {}).first
      expect(result.value).to eq('result' => 'ok')
    end

    it 'gives the user the tmpdir once the task is staged, and starts its run file through sudo' do
      runs = record_shell_runs
      starts = record_shell_starts('node1.example.com' => 'test-handle-uuid')

      result = transport.batch_task([target], task, {}, { run_as: 'deploy' }).first

      expect(result.value).to eq('result' => 'ok')
      expect(runs.map(&:first).last(2)).to eq(['chown -R -- deploy /tmp/bolt-choria-test-uuid', 'rm -rf -- /tmp/bolt-choria-test-uuid'])
      expect(starts).to eq([["#{sudo} sh /tmp/bolt-choria-test-uuid/bolt_run.sh", ['node1.example.com']]])
    end

    it "excludes a target where the tmpdir cannot be given to the user, with the Bash shell's error, and starts the task on the rest" do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      allow(mock_rpc_client).to receive(:run) do |args|
        failing = args[:command].start_with?('chown') ? ['node2.example.com'] : []
        mock_rpc_client.options[:filter]['identity'].map do |name|
          exitcode = failing.include?(name) ? 1 : 0
          make_shell_run_result(name, stderr: exitcode.zero? ? '' : "chown: invalid user: 'deploy'", exitcode: exitcode)
        end
      end
      starts = record_shell_starts('node1.example.com' => 'test-handle-uuid')

      results = transport.batch_task([target, target2], task, {}, { run_as: 'deploy' })

      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      failed = results.find { |result| result.target == target2 }
      expect(failed.error_hash).to include('kind' => 'puppetlabs.tasks/task_file_error',
                                           'msg' => "Could not change owner of '/tmp/bolt-choria-test-uuid' to deploy: " \
                                                    "chown: invalid user: 'deploy'")
      expect(starts.map(&:last)).to eq([['node1.example.com']])
    end

    it "gives the user of the targets' run-as option the tmpdir and starts the task through sudo only on the POSIX target of a batch" do
      stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria run-as], 'deploy') }
      allow(File).to receive(:binread).with('/path/to/crosstask.ps1').and_return('Write-Output ok')
      allow(File).to receive(:binread).with('/path/to/crosstask.sh').and_return(task_content)
      runs = record_shell_runs
      starts = record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2')
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_status({ target => { handle: 'h1', stdout: '{}' }, target2 => { handle: 'h2', stdout: '{}' } })

      transport.batch_task([target, target2], cross_platform_task, {})

      windows_scripts = runs.filter_map do |command, identities|
        Base64.decode64(command.split.last).force_encoding('UTF-16LE').encode('UTF-8') if identities == ['node2.example.com']
      end
      expect(runs).to include(['chown -R -- deploy /tmp/bolt-choria-test-uuid', ['node1.example.com']])
      expect(windows_scripts.grep(/chown/)).to be_empty
      expect(starts).to contain_exactly(
        ["#{sudo} sh /tmp/bolt-choria-test-uuid/bolt_run.sh", ['node1.example.com']],
        [transport.powershell_cmd(transport.run_file_command(target2, 'C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1')), ['node2.example.com']]
      )
    end

    it 'gives the target an error result and sends the shell agent nothing when the tmpdir is not an absolute path' do
      inventory.set_config(target, %w[choria tmpdir], 'reltmp')
      expect(mock_rpc_client).not_to receive(:run)
      expect(mock_rpc_client).not_to receive(:start)

      result = transport.batch_task([target], task, {}).first

      expect(result.error_hash).to include('kind' => 'bolt/validation-error', 'msg' => "Choria tmpdir must be an absolute path, got 'reltmp'")
    end

    it 'removes the tmpdir when an upload is interrupted' do
      commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        commands << args[:command]
        raise Interrupt if args[:command].include?('base64 -d')

        [make_rpc_result(sender: target, data: { exitcode: 0 })]
      end

      expect { transport.batch_task([target], task, {}) }.to raise_error(Interrupt)
      expect(commands.last).to eq('rm -rf -- /tmp/bolt-choria-test-uuid')
    end

    it 'removes the tmpdir when building the task command raises after the uploads' do
      commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        commands << args[:command]
        [make_rpc_result(sender: target, data: { exitcode: 0 })]
      end

      result = transport.batch_task([target], task, { 'a;b' => 'value' }).first

      expect(result.error_hash).to include('kind' => 'bolt/invalid-env-var-name',
                                           'msg' => /Unsafe environment variable name 'PT_a;b' in task argument/)
      expect(commands.last).to eq('rm -rf -- /tmp/bolt-choria-test-uuid')
    end

    it 'creates, uses and removes the tmpdir it generated' do
      allow(SecureRandom).to receive(:uuid).and_return('uuid-1', 'uuid-2')
      commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        commands << args[:command]
        [make_rpc_result(sender: target, data: { exitcode: 0 })]
      end
      start_command = nil
      allow(mock_rpc_client).to receive(:start) do |args|
        start_command = args[:command]
        [make_shell_start_result(target)]
      end

      transport.batch_task([target], task, {})

      expect(commands).to match([
                                  'mkdir -m 700 /tmp/bolt-choria-uuid-1',
                                  a_string_matching(%r{\| base64 -d > /tmp/bolt-choria-uuid-1/mytask\.sh\z}),
                                  'chmod u+x /tmp/bolt-choria-uuid-1/mytask.sh',
                                  a_string_matching(%r{\| base64 -d > /tmp/bolt-choria-uuid-1/bolt_run\.sh\z}),
                                  'rm -rf -- /tmp/bolt-choria-uuid-1'
                                ])
      expect(start_command).to eq('sh /tmp/bolt-choria-uuid-1/bolt_run.sh')
      expect(uploaded_files(commands)['/tmp/bolt-choria-uuid-1/bolt_run.sh']).to include('/tmp/bolt-choria-uuid-1/mytask.sh')
    end

    it 'runs a task that takes its input from stdin as a pipeline in the run file' do
      commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        commands << args[:command]
        [make_shell_run_result(target)]
      end

      transport.batch_task([target], task, { 'name' => 'value' })

      expect(uploaded_files(commands)['/tmp/bolt-choria-test-uuid/bolt_run.sh'].lines.last)
        .to start_with("printf '%s' ").and include('| /usr/bin/env PT_name=value /tmp/bolt-choria-test-uuid/mytask.sh')
    end

    it 'runs a task that takes its input from env vars in place of sh' do
      env_task = Bolt::Task.new(task_name, { 'input_method' => 'environment' },
                                [{ 'name' => 'mytask.sh', 'path' => task_executable }])
      commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        commands << args[:command]
        [make_shell_run_result(target)]
      end

      transport.batch_task([target], env_task, { 'name' => 'value' })

      expect(uploaded_files(commands)['/tmp/bolt-choria-test-uuid/bolt_run.sh'].lines.last)
        .to eq("exec /usr/bin/env PT_name=value /tmp/bolt-choria-test-uuid/mytask.sh\n")
    end

    it 'excludes a target that fails the run file upload and starts the task on the rest' do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      allow(mock_rpc_client).to receive(:run) do |args|
        failing = args[:command].end_with?('/bolt_run.sh') ? ['node2.example.com'] : []
        mock_rpc_client.options[:filter]['identity'].map do |name|
          exitcode = failing.include?(name) ? 1 : 0
          make_shell_run_result(name, stderr: exitcode.zero? ? '' : 'disk full', exitcode: exitcode)
        end
      end
      started = nil
      allow(mock_rpc_client).to receive(:start) do
        started = mock_rpc_client.options[:filter]['identity'].dup
        [make_shell_start_result(target)]
      end

      results = transport.batch_task([target, target2], task, {})

      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      failed = results.find { |result| result.target == target2 }
      expect(failed.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
      expect(failed.error_hash['msg']).to eq('Could not copy file to /tmp/bolt-choria-test-uuid/bolt_run.sh: disk full')
      expect(started).to eq(['node1.example.com'])
    end

    it 'removes a generated tmpdir also from a target that did not answer the mkdir' do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      runs = []
      allow(mock_rpc_client).to receive(:run) do |args|
        identities = mock_rpc_client.options[:filter]['identity'].dup
        runs << [args[:command], identities]
        answering = args[:command].start_with?('mkdir') ? identities - ['node2.example.com'] : identities
        answering.map { |identity| make_shell_run_result(identity) }
      end

      results = transport.batch_task([target, target2], task, {})

      expect(results.find { |result| result.target == target2 }.error_hash)
        .to include('kind' => 'bolt/choria-no-response',
                    'msg' => 'No response from choria://node2.example.com for make tmpdir /tmp/bolt-choria-test-uuid')
      expect(runs.last).to eq(['rm -rf -- /tmp/bolt-choria-test-uuid', %w[node1.example.com node2.example.com]])
    end

    it 'stages the task and starts it once for targets with different arguments, each with its own run file' do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      handles = { 'node1.example.com' => 'h1', 'node2.example.com' => 'h2' }
      runs = record_shell_runs
      starts = []
      allow(mock_rpc_client).to receive(:start) do
        starts << mock_rpc_client.options[:filter]['identity'].dup
        starts.last.map { |identity| make_shell_start_result(identity, handle: handles[identity]) }
      end
      lists = []
      allow(mock_rpc_client).to receive(:list) do
        lists << mock_rpc_client.options[:filter]['identity'].dup
        lists.last.map { |identity| make_shell_list_result(identity, handles[identity]) }
      end
      stub_shell_status({ target => { handle: 'h1', stdout: '{"result":"ok"}' },
                          target2 => { handle: 'h2', stdout: '{"result":"ok"}' } })
      both = %w[node1.example.com node2.example.com]

      results = transport.batch_task_with([target, target2], task, { target => { 'param' => 'value1' }, target2 => { 'param' => 'value2' } })

      expect(runs).to match([
                              ['mkdir -m 700 /tmp/bolt-choria-test-uuid', both],
                              [a_string_ending_with('| base64 -d > /tmp/bolt-choria-test-uuid/mytask.sh'), both],
                              ['chmod u+x /tmp/bolt-choria-test-uuid/mytask.sh', both],
                              [a_string_ending_with('| base64 -d > /tmp/bolt-choria-test-uuid/bolt_run.sh'), ['node1.example.com']],
                              [a_string_ending_with('| base64 -d > /tmp/bolt-choria-test-uuid/bolt_run.sh'), ['node2.example.com']],
                              ['rm -rf -- /tmp/bolt-choria-test-uuid', both]
                            ])
      run_files = runs[3..4].map { |command, _identities| uploaded_files([command])['/tmp/bolt-choria-test-uuid/bolt_run.sh'] }
      expect(run_files).to match([include('PT_param=value1'), include('PT_param=value2')])
      expect(starts).to eq([both])
      expect(lists).to eq([both])
      expect(results.map(&:value)).to eq([{ 'result' => 'ok' }] * 2)
    end

    it 'starts the task on no target and removes both tmpdirs when a later implementation takes its input from env vars and a ' \
       'parameter name cannot be an env var' do
      stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      # The Windows implementation builds its command, since it takes its input on stdin
      stdin_and_env_task = Bolt::Task.new(
        'mymod::crosstask',
        { 'implementations' => [
          { 'name' => 'crosstask.ps1', 'requirements' => ['powershell'], 'input_method' => 'stdin' },
          { 'name' => 'crosstask.sh', 'requirements' => ['shell'], 'input_method' => 'environment' }
        ] },
        cross_platform_task.files
      )
      allow(File).to receive(:binread).with('/path/to/crosstask.ps1').and_return('Write-Output ok')
      allow(File).to receive(:binread).with('/path/to/crosstask.sh').and_return(task_content)
      runs = []
      allow(mock_rpc_client).to receive(:run) do |args|
        identities = mock_rpc_client.options[:filter]['identity'].dup
        command = args[:command]
        command = Base64.decode64(command.split.last).force_encoding('UTF-16LE').encode('UTF-8') if command.start_with?('powershell.exe ')
        runs << [command, identities]
        identities.map { |identity| make_shell_run_result(identity) }
      end
      expect(mock_rpc_client).not_to receive(:start)
      # The Windows target comes first, so its implementation is the first group
      results = transport.batch_task([target2, target], stdin_and_env_task, { 'a;b' => 'value' })

      expect(results.map { |result| result.error_hash['kind'] }).to eq(['bolt/invalid-env-var-name'] * 2)
      expect(runs.last(2)).to contain_exactly(["$ProgressPreference = 'SilentlyContinue'\n" \
                                               "Remove-Item -LiteralPath 'C:\\Windows\\Temp\\bolt-choria-test-uuid' -Recurse -Force",
                                               ['node2.example.com']],
                                              ['rm -rf -- /tmp/bolt-choria-test-uuid', ['node1.example.com']])
    end

    it 'stages a run file of its own platform on each platform of an implementation that both select' do
      stub_agents(target2, %w[rpcutil shell], os_family: 'windows')
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      ruby_task = Bolt::Task.new('mymod::rubytask', { 'input_method' => 'both' }, [{ 'name' => 'rubytask.rb', 'path' => '/path/to/rubytask.rb' }])
      allow(File).to receive(:binread).with('/path/to/rubytask.rb').and_return('puts "{}"')
      runs = record_shell_runs
      record_shell_starts('node1.example.com' => 'h1', 'node2.example.com' => 'h2')
      stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
      stub_shell_status({ target => { handle: 'h1', stdout: '{}' }, target2 => { handle: 'h2', stdout: '{}' } })

      results = transport.batch_task([target2, target], ruby_task, {})

      files = runs.group_by(&:last).transform_values { |commands| uploaded_files(commands.map(&:first)) }
      expect(files).to match(
        %w[node1.example.com] => include('/tmp/bolt-choria-test-uuid/bolt_run.sh' => include('/tmp/bolt-choria-test-uuid/rubytask.rb')),
        %w[node2.example.com] => include('C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1' =>
                                         include(%(& 'ruby.exe' '-S' '"C:\\Windows\\Temp\\bolt-choria-test-uuid\\rubytask.rb"')))
      )
      expect(results.map(&:value)).to eq([{}, {}])
    end

    it 'adds the tmpdir to the PSModulePath of a task with extra files on a Windows target, and not the directory of the task file' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      module_task = Bolt::Task.new('mymod::pstask', { 'files' => ['other/files/Helper.psm1'] },
                                   [{ 'name' => 'pstask.ps1', 'path' => '/path/to/pstask.ps1' },
                                    { 'name' => 'other/files/Helper.psm1', 'path' => '/path/to/Helper.psm1' }])
      %w[/path/to/pstask.ps1 /path/to/Helper.psm1].each { |path| allow(File).to receive(:binread).with(path).and_return('content') }
      runs = record_shell_runs

      transport.batch_task([target], module_task, {})

      run_file = uploaded_files(runs.map(&:first))['C:\Windows\Temp\bolt-choria-test-uuid\bolt_run.ps1']
      expect(run_file).to include(%(\n$env:PSModulePath += ";C:\\Windows\\Temp\\bolt-choria-test-uuid"\n))
      expect(run_file).to include('& "C:\Windows\Temp\bolt-choria-test-uuid\mymod\tasks\pstask.ps1" @taskArgs')
    end

    it 'sends no poll and does not sleep when no target gets past the mkdir' do
      stub_shell_run(stderr: 'no space', exitcode: 1)
      expect(mock_rpc_client).not_to receive(:start)
      expect(mock_rpc_client).not_to receive(:list)
      expect(transport).not_to receive(:sleep)

      results = transport.batch_task([target], task, {})

      expect(results.length).to eq(1)
      expect(results.first.error_hash).to include(
        'kind' => 'puppetlabs.tasks/task_file_error',
        'msg' => 'Could not make tmpdir /tmp/bolt-choria-test-uuid: no space'
      )
    end

    it 'excludes a target that fails the task upload and starts the task on the rest' do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      allow(mock_rpc_client).to receive(:run) do |args|
        failing = args[:command].include?('base64 -d') ? ['node2.example.com'] : []
        mock_rpc_client.options[:filter]['identity'].map do |name|
          exitcode = failing.include?(name) ? 1 : 0
          make_shell_run_result(name, stderr: exitcode.zero? ? '' : 'disk full', exitcode: exitcode)
        end
      end
      started = nil
      allow(mock_rpc_client).to receive(:start) do
        started = mock_rpc_client.options[:filter]['identity'].dup
        [make_shell_start_result(target)]
      end

      results = transport.batch_task([target, target2], task, {})

      expect(results.length).to eq(2)
      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      failed = results.find { |result| result.target == target2 }
      expect(failed.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
      expect(failed.error_hash['msg']).to eq('Could not copy file to /tmp/bolt-choria-test-uuid/mytask.sh: disk full')
      expect(started).to eq(['node1.example.com'])
    end

    it 'excludes a target that fails the task chmod and starts the task on the rest' do
      stub_agents([target, target2], %w[rpcutil shell])
      inventory.set_config(target2, %w[choria task-agent], 'shell')
      allow(mock_rpc_client).to receive(:run) do |args|
        failing = args[:command].start_with?('chmod u+x') ? ['node2.example.com'] : []
        mock_rpc_client.options[:filter]['identity'].map do |name|
          exitcode = failing.include?(name) ? 1 : 0
          make_shell_run_result(name, stderr: exitcode.zero? ? '' : 'read-only file system', exitcode: exitcode)
        end
      end
      started = nil
      allow(mock_rpc_client).to receive(:start) do
        started = mock_rpc_client.options[:filter]['identity'].dup
        [make_shell_start_result(target)]
      end

      results = transport.batch_task([target, target2], task, {})

      expect(results.length).to eq(2)
      expect(results.find { |result| result.target == target }.value).to eq('result' => 'ok')
      failed = results.find { |result| result.target == target2 }
      expect(failed.error_hash['kind']).to eq('puppetlabs.tasks/task_file_error')
      expect(failed.error_hash['msg']).to eq("Could not make file '/tmp/bolt-choria-test-uuid/mytask.sh' executable: read-only file system")
      expect(started).to eq(['node1.example.com'])
    end

    it 'reports a failed mkdir of the task subdirectories as a file error' do
      extra_task = Bolt::Task.new(
        task_name,
        { 'input_method' => 'both', 'files' => ['mymod/lib/helper.rb'] },
        [
          { 'name' => 'mytask.sh', 'path' => task_executable },
          { 'name' => 'mymod/lib/helper.rb', 'path' => '/path/to/mymod/lib/helper.rb' }
        ]
      )
      allow(File).to receive(:binread).with('/path/to/mymod/lib/helper.rb').and_return('# helper')
      run_calls = 0
      allow(mock_rpc_client).to receive(:run) do
        run_calls += 1
        exitcode = run_calls == 2 ? 1 : 0
        [make_shell_run_result(target, stderr: exitcode.zero? ? '' : 'no space', exitcode: exitcode)]
      end
      expect(mock_rpc_client).not_to receive(:start)

      result = transport.batch_task([target], extra_task, {}).first

      expect(result.error_hash).to include(
        'kind' => 'puppetlabs.tasks/task_file_error',
        'msg' => "Could not create subdirectories in '/tmp/bolt-choria-test-uuid': no space"
      )
    end

    # Command-building details (stdin/environment/both input methods,
    # JSON serialization, interpreter selection) are covered by the
    # pure function tests for #build_task_command in command_builders_spec.

    it 'does not mutate the original arguments hash' do
      original_args = { 'key' => 'value' }
      original_args_dup = original_args.dup

      extra_task = Bolt::Task.new(
        task_name,
        { 'input_method' => 'both', 'files' => ['mymod/lib/helper.rb'] },
        [
          { 'name' => 'mytask.sh', 'path' => task_executable },
          { 'name' => 'mymod/lib/helper.rb', 'path' => '/path/to/mymod/lib/helper.rb' }
        ]
      )
      allow(File).to receive(:binread).with('/path/to/mymod/lib/helper.rb').and_return('# helper')

      transport.batch_task([target], extra_task, original_args)

      expect(original_args).to eq(original_args_dup)
    end

    it 'handles tasks with extra files' do
      extra_task = Bolt::Task.new(
        task_name,
        { 'input_method' => 'both', 'files' => ['mymod/lib/helper.rb'] },
        [
          { 'name' => 'mytask.sh', 'path' => task_executable },
          { 'name' => 'mymod/lib/helper.rb', 'path' => '/path/to/mymod/lib/helper.rb' }
        ]
      )
      allow(File).to receive(:binread).with('/path/to/mymod/lib/helper.rb').and_return('# helper')

      result = transport.batch_task([target], extra_task, {}).first
      expect(result.ok?).to be true
      expect(result.value).to eq('result' => 'ok')
    end
  end

  describe '#shell_run' do
    before(:each) do
      transport.configure_client(target)
    end

    it 'returns empty hash when all targets succeed' do
      stub_shell_run({ target => {}, target2 => {} })

      failures = transport.shell_run([target, target2], 'echo ok',
                                     description: 'test')
      expect(failures).to be_empty
    end

    it 'returns failures for non-responding targets' do
      stub_shell_run({ target => {} })

      failures = transport.shell_run([target, target2], 'echo ok',
                                     description: 'test')
      expect(failures.keys).to eq([target2])
      expect(failures[target2][:error]).to match(/No response/)
    end

    it 'returns failures for non-zero exit codes' do
      stub_shell_run({ target => {},
                       target2 => { exitcode: 1, stderr: 'Permission denied' } })

      failures = transport.shell_run([target, target2], 'mkdir /foo',
                                     description: 'make directory /foo')
      expect(failures.keys).to eq([target2])
      expect(failures[target2]).to include(error: 'Could not make directory /foo: Permission denied',
                                           error_kind: 'puppetlabs.tasks/task_file_error')
    end

    it 'returns all targets as failed when RPC call raises' do
      allow(mock_rpc_client).to receive(:run).and_raise(StandardError, 'NATS timeout')

      failures = transport.shell_run([target, target2], 'echo ok',
                                     description: 'test')
      expect(failures.keys).to contain_exactly(target, target2)
      expect(failures[target][:error]).to match(/NATS timeout/)
    end

    it 'returns failures for non-zero RPC statuscodes' do
      allow(mock_rpc_client).to receive(:run).and_return([
                                                           make_shell_run_result(target),
                                                           make_rpc_result(sender: target2, statuscode: 5,
                                                                           statusmsg: 'Authorization denied', data: {})
                                                         ])

      failures = transport.shell_run([target, target2], 'echo ok',
                                     description: 'test')
      expect(failures.keys).to eq([target2])
      expect(failures[target2][:error]).to match(/test on .+ returned RPC error: Authorization denied/)
    end
  end

  describe '#shell_start' do
    before(:each) do
      transport.configure_client(target)
    end

    it 'returns error output hashes for all targets when RPC call raises' do
      allow(mock_rpc_client).to receive(:start).and_raise(StandardError, 'NATS connection lost')

      pending_map, errors = transport.shell_start([target, target2], 'echo hi')
      expect(pending_map).to be_empty
      expect(errors.length).to eq(2)
      errors.each_value do |output|
        expect(output[:error_kind]).to eq('bolt/choria-rpc-failed')
        expect(output[:error]).to match(/NATS connection lost/)
      end
    end

    it 'handles nil data from shell.start gracefully' do
      stub_agents(target, %w[rpcutil shell])

      start_result = make_rpc_result(sender: target, statuscode: 0, data: nil)
      allow(mock_rpc_client).to receive(:start).and_return([start_result])

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['msg']).to match(/no handle/)
    end
  end

  describe '#upload_file_content' do
    before(:each) do
      transport.configure_client(target)
    end

    it 'base64-encodes content and runs via shell_run' do
      content = "binary\x00content\nwith\tnewlines"

      allow(mock_rpc_client).to receive(:run) do |args|
        expect(args[:command]).to match(%r{printf '%s' .+ \| base64 -d > /remote/path})
        [make_rpc_result(sender: target, data: { stdout: '', stderr: '', exitcode: 0 })]
      end

      failures = transport.upload_file_content([target], content, '/remote/path')
      expect(failures).to be_empty
    end

    it 'returns failures from underlying shell_run' do
      allow(mock_rpc_client).to receive(:run).and_return([
                                                           make_rpc_result(sender: target,
                                                                           data: { stdout: '', stderr: 'disk full', exitcode: 1 })
                                                         ])

      failures = transport.upload_file_content([target], 'data', '/remote/path')
      expect(failures).to have_key(target)
      expect(failures[target][:error]).to match(/disk full/)
    end

    it 'writes an empty file for empty content' do
      commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        commands << args[:command]
        [make_shell_run_result(target)]
      end

      transport.upload_file_content([target], '', '/tmp/dir/file')

      expect(commands).to eq(["printf '%s' '' | base64 -d > /tmp/dir/file"])
    end

    context 'with content larger than 1 chunk' do
      before(:each) do
        stub_const('Bolt::Transport::Choria::POSIX_UPLOAD_CHUNK_BYTES', 4)
        stub_const('Bolt::Transport::Choria::WINDOWS_UPLOAD_CHUNK_BYTES', 4)
        # With the real limit, content this small would go in 1 request
        allow(transport).to receive(:ddl_input_limit).with('shell', 'run', :command).and_return(20)
      end

      it 'uploads it in pieces that rebuild the whole file' do
        skip 'Needs a POSIX shell' if Bolt::Util.windows?

        content = "binary \x00\xFF and text"
        Dir.mktmpdir do |dir|
          destination = File.join(dir, 'file')
          commands = []
          allow(mock_rpc_client).to receive(:run) do |args|
            commands << args[:command]
            # The shell agent starts the command string the way system does
            system(args[:command], exception: true)
            [make_shell_run_result(target)]
          end

          expect(transport.upload_file_content([target], content, destination)).to be_empty
          expect(commands.length).to eq((content.bytesize / 4.0).ceil)
          expect(File.binread(destination)).to eq(content.b)
        end
      end

      it 'sends no later chunks to a target that failed one' do
        recipients = []
        allow(mock_rpc_client).to receive(:run) do
          recipients << mock_rpc_client.options[:filter]['identity'].dup
          [make_shell_run_result(target), make_shell_run_result(target2, stderr: 'disk full', exitcode: 1)]
        end

        failures = transport.upload_file_content([target, target2], 'abcdefgh', '/tmp/dir/file')

        expect(failures.keys).to eq([target2])
        expect(recipients).to eq([%w[node1.example.com node2.example.com], %w[node1.example.com]])
      end

      it 'adds the later chunks to the file on Windows targets' do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        transport.discover_agents([target])
        scripts = []
        allow(mock_rpc_client).to receive(:run) do |args|
          scripts << Base64.decode64(args[:command].split.last).force_encoding('UTF-16LE').encode('UTF-8')
          [make_shell_run_result(target)]
        end

        transport.upload_file_content([target], 'abcdef', 'C:\temp\file')

        expect(scripts).to eq([
                                "$ProgressPreference = 'SilentlyContinue'\n" \
                                "[IO.File]::WriteAllBytes('C:\\temp\\file', [Convert]::FromBase64String('YWJjZA=='))",
                                "$ProgressPreference = 'SilentlyContinue'\n" \
                                "$bytes = [Convert]::FromBase64String('ZWY='); $stream = [IO.File]::Open('C:\\temp\\file', 'Append', 'Write'); " \
                                'try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Close() }'
                              ])
      end
    end

    context 'with a script larger than 1 chunk' do
      include_context 'choria script file stubs'

      let(:script_path) { '/tmp/test_script.rb' }
      let(:windows_path) { 'C:\Windows\Temp\bolt-choria-test-uuid\test_script.rb' }
      let(:posix_path) { '/tmp/bolt-choria-test-uuid/test_script.rb' }

      before(:each) do
        stub_shell_start
        stub_shell_list
        stub_shell_status
      end

      # Runs a script with the content and returns the shell.run commands.
      # The first one makes the tmpdir, and the second one starts the upload.
      def script_commands(content)
        allow(File).to receive(:binread).with(script_path).and_return(content)
        runs = record_shell_runs
        transport.batch_script([target], script_path, [], {}, [])
        runs.map(&:first)
      end

      it 'sends 2,500 bytes to a Windows target in 1 request, since the whole command fits the limit' do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        content = 'x' * 2_500

        commands = script_commands(content)

        expect(uploaded_files([commands[1]])).to eq(windows_path => content)
        expect(uploaded_files(commands)[windows_path]).to eq(content)
      end

      it 'sends 3,500 bytes to a Windows target in chunks, since the whole command, encoded for powershell.exe, is over the limit' do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        content = 'x' * 3_500

        commands = script_commands(content)

        expect(uploaded_files([commands[1]])).to eq(windows_path => content[0, described_class::WINDOWS_UPLOAD_CHUNK_BYTES])
        expect(uploaded_files(commands)[windows_path]).to eq(content)
      end

      it 'sends 7,000 bytes to a POSIX target in 1 request, since the whole command fits the limit' do
        stub_agents(target, %w[rpcutil shell])
        content = 'x' * 7_000

        commands = script_commands(content)

        expect(uploaded_files([commands[1]])).to eq(posix_path => content)
        expect(uploaded_files(commands)[posix_path]).to eq(content)
      end
    end
  end

  describe '#cleanup_tmpdir' do
    before(:each) do
      stub_agents(target, %w[rpcutil shell])
    end

    it 'skips cleanup and warns with the tmpdir when cleanup option is false' do
      inventory.set_config(target, %w[choria cleanup], false)
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'ok')
      allow(File).to receive(:binread).and_return('#!/bin/bash\necho hi')
      allow(SecureRandom).to receive(:uuid).and_return('test-uuid')

      run_commands = []
      allow(mock_rpc_client).to receive(:run) do |args|
        run_commands << args[:command]
        [make_rpc_result(sender: target, data: { exitcode: 0 })]
      end
      expect(Bolt::Logger).to receive(:warn).with('skip_cleanup', 'Skipping cleanup of tmpdir /tmp/bolt-choria-test-uuid')

      transport.batch_script([target], task_executable, [], {})
      expect(run_commands).not_to include(match(/rm -rf/))
    end

    it 'does not mask task results when cleanup fails' do
      stub_shell_start
      stub_shell_list
      stub_shell_status(stdout: 'task output')
      allow(File).to receive(:binread).and_return("#!/bin/bash\necho hi")

      allow(mock_rpc_client).to receive(:run) do |args|
        if args[:command]&.include?('rm -rf')
          raise StandardError, 'NATS timeout during cleanup'
        end

        [make_rpc_result(sender: target, data: { exitcode: 0 })]
      end

      results = transport.batch_script([target], task_executable, [], {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be true
    end

    it 'refuses to delete paths that do not start with bolt-choria-' do
      transport.configure_client(target)

      expect(mock_rpc_client).not_to receive(:run)
      transport.cleanup_tmpdir([target], '/tmp/some-other-dir')
    end

    context 'on a Windows target' do
      before(:each) do
        stub_agents(target, %w[rpcutil shell], os_family: 'windows')
        transport.configure_client(target)
        transport.discover_agents([target])
      end

      it 'removes a tmpdir whose path is joined with backslashes' do
        scripts = []
        allow(mock_rpc_client).to receive(:run) do |args|
          encoded = args[:command].split.last
          scripts << Base64.decode64(encoded).force_encoding('UTF-16LE').encode('UTF-8')
          [make_rpc_result(sender: target, data: { exitcode: 0 })]
        end

        transport.cleanup_tmpdir([target], 'C:\Windows\Temp\bolt-choria-test-uuid')

        expect(scripts).to eq(["$ProgressPreference = 'SilentlyContinue'\n" \
                               "Remove-Item -LiteralPath 'C:\\Windows\\Temp\\bolt-choria-test-uuid' -Recurse -Force"])
      end

      it 'refuses to delete a backslash path whose last part does not start with bolt-choria-' do
        expect(mock_rpc_client).not_to receive(:run)
        transport.cleanup_tmpdir([target], 'C:\Windows\Temp')
      end
    end
  end

  describe '#shell_statuses' do
    before(:each) do
      stub_agents(target, %w[rpcutil shell])
    end

    it 'returns error result when status is failed' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_list({ target => { handle: 'h1', status: 'failed' } })
      stub_shell_status({ target => { handle: 'h1', status: 'failed', stderr: 'exec format error', exitcode: nil } })
      stub_shell_kill

      results = transport.batch_command([target], 'bad_command', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['kind']).to eq('bolt/choria-process-failed')
    end

    it 'returns error result when status is error (handle not found)' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_list({ target => { handle: 'h1', status: 'stopped' } })
      stub_shell_kill

      allow(mock_rpc_client).to receive(:statuses).and_return([
                                                                make_rpc_result(sender: target, data: {
                                                                                  statuses: { 'h1' => { 'status' => 'error' } }
                                                                                })
                                                              ])

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['kind']).to eq('bolt/choria-handle-not-found')
    end

    it 'returns error result when statuses data is nil' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_list({ target => { handle: 'h1' } })
      stub_shell_kill

      allow(mock_rpc_client).to receive(:statuses).and_return([
                                                                make_rpc_result(sender: target, data: { statuses: nil })
                                                              ])

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['kind']).to eq('bolt/choria-missing-data')
    end

    it 'returns error result when specific handle is missing from statuses' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_list({ target => { handle: 'h1' } })
      stub_shell_kill

      statuses_data = {
        statuses: { 'wrong-handle' => { 'status' => 'stopped', 'stdout' => 'ok' } }
      }
      allow(mock_rpc_client).to receive(:statuses).and_return(
        [make_rpc_result(sender: target, data: statuses_data)]
      )

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['kind']).to eq('bolt/choria-missing-data')
      expect(results.first.error_hash['msg']).to match(/did not include handle/)
    end

    it 'returns error results for all targets when statuses raises' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_list({ target => { handle: 'h1' } })

      allow(mock_rpc_client).to receive(:statuses).and_raise(StandardError, 'NATS timeout')

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      # The exception is caught by rpc_request's rescue (before shell_statuses'
      # rescue), which returns it as a rpc-failed error for the target.
      expect(results.first.error_hash['kind']).to eq('bolt/choria-rpc-failed')
      expect(results.first.error_hash['msg']).to match(/NATS timeout/)
    end
  end

  describe '#shell_list' do
    before(:each) do
      stub_agents(target, %w[rpcutil shell])
    end

    it 'returns error when handle is not found in shell.list response' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_kill

      allow(mock_rpc_client).to receive(:list).and_return([
                                                            make_rpc_result(sender: target,
                                                                            data: { jobs: { 'other-handle' => { 'status' => 'stopped' } } })
                                                          ])

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
      expect(results.first.error_hash['kind']).to eq('bolt/choria-handle-not-found')
    end

    it 'returns error when shell.list responds with nil data' do
      stub_shell_start({ target => { handle: 'h1' } })
      stub_shell_kill

      allow(mock_rpc_client).to receive(:list).and_return([
                                                            make_rpc_result(sender: target, data: nil)
                                                          ])

      results = transport.batch_command([target], 'hostname', {})
      expect(results.length).to eq(1)
      expect(results.first.ok?).to be false
    end
  end

  describe '#wait_for_shell_results' do
    describe 'persistent poll failure' do
      before(:each) do
        stub_agents(target, %w[rpcutil shell])
      end

      it 'fails all targets after 3 consecutive poll RPC failures' do
        stub_shell_start({ target => { handle: 'h1' } })
        stub_shell_kill

        allow(mock_rpc_client).to receive(:list)
          .and_raise(StandardError, 'NATS connection lost')

        results = transport.batch_command([target], 'hostname', {})
        expect(results.length).to eq(1)
        expect(results.first.ok?).to be false
        expect(results.first.error_hash['kind']).to eq('bolt/choria-poll-failed')
        expect(results.first.error_hash['msg']).to match(/failed persistently/)
      end
    end

    describe 'RPC error statuscode during polling' do
      before(:each) do
        stub_agents(target, %w[rpcutil shell])
      end

      it 'returns error result immediately when shell.list returns non-zero statuscode' do
        stub_shell_start({ target => { handle: 'h1' } })
        stub_shell_kill

        list_result = make_rpc_result(sender: target, statuscode: 4, statusmsg: 'Authorization denied')
        allow(mock_rpc_client).to receive(:list).and_return([list_result])

        results = transport.batch_command([target], 'hostname', {})
        expect(results.length).to eq(1)
        expect(results.first.ok?).to be false
        expect(results.first.error_hash['kind']).to eq('bolt/choria-rpc-error')
        expect(results.first.error_hash['msg']).to match(/Authorization denied/)
        expect(results.first.error_hash['msg']).to match(/code 4/)
      end
    end

    describe 'partial target failures during polling' do
      before(:each) do
        transport.configure_client(target)
      end

      it 'completes unaffected targets when one target does not respond to statuses' do
        stub_agents([target, target2], %w[rpcutil shell])

        stub_shell_start({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        stub_shell_list({ target => { handle: 'h1' }, target2 => { handle: 'h2' } })
        # Only target2 responds to shell.statuses. target does not respond,
        # so rpc_request will put it in errors as a no-response error.
        stub_shell_status({ target2 => { handle: 'h2', stdout: 'hello' } })
        stub_shell_kill

        results = transport.batch_command([target, target2], 'hostname', {})
        expect(results.length).to eq(2)

        ok_results = results.select(&:ok?)
        error_results = results.reject(&:ok?)
        expect(ok_results.length).to eq(1)
        expect(ok_results.first.target).to eq(target2)
        expect(error_results.length).to eq(1)
        expect(error_results.first.target).to eq(target)
        expect(error_results.first.error_hash['msg']).to match(/No response/)
      end
    end
  end

  describe 'streaming' do
    include_context 'choria multi-target'

    let(:runs) { record_shell_runs }
    let(:warnings) { [] }
    let(:both) { %w[node1.example.com node2.example.com] }

    before(:each) do
      stub_agents([target, target2], %w[rpcutil shell])
      allow(transport.logger).to receive(:warn) { |*args, &block| warnings << (block ? block.call : args.first) }
    end

    # Runs a command on nodes whose jobs go through the given states, and
    # returns the value of each result with the directories it removed, and
    # the poll requests and the printed texts in their order.
    def run_jobs(states, stream:)
      Bolt::Logger.stream = stream
      runs.clear
      warnings.clear
      events = stub_shell_jobs(states)
      allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| events << text }
      results = transport.batch_command(states.keys, 'hostname', {})
      [[results.to_h { |result| [result.target, result.value] }, runs.dup], events]
    end

    # Runs the jobs with streaming, expects the results of a run without it,
    # and returns the poll requests and the printed texts.
    def stream_jobs(states)
      without, = run_jobs(states, stream: false)
      with, events = run_jobs(states, stream: true)
      expect(with).to eq(without)
      events
    end

    it 'polls with shell.list and prints nothing when streaming is disabled' do
      _results, events = run_jobs({ target => [{ stdout: "one\n" }, { stdout: "one\n", exitcode: 0 }], target2 => [{ exitcode: 0 }] },
                                  stream: false)

      expect(events).to eq([[:list, both], [:statuses, ['node2.example.com']],
                            [:list, ['node1.example.com']], [:statuses, ['node1.example.com']]])
    end

    it 'prints each complete line once while the jobs run and the rest when they end, with 1 shell.statuses request for each round' do
      events = stream_jobs(target => [{ stdout: "\u00fcber\ntw" }, { stdout: "\u00fcber\ntwo\n", stderr: "oops\n" },
                                      { stdout: "\u00fcber\ntwo\nthree", stderr: "oops\n", exitcode: 3 }],
                           target2 => [{ stdout: "only\n", exitcode: 0 }])

      expect(events).to eq([[:statuses, both],
                            "[choria://node1.example.com] out: \u00fcber", '[choria://node2.example.com] out: only',
                            [:statuses, ['node1.example.com']],
                            '[choria://node1.example.com] out: two', '[choria://node1.example.com] err: oops',
                            [:statuses, ['node1.example.com']],
                            '[choria://node1.example.com] out: three'])
    end

    it 'prints the output of a job when it ends while more than LARGE_REPLY_BATCH_SIZE jobs run, with a warning only then, ' \
       'and in each round once no more do' do
      stub_const('Bolt::Transport::Choria::LARGE_REPLY_BATCH_SIZE', 1)
      allow(Bolt::Logger).to receive(:warn_once)
      expect(Bolt::Logger).to receive(:warn_once).once.with(
        'choria_stream_live_limit',
        'Live output over the Choria transport starts once at most 1 targets of a batch are still running. ' \
        'Until then, the output of a target is printed when its command has ended.'
      )

      # A poll of as many jobs as the limit gives no warning.
      stream_jobs(target => [{ exitcode: 0 }])
      events = stream_jobs(target => [{ stdout: "a\n" }, { stdout: "a\nb", exitcode: 0 }],
                           target2 => [{ stdout: "c\n" }, { stdout: "c\n" }, { stdout: "c\nd\ne" }, { stdout: "c\nd\ne", exitcode: 0 }])

      expect(events).to eq([[:list, both],
                            [:list, both], [:statuses, ['node1.example.com']],
                            "[choria://node1.example.com] out: a\n[choria://node1.example.com] out: b",
                            [:statuses, ['node2.example.com']],
                            "[choria://node2.example.com] out: c\n[choria://node2.example.com] out: d",
                            [:statuses, ['node2.example.com']],
                            '[choria://node2.example.com] out: e'])
    end

    it 'asks again for a job that stopped but has no exit code yet' do
      (results,), events = run_jobs({ target => [{ status: 'stopped', stdout: "one\ntw" }, { stdout: "one\ntwo", exitcode: 0 }] },
                                    stream: true)

      expect(results[target]).to include('stdout' => "one\ntwo", 'exit_code' => 0)
      expect(events).to eq([[:statuses, ['node1.example.com']], '[choria://node1.example.com] out: one',
                            [:statuses, ['node1.example.com']], '[choria://node1.example.com] out: two'])
    end

    it 'reports a job that failed like without streaming, with its output' do
      events = stream_jobs(target => [{ stdout: "one\n" }, { status: 'failed', stdout: "one\n", stderr: 'no space left' }])

      expect(events).to eq([[:statuses, ['node1.example.com']], '[choria://node1.example.com] out: one',
                            [:statuses, ['node1.example.com']], '[choria://node1.example.com] err: no space left'])
    end

    # Runs 2 jobs where node1 gives the reply to the first shell.statuses request, and expects the
    # results of a run without streaming, the rest of the output when each job ends, and 1 warning.
    def expect_live_output_to_stop(reply, error)
      events = stream_jobs(target => [{ stdout: "a\n", replies: { statuses: reply } }, { stdout: "a\nb\n", exitcode: 0 }],
                           target2 => [{ stdout: "c\n" }, { stdout: "c\nd\n", exitcode: 0 }])

      expect(events).to eq([[:statuses, both], '[choria://node2.example.com] out: c',
                            [:list, both], [:statuses, both],
                            "[choria://node1.example.com] out: a\n[choria://node1.example.com] out: b",
                            '[choria://node2.example.com] out: d'])
      expect(warnings).to eq(["Live output stopped, since the output so far could not be fetched from 1 target (#{error}). " \
                              'The rest of the output is printed as each target finishes.'])
    end

    it 'stops live output when a target does not answer, polls with shell.list, and prints the rest when each job ends, ' \
       'or the unfinished last line when the target no longer answers at all' do
      expect_live_output_to_stop(nil, 'No response from choria://node1.example.com for shell.statuses')

      events = stream_jobs(target => [{ stdout: "a\nb" }, { replies: { list: nil, statuses: nil } }])
      expect(events).to eq([[:statuses, ['node1.example.com']], '[choria://node1.example.com] out: a',
                            [:statuses, ['node1.example.com']], [:list, ['node1.example.com']], '[choria://node1.example.com] out: b'])
    end

    it 'stops live output when a target answers with an error, like the one for output that ends inside a character' do
      reply = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'Cannot decode output', data: {})

      expect_live_output_to_stop(reply, 'shell.statuses on choria://node1.example.com returned RPC error: Cannot decode output (code 1)')
    end

    it 'stops live output when a reply does not have the job' do
      expect_live_output_to_stop(make_rpc_result(sender: target, data: { statuses: {} }),
                                 'shell.statuses on choria://node1.example.com did not include handle 00000001-0000-4000-8000-000000000000')
    end

    it 'leaves it to shell.list to fail a job that the node no longer has or cannot read, in the round in which the other job ends' do
      unreadable = 'invalid value for Integer(): ""'
      list_replies = { 'No such file or directory' => make_shell_list_result(target, 'other'),
                       unreadable => make_rpc_result(sender: target, statuscode: 5, statusmsg: unreadable) }

      list_replies.each do |error, list_reply|
        entry = { '00000001-0000-4000-8000-000000000000' => { 'status' => 'error', 'error' => error } }
        replies = { list: list_reply, statuses: make_rpc_result(sender: target, data: { statuses: entry }) }
        events = stream_jobs(target => [{ replies: replies }], target2 => [{}, { stdout: 'ok', exitcode: 0 }])

        expect(events).to eq([[:statuses, both], [:list, both], [:statuses, ['node2.example.com']], '[choria://node2.example.com] out: ok'])
      end
    end

    it 'goes on with shell.list after a stream round whose request fails, and does not count that round as a failed poll' do
      failed = { replies: { list: :failed, statuses: :failed } }

      events = stream_jobs(target => [failed, { stdout: "a\n", exitcode: 0 }])
      expect(events).to eq([[:statuses, ['node1.example.com']], [:list, ['node1.example.com']], [:statuses, ['node1.example.com']],
                            '[choria://node1.example.com] out: a'])

      events = stream_jobs(target => [failed])
      expect(events.map(&:first)).to eq(%i[statuses list list list])
      expect(warnings.grep(/Live output stopped/).size).to eq(1)
    end

    it 'does not time out a job that ended while a round waited for a reply that is too large to arrive' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria command-timeout], 20) }
      too_large = { replies: { statuses: nil } }

      events = stream_jobs(target => ([too_large] * 14) + [{ exitcode: 0, **too_large }],
                           target2 => ([{}] * 14) + [{ stdout: 'ok', exitcode: 0 }])

      expect(events).to eq([[:statuses, both], [:list, both], [:statuses, both], '[choria://node2.example.com] out: ok'])
    end

    context 'with a lot of output' do
      let(:two_mib) { "#{'x' * ((2 * 1_048_576) - 1)}\n" }

      it 'stops live output after a round with more than 4 MiB of stdout and stderr, and prints the rest when each job ends' do
        events = stream_jobs(target => [{ stdout: two_mib }, { stdout: "#{two_mib}a" }, { stdout: "#{two_mib}a\nb", exitcode: 0 }],
                             target2 => [{ stderr: two_mib }, { stderr: two_mib }, { stderr: "#{two_mib}c", exitcode: 0 }])

        expect(events.grep(Array)).to eq([[:statuses, both], [:statuses, both], [:list, both], [:statuses, both]])
        expect(events.last(2)).to eq(["[choria://node1.example.com] out: a\n[choria://node1.example.com] out: b",
                                      '[choria://node2.example.com] err: c'])
        expect(warnings).to eq(['Live output stopped, since the targets have printed more than 4 MiB so far, which would be fetched ' \
                                'again every second. The rest of the output is printed as each target finishes.'])
      end

      it 'logs no warning about a round with that much output when every job has ended in it' do
        events = stream_jobs(target => [{ stdout: two_mib * 3, exitcode: 0 }])

        expect(events.grep(Array)).to eq([[:statuses, ['node1.example.com']]])
        expect(warnings).to be_empty
      end
    end

    it 'polls with shell.list in the last round, so a node that does not answer it fails with the same error as without streaming' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria command-timeout], 2) }

      events = stream_jobs(target => [{ stdout: "a\n" }], target2 => [{ stdout: "b\n" }, { replies: { list: nil, statuses: nil } }])

      expect(events).to eq([[:statuses, both], '[choria://node1.example.com] out: a', '[choria://node2.example.com] out: b', [:list, both]])
    end

    it 'prints the unfinished last line of a job at its timeout, like a prompt, and reports the same timeout error as without streaming' do
      inventory.set_config(target, %w[choria command-timeout], 2)
      states = { target => [{ stdout: "step 1\nPassword: " }] }

      expect(stream_jobs(states)).to eq([[:statuses, ['node1.example.com']], '[choria://node1.example.com] out: step 1',
                                         [:list, ['node1.example.com']], '[choria://node1.example.com] out: Password: '])
      (results,), = run_jobs(states, stream: true)
      expect(results[target]['_error']).to include('kind' => 'bolt/choria-command-timeout')
    end

    it 'does not print the noexec message, like the Bash shell' do
      stub_const('Bolt::Transport::Choria::LARGE_REPLY_BATCH_SIZE', 1)
      noexec = { stderr: "Permission denied\n", exitcode: 126 }

      events = stream_jobs(target => [noexec], target2 => [noexec])

      expect(events.grep(String)).to eq(['[choria://node1.example.com] err: Permission denied',
                                         '[choria://node2.example.com] err: Permission denied'])
    end

    it 'adds the noexec message to the result of a job that ends in a stream round, and does not print it' do
      (results,), events = run_jobs({ target => [{ stderr: "Permission denied\n", exitcode: 126 }] }, stream: true)

      expect(results[target]['stderr']).to eq("Permission denied\n#{Bolt::Shell::Bash::NOEXEC_HINT}")
      expect(events).to eq([[:statuses, ['node1.example.com']], '[choria://node1.example.com] err: Permission denied'])
    end
  end

  describe 'streaming a script' do
    include_context 'choria multi-target'
    include_context 'choria script file stubs'

    it 'prints the output of the script and nothing of its staging' do
      stub_agents(target, %w[rpcutil shell])
      printed = []
      allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text }
      stub_shell_run(stdout: 'staged', stderr: 'staged')
      stub_shell_jobs(target => [{ stdout: "script\n", exitcode: 0 }])
      Bolt::Logger.stream = true

      expect(transport.batch_script([target], script_path, []).first.value['stdout']).to eq("script\n")
      expect(printed).to eq(['[choria://node1.example.com] out: script'])
    end
  end

  describe '#kill_timed_out_processes' do
    before(:each) { transport.configure_client(target) }

    it 'still returns timeout error and warns when kill fails' do
      pending_map = { target => { handle: 'h1' } }
      warnings = []

      # shell_list never finds completion, so the loop times out
      allow(transport).to receive(:shell_list).and_return([{}, {}, false])
      allow(mock_rpc_client).to receive(:kill).and_return(
        [make_rpc_result(sender: target, statuscode: 5, statusmsg: 'Could not kill the process')]
      )
      allow(transport.logger).to receive(:warn) { |*args, &block| warnings << (block ? block.call : args.first) }

      inventory.set_config(target, %w[choria command-timeout], 1)
      outputs = transport.wait_for_shell_results(pending_map, 1)

      expect(outputs.length).to eq(1)
      expect(outputs[target][:error_kind]).to eq('bolt/choria-command-timeout')
      expect(warnings).to include(
        'Failed to kill process on choria://node1.example.com: shell.kill on ' \
        'choria://node1.example.com returned RPC error: Could not kill the process (code 5)'
      )
    end

    it 'still returns timeout error and warns when kill answers statuscode 1' do
      pending_map = { target => { handle: 'h1' } }
      warnings = []

      allow(transport).to receive(:shell_list).and_return([{}, {}, false])
      allow(mock_rpc_client).to receive(:kill).and_return(
        [make_rpc_result(sender: target, statuscode: 1, statusmsg: 'You are not authorized to call this agent or action', data: {})]
      )
      allow(transport.logger).to receive(:warn) { |*args, &block| warnings << (block ? block.call : args.first) }

      inventory.set_config(target, %w[choria command-timeout], 1)
      outputs = transport.wait_for_shell_results(pending_map, 1)

      expect(outputs[target][:error_kind]).to eq('bolt/choria-command-timeout')
      expect(warnings).to include(
        'Failed to kill process on choria://node1.example.com: shell.kill on choria://node1.example.com ' \
        'returned RPC error: You are not authorized to call this agent or action (code 1)'
      )
    end

    it 'still returns timeout error and warns when kill raises' do
      pending_map = { target => { handle: 'h1' } }
      warnings = []

      allow(transport).to receive(:shell_list).and_return([{}, {}, false])
      allow(mock_rpc_client).to receive(:kill).and_raise(StandardError, 'NATS timeout on kill')
      allow(transport.logger).to receive(:warn) { |*args, &block| warnings << (block ? block.call : args.first) }

      inventory.set_config(target, %w[choria command-timeout], 1)
      outputs = transport.wait_for_shell_results(pending_map, 1)

      expect(outputs[target][:error_kind]).to eq('bolt/choria-command-timeout')
      expect(warnings).to include(
        'Failed to kill process on choria://node1.example.com: shell.kill failed on ' \
        'choria://node1.example.com: NATS timeout on kill'
      )
    end
  end

  describe 'the timeout error of a job that starts from a run file' do
    include_context 'choria script file stubs'

    let(:still_running) do
      'Command timed out after 1 seconds on choria://node1.example.com. ' \
        'The shell agent cannot always stop a command, so it may still be running.'
    end

    # The job keeps running, and the clock passes the deadline before the second poll, which is the last round
    before(:each) do
      stub_agents([target], %w[rpcutil shell])
      record_shell_runs
      stub_shell_start
      stub_shell_list(status: 'running')
      stub_shell_kill
      allow(Process).to receive(:clock_gettime).and_return(0, 0, 1000)
    end

    it 'gives a script that runs past command-timeout the timeout error' do
      inventory.set_config(target, %w[choria command-timeout], 1)

      result = transport.batch_script([target], script_path, []).first

      expect(result.error_hash).to include('kind' => 'bolt/choria-command-timeout', 'msg' => still_running)
    end

    it 'gives a task through the shell agent that runs past task-timeout the timeout error' do
      inventory.set_config(target, %w[choria task-agent], 'shell')
      inventory.set_config(target, %w[choria task-timeout], 1)
      allow(File).to receive(:binread).with(task_executable).and_return(task_content)

      result = transport.batch_task([target], task, {}).first

      expect(result.error_hash).to include('kind' => 'bolt/choria-command-timeout', 'msg' => still_running)
    end
  end

  describe 'shell job directories' do
    include_context 'choria multi-target'

    let(:handle) { '0f2d8c4e-1b3a-4c5d-8e9f-0a1b2c3d4e5f' }
    let(:handle2) { '9a8b7c6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d' }
    let(:removals) { [] }

    def start_two_jobs(first_handle, second_handle)
      stub_shell_start({ target => { handle: first_handle }, target2 => { handle: second_handle } })
      stub_shell_list({ target => { handle: first_handle }, target2 => { handle: second_handle } })
      stub_shell_status({ target => { handle: first_handle, stdout: 'ok' }, target2 => { handle: second_handle, stdout: 'ok' } })
      allow(mock_rpc_client).to receive(:run) do |args|
        removals << [mock_rpc_client.options[:filter]['identity'].dup, args[:command]]
        [make_shell_run_result(target), make_shell_run_result(target2)]
      end
    end

    it 'removes the directories of the jobs that finished' do
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(results.map { |result| result.value['stdout'] }).to eq(%w[ok ok])
      expect(removals).to eq([[%w[node1.example.com node2.example.com],
                               "rm -rf -- /var/run/mcollective-shell/#{handle} /var/run/mcollective-shell/#{handle2}"]])
    end

    it 'keeps the directory of a job that timed out' do
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)
      allow(mock_rpc_client).to receive(:list).and_return([make_shell_list_result(target, handle),
                                                           make_shell_list_result(target2, handle2, status: 'running')])
      stub_shell_kill
      allow(Process).to receive(:clock_gettime).and_return(0, 0, 100)
      inventory.set_config(target, %w[choria command-timeout], 1)

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(results.find { |result| result.target == target2 }.error_hash['kind']).to eq('bolt/choria-command-timeout')
      expect(removals).to eq([[%w[node1.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle}"]])
    end

    it 'keeps the directory on a target that stopped answering' do
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)
      allow(mock_rpc_client).to receive(:list).and_return([make_shell_list_result(target, handle)])

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(results.find { |result| result.target == target2 }.error_hash['kind']).to eq('bolt/choria-no-response')
      expect(removals).to eq([[%w[node1.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle}"]])
    end

    it 'keeps the results and warns when the removal fails' do
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)
      allow(mock_rpc_client).to receive(:run).and_raise(StandardError, 'broker went away')
      warnings = []
      allow(transport.logger).to receive(:warn) { |*args, &block| warnings << (block ? block.call : args.first) }

      results = transport.batch_command([target, target2], 'hostname', {})

      expect(results.map { |result| result.value['stdout'] }).to eq(%w[ok ok])
      expect(warnings).to include(a_string_including('broker went away'))
    end

    it 'sends each platform its own removal command' do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      stub_agents(target2, %w[rpcutil shell])
      transport.discover_agents([target, target2])
      allow(mock_rpc_client).to receive(:run) do |args|
        removals << [mock_rpc_client.options[:filter]['identity'].dup, args[:command]]
        [make_shell_run_result(target), make_shell_run_result(target2)]
      end

      transport.remove_job_dirs({ target => { handle: handle }, target2 => { handle: handle2 } })

      expect(removals.to_h.keys).to contain_exactly(%w[node1.example.com], %w[node2.example.com])
      expect(removals.to_h[%w[node1.example.com]]).to start_with('powershell.exe ')
      expect(removals.to_h[%w[node2.example.com]]).to eq("rm -rf -- /var/run/mcollective-shell/#{handle2}")
    end

    it 'removes the directories in groups of SHELL_JOB_DIR_BATCH_SIZE' do
      stub_const('Bolt::Transport::Choria::SHELL_JOB_DIR_BATCH_SIZE', 1)
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)

      transport.batch_command([target, target2], 'hostname', {})

      expect(removals).to eq([[%w[node1.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle}"],
                              [%w[node2.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle2}"]])
    end

    it 'removes the directories under the agent path on Windows targets' do
      stub_agents([target, target2], %w[rpcutil shell], os_family: 'windows')
      start_two_jobs(handle, handle2)

      transport.batch_command([target, target2], 'hostname', {})

      script = Base64.decode64(removals.first.last.split.last).force_encoding('UTF-16LE').encode('UTF-8')
      expect(script).to eq("$ProgressPreference = 'SilentlyContinue'\n" \
                           "foreach ($path in @('C:/ProgramData/mcollective-shell/#{handle}', " \
                           "'C:/ProgramData/mcollective-shell/#{handle2}')) { if (Test-Path -LiteralPath $path) " \
                           '{ Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop } }')
    end

    it 'leaves out a handle that is not a UUID' do
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs('../../etc', handle2)

      transport.batch_command([target, target2], 'hostname', {})

      expect(removals).to eq([[%w[node2.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle2}"]])
    end

    it 'leaves out a handle with more text after the UUID' do
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs("#{handle}\necho injected", handle2)

      transport.batch_command([target, target2], 'hostname', {})

      expect(removals).to eq([[%w[node2.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle2}"]])
    end

    it 'keeps the directory of a target whose cleanup option is off' do
      inventory.set_config(target, %w[choria cleanup], false)
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)

      transport.batch_command([target, target2], 'hostname', {})

      expect(removals).to eq([[%w[node2.example.com], "rm -rf -- /var/run/mcollective-shell/#{handle2}"]])
    end

    it 'keeps the directories when cleanup is false' do
      inventory.set_config(target, %w[choria cleanup], false)
      inventory.set_config(target2, %w[choria cleanup], false)
      stub_agents([target, target2], %w[rpcutil shell])
      start_two_jobs(handle, handle2)

      transport.batch_command([target, target2], 'hostname', {})

      expect(removals).to be_empty
    end
  end
end
