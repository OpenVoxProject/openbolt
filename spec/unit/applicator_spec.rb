# frozen_string_literal: true

require 'spec_helper'
require 'bolt/applicator'
require 'bolt/executor'
require 'bolt/inventory'
require 'bolt/pal'
require 'bolt/puppetdb'
require 'bolt/target'

describe Bolt::Applicator do
  let(:uri) { 'foobar' }
  let(:plugindirs) { [] }
  let(:target) { inventory.get_target(uri) }
  let(:inventory) { Bolt::Inventory.empty }
  let(:executor) { Bolt::Executor.new }
  let(:config) do
    { 'server_urls' => 'https://localhost:8081',
      'cacert' => '/path/to/cacert',
      'token' => 'token' }
  end
  let(:pdb_client) { Bolt::PuppetDB::Client.new(config: config) }
  let(:modulepath) { [Bolt::Config::Modulepath::BOLTLIB_PATH, Bolt::Config::Modulepath::MODULES_PATH] }
  let(:applicator) { Bolt::Applicator.new(inventory, executor, modulepath, plugindirs, nil, pdb_client, nil, 2, {}) }
  let(:ast) { { 'resources' => [] } }

  let(:report) {
    {
      'status' => 'unchanged',
      'resource_statuses' => {},
      'metrics' => {}
    }
  }

  let(:input) {
    {
      code_ast: ast,
      modulepath: modulepath,
      pdb_config: config.to_hash,
      hiera_config: nil,
      future: {}
    }
  }

  let(:target_hash) {
    {
      target: {
        name: uri,
        facts: { 'bolt' => true },
        variables: {},
        trusted: {
          authenticated: 'local',
          certname: uri,
          extensions: {},
          hostname: uri,
          domain: nil,
          external: {}
        }
      }
    }
  }

  it 'instantiates' do
    expect(applicator).to be
  end

  it 'errors with an empty catalog' do
    expect { applicator.apply([target], nil, nil) }
      .to raise_error(ArgumentError, /apply requires at least one statement/)
  end

  it 'passes catalog input' do
    expect(Open3).to receive(:capture3)
      .with('ruby', /bolt_catalog/, 'compile', stdin_data: input.merge(target_hash).to_json)
      .and_return(['{}', '', double(:status, success?: true)])
    expect(applicator.compile(target, input)).to eq({})
  end

  it 'logs messages returned on stderr at a lower level' do
    logs = [
      { level: 'debug', message: 'A message' },
      { level: 'info', message: 'Stuff happened' }
    ]

    expect(Open3).to receive(:capture3)
      .with('ruby', /bolt_catalog/, 'compile', stdin_data: input.merge(target_hash).to_json)
      .and_return(['{}', logs.map(&:to_json).join("\n"), double(:status, success?: true)])
    expect(applicator.compile(target, input)).to eq({})
    expect(@log_output.readlines).to eq(
      [
        "DEBUG  Bolt::Executor : Started with 1 max thread(s)\n",
        "DEBUG  Bolt::Inventory::Inventory : Did not find config for #{target.uri} in inventory\n",
        "TRACE  Bolt::Applicator : #{target.uri}: A message\n",
        "DEBUG  Bolt::Applicator : #{target.uri}: Stuff happened\n"
      ]
    )
  end

  context 'with Puppet mocked' do
    let(:loaders) { double('loaders') }
    let(:env_loader) { double('env_loader') }
    before(:each) do
      env = Puppet::Node::Environment.create(:testing, modulepath)
      allow(Puppet).to receive(:lookup).with(:current_environment).and_return(env)
      allow(scope).to receive(:to_hash).and_return({})
      allow(Puppet).to receive(:lookup).with(:pal_script_compiler).and_return(double(:script_compiler, type: nil))
      allow(Puppet).to receive(:lookup).with(:loaders).and_return(loaders)
      allow(Puppet).to receive(:lookup).with(:bolt_project).and_return(nil)
      allow(loaders).to receive(:private_environment_loader).and_return(env_loader)
      allow(env_loader).to receive(:load).with(:type, 'result').and_return(double('result'))
      allow(env_loader).to receive(:load).with(:type, 'resultset').and_return(double('resultset'))
      allow(env_loader).to receive(:load).with(:type, 'applyresult').and_return(double('applyresult'))
      allow(Puppet::Pal).to receive(:assert_type)
      allow(Puppet::Pops::Serialization::ToDataConverter).to receive(:convert).and_return(ast)
      allow(applicator).to receive(:count_statements)
    end

    let(:scope) { double('scope') }

    context 'without required modules specified (default)' do
      before do
        allow(Logging).to receive(:logger).and_return(mock_logger)
        allow(mock_logger).to receive(:[]).and_return(mock_logger)
        allow(mock_logger).to receive(:level=).with(any_args)
        allow(mock_logger).to receive(:debug).with(any_args)
        allow(mock_logger).to receive(:trace).with(any_args)
      end

      let(:mock_logger) { instance_double("Logging.logger") }
      let(:plugindirs) { modulepath }

      it 'syncs all modules' do
        #
        # Use a variable here instead of the Rspec let, so we can mock the logger
        #
        applicator = Bolt::Applicator.new(inventory, executor, modulepath, plugindirs, nil, pdb_client, nil, 2, {})
        expect(applicator).to receive(:compile).and_return(ast)
        result = Bolt::Result.new(target, value: report)
        allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task).and_return(result)
        allow(Bolt::ApplyResult).to receive(:puppet_missing_error).with(result).and_return(nil)

        expect(mock_logger).to receive(:trace).with(/Packing plugin/).at_least(:once)
        expect(mock_logger).to_not receive(:debug).with(/Syncing only required modules/)
        applicator.apply([target], :body, scope)
      end
    end

    context 'required modules specified' do
      before do
        allow(Logging).to receive(:logger).and_return(mock_logger)
        allow(mock_logger).to receive(:[]).and_return(mock_logger)
        allow(mock_logger).to receive(:level=).with(any_args)
        allow(mock_logger).to receive(:debug).with(any_args)
      end

      let(:mock_logger) { instance_double("Logging.logger") }
      let(:plugindirs) { modulepath }

      it 'syncs only required modules' do
        #
        # Use a variable here instead of the Rspec let, so we can mock the logger
        #
        applicator = Bolt::Applicator.new(inventory, executor, modulepath, plugindirs, nil, pdb_client, nil, 2, {})
        expect(applicator).to receive(:compile).and_return(ast)
        result = Bolt::Result.new(target, value: report)
        allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task).and_return(result)
        allow(Bolt::ApplyResult).to receive(:puppet_missing_error).with(result).and_return(nil)

        expect(mock_logger).to_not receive(:trace).with(/Packing plugin/)
        expect(mock_logger).to receive(:debug).with('Syncing only required modules: just_a_module_name.')

        applicator.apply_ast(:body, [target], { required_modules: ['just_a_module_name'] })
      end
    end

    it 'replaces failures to find Puppet' do
      expect(applicator).to receive(:compile).and_return(ast)
      result = Bolt::Result.new(target, value: report)
      allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task).and_return(result)

      expect(Bolt::ApplyResult).to receive(:puppet_missing_error).with(result).and_return(nil)

      applicator.apply([target], :body, scope)
    end

    it 'captures compile errors in a result set' do
      expect(applicator).to receive(:compile).and_raise('Something weird happened')

      resultset = applicator.apply([uri, '_catch_errors' => true], :body, scope)
      expect(resultset).to be_a(Bolt::ResultSet)
      expect(resultset).not_to be_ok
      expect(resultset.count).to eq(1)
      expect(resultset.first).not_to be_ok
      expect(resultset.first.error_hash['msg']).to match(/Something weird happened/)
    end

    it 'fails if the report signals failure' do
      expect(applicator).to receive(:compile).and_return(ast)
      allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task).and_return(
        Bolt::Result.new(target, value: report.merge('status' => 'failed'))
      )

      resultset = applicator.apply([target, '_catch_errors' => true], :body, scope)
      expect(resultset).to be_a(Bolt::ResultSet)
      expect(resultset).not_to be_ok
      expect(resultset.count).to eq(1)
      expect(resultset.first).not_to be_ok
      expect(resultset.first.error_hash['msg']).to match(/Resources failed to apply for #{uri}/)
    end

    it 'includes failed resource events for all failing targets when errored' do
      resources = {
        '/tmp/does/not/exist' => [{ 'status' => 'failure', 'message' => 'It failed.' }],
        'C:/does/not/exist' => [{ 'status' => 'failure', 'message' => 'It failed.' }],
        '/tmp/sure' => []
      }.map { |name, events| { "File[#{name}]" => { 'failed' => !events.empty?, 'events' => events } } }

      targets = inventory.get_targets(%w[target1 target2 target3])
      results = targets.zip(resources, %w[failed failed success]).map do |target, res, status|
        Bolt::Result.new(target, value: { 'status' => status, 'resource_statuses' => res, 'metrics' => {} })
      end

      allow(applicator).to receive(:compile).and_return(ast)
      allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task).and_return(*results)

      expect {
        applicator.apply([targets], :body, scope)
      }.to raise_error(Bolt::ApplyFailure, <<~MSG.chomp)
        Resources failed to apply for target1
          File[/tmp/does/not/exist]: It failed.
        Resources failed to apply for target2
          File[C:/does/not/exist]: It failed.
      MSG
    end

    it "only creates 2 threads" do
      running = Concurrent::AtomicFixnum.new
      promises = Concurrent::Array.new
      allow(applicator).to receive(:compile) do
        count = running.increment
        if count <= 2
          # Only first two will block, simplifying cleanup at the end
          delay = Concurrent::Promise.new { ast }
          promises << delay
          delay.value
        else
          ast
        end
      end

      targets = inventory.get_targets(%w[target1 target2 target3])
      allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task) do |_, batch|
        Bolt::Result.new(batch.first, value: report)
      end

      t = Thread.new {
        applicator.apply([targets], :body, scope)
      }
      sleep(0.2)

      expect(running.value).to eq(2)

      # execute all the promises to release the threads
      expect(promises.count).to eq(2)
      promises.each(&:execute)
      t.join
    end

    context 'with targets of the Choria transport' do
      let(:targets) { inventory.get_targets(%w[choria://node1 choria://node2 choria://node3]) }
      let(:failing_targets) { [] }
      let(:batch_task_with_calls) { Concurrent::Array.new }
      let(:published_events) { Concurrent::Array.new }

      def catalog_for(target)
        { 'resources' => [], 'name' => target.name }
      end

      before(:each) do
        allow(applicator).to receive(:compile) do |target, _scope|
          raise 'Something weird happened' if failing_targets.include?(target)

          catalog_for(target)
        end
        allow_any_instance_of(Bolt::Transport::Choria).to receive(:batches) { |_transport, choria_targets| [choria_targets] }
        allow_any_instance_of(Bolt::Transport::Choria)
          .to receive(:batch_task_with) do |_transport, batch, _task, target_mapping, options, &callback|
            batch_task_with_calls << { targets: batch, target_mapping: target_mapping, options: options.dup }
            batch.map do |batch_target|
              result = Bolt::Result.new(batch_target, value: report)
              callback.call(type: :node_result, result: result)
              result
            end
          end
        allow(executor).to receive(:publish_event) { |event| published_events << event }
      end

      it 'applies the catalogs of all targets in 1 batch_task_with call and publishes and returns an apply result for each target' do
        resultset = applicator.apply([targets, '_noop' => true, '_catch_errors' => true], :body, scope)

        expect(batch_task_with_calls.length).to eq(1)
        expect(batch_task_with_calls.first[:targets]).to match_array(targets)
        target_mapping = batch_task_with_calls.first[:target_mapping]
        expect(target_mapping.keys).to match_array(targets)
        target_mapping.each do |mapped_target, arguments|
          expect(arguments['catalog'].unwrap).to eq(catalog_for(mapped_target))
          expect(arguments).to include('_task' => 'apply_helpers::apply_catalog', '_noop' => true)
        end

        published_results = published_events.select { |event| event[:type] == :node_result }.map { |event| event[:result] }
        [published_results, resultset.results].each do |results|
          expect(results.map(&:target)).to match_array(targets)
          results.each do |result|
            expect(result).to be_a(Bolt::ApplyResult)
            expect(result.catalog).to eq(catalog_for(result.target))
          end
        end
      end

      it 'calls batch_task for an SSH target and batch_task_with once for the Choria targets, with the same task arguments ' \
         'apart from the catalog, and returns a successful result for each target' do
        ssh_target = inventory.get_target('ssh://node4')
        ssh_calls = Concurrent::Array.new
        allow_any_instance_of(Bolt::Transport::SSH).to receive(:batch_task) do |_transport, batch, _task, arguments|
          ssh_calls << { targets: batch, arguments: arguments }
          Bolt::Result.new(batch.first, value: report)
        end

        resultset = applicator.apply([[ssh_target] + targets, '_noop' => true, '_catch_errors' => true], :body, scope)

        expect(ssh_calls.map { |ssh_call| ssh_call[:targets] }).to eq([[ssh_target]])
        expect(batch_task_with_calls.map { |batch_call| batch_call[:targets] }).to match([match_array(targets)])
        batch_task_with_calls.first[:target_mapping].each_value do |arguments|
          expect(arguments.except('catalog')).to eq(ssh_calls.first[:arguments].except('catalog'))
        end
        expect(resultset.targets).to match_array([ssh_target] + targets)
        expect(resultset).to be_ok
      end

      it 'returns the compile error of every target and makes no batch_task_with call when every compile fails' do
        allow(applicator).to receive(:compile).and_raise('Something weird happened')

        resultset = applicator.apply([targets, '_catch_errors' => true], :body, scope)

        expect(batch_task_with_calls).to be_empty
        expect(resultset.targets).to match_array(targets)
        expect(resultset.map { |result| result.error_hash['msg'] }).to all(match(/Something weird happened/))
      end

      context 'when the compile of the first target fails' do
        let(:failing_targets) { targets.first(1) }

        it 'returns and publishes the compile error of that target and applies the catalogs of the other targets without it' do
          resultset = applicator.apply([targets, '_catch_errors' => true], :body, scope)

          failed_result = resultset.find(failing_targets.first.name)
          expect(failed_result.error_hash['msg']).to match(/Something weird happened/)
          expect(published_events).to include(type: :node_result, result: failed_result)
          expect(batch_task_with_calls.map { |batch_call| batch_call[:targets] }).to match([match_array(targets.drop(1))])
          expect(resultset.ok_set.targets).to match_array(targets.drop(1))
        end

        it 'returns the compile error of that target and the error of batch_task_with for the other targets when batch_task_with raises' do
          allow_any_instance_of(Bolt::Transport::Choria).to receive(:batch_task_with).and_raise('The transport failed')

          resultset = applicator.apply([targets, '_catch_errors' => true], :body, scope)

          expect(resultset.find(failing_targets.first.name).error_hash['msg']).to match(/Something weird happened/)
          expect(targets.drop(1).map { |target| resultset.find(target.name).error_hash['msg'] })
            .to all(match(/The transport failed/))
        end
      end

      it 'makes 1 batch_task_with call for each batch of the transport, with the targets of that batch' do
        allow_any_instance_of(Bolt::Transport::Choria)
          .to receive(:batches) { |_transport, choria_targets| [choria_targets.first(2), choria_targets.drop(2)] }

        resultset = applicator.apply([targets, '_catch_errors' => true], :body, scope)

        expect(batch_task_with_calls.map { |batch_call| batch_call[:targets] })
          .to contain_exactly(targets.first(2), targets.drop(2))
        expect(resultset.ok_set.targets).to match_array(targets)
      end

      it 'passes the run_as default of the executor in the options of batch_task_with' do
        executor.run_as = 'root'

        applicator.apply([targets, '_catch_errors' => true], :body, scope)

        expect(batch_task_with_calls.first[:options]).to include(run_as: 'root')
      end
    end

    it 'calls batch_task once per target for targets of the pcp transport, whose batch_task_with raises' do
      targets = inventory.get_targets(%w[pcp://node1 pcp://node2])
      allow(applicator).to receive(:compile).and_return(ast)
      batch_task_batches = Concurrent::Array.new
      allow_any_instance_of(Bolt::Transport::Orch).to receive(:batch_task) do |_transport, batch|
        batch_task_batches << batch
        Bolt::Result.new(batch.first, value: report)
      end

      resultset = applicator.apply([targets, '_catch_errors' => true], :body, scope)

      expect(batch_task_batches).to match_array(targets.zip)
      expect(resultset).to be_ok
    end
  end
end
