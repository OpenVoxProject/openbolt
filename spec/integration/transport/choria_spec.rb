# frozen_string_literal: true

require 'spec_helper'
require 'bolt_spec/choria'
require 'bolt_spec/files'
require 'bolt_spec/integration'
require 'bolt_spec/pal'
require 'bolt_spec/project'
require 'bolt_spec/task'
require 'bolt/executor'
require 'bolt/inventory'
require 'bolt/transport/choria'
require 'digest'
require 'securerandom'
require 'tmpdir'

require 'shared_examples/streaming_output'
require 'shared_examples/transport'

# Runs against the containers acceptance:choria:up starts. choria_node1 and choria_node2 have the
# shell, file_transfer, bolt_tasks, and openbolt_apply agents, and choria_node3 has only the ones Choria installs.
# boltserver is the OpenVox server the bolt_tasks agent downloads the fixture modules' tasks from.
describe Bolt::Transport::Choria do
  include BoltSpec::Choria
  include BoltSpec::Files
  include BoltSpec::Task

  # MCollective loads the config once per process, so the first example's file serves them all
  let(:client_config) do
    # The transport loads the file_transfer client library from this libdir.
    # BOLT_CHORIA_FILE_TRANSFER_LIBDIR points it at the files directory of an
    # agent checkout instead.
    libdir = ENV.fetch('BOLT_CHORIA_FILE_TRANSFER_LIBDIR') do
      File.expand_path('../../fixtures/choria/modules/mcollective_agent_file_transfer/files', __dir__)
    end
    write_choria_config(collectives: 'mcollective', main_collective: 'mcollective', connector: 'nats',
                        securityprovider: 'choria', identity: 'bolt.mcollective', libdir: libdir, loglevel: 'warn')
  end
  let(:client_ssl_dir) { File.expand_path('../../fixtures/choria/ssl/bolt.mcollective', __dir__) }
  let(:transport_config) do
    {
      'config-file' => client_config.path,
      'brokers' => 'localhost:4222',
      'mcollective-certname' => 'bolt.mcollective',
      'ssl-ca' => File.expand_path('../../fixtures/ssl/ca.pem', __dir__),
      'ssl-cert' => File.join(client_ssl_dir, 'cert.pem'),
      'ssl-key' => File.join(client_ssl_dir, 'key.pem'),
      # The shared examples write their tasks to temporary files, which the server doesn't have
      'task-agent' => 'shell',
      # The examples with a node that never answers wait this long
      'rpc-timeout' => 10
    }
  end
  let(:inventory) { Bolt::Inventory.empty }
  let(:transport) { :choria }
  let(:os_context) { posix_context }
  let(:target) { choria_target('choria_node1') }
  let(:second_target) { choria_target('choria_node2') }
  let(:target_without_agents) { choria_target('choria_node3') }
  let(:missing_target) { choria_target('choria_missing') }
  # The shared examples call the transport runner. As a let it is 1 instance per example,
  # so the nodes are discovered once
  let(:runner) { Bolt::Transport::Choria.new }

  after { client_config.close! }

  def choria_target(identity)
    node = inventory.get_target("choria://#{identity}")
    inventory.set_config(node, 'choria', transport_config)
    node
  end

  def missing_agent_error(agent, hint = nil)
    { 'kind' => 'bolt/choria-agent-not-available',
      'msg' => ["The '#{agent}' agent is not available on choria://choria_node3.", hint].compact.join(' ') }
  end

  # Returns the list that gets every text that streaming prints
  def record_streamed_output
    [].tap { |printed| allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text } }
  end

  include_examples 'transport api'

  it 'sets environment variables for a script' do
    with_tempfile_containing('script', "#!/bin/sh\nprintenv BOLT_TEST_VAR", '.sh') do |file|
      result = runner.batch_script([target], file.path, [], env_vars: { 'BOLT_TEST_VAR' => 'hello world' }).first
      expect(result['stdout']).to eq("hello world\n")
    end
  end

  it 'gives a command and a script merged_output, with stdout followed by stderr' do
    command = 'echo hello; echo goodbye 1>&2'
    expect(runner.run_command(target, command)['merged_output']).to eq("hello\ngoodbye\n")
    with_tempfile_containing('script', "#!/bin/sh\n#{command}\n", '.sh') do |file|
      expect(runner.batch_script([target], file.path, []).first['merged_output']).to eq("hello\ngoodbye\n")
    end
  end

  it 'ends the stderr of a command that exits with 126 with the noexec hint' do
    result = runner.run_command(target, "sh -c 'echo denied 1>&2; exit 126'")
    expect(result['exit_code']).to eq(126)
    expect(result['stderr']).to eq("denied\n#{Bolt::Shell::Bash::NOEXEC_HINT}")
  end

  it 'runs a script that takes several upload commands, with its content intact' do
    # The padding takes the script past what fits in 1 upload command
    padding = "# a line that pads the script\n" * 700
    script = "#!/bin/sh\n#{padding}sha256sum \"$0\"\n"
    with_tempfile_containing('script', script, '.sh') do |file|
      results = runner.batch_script([target, second_target], file.path, [])
      expect(results.map { |result| result['stdout'].split.first }).to eq([Digest::SHA256.hexdigest(script)] * 2)
    end
  end

  it 'runs a task with the interpreter configured for its extension' do
    set_config(target, 'interpreters' => { '.rb' => '/opt/puppetlabs/puppet/bin/ruby' })
    with_task_containing('tasks_test', 'puts RUBY_VERSION', 'environment', '.rb') do |task|
      result = runner.batch_task([target], task, {}).first
      expect(result.message).to match(/\A\d+\.\d+\.\d+\n\z/)
    end
  end

  it 'reaches the node the host option names when the target has another name' do
    node = choria_target('some_alias')
    set_config(node, 'host' => 'choria_node2')

    result = runner.batch_command([node], 'cat /etc/hostname').first
    expect(result.target).to eq(node)
    expect(result['stdout']).to eq("choria_node2\n")
  end

  context 'with a node without the OpenBolt agents' do
    it 'fails a command' do
      result = runner.batch_command([target_without_agents], 'echo hello').first
      expect(result.error_hash).to include(missing_agent_error('shell'))
    end

    it 'fails a script' do
      with_tempfile_containing('script', "#!/bin/sh\necho hello", '.sh') do |file|
        result = runner.batch_script([target_without_agents], file.path, []).first
        expect(result.error_hash).to include(missing_agent_error('shell'))
      end
    end

    it 'fails a task through the shell agent' do
      with_task_containing('tasks_test', "#!/bin/sh\necho hello", 'stdin', '.sh') do |task|
        result = runner.batch_task([target_without_agents], task, {}).first
        expect(result.error_hash).to include(missing_agent_error('shell'))
      end
    end

    it 'fails a task through the bolt_tasks agent' do
      set_config(target_without_agents, 'task-agent' => 'bolt_tasks')
      with_task_containing('tasks_test', "#!/bin/sh\necho hello", 'stdin', '.sh') do |task|
        result = runner.batch_task([target_without_agents], task, {}).first
        expect(result.error_hash).to include(missing_agent_error('bolt_tasks'))
      end
    end

    it 'fails an upload' do
      with_tempfile_containing('upload', 'content') do |file|
        result = runner.batch_upload([target_without_agents], file.path, '/tmp/choria-upload').first
        expect(result.error_hash).to include(missing_agent_error('file_transfer'))
      end
    end

    it 'fails a download' do
      Dir.mktmpdir do |destination|
        result = runner.batch_download([target_without_agents], '/etc/hostname', destination).first
        expect(result.error_hash).to include(missing_agent_error('file_transfer'))
      end
    end
  end

  context 'with run_as' do
    it 'runs a command as a user other than root through sudo' do
      result = runner.batch_command([target], 'whoami', run_as: 'nobody').first
      expect(result['stdout']).to eq("nobody\n")
    end

    it 'runs a script as the user, who owns the script file, from a tmpdir that the run removes' do
      with_tempfile_containing('script', "#!/bin/sh\nid -un\nstat -c %U \"$0\"\necho \"$0\"\n", '.sh') do |file|
        result = runner.batch_script([target], file.path, [], run_as: 'nobody').first
        user, owner, script = result['stdout'].lines(chomp: true)
        expect([user, owner]).to eq(%w[nobody nobody])
        expect(runner.run_command(target, "test -e #{File.dirname(script)}")['exit_code']).to eq(1)
      end
    end

    it 'runs a task through the shell agent as the user' do
      with_task_containing('tasks_test', "#!/bin/sh\nid -un", 'environment', '.sh') do |task|
        result = runner.batch_task([target], task, {}, run_as: 'nobody').first
        expect(result.message).to eq("nobody\n")
      end
    end

    it 'runs a command for root' do
      result = runner.batch_command([target], 'whoami', run_as: 'root').first
      expect(result['stdout']).to eq("root\n")
    end
  end

  context 'with a batch of targets' do
    it 'gives each target the output of its own node' do
      results = runner.batch_command([target, second_target], 'cat /etc/hostname')
      expect(results.to_h { |result| [result.target.host, result['stdout']] })
        .to eq('choria_node1' => "choria_node1\n", 'choria_node2' => "choria_node2\n")
    end

    it 'runs a command on every node through the executor' do
      results = Bolt::Executor.new.run_command([target, second_target], 'cat /etc/hostname')
      expect(results.to_h { |result| [result.target.host, result['stdout']] })
        .to eq('choria_node1' => "choria_node1\n", 'choria_node2' => "choria_node2\n")
    end

    it 'runs a task on every node' do
      contents = %(#!/bin/sh\nprintf '{"host":"%s"}' "$(cat /etc/hostname)")
      with_task_containing('tasks_test', contents, 'stdin', '.sh') do |task|
        results = runner.batch_task([target, second_target], task, {})
        expect(results.to_h { |result| [result.target.host, result['host']] })
          .to eq('choria_node1' => 'choria_node1', 'choria_node2' => 'choria_node2')
      end
    end

    it 'runs a task on every node with the parameters of its own target' do
      with_task_containing('tasks_test', "#!/bin/sh\nprintenv PT_message", 'environment', '.sh') do |task|
        mapping = { target => { 'message' => 'hello' }, second_target => { 'message' => 'goodbye' } }
        results = runner.batch_task_with([target, second_target], task, mapping)
        expect(results.to_h { |result| [result.target.host, result.message.chomp] })
          .to eq('choria_node1' => 'hello', 'choria_node2' => 'goodbye')
      end
    end

    it 'fails only the node without the agent and reports an event for each target' do
      events = []
      results = runner.batch_command([target, target_without_agents], 'echo hello') { |event| events << event }

      successes, failures = results.partition(&:ok?)
      expect(successes.map(&:target)).to eq([target])
      expect(successes.first['stdout']).to eq("hello\n")
      expect(failures.map(&:target)).to eq([target_without_agents])
      expect(failures.first.error_hash).to include(missing_agent_error('shell'))
      expect(events.filter_map { |event| event[:target] if event[:type] == :node_start })
        .to contain_exactly(target, target_without_agents)
      expect(events.filter_map { |event| event[:result] if event[:type] == :node_result }).to match_array(results)
    end

    it 'fails only the node that does not answer discovery' do
      results = runner.batch_command([target, missing_target], 'echo hello')

      successes, failures = results.partition(&:ok?)
      expect(successes.map(&:target)).to eq([target])
      expect(failures.map(&:target)).to eq([missing_target])
      expect(failures.first.error_hash).to include(
        'kind' => 'bolt/choria-no-response',
        'msg' => 'No response from choria://choria_missing for rpcutil.agent_inventory'
      )
    end
  end

  context 'batch_connected?' do
    it 'is true when every node answers' do
      expect(runner.batch_connected?([target, target_without_agents])).to eq(true)
    end

    it 'is false when a node does not answer' do
      expect(runner.batch_connected?([target, missing_target])).to eq(false)
    end
  end

  context 'tmpdir cleanup' do
    let(:tmpdir_pattern) { %r{\A/tmp/bolt-choria-\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z} }

    it 'removes the directory a script was uploaded to' do
      with_tempfile_containing('script', os_context[:identity_script], '.sh') do |file|
        result = runner.batch_script([target], file.path, []).first
        expect(result).to be_ok
        script_dir = File.dirname(result['stdout'].chomp)
        expect(script_dir).to match(tmpdir_pattern)
        expect(runner.run_command(target, "test -e #{script_dir}")['exit_code']).to eq(1)
      end
    end

    it 'keeps the directory a script was uploaded to, with mode 700, when cleanup is off' do
      set_config(target, 'cleanup' => false)
      with_tempfile_containing('script', os_context[:identity_script], '.sh') do |file|
        result = runner.batch_script([target], file.path, []).first
        expect(result).to be_ok
        script_dir = File.dirname(result['stdout'].chomp)
        expect(script_dir).to match(tmpdir_pattern)
        expect(runner.run_command(target, "stat -c %a #{script_dir}")['stdout']).to eq("700\n")
        runner.run_command(target, "rm -rf #{script_dir}")
      end
    end

    it 'removes the directory a task was uploaded to' do
      with_task_containing('tasks_test', os_context[:identity_script], 'environment', '.sh') do |task|
        result = runner.batch_task([target], task, {}).first
        expect(result).to be_ok
        task_dir = File.dirname(result.message.chomp)
        expect(task_dir).to match(tmpdir_pattern)
        expect(runner.run_command(target, "test -e #{task_dir}")['exit_code']).to eq(1)
      end
    end
  end

  context 'shell job directories' do
    # The shell agent keeps a directory per job. The count includes the one of the job that counts
    def job_directory_count(node)
      Integer(runner.run_command(node, 'ls /var/run/mcollective-shell | wc -l')['stdout'])
    end

    it 'removes the directory of each finished job' do
      initial_count = job_directory_count(target)
      3.times { runner.run_command(target, 'echo hello') }

      expect(initial_count).to be >= 1
      expect(job_directory_count(target)).to eq(initial_count)
    end
  end

  context 'with a command that runs past command-timeout' do
    it 'fails the command and keeps it from completing' do
      set_config(target, 'command-timeout' => 2)
      marker = "/tmp/choria-timeout-#{SecureRandom.hex(4)}"

      result = runner.batch_command([target], "sleep 10; touch #{marker}").first
      expect(result.error_hash).to include('kind' => 'bolt/choria-command-timeout',
                                           'msg' => 'Command timed out after 2 seconds on choria://choria_node1. ' \
                                                    'The shell agent cannot always stop a command, so it may still be running.')
      # The command started at least 2 seconds ago, so one that is still running creates the marker within 8 seconds
      sleep(10)
      expect(runner.run_command(target, "test -e #{marker}")['exit_code']).to eq(1)
    end
  end

  context 'with a task that runs past task-timeout' do
    it 'fails the task and keeps it from completing' do
      set_config(target, 'task-timeout' => 2)
      marker = "/tmp/choria-timeout-#{SecureRandom.hex(4)}"

      # With its parameters in the environment the task is the job itself, so the kill reaches it
      with_task_containing('tasks_test', "#!/bin/sh\nsleep 10\ntouch #{marker}", 'environment', '.sh') do |task|
        result = runner.batch_task([target], task, {}).first
        expect(result.error_hash).to include('kind' => 'bolt/choria-command-timeout',
                                             'msg' => 'Command timed out after 2 seconds on choria://choria_node1. ' \
                                                      'The shell agent cannot always stop a command, so it may still be running.')
      end
      # The task started at least 2 seconds ago, so one that is still running creates the marker within 8 seconds
      sleep(10)
      expect(runner.run_command(target, "test -e #{marker}")['exit_code']).to eq(1)
    end
  end

  describe 'streaming output over Choria' do
    let(:uri) { 'choria://choria_node1' }
    let(:whoami) { 'whoami' }
    let(:user) { 'root' }
    let(:err_cmd) { "echo 'error' 1>&2" }
    # Nothing asks for a password, since the agents run as root
    let(:pw) { 'unused' }
    # Only task run accepts --choria-task-agent, so the task of these examples runs through the bolt_tasks agent, whose
    # first download waits for the server to load its environment
    let(:config_flags) do
      transport_config.except('task-agent').merge('rpc-timeout' => 60).flat_map { |option, value| ["--choria-#{option}", value.to_s] }
    end

    include_examples 'streaming output'
  end

  context 'with streaming enabled' do
    before { Bolt::Logger.stream = true }

    it 'prints the lines of a task through the shell agent' do
      printed = record_streamed_output
      with_task_containing('tasks_test', "#!/bin/sh\nprintf 'In like a lion\\nOut like a lamb\\n'", 'environment', '.sh') do |task|
        expect(runner.batch_task([target], task, {})).to all(be_ok)
      end

      expect(printed).to eq(["[choria://choria_node1] out: In like a lion\n[choria://choria_node1] out: Out like a lamb"])
    end

    it 'prints the output of a command that runs as another user' do
      printed = record_streamed_output

      expect(runner.batch_command([target], 'whoami', run_as: 'nobody')).to all(be_ok)
      expect(printed).to include('[choria://choria_node1] out: nobody')
    end

    it 'prints the output of each node with the name of its own target' do
      printed = record_streamed_output

      expect(runner.batch_command([target, second_target], 'cat /etc/hostname')).to all(be_ok)
      expect(printed).to contain_exactly('[choria://choria_node1] out: choria_node1', '[choria://choria_node2] out: choria_node2')
    end

    it 'prints a line while the command still runs' do
      events = record_streamed_output
      results = runner.batch_command([target], 'echo one; sleep 3; echo two') { |event| events << event[:type] }

      expect(results).to all(be_ok)
      expect(events).to eq([:node_start, '[choria://choria_node1] out: one', '[choria://choria_node1] out: two', :node_result])
    end
  end

  context 'with the file_transfer agent' do
    let(:remote_dir) { "/tmp/choria-transfer-#{SecureRandom.hex(4)}" }

    before { runner.batch_command([target, second_target], "mkdir #{remote_dir}") }
    after { runner.batch_command([target, second_target], "rm -rf #{remote_dir}") }

    it 'uploads a file of several messages to every node with its content and mode and no temporary file' do
      Dir.mktmpdir do |dir|
        source = File.join(dir, 'random.bin')
        File.binwrite(source, Random.new(1).bytes(3_000_000))
        File.chmod(0o640, source)
        destination = File.join(remote_dir, 'random.bin')

        expect(runner.batch_upload([target, second_target], source, destination)).to all(be_ok)
        [target, second_target].each do |node|
          listing = runner.run_command(node, "sha256sum #{destination}; stat -c %a #{destination}; ls -A #{remote_dir}")
          expect(listing['stdout']).to eq("#{Digest::SHA256.file(source).hexdigest}  #{destination}\n640\nrandom.bin\n")
        end
      end
    end

    it 'downloads a file of several messages from every node with its content' do
      source = File.join(remote_dir, 'random.bin')
      expect(runner.batch_command([target, second_target], "head -c 3000000 /dev/urandom > #{source}")).to all(be_ok)

      Dir.mktmpdir do |destination|
        results = runner.batch_download([target, second_target], source, destination)

        expect(results).to all(be_ok)
        expect(results.map(&:target)).to contain_exactly(target, second_target)
        results.each do |result|
          checksum = runner.run_command(result.target, "sha256sum #{source}")
          expect(checksum).to be_ok
          expect(File.size(result['path'])).to eq(3_000_000)
          expect(Digest::SHA256.file(result['path']).hexdigest).to eq(checksum['stdout'].split.first)
        end
      end
    end

    it 'fails a node whose destination directory does not exist and leaves nothing there' do
      with_tempfile_containing('upload', 'content') do |file|
        result = runner.batch_upload([target], file.path, File.join(remote_dir, 'missing', 'file')).first
        expect(result.error_hash).to include('kind' => 'bolt/choria-file-transfer-failed',
                                             'msg' => %r{Errno::ENOENT.*#{Regexp.escape(remote_dir)}/missing/})
      end
      listing = runner.run_command(target, "ls -A #{remote_dir}")
      expect(listing).to be_ok
      expect(listing['stdout']).to eq('')
    end

    it 'fails a node that does not have the file to download and writes nothing' do
      source = File.join(remote_dir, 'missing')
      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], source, destination).first
        expect(result.error_hash).to include('kind' => 'bolt/choria-file-transfer-failed',
                                             'msg' => "#{source} does not exist on choria_node1")
        expect(Dir.children(destination)).to be_empty
      end
    end

    it 'downloads the file of each node into the directory of its target with its mode' do
      source = File.join(remote_dir, 'hostname')
      expect(runner.batch_command([target, second_target], "cp /etc/hostname #{source} && chmod 640 #{source}")).to all(be_ok)

      Dir.mktmpdir do |destination|
        results = runner.batch_download([target, second_target], source, destination)

        expect(results).to all(be_ok)
        expect(results.map(&:target)).to contain_exactly(target, second_target)
        results.each do |result|
          host = result.target.host
          target_dir = File.join(destination, "choria%3A%2F%2F#{host}")
          expect(result.message).to eq("Downloaded '#{host}:#{source}' to '#{target_dir}'")
          expect([result.action, result.object]).to eq(['download', source])
          expect(result['path']).to eq(File.join(target_dir, 'hostname'))
          expect(Dir.children(target_dir)).to eq(['hostname'])
          expect(File.read(result['path'])).to eq("#{host}\n")
          expect(File.stat(result['path']).mode & 0o777).to eq(0o640 & ~File.umask)
        end
      end
    end

    it 'downloads the directory of each node into the directory of its target' do
      tree = File.join(remote_dir, 'tree')
      setup = "mkdir -p #{tree}/sub && cp /etc/hostname #{tree}/top.txt && echo inner > #{tree}/sub/inner.txt"
      expect(runner.batch_command([target, second_target], setup)).to all(be_ok)

      Dir.mktmpdir do |destination|
        results = runner.batch_download([target, second_target], tree, destination)

        expect(results).to all(be_ok)
        expect(results.map(&:target)).to contain_exactly(target, second_target)
        results.each do |result|
          host = result.target.host
          target_dir = File.join(destination, "choria%3A%2F%2F#{host}")
          expect(result.message).to eq("Downloaded '#{host}:#{tree}' to '#{target_dir}'")
          expect(result['path']).to eq(File.join(target_dir, 'tree'))
          expect(Dir.children(result['path'])).to contain_exactly('top.txt', 'sub')
          expect(Dir.children(File.join(result['path'], 'sub'))).to eq(['inner.txt'])
          expect(File.read(File.join(result['path'], 'top.txt'))).to eq("#{host}\n")
          expect(File.read(File.join(result['path'], 'sub', 'inner.txt'))).to eq("inner\n")
        end
      end
    end

    it 'uploads as the run-as user into a directory that the user owns, who then owns the file' do
      expect(runner.run_command(target, "chown nobody #{remote_dir}")).to be_ok
      destination = File.join(remote_dir, 'upload')

      with_tempfile_containing('upload', 'content') do |file|
        expect(runner.batch_upload([target], file.path, destination, run_as: 'nobody')).to all(be_ok)
      end
      expect(runner.run_command(target, "stat -c %U #{destination}")['stdout']).to eq("nobody\n")
    end

    it 'downloads as the run-as user a file that only the user may read' do
      source = File.join(remote_dir, 'secret')
      expect(runner.run_command(target, "echo secret > #{source} && chown nobody #{source} && chmod 400 #{source}")).to be_ok

      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], source, destination, run_as: 'nobody').first

        expect(result).to be_ok
        expect(File.read(result['path'])).to eq("secret\n")
      end
    end

    it 'fails a download as the run-as user of a file that only root may read, and writes nothing' do
      source = File.join(remote_dir, 'root-only')
      expect(runner.run_command(target, "echo secret > #{source} && chmod 600 #{source}")).to be_ok

      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], source, destination, run_as: 'nobody').first

        expect(result.error_hash).to include('kind' => 'bolt/choria-file-transfer-failed', 'msg' => /Permission denied/)
        expect(Dir.children(destination)).to be_empty
      end
    end
  end

  context 'with the bolt_tasks agent and the OpenVox server' do
    include BoltSpec::PAL

    let(:pal) { make_pal }
    let(:hint) { 'Set task-agent to shell, or pass --choria-task-agent shell, to run the task through the shell agent.' }

    before do
      # The first download waits for the server to load its environment
      bolt_tasks = { 'task-agent' => 'bolt_tasks', 'rpc-timeout' => 60 }
      set_config(target, bolt_tasks)
      set_config(second_target, bolt_tasks)
    end

    it 'runs a task that every node downloads from the server, with its parameters in the environment' do
      results = runner.batch_task([target, second_target], pal.get_task('sample::echo'), { 'message' => 'hello' })

      expect(results.to_h { |result| [result.target.host, result.message.chomp] })
        .to eq('choria_node1' => 'choria_node1 got passed the message: hello',
               'choria_node2' => 'choria_node2 got passed the message: hello')
    end

    it 'runs a task that every node downloads from the server, with the parameters of its own target' do
      mapping = { target => { 'message' => 'hello' }, second_target => { 'message' => 'goodbye' } }
      results = runner.batch_task_with([target, second_target], pal.get_task('sample::echo'), mapping)

      expect(results.to_h { |result| [result.target.host, result.message.chomp] })
        .to eq('choria_node1' => 'choria_node1 got passed the message: hello',
               'choria_node2' => 'choria_node2 got passed the message: goodbye')
    end

    it 'passes the parameters of a task on stdin' do
      result = runner.batch_task([target], pal.get_task('sample::stdin'), { 'message' => 'hello' }).first

      expect(result.value).to eq('message' => 'hello')
    end

    it 'gives a task the files its metadata lists, from its own module and from others' do
      result = runner.batch_task([target], pal.get_task('shareable'), {}).first

      files = result.message.split("\n").map(&:strip).sort
      expect(files.count).to eq(4)
      expect(files[0]).to match(%r{^174 .*/shareable/tasks/unknown_file.json$})
      expect(files[1]).to match(%r{^236 .*/shareable/tasks/list.sh$})
      expect(files[2]).to match(%r{^398 .*/results/lib/puppet/functions/results/make_result.rb$})
      expect(files[3]).to match(%r{^43 .*/error/tasks/fail.sh$})
    end

    it 'reports a task that exits non-zero with its output and the error the other transports report' do
      result = runner.batch_task([target], pal.get_task('error::fail'), {}).first

      expect(result['_output']).to eq("failing\n")
      expect(result.error_hash).to include('kind' => 'puppetlabs.tasks/task-error', 'msg' => 'The task failed with exit code 1',
                                           'details' => { 'exit_code' => 1 })
    end

    it 'prints a JSON object that a task returns with streaming enabled' do
      Bolt::Logger.stream = true
      printed = record_streamed_output

      expect(runner.batch_task([target], pal.get_task('sample::stdin'), { 'message' => 'hello' })).to all(be_ok)
      expect(printed).to eq(['[choria://choria_node1] out: {"message":"hello"}'])
    end

    it 'fails a task that the server does not have' do
      with_task_containing('tasks_test', "#!/bin/sh\necho hello", 'stdin', '.sh') do |task|
        result = runner.batch_task([target], task, {}).first

        expect(result.error_hash).to include(
          'kind' => 'bolt/choria-rpc-error',
          'msg' => %r{\Abolt_tasks\.download on choria://choria_node1 returned RPC error: Could not download task file: .*404.*\(code 5\)\. }m
        )
        expect(result.error_hash['msg']).to end_with(
          "If the task is missing from the 'production' environment on the OpenVox server, or its files differ there, add or " \
          'update it there, since the bolt_tasks agent downloads a task from the server. Set task-agent to shell, or pass ' \
          '--choria-task-agent shell, to run the task through the shell agent.'
        )
      end
    end

    it 'fails a task whose file type has an interpreters entry, which the agent cannot apply' do
      set_config(target, 'interpreters' => { '.sh' => '/bin/sh' })

      result = runner.batch_task([target], pal.get_task('sample::echo'), { 'message' => 'hello' }).first

      expect(result.error_hash).to include(
        'kind' => 'bolt/choria-unsupported-task',
        'msg' => "The interpreters option has an entry for .sh files, which the bolt_tasks agent cannot apply to task sample::echo. #{hint}"
      )
    end

    it 'fails a task whose arguments are longer as JSON than the agent accepts' do
      result = runner.batch_task([target], pal.get_task('sample::echo'), { 'message' => 'x' * 102_400 }).first

      expect(result.error_hash).to include(
        'kind' => 'bolt/choria-unsupported-task',
        'msg' => "The arguments of task sample::echo are 102414 characters long as JSON, and the bolt_tasks agent accepts 102400. #{hint}"
      )
    end

    it 'fails a task that takes its input from the environment only and has a hash argument, which the agent does not pass as JSON' do
      with_task_containing('tasks_test', "#!/bin/sh\nprintenv PT_tags", 'environment', '.sh') do |task|
        result = runner.batch_task([target], task, { 'tags' => { 'role' => 'web' } }).first

        expect(result.error_hash).to include(
          'kind' => 'bolt/choria-unsupported-task',
          'msg' => 'Task tasks_test takes its input from the environment only, where the bolt_tasks agent does not pass these ' \
                   "parameters as JSON: tags. #{hint}"
        )
      end
    end
  end

  context 'with the openbolt_apply agent' do
    include BoltSpec::Integration
    include BoltSpec::Project

    let(:job_root) { '/opt/puppetlabs/mcollective/openbolt_apply-jobs' }

    # Runs a plan of the choria_apply fixture module through the CLI, with the Choria config above
    # and the changes in config
    def run_apply_plan(plan, targets, params: {}, config: {}, flags: [])
      project_config = { 'modulepath' => [fixtures_path('choria', 'apply')] }
      project_inventory = { 'config' => { 'choria' => transport_config.merge(config) } }
      with_project(config: project_config, inventory: project_inventory) do |project|
        run_cli_json(['plan', 'run', "choria_apply::#{plan}", '--targets', targets.map(&:name).join(','),
                      '--params', JSON.generate(params), *flags], project: project)
      end
    end

    # The names of the job directories on the node. Their root exists once the node had its first job
    def job_directories(node)
      runner.run_command(node, "ls -A #{job_root}")['stdout'].split
    end

    it 'collects the facts of every node, with a custom fact from a module that only the local project has' do
      results = run_apply_plan('facts', [target, second_target])

      expect(results).to all(include('status' => 'success'))
      expect(results.to_h { |result| [result['target'], result.dig('value', 'networking', 'hostname')] })
        .to eq(target.name => 'choria_node1', second_target.name => 'choria_node2')
      expect(results.map { |result| result.dig('value', 'choria_apply_project') }).to all(eq('from the local project'))
    end

    it 'gets a resource from every node' do
      results = run_apply_plan('resources', [target, second_target])

      expect(results).to all(include('status' => 'success',
                                     'value' => { 'resources' => [include('type' => 'File', 'title' => '/etc/hostname')] }))
      expect(results.map { |result| result['target'] }).to contain_exactly(target.name, second_target.name)
    end

    it 'fails only the node without the agent' do
      hint = 'Running an apply block, apply_prep, or get_resources over Choria needs the OpenVox agent ' \
             'and the openbolt_apply Choria agent on the target.'
      results = run_apply_plan('facts', [target, second_target, target_without_agents])

      expect(results).to contain_exactly(
        include('target' => target.name, 'status' => 'success'),
        include('target' => second_target.name, 'status' => 'success'),
        include('target' => target_without_agents.name,
                'value' => include('_error' => include(missing_agent_error('openbolt_apply', hint))))
      )
    end

    it 'fails a run past apply-timeout and removes its job directory also when cleanup is off' do
      jobs_before = job_directories(target)
      # The node takes 5 seconds or a little more to stop the run, and the cleanup waits rpc-timeout for that
      results = run_apply_plan('sleep', [target], config: { 'apply-timeout' => 5, 'cleanup' => false, 'rpc-timeout' => 30 })

      expect(results).to contain_exactly(
        include('status' => 'failure', 'value' => include('_error' => include('kind' => 'bolt/choria-apply-timeout')))
      )
      expect(job_directories(target)).to eq(jobs_before)
    end

    context 'with a file to apply' do
      let(:path) { "/tmp/choria-apply-#{SecureRandom.hex(4)}" }

      after { runner.batch_command([target, second_target], "rm -f #{path}") }

      def file_digests
        runner.batch_command([target, second_target], "sha256sum #{path}").map { |result| result['stdout'].split.first }
      end

      it 'applies the file on every node, returns a report per node, and leaves no job directory' do
        jobs_before = [target, second_target].map { |node| job_directories(node) }
        results = run_apply_plan('file', [target, second_target], params: { 'path' => path, 'content' => "applied\n" })

        expect(results).to all(include('status' => 'success',
                                       'value' => include('report' => include('resource_statuses' => include("File[#{path}]")))))
        expect(results.map { |result| result['target'] }).to contain_exactly(target.name, second_target.name)
        expect(runner.batch_command([target, second_target], "cat #{path}").map { |result| result['stdout'] })
          .to eq(["applied\n"] * 2)
        expect([target, second_target].map { |node| job_directories(node) }).to eq(jobs_before)
      end

      it 'prints the report of each node with streaming enabled' do
        printed = record_streamed_output
        results = run_apply_plan('file', [target, second_target], params: { 'path' => path, 'content' => "applied\n" }, flags: ['--stream'])

        expect(results).to all(include('status' => 'success'))
        reports = printed.grep(/\] out: /).to_h do |text|
          prefix = text[/\A.*?\] out: /]
          [prefix, JSON.parse(text.lines.map { |line| line.delete_prefix(prefix) }.join)]
        end
        expect(reports).to eq(results.to_h { |result| ["[#{result['target']}] out: ", result['value']['report']] })
      end

      it 'applies the file as root when run-as names another user' do
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => "applied\n" }, config: { 'run-as' => 'nobody' })

        expect(results).to contain_exactly(include('status' => 'success'))
        expect(runner.run_command(target, "stat -c %U #{path}")['stdout']).to eq("root\n")
      end

      it 'keeps the job directory of a completed run without its arguments and plugins when cleanup is off' do
        jobs_before = job_directories(target)
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => "kept\n" }, config: { 'cleanup' => false })

        expect(results).to contain_exactly(include('status' => 'success'))
        kept_jobs = job_directories(target) - jobs_before
        expect(kept_jobs.size).to eq(1)
        job_directory = File.join(job_root, kept_jobs.first)
        kept_files = runner.run_command(target, "ls -A #{job_directory}")['stdout'].split
        expect(kept_files).to include('helper.rb', 'result.json')
        expect(kept_files & %w[arguments.json plugins.tgz]).to be_empty
        runner.run_command(target, "rm -rf #{job_directory}")
      end

      it 'runs the apply on both nodes as 1 job, which leaves the same job directory on each when cleanup is off' do
        jobs_before = [target, second_target].map { |node| job_directories(node) }
        results = run_apply_plan('file', [target, second_target], params: { 'path' => path, 'content' => "kept\n" },
                                                                  config: { 'cleanup' => false })

        expect(results).to contain_exactly(include('target' => target.name, 'status' => 'success'),
                                           include('target' => second_target.name, 'status' => 'success'))
        kept_jobs = [target, second_target].zip(jobs_before).map { |node, node_jobs_before| job_directories(node) - node_jobs_before }
        expect(kept_jobs.map(&:size)).to eq([1, 1])
        expect(kept_jobs.last).to eq(kept_jobs.first)
        job_directory = File.join(job_root, kept_jobs.first.first)
        runner.batch_command([target, second_target], "rm -rf #{job_directory}")
      end

      it 'applies a catalog larger than message-data-size' do
        # The catalog contains the content, so it takes several requests of 1 KiB
        content = "A line that takes the catalog past 1 KiB\n" * 100
        results = run_apply_plan('file', [target, second_target], params: { 'path' => path, 'content' => content },
                                                                  config: { 'message-data-size' => 1 })

        expect(results).to all(include('status' => 'success'))
        expect(file_digests).to eq([Digest::SHA256.hexdigest(content)] * 2)
      end

      it 'applies a catalog with characters outside ASCII and writes them intact' do
        # The Choria server starts the agent without a locale
        content = "Grüße aus Köln, 東京 ✓\n"
        results = run_apply_plan('file', [target, second_target], params: { 'path' => path, 'content' => content })

        expect(results).to all(include('status' => 'success'))
        expect(file_digests).to eq([Digest::SHA256.hexdigest(content)] * 2)
      end

      it 'gives the commands of the apply the tmpdir option as their TMPDIR' do
        results = run_apply_plan('tmpdir', [target], params: { 'path' => path }, config: { 'tmpdir' => '/var/tmp' })

        expect(results).to contain_exactly(include('status' => 'success'))
        expect(runner.run_command(target, "cat #{path}")['stdout']).to eq('/var/tmp')
      end

      it 'fails the run on a node where the tmpdir option names no directory' do
        jobs_before = job_directories(target)
        missing = "/tmp/choria-apply-missing-#{SecureRandom.hex(4)}"
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => "applied\n" }, config: { 'tmpdir' => missing })

        expect(results).to contain_exactly(
          include('status' => 'failure',
                  'value' => include('_error' => include('msg' => include("The tmpdir #{missing} is not a directory on this node, so the job "))))
        )
        # The job directory of a failed run request stays on the node, since the run may have started
        (job_directories(target) - jobs_before).each { |job| runner.run_command(target, "rm -rf #{File.join(job_root, job)}") }
      end
    end
  end
end
