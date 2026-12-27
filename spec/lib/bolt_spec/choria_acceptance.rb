# frozen_string_literal: true

require 'bolt_spec/choria'
require 'bolt_spec/files'
require 'bolt_spec/integration'
require 'bolt_spec/project'
require 'bolt_spec/task'

# The setup of the acceptance suites, which run against real nodes.
RSpec.shared_context 'choria acceptance' do
  include BoltSpec::Choria
  include BoltSpec::Files
  include BoltSpec::Integration
  include BoltSpec::Project
  include BoltSpec::Task

  # MCollective loads the config once per process, so the first example's file serves them all
  let(:client_config) do
    # The transport loads the file_transfer client library from this libdir.
    # BOLT_CHORIA_FILE_TRANSFER_LIBDIR points it at the files directory of an
    # agent checkout instead.
    libdir = ENV.fetch('BOLT_CHORIA_FILE_TRANSFER_LIBDIR') do
      fixtures_path('choria', 'modules', 'mcollective_agent_file_transfer', 'files')
    end
    write_choria_config(collectives: 'mcollective', main_collective: 'mcollective', connector: 'nats',
                        securityprovider: 'choria', identity: 'bolt.mcollective', libdir: libdir, loglevel: 'warn')
  end
  let(:client_ssl_dir) { fixtures_path('choria', 'ssl', 'bolt.mcollective') }
  let(:transport_config) do
    {
      'config-file' => client_config.path,
      # Both brokers listen on 127.0.0.1, and on Windows the NATS client does not try a second address of
      # localhost when the first refuses
      'brokers' => '127.0.0.1:4222',
      'mcollective-certname' => 'bolt.mcollective',
      'ssl-ca' => fixtures_path('ssl', 'ca.pem'),
      'ssl-cert' => File.join(client_ssl_dir, 'cert.pem'),
      'ssl-key' => File.join(client_ssl_dir, 'key.pem'),
      # The shared examples write their tasks to temporary files, which no OpenVox server has for the
      # bolt_tasks agent to download
      'task-agent' => 'shell',
      # The examples with a node that never answers wait this long
      'rpc-timeout' => 10
    }
  end
  let(:inventory) { Bolt::Inventory.empty }
  let(:transport) { :choria }
  # The shared examples call the transport runner. As a let it is 1 instance per example,
  # so the nodes are discovered once
  let(:runner) { Bolt::Transport::Choria.new }

  after { client_config.close! }

  def choria_target(identity)
    node = inventory.get_target("choria://#{identity}")
    inventory.set_config(node, 'choria', transport_config)
    node
  end

  # Returns the list that gets every text that streaming prints
  def record_streamed_output
    [].tap { |printed| allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text } }
  end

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
end
