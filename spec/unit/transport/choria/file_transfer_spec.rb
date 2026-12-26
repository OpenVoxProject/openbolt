# frozen_string_literal: true

require 'spec_helper'
require 'bolt_spec/choria'
require 'bolt_spec/choria_file_transfer'
require 'tmpdir'

describe Bolt::Transport::Choria do
  include_context 'choria transport'
  include_context 'choria multi-target'
  include_context 'choria file transfer library'

  let(:library) { BoltSpec::FakeFileTransfer }
  let(:source) { '/srv/app.tar' }
  let(:destination) { '/opt/app/app.tar' }
  let(:identities) { %w[node1.example.com node2.example.com] }

  before { stub_agents([target, target2], %w[rpcutil file_transfer]) }

  describe '#batch_upload' do
    it 'uploads through the library to the identities of the targets and answers a result per target' do
      results = transport.batch_upload([target, target2], source, destination)

      expect(library.clients.length).to eq(1)
      expect(library.clients.last.uploads).to eq([[source, destination, identities]])
      expect(results.map(&:target)).to eq([target, target2])
      expect(results.map(&:ok?)).to eq([true, true])
      expect(results.map(&:action).uniq).to eq(['upload'])
      expect(results.first.message).to include(destination)
    end

    it 'reports the destination it was given, like the other transports, when the file landed inside that directory' do
      library.on_upload { |_source, _destination, names| names.to_h { |name| [name, library::Outcome.success(name, '/opt/app/app.tar')] } }

      results = transport.batch_upload([target], source, '/opt/app')

      expect(results.first.message).to eq("Uploaded '/srv/app.tar' to 'node1.example.com:/opt/app'")
    end

    it 'answers agent-not-available for every target and builds no client when none has the agent' do
      stub_agents([target, target2], %w[rpcutil shell])

      results = transport.batch_upload([target, target2], source, destination)

      expect(results.map { |result| result.error_hash['kind'] }).to eq(%w[bolt/choria-agent-not-available bolt/choria-agent-not-available])
      expect(library.clients).to be_empty
    end

    it 'uploads as the user the call names through the run_as keyword of the library' do
      results = transport.batch_upload([target], source, destination, { run_as: 'deploy' })

      expect(results.first.ok?).to be(true)
      expect(library.clients.last.uploads).to eq([[source, destination, ['node1.example.com'], { run_as: 'deploy' }]])
    end

    it 'builds the client with the batch options and the transport logger' do
      inventory.set_config(target, %w[choria message-data-size], 65_536)
      inventory.set_config(target, %w[choria upload-batch-size], 100)
      inventory.set_config(target, %w[choria file-transfer-timeout], 45)

      transport.batch_upload([target, target2], source, destination)

      arguments = library.clients.last.arguments
      expect(arguments).to include(rpc_timeout: 45, message_data_size: 65_536, upload_batch_size: 100)
      expect(arguments[:logger]).to be(transport.logger)
    end

    it 'passes the default sizes and timeout without the options' do
      inventory.set_config(target, %w[choria rpc-timeout], 45)

      transport.batch_upload([target], source, destination)

      expect(library.clients.last.arguments).to include(rpc_timeout: 300, message_data_size: 512, upload_batch_size: 256)
    end

    it 'warns once that tmpdir has no effect, and uploads, when tmpdir is set' do
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria tmpdir], '/var/tmp') }
      expect(Bolt::Logger).to receive(:warn_once).with(
        'choria_upload_tmpdir',
        'The tmpdir option has no effect on an upload over the Choria transport. The file_transfer agent writes a file under a ' \
        'temporary name next to its destination.'
      )

      results = transport.batch_upload([target, target2], source, destination)

      expect(results.map(&:ok?)).to eq([true, true])
    end

    it 'does not warn about tmpdir when it has its default' do
      expect(Bolt::Logger).not_to receive(:warn_once)

      transport.batch_upload([target], source, destination)
    end

    it 'fires node_start and node_result for every target' do
      events = []

      transport.batch_upload([target, target2], source, destination) { |event| events << event }

      expect(events.map { |event| event[:type] }).to eq(%i[node_start node_start node_result node_result])
      expect(events.last(2).map { |event| event[:result].target }).to eq([target, target2])
    end

    it 'reports a failed outcome with the library message under the transport error kind and keeps the rest' do
      library.on_upload do |_source, _destination, names|
        names.to_h do |name|
          outcome = if name == 'node2.example.com'
                      library::Outcome.failure(name, :checksum_mismatch, 'expected abc, got def')
                    else
                      library::Outcome.success(name, destination)
                    end
          [name, outcome]
        end
      end

      results = transport.batch_upload([target, target2], source, destination)

      failed = results.find { |result| result.target == target2 }
      expect(failed.ok?).to be(false)
      expect(failed.error_hash['kind']).to eq('bolt/choria-checksum-mismatch')
      expect(failed.error_hash['msg']).to eq('expected abc, got def')
      expect(results.find { |result| result.target == target }.ok?).to be(true)
    end

    # The error kind a user sees for each failure kind the library answers.
    {
      no_response: 'bolt/choria-no-response',
      rpc_error: 'bolt/choria-rpc-error',
      rpc_failed: 'bolt/choria-rpc-failed',
      transfer_failed: 'bolt/choria-file-transfer-failed',
      payload_too_large: 'bolt/choria-payload-too-large',
      checksum_mismatch: 'bolt/choria-checksum-mismatch'
    }.each do |outcome_kind, error_kind|
      it "reports a #{outcome_kind} outcome as #{error_kind}" do
        library.on_upload do |_source, _destination, names|
          names.to_h { |name| [name, library::Outcome.failure(name, outcome_kind, 'not delivered')] }
        end

        results = transport.batch_upload([target], source, destination)

        expect(results.first.error_hash['kind']).to eq(error_kind)
      end
    end

    it 'reports an outcome kind a later library adds as a transfer failure' do
      library.on_upload { |_source, _destination, names| names.to_h { |name| [name, library::Outcome.failure(name, :quota_exceeded, 'over quota')] } }

      results = transport.batch_upload([target], source, destination)

      expect(results.first.error_hash['kind']).to eq('bolt/choria-file-transfer-failed')
      expect(results.first.error_hash['msg']).to eq('over quota')
    end

    it 'reports every target with the library message when it refuses the source before any call, after node_start' do
      library.on_upload { |_source, _destination, _names| raise ArgumentError, 'The source name "caf\xE9.bin" is not valid UTF-8' }
      events = []

      results = transport.batch_upload([target, target2], source, destination) { |event| events << event }

      expect(results.map { |result| result.error_hash['kind'] }.uniq).to eq(['bolt/choria-file-transfer-failed'])
      expect(results.map { |result| result.error_hash['msg'] }.uniq)
        .to eq(['The source name "caf\xE9.bin" is not valid UTF-8 (ArgumentError on the controller)'])
      expect(results.map(&:action).uniq).to eq(['upload'])
      expect(events.map { |event| event[:type] }).to eq(%i[node_start node_start node_result node_result])
    end

    it 'keeps the result of a target without the agent when the library raises for the rest' do
      stub_agents(target2, %w[rpcutil shell])
      library.on_upload { |source, _destination, _names| raise Errno::ENOENT, source }

      results = transport.batch_upload([target, target2], source, destination)

      expect(results.map { |result| [result.target, result.error_hash['kind']] })
        .to contain_exactly([target2, 'bolt/choria-agent-not-available'], [target, 'bolt/choria-file-transfer-failed'])
    end

    it 'gives each target the error itself, not a transfer failure, when the library raises an error that is not about the files on the controller' do
      library.on_upload { |_source, _destination, _names| raise 'the library hit a bug' }
      events = []

      results = transport.batch_upload([target, target2], source, destination) { |event| events << event }

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include('kind' => 'puppetlabs.tasks/exception-error', 'msg' => 'the library hit a bug'))
      expect(results.map(&:action).uniq).to eq(['upload'])
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'fails fast for a target without the agent and sends the library only the rest' do
      stub_agents(target2, %w[rpcutil shell])

      results = transport.batch_upload([target, target2], source, destination)

      expect(results.find { |result| result.target == target2 }.error_hash['kind']).to eq('bolt/choria-agent-not-available')
      expect(library.clients.last.uploads).to eq([[source, destination, ['node1.example.com']]])
    end

    it 'gives two targets behind one identity that identity once and the same outcome' do
      twin = inventory.get_target('twin')
      inventory.set_config(twin, 'transport', 'choria')
      inventory.set_config(twin, %w[choria host], 'node1.example.com')
      library.on_upload { |_source, _destination, names| names.to_h { |name| [name, library::Outcome.failure(name, :no_response, 'silent')] } }

      results = transport.batch_upload([target, twin], source, destination)

      expect(library.clients.last.uploads).to eq([[source, destination, ['node1.example.com']]])
      expect(results.map(&:target)).to eq([target, twin])
      expect(results.map { |result| result.error_hash['kind'] }.uniq).to eq(['bolt/choria-no-response'])
    end

    context 'when the library is not installed on this host' do
      before do
        allow(transport).to receive(:require).with('mcollective/util/file_transfer').and_raise(LoadError, 'cannot load such file')
      end

      it 'reports every capable target with the module to install and creates no client' do
        events = []

        results = transport.batch_upload([target, target2], source, destination) { |event| events << event }

        expect(results.map { |result| result.error_hash['kind'] }.uniq).to eq(['bolt/choria-file-transfer-library'])
        expect(results.first.error_hash['msg']).to include('not installed', 'mcollective_agent_file_transfer', 'client => true')
        expect(library.clients).to be_empty
        expect(events.map { |event| event[:type] }).to eq(%i[node_start node_start node_result node_result])
      end
    end
  end

  describe '#upload' do
    it 'uploads through the library to the identity of the target and returns its result' do
      result = transport.upload(target, source, destination)

      expect(library.clients.last.uploads).to eq([[source, destination, ['node1.example.com']]])
      expect(result.target).to eq(target)
      expect(result.ok?).to be(true)
      expect(result.message).to eq("Uploaded '/srv/app.tar' to 'node1.example.com:/opt/app/app.tar'")
    end

    it 'returns the failed outcome of the target as its result' do
      library.on_upload do |_source, _destination, names|
        names.to_h { |name| [name, library::Outcome.failure(name, :checksum_mismatch, 'expected abc, got def')] }
      end

      result = transport.upload(target, source, destination)

      expect(result.error_hash).to include('kind' => 'bolt/choria-checksum-mismatch', 'msg' => 'expected abc, got def')
    end
  end

  describe '#batch_download' do
    let(:workdir) { Dir.mktmpdir('bolt-choria-download') }

    after { FileUtils.remove_entry_secure(workdir) }

    # The per-target directory is the url-encoded safe name under the
    # destination, as Transport::Base names it for every transport.
    def directory_for(target)
      File.join(workdir, ERB::Util.url_encode(target.safe_name))
    end

    it 'downloads through the library into a directory per target under the destination' do
      results = transport.batch_download([target, target2], '/var/log/app.log', workdir)

      destination_dirs = { 'node1.example.com' => directory_for(target), 'node2.example.com' => directory_for(target2) }
      expect(library.clients.last.downloads).to eq([['/var/log/app.log', destination_dirs]])
      expect(directory_for(target)).to end_with('choria%3A%2F%2Fnode1.example.com')
      expect(results.map(&:ok?)).to eq([true, true])
      expect(results.map(&:action).uniq).to eq(['download'])
      expect(results.first.value['path']).to eq(File.join(directory_for(target), 'app.log'))
      expect(results.first.message).to eq("Downloaded 'node1.example.com:/var/log/app.log' to '#{directory_for(target)}'")
    end

    it 'downloads twin targets behind one identity in one call into the last twin\'s directory' do
      twin = inventory.get_target('twin')
      inventory.set_config(twin, 'transport', 'choria')
      inventory.set_config(twin, %w[choria host], 'node1.example.com')

      results = transport.batch_download([target, twin, target2], '/var/log/app.log', workdir)

      destination_dirs = { 'node1.example.com' => directory_for(twin), 'node2.example.com' => directory_for(target2) }
      expect(library.clients.last.downloads).to eq([['/var/log/app.log', destination_dirs]])
      expect(results.map(&:target)).to eq([target, twin, target2])
      expect(results.map { |result| result.value['path'] }).to eq([twin, twin, target2].map { |each| File.join(directory_for(each), 'app.log') })
    end

    it 'reports a failed outcome under the transport error kind' do
      library.on_download do |_source, destination_dirs|
        destination_dirs.keys.to_h { |name| [name, library::Outcome.failure(name, :transfer_failed, "/var/log/app.log does not exist on #{name}")] }
      end

      results = transport.batch_download([target], '/var/log/app.log', workdir)

      expect(results.first.error_hash['kind']).to eq('bolt/choria-file-transfer-failed')
      expect(results.first.error_hash['msg']).to include('does not exist')
      expect(results.first.action).to eq('download')
    end

    it 'downloads as the user the call names through the run_as keyword of the library' do
      results = transport.batch_download([target], '/var/log/app.log', workdir, { run_as: 'deploy' })

      expect(results.first.ok?).to be(true)
      expect(library.clients.last.downloads).to eq([['/var/log/app.log', { 'node1.example.com' => directory_for(target) }, { run_as: 'deploy' }]])
    end

    it 'fires node_start and node_result for every target' do
      events = []

      transport.batch_download([target, target2], '/var/log/app.log', workdir) { |event| events << event }

      expect(events.map { |event| event[:type] }).to eq(%i[node_start node_start node_result node_result])
    end

    it 'reports every capable target with the library message when it refuses a directory, and keeps the target without the agent' do
      stub_agents(target2, %w[rpcutil shell])
      library.on_download { |_source, _destination_dirs| raise ArgumentError, 'The destination directory for node1.example.com is not valid UTF-8' }
      events = []

      results = transport.batch_download([target, target2], '/var/log/app.log', workdir) { |event| events << event }

      expect(results.map { |result| [result.target, result.error_hash['kind'], result.action] })
        .to contain_exactly([target2, 'bolt/choria-agent-not-available', 'download'], [target, 'bolt/choria-file-transfer-failed', 'download'])
      expect(results.find { |result| result.target == target }.error_hash['msg']).to end_with('(ArgumentError on the controller)')
      expect(events.map { |event| event[:type] }).to eq(%i[node_start node_start node_result node_result])
      expect(events.last(2).map { |event| event[:result].target }).to contain_exactly(target, target2)
    end

    it 'gives each target the error itself, not a transfer failure, when the library raises an error that is not about the files on the controller' do
      library.on_download { |_source, _destination_dirs| raise 'the library hit a bug' }
      events = []

      results = transport.batch_download([target, target2], '/var/log/app.log', workdir) { |event| events << event }

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(results.map(&:error_hash)).to all(include('kind' => 'puppetlabs.tasks/exception-error', 'msg' => 'the library hit a bug'))
      expect(results.map(&:action).uniq).to eq(['download'])
      expect(events.select { |event| event[:type] == :node_result }.map { |event| event[:result].target }).to contain_exactly(target, target2)
    end
  end

  describe '#download' do
    it 'downloads through the library into the destination itself and returns the result of the target' do
      result = transport.download(target, '/var/log/app.log', '/srv/logs')

      expect(library.clients.last.downloads).to eq([['/var/log/app.log', { 'node1.example.com' => '/srv/logs' }]])
      expect(result.target).to eq(target)
      expect(result.value['path']).to eq('/srv/logs/app.log')
      expect(result.message).to eq("Downloaded 'node1.example.com:/var/log/app.log' to '/srv/logs'")
    end

    it 'returns the failed outcome of the target as its result' do
      library.on_download do |_source, destination_dirs|
        destination_dirs.keys.to_h { |name| [name, library::Outcome.failure(name, :transfer_failed, "/var/log/app.log does not exist on #{name}")] }
      end

      result = transport.download(target, '/var/log/app.log', '/srv/logs')

      expect(result.error_hash).to include('kind' => 'bolt/choria-file-transfer-failed')
      expect(result.action).to eq('download')
    end

    it 'downloads as the user in its options' do
      result = transport.download(target, '/var/log/app.log', '/srv/logs', { run_as: 'deploy' })

      expect(result.ok?).to be(true)
      expect(library.clients.last.downloads).to eq([['/var/log/app.log', { 'node1.example.com' => '/srv/logs' }, { run_as: 'deploy' }]])
    end
  end

  describe 'a transfer as another user' do
    it 'downloads from a Windows target in a call of its own without the user, since run-as has no effect there' do
      stub_agents(target2, %w[rpcutil file_transfer], os_family: 'windows')
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria run-as], 'deploy') }

      results = transport.batch_download([target, target2], '/var/log/app.log', '/srv/logs')

      expect(results.map(&:ok?)).to eq([true, true])
      # The transport expands the destination, which adds a drive on a Windows controller
      node1_dir, node2_dir = %w[node1 node2].map { |name| File.expand_path("/srv/logs/choria%3A%2F%2F#{name}.example.com") }
      expect(library.clients.flat_map(&:downloads))
        .to contain_exactly(['/var/log/app.log', { 'node1.example.com' => node1_dir }, { run_as: 'deploy' }],
                            ['/var/log/app.log', { 'node2.example.com' => node2_dir }])
    end

    it 'uploads without a user for the run-as user root, which the Choria server runs as' do
      result = transport.batch_upload([target], source, destination, { run_as: 'root' }).first

      expect(result.ok?).to be(true)
      expect(library.clients.last.uploads).to eq([[source, destination, ['node1.example.com']]])
    end

    { 'run-as-command' => %w[doas -u], 'sudo-executable' => '/usr/local/bin/sudo' }.each do |option, value|
      it "warns once that run-as-command and sudo-executable have no effect, and downloads, when #{option} is set for a user" do
        inventory.set_config(target, %w[choria run-as], 'deploy')
        inventory.set_config(target, ['choria', option], value)
        expect(Bolt::Logger).to receive(:warn_once).with(
          'choria_transfer_run_as_options',
          'The run-as-command and sudo-executable options have no effect on an upload or a download over the Choria transport. ' \
          'The file_transfer agent switches to the run-as user itself.'
        )

        result = transport.download(target, '/var/log/app.log', '/srv/logs')

        expect(result.ok?).to be(true)
      end
    end

    it 'uploads as the user only to the POSIX target of a batch that has its Windows target first, and warns about run-as-command' do
      stub_agents(target2, %w[rpcutil file_transfer], os_family: 'windows')
      [target, target2].each { |each_target| inventory.set_config(each_target, %w[choria run-as-command], %w[doas -u]) }
      expect(Bolt::Logger).to receive(:warn_once).with('choria_transfer_run_as_options', /run-as-command/)

      results = transport.batch_upload([target2, target], source, destination, { run_as: 'deploy' })

      expect(results.map(&:target)).to contain_exactly(target, target2)
      expect(library.clients.flat_map(&:uploads))
        .to contain_exactly([source, destination, ['node1.example.com'], { run_as: 'deploy' }], [source, destination, ['node2.example.com']])
    end

    it 'does not warn about run-as-command without a user' do
      inventory.set_config(target, %w[choria run-as-command], %w[doas -u])
      expect(Bolt::Logger).not_to receive(:warn_once)

      transport.download(target, '/var/log/app.log', '/srv/logs')
    end

    it 'does not warn about run-as-command for a Windows target, where run-as has no effect' do
      stub_agents(target, %w[rpcutil file_transfer], os_family: 'windows')
      inventory.set_config(target, %w[choria run-as-command], %w[doas -u])
      expect(Bolt::Logger).not_to receive(:warn_once)

      transport.download(target, '/var/log/app.log', '/srv/logs', { run_as: 'deploy' })
    end
  end

  describe 'a transfer with a client library before 1.1.0' do
    let(:library_error) do
      { 'kind' => 'bolt/choria-file-transfer-library',
        'msg' => 'The file_transfer client library on this host is older than 1.1.0, which the Choria transport requires. ' \
                 'Update the mcollective_agent_file_transfer module to 1.1.0 or later where OpenBolt runs.' }
    end

    before do
      stub_const('BoltSpec::FakeFileTransfer::Client', library::ClientWithoutRunAs)
      # A Windows target gets a library call of its own when the POSIX targets have a user
      stub_agents(target2, %w[rpcutil file_transfer], os_family: 'windows')
    end

    { 'without a user' => {}, 'as a user' => { run_as: 'deploy' } }.each do |description, options|
      it "gives every target the library error for an upload #{description} and uploads nothing" do
        results = transport.batch_upload([target, target2], source, destination, options)

        expect(results.map(&:target)).to eq([target, target2])
        expect(results.map(&:error_hash)).to all(include(library_error))
        expect(library.clients.flat_map(&:uploads)).to be_empty
      end

      it "gives every target the library error for a download #{description} and downloads nothing" do
        results = transport.batch_download([target, target2], '/var/log/app.log', '/srv/logs', options)

        expect(results.map(&:target)).to eq([target, target2])
        expect(results.map(&:error_hash)).to all(include(library_error))
        expect(library.clients.flat_map(&:downloads)).to be_empty
      end
    end
  end

  describe 'the options and the mutex the library gets' do
    it 'are the options the transport gives its own clients and the RPC mutex every call takes' do
      inventory.set_config(target, %w[choria broker-timeout], 45)
      inventory.set_config(target, %w[choria collective], 'production')
      transport.batch_upload([target, target2], source, destination)
      arguments = library.clients.last.arguments

      expect(arguments[:options]).to include(verbose: false, connection_timeout: 45, collective: 'production')
      held = nil
      transport.rpc_request('rpcutil', [target], 'lock check') do |_client|
        held = arguments[:mutex].owned?
        []
      end
      expect(held).to be(true)
    end
  end
end
