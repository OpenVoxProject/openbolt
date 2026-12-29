# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'json'
require 'bolt_spec/choria'
require 'bolt_spec/sensitive'

describe Bolt::Transport::Choria::Apply::Run do
  include_context 'choria transport'
  include_context 'choria multi-target'
  include BoltSpec::Sensitive

  let(:target3) { inventory.get_target('choria://node3.example.com') }
  let(:job) { '0123456789abcdef' }
  let(:helper_path) { File.expand_path('../../../../../libexec/apply_catalog.rb', __dir__) }
  let(:helper_content) { "puts 'the helper'" }
  let(:task) { make_apply_helper_task('apply_helpers::apply_catalog', helper_path) }
  let(:tarball) { 'the plugin tarball' }
  # As the Applicator passes them, with the catalog and the plugins Sensitive.
  let(:arguments) do
    { 'catalog' => make_sensitive({ 'name' => 'node' }), 'plugins' => make_sensitive(Base64.encode64(tarball)), '_noop' => false }
  end
  let(:report) { '{"status":"unchanged"}' }
  let(:logged) { [] }
  let(:posix_directory) { "/opt/puppetlabs/mcollective/openbolt_apply-jobs/#{job}" }

  before(:each) do
    inventory.set_config(target3, 'transport', 'choria')
    inventory.set_config(target3, %w[choria config-file], @choria_config_file.path)
    stub_agents([target, target2], %w[rpcutil openbolt_apply])
    allow(File).to receive(:binread).and_call_original
    allow(File).to receive(:binread).with(helper_path).and_return(helper_content)
    allow(SecureRandom).to receive(:hex).and_call_original
    allow(SecureRandom).to receive(:hex).with(8).and_return(job)
    %i[debug info warn error].each do |level|
      allow(transport.logger).to receive(level) { |*messages, &block| logged << [level, block ? block.call : messages.first] }
    end
  end

  def warnings
    logged.filter_map { |level, message| message if level == :warn }
  end

  # The identities each request of the action went to.
  def recipients(requests, action)
    requests.select { |request| request[:action] == action }.map { |request| request[:identities] }
  end

  # The content of each put of the named file, with the identities it went to.
  def puts_of(requests, name)
    requests.select { |request| request[:action] == :put && request[:name] == name }
            .map { |request| [Base64.strict_decode64(request[:data]), request[:identities]] }
  end

  def unknown_warning(each_target)
    "No answer shows whether the run on #{each_target.safe_name} has ended, so its job directory #{posix_directory} stays on " \
      "the node. The run's arguments in it, which can contain a catalog, are removed when the run ends. If the run never " \
      'started or ended without a result, they stay until someone removes the directory.'
  end

  describe 'a job' do
    it 'makes 12 RPC calls on 3 targets with output on both streams, and 10 once discovery is cached' do
      stub_agents(target3, %w[rpcutil openbolt_apply])
      targets = [target, target2, target3]
      requests = stub_apply_job(targets.to_h { |each_target| [each_target, { stdout: report, stderr: 'warning' }] })
      mapping = targets.to_h { |each_target| [each_target, arguments.merge('catalog' => make_sensitive({ 'name' => each_target.host }))] }
      clients = 0
      allow(MCollective::RPC::Client).to receive(:new) do
        clients += 1
        mock_rpc_client
      end

      transport.batch_task_with(targets, task, mapping)
      first_job = clients
      transport.batch_task_with(targets, task, mapping)

      all = %w[node1.example.com node2.example.com node3.example.com]
      expect(requests.first(10).map { |request| [request[:action], request[:name] || request[:stream], request[:identities]] })
        .to eq([[:put, 'helper', all], [:put, 'plugins', all], [:put, 'arguments', ['node1.example.com']],
                [:put, 'arguments', ['node2.example.com']], [:put, 'arguments', ['node3.example.com']], [:run, nil, all],
                [:status, nil, all], [:output, 'stdout', all], [:output, 'stderr', all], [:cleanup, nil, all]])
      expect([first_job, clients - first_job]).to eq([12, 10])
    end

    it 'starts 1 run with apply-timeout as its timeout and without tmpdir, which has its default, on the targets that got all 3 files' do
      inventory.set_config(target, %w[choria apply-timeout], 900)
      refused = make_rpc_result(sender: target2, statuscode: 1, statusmsg: 'The job directory is full')
      requests = stub_apply_job(target => { stdout: report }, target2 => { replies: { put: refused } })

      results = transport.batch_task([target, target2], task, arguments)

      expect(requests.select { |request| request[:action] == :run })
        .to eq([{ job: job, timeout: 900, action: :run, identities: ['node1.example.com'] }])
      expect(results.last.error_hash).to include('msg' => 'The job directory is full', 'kind' => 'bolt/choria-apply-failed')
    end

    { 'plugins' => %w[helper plugins], 'arguments' => %w[helper plugins arguments] }.each do |file_name, files_to_node2|
      it "sends no later file and no run to a target that does not answer the put of the #{file_name} file, fails it with " \
         'that error while the other target completes, and cleans up both without a warning' do
        requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
        # The second node does not answer the put of this file.
        allow(mock_rpc_client).to receive(:put).with(hash_including(name: file_name)) do |**request|
          requests << request.merge(action: :put, identities: mock_rpc_client.options[:filter]['identity'].dup)
          [make_rpc_result(sender: target)]
        end

        results = transport.batch_task([target, target2], task, arguments)

        expect(requests.select { |request| request[:action] == :put && request[:identities].include?('node2.example.com') }
                       .map { |request| request[:name] }).to eq(files_to_node2)
        expect(recipients(requests, :run)).to eq([['node1.example.com']])
        expect(results.first.value).to eq('status' => 'unchanged')
        expect(results.last.error_hash['msg']).to eq('No response from choria://node2.example.com for openbolt_apply.put')
        expect(recipients(requests, :cleanup)).to eq([%w[node1.example.com node2.example.com]])
        expect(warnings).to be_empty
      end
    end

    it 'sends no run and no status request when no target answers the put of the helper, fails each with that error, ' \
       'and cleans up both without a warning' do
      requests = stub_apply_job(target => { replies: { put: nil } }, target2 => { replies: { put: nil } })

      results = transport.batch_task([target, target2], task, arguments)

      both = %w[node1.example.com node2.example.com]
      expect(requests.map { |request| [request[:action], request[:identities]] }).to eq([[:put, both], [:cleanup, both]])
      expect(results.map { |result| result.error_hash['msg'] })
        .to eq(['No response from choria://node1.example.com for openbolt_apply.put',
                'No response from choria://node2.example.com for openbolt_apply.put'])
      expect(warnings).to be_empty
    end

    it "puts the helper's bytes in chunks of 512 KiB with a batch size of 256 when the options are unset" do
      allow(File).to receive(:binread).with(helper_path).and_return(('h' * 512 * 1024) + 't')
      requests = stub_apply_job(target => { stdout: report })
      batch_sizes = []
      allow(mock_rpc_client).to receive(:batch_size=) { |size| batch_sizes << size }

      transport.batch_task([target], task, arguments)

      helper_puts = requests.select { |request| request[:action] == :put && request[:name] == 'helper' }
      expect(helper_puts.map { |request| request[:offset] }).to eq([0, 512 * 1024])
      expect(puts_of(requests, 'helper').map(&:first).join).to eq(('h' * 512 * 1024) + 't')
      expect(batch_sizes.uniq).to eq([256])
    end

    it 'cuts files and output pages at message-data-size KiB and batches by upload-batch-size when they are set' do
      inventory.set_config(target, %w[choria message-data-size], 1)
      inventory.set_config(target, %w[choria upload-batch-size], 7)
      allow(File).to receive(:binread).with(helper_path).and_return('h' * 1025)
      requests = stub_apply_job(target => { stdout: report })
      batch_sizes = []
      allow(mock_rpc_client).to receive(:batch_size=) { |size| batch_sizes << size }

      transport.batch_task([target], task, arguments)

      helper_puts = requests.select { |request| request[:action] == :put && request[:name] == 'helper' }
      expect(helper_puts.map { |request| request[:offset] }).to eq([0, 1024])
      expect(requests.select { |request| request[:action] == :output }.map { |request| request[:max_bytes] }.uniq).to eq([1024])
      expect(batch_sizes.uniq).to eq([7])
    end

    it 'puts the decoded plugin tarball once to all of the targets' do
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })

      transport.batch_task([target, target2], task, arguments)

      expect(puts_of(requests, 'plugins')).to eq([[tarball, %w[node1.example.com node2.example.com]]])
    end

    it 'puts the unwrapped arguments of 1 group once, without plugins and with plugins_file' do
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })

      transport.batch_task([target, target2], task, arguments)

      sent = puts_of(requests, 'arguments')
      expect(sent.map(&:last)).to eq([%w[node1.example.com node2.example.com]])
      expect(JSON.parse(sent.first.first)).to eq('catalog' => { 'name' => 'node' }, '_noop' => false, 'plugins_file' => 'plugins.tgz')
    end

    it "returns task results whose value is the helper's parsed stdout and whose exit code is the helper's, also when it is not 0" do
      stub_apply_job(target => { stdout: report }, target2 => { stdout: '{"status":"failed"}', stderr: 'Error: boom', exitcode: 2 })

      results = transport.batch_task([target, target2], task, arguments)

      expect(results.map { |result| [result.target, result.action, result.object] })
        .to eq([[target, 'task', task.name], [target2, 'task', task.name]])
      expect(results.first.value).to eq('status' => 'unchanged')
      expect(results.last.value).to include('status' => 'failed')
      expect(results.last.error_hash['details']).to include('exit_code' => 2)
    end
  end

  describe 'the targets it refuses' do
    it 'fails a target without the agent with the hint before any request to it, while the other target completes, ' \
       'and fires node_start and node_result once for each' do
      stub_agents(target2, %w[rpcutil])
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      events = []

      results = transport.batch_task([target, target2], task, arguments) { |event| events << event }

      expect(results.find { |result| result.target == target2 }.error_hash).to include(
        'kind' => 'bolt/choria-agent-not-available',
        'msg' => "The 'openbolt_apply' agent is not available on choria://node2.example.com. Running an apply block, " \
                 'apply_prep, or get_resources over Choria needs the OpenVox agent and the openbolt_apply Choria agent ' \
                 'on the target.'
      )
      expect(results.find { |result| result.target == target }.value).to eq('status' => 'unchanged')
      expect(requests.flat_map { |request| request[:identities] }.uniq).to eq(['node1.example.com'])
      expect(events.select { |event| event[:type] == :node_start }.map { |event| event[:target] }).to contain_exactly(target, target2)
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end
  end

  describe 'a run as another user' do
    it 'warns that a run_as user other than root has no effect on a POSIX target, and runs the job as root' do
      requests = stub_apply_job(target => { stdout: report })
      expect(Bolt::Logger).to receive(:warn_once).with(
        'choria_apply_run_as',
        'Run-as has no effect on an apply block, apply_prep, or get_resources over the Choria transport. The openbolt_apply ' \
        "Choria agent runs them as the user of the Choria server, which is root, and not as 'deploy'."
      )

      result = transport.batch_task([target], task, arguments, { run_as: 'deploy' }).first

      expect(result.value).to eq('status' => 'unchanged')
      expect(requests.find { |request| request[:action] == :run }).not_to include(:run_as)
    end

    it 'warns about a run_as user for the POSIX target of a batch that has its Windows target first' do
      stub_agents(target2, %w[rpcutil openbolt_apply], os_family: 'windows')
      stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      expect(Bolt::Logger).to receive(:warn_once).with('choria_apply_run_as', /not as 'deploy'/)

      transport.batch_task([target2, target], task, arguments, { run_as: 'deploy' })
    end

    it 'does not warn about a run_as user in a batch of only Windows targets' do
      stub_agents([target, target2], %w[rpcutil openbolt_apply], os_family: 'windows')
      stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      expect(Bolt::Logger).not_to receive(:warn_once)

      results = transport.batch_task([target, target2], task, arguments, { run_as: 'deploy' })

      expect(results.count(&:ok?)).to eq(2)
    end
  end

  describe 'the tmpdir option' do
    it 'goes as the user wrote it into the run request to every target, without a warning' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria tmpdir], '/var/tmp') }
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      expect(Bolt::Logger).not_to receive(:warn_once)

      results = transport.batch_task([target, target2], task, arguments)

      expect(requests.select { |request| request[:action] == :run })
        .to eq([{ job: job, timeout: 3600, tmpdir: '/var/tmp', action: :run, identities: %w[node1.example.com node2.example.com] }])
      expect(results.count(&:ok?)).to eq(2)
    end

    it 'fails every target with the error of a script and sends no request when it is not an absolute path' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria tmpdir], 'reltmp') }
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      events = []

      results = transport.batch_task([target, target2], task, arguments) { |event| events << event }

      expect(requests).to be_empty
      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash))
        .to all(include('kind' => 'bolt/validation-error', 'msg' => "Choria tmpdir must be an absolute path, got 'reltmp'"))
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end
  end

  describe 'the options it cannot apply' do
    it 'warns once that an interpreters entry for .rb files has no effect, and runs the job' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria interpreters], { '.rb' => '/usr/bin/ruby' }) }
      stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      expect(Bolt::Logger).to receive(:warn_once).with(
        'choria_apply_options',
        'An interpreters entry for .rb files has no effect on an apply block, apply_prep, or get_resources over the Choria ' \
        'transport. The openbolt_apply Choria agent runs them with the Ruby of the OpenVox agent.'
      )

      results = transport.batch_task([target, target2], task, arguments)

      expect(results.count(&:ok?)).to eq(2)
    end

    it 'does not warn with the default tmpdir and an interpreters entry for another extension' do
      inventory.set_config(target, %w[choria interpreters], { '.sh' => '/bin/bash' })
      stub_apply_job(target => { stdout: report })
      expect(Bolt::Logger).not_to receive(:warn_once)

      transport.batch_task([target], task, arguments)
    end
  end

  describe 'cleanup' do
    it 'goes in 1 request to the targets whose own option is on and to a timed out target whose option is off, and to no other' do
      inventory.set_config(target2, %w[choria cleanup], false)
      inventory.set_config(target3, %w[choria cleanup], false)
      stub_agents(target3, %w[rpcutil openbolt_apply])
      allow(Process).to receive(:clock_gettime).and_return(0, 0, 4000)
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report },
                                target3 => { replies: { status: make_apply_status_result(target3, completed: false) } })

      results = transport.batch_task([target, target2, target3], task, arguments)

      expect(recipients(requests, :cleanup)).to eq([%w[node1.example.com node3.example.com]])
      expect(results.last.error_hash).to include('msg' => 'The run timed out after 3600 seconds on choria://node3.example.com',
                                                 'kind' => 'bolt/choria-apply-timeout')
    end

    it 'sends no request when the option is off for every target and no run timed out, warns once that it skips the ' \
       'cleanup of the job directory that both share, and keeps the results' do
      inventory.set_config(target, %w[choria cleanup], false)
      inventory.set_config(target2, %w[choria cleanup], false)
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report })
      expect(Bolt::Logger).to receive(:warn).with('skip_cleanup', "Skipping cleanup of tmpdir #{posix_directory}")

      results = transport.batch_task([target, target2], task, arguments)

      expect(recipients(requests, :cleanup)).to be_empty
      expect(warnings).to be_empty
      expect(results.map(&:value)).to eq([{ 'status' => 'unchanged' }] * 2)
    end

    it 'leaves out a target whose run got no reply and one whose run got statuscode 1, which fail with that error, get no ' \
       'status request, and get the warning that names the job directory' do
      stub_agents(target3, %w[rpcutil openbolt_apply])
      unreadable = make_rpc_result(sender: target3, statuscode: 1, statusmsg: 'Could not run the agent')
      requests = stub_apply_job(target => { stdout: report }, target2 => { replies: { run: nil } },
                                target3 => { replies: { run: unreadable } })

      results = transport.batch_task([target, target2, target3], task, arguments)

      expect(results.drop(1).map { |result| result.error_hash['kind'] }).to eq(%w[bolt/choria-no-response bolt/choria-rpc-error])
      expect(results.last.error_hash['msg']).to include('Could not run the agent')
      expect(recipients(requests, :status)).to eq([['node1.example.com']])
      expect(recipients(requests, :cleanup)).to eq([['node1.example.com']])
      expect(warnings).to include(unknown_warning(target2), unknown_warning(target3))
    end

    it 'leaves out a target that the status rounds lost, which gets the warning, while the other target completes and ' \
       'is cleaned up' do
      requests = stub_apply_job(target => { stdout: report }, target2 => { replies: { status: nil } })

      results = transport.batch_task([target, target2], task, arguments)

      expect(results.first.value).to eq('status' => 'unchanged')
      expect(results.last.error_hash['kind']).to eq('bolt/choria-no-response')
      expect(recipients(requests, :status).size).to eq(3)
      expect(recipients(requests, :cleanup)).to eq([['node1.example.com']])
      expect(warnings).to eq([unknown_warning(target2)])
    end

    it 'leaves out every target the run went to when a status reply that is not a hash raises after the run has started, ' \
       'and gives each target the error as its result' do
      stub_agents(target3, %w[rpcutil openbolt_apply])
      refused = make_rpc_result(sender: target3, statuscode: 1, statusmsg: 'The job directory is full')
      requests = stub_apply_job(target => { stdout: report }, target2 => { stdout: report }, target3 => { replies: { put: refused } })
      allow(mock_rpc_client).to receive(:status).and_return([make_rpc_result(sender: target, data: ['not a hash']), make_rpc_result(sender: target2)])
      events = []

      results = transport.batch_task([target, target2, target3], task, arguments) { |event| events << event }

      expect(results.map(&:target)).to contain_exactly(target, target2, target3)
      expect(results.map { |result| result.error_hash.dig('details', 'class') }).to eq(%w[TypeError] * 3)
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target })
        .to contain_exactly(target, target2, target3)
      expect(recipients(requests, :cleanup)).to eq([['node3.example.com']])
      expect(warnings).to include(unknown_warning(target), unknown_warning(target2))
    end

    it 'warns with the job directory of each target where it fails, in the Windows form for a Windows target, and keeps the results' do
      stub_agents(target2, %w[rpcutil openbolt_apply], os_family: 'windows')
      refused = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'The helper may still be running')
      stub_apply_job(target => { stdout: report, replies: { cleanup: refused } }, target2 => { stdout: report, replies: { cleanup: nil } })

      results = transport.batch_task([target, target2], task, arguments)

      expect(results.map(&:value)).to eq([{ 'status' => 'unchanged' }] * 2)
      expect(warnings).to eq([
                               "The job directory #{posix_directory} on choria://node1.example.com could not be removed: " \
                               'openbolt_apply.cleanup on choria://node1.example.com returned RPC error: The helper may still be running (code 1)',
                               "The job directory %ALLUSERSPROFILE%\\PuppetLabs\\choria\\openbolt_apply-jobs\\#{job} on " \
                               'choria://node2.example.com could not be removed: ' \
                               'No response from choria://node2.example.com for openbolt_apply.cleanup'
                             ])
    end
  end

  it 'logs the job with the task and nothing of the arguments, the tarball, or the output' do
    stub_apply_job(target => { stdout: '{"message":"OUTPUT-MARKER"}' })
    secret_arguments = arguments.merge('catalog' => make_sensitive({ 'name' => 'CATALOG-MARKER' }),
                                       'plugins' => make_sensitive(Base64.encode64('TARBALL-MARKER')))

    transport.batch_task([target], task, secret_arguments)

    expect(logged).to include([:debug, a_string_including(job, 'apply_helpers::apply_catalog')])
    everything = logged.map(&:last).join("\n")
    ['CATALOG-MARKER', 'TARBALL-MARKER', Base64.strict_encode64('TARBALL-MARKER'), 'OUTPUT-MARKER'].each do |marker|
      expect(everything).not_to include(marker)
    end
  end
end
