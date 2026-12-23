# frozen_string_literal: true

require 'bolt_spec/files'
require 'bolt_spec/integration'
require 'bolt_spec/project'

shared_examples 'streaming output' do |run_as: true|
  include BoltSpec::Files
  include BoltSpec::Integration
  include BoltSpec::Project

  let(:logger)        { Bolt::Logger.logger(:stream) }
  let(:rootuser)      { 'root' }
  let(:run_as_flags)  { config_flags + %W[--run-as #{rootuser} --sudo-password #{pw}] }

  around :each do |example|
    with_project(config: config) do |project|
      @project = project
      example.run
    end
  end

  context 'with streaming enabled' do
    let(:config) {
      { 'modulepath' => fixtures_path('modules'),
        'stream' => true }
    }

    before :each do
      allow(Bolt::Logger).to receive(:logger).with(any_args).and_call_original
      expect(Bolt::Logger).to receive(:logger).with(:stream).and_return(logger)
      # Don't actually print logs
      allow(logger).to receive(:warn)
    end

    it 'streams stdout to the console' do
      expect(logger).to receive(:warn).with(/\[#{uri}\] out: #{user}/)
      run_cli(%W[command run #{whoami} -t #{uri}] + config_flags, project: @project)
    end

    it 'streams stderr to the console' do
      expect(logger).to receive(:warn).with(/\[#{uri}\] err: error/)
      run_cli(%W[command run #{err_cmd} -t #{uri}] + config_flags, project: @project)
    end

    if run_as
      it 'streams when using run-as' do
        expect(logger).to receive(:warn).with(/\[#{uri}\] out: #{rootuser}/)
        run_cli(%W[command run #{whoami} -t #{uri}] + run_as_flags, project: @project)
      end
    end

    it 'formats multi-line messages correctly' do
      expected = <<~OUTPUT
      [#{uri}] out: In like a lion
      [#{uri}] out: Out like a lamb
      OUTPUT
      expect(logger).to receive(:warn).with(expected.chomp)
      run_cli(%W[task run sample::multiline -t #{uri}] + config_flags, project: @project)
    end

    it 'does not print streaming logs to log files' do
      run_cli(%W[command run #{whoami} -t #{uri}] + config_flags, project: @project)
      expect(File.read(File.join(@project.path, 'bolt-debug.log'))).not_to include("[#{uri}] out: #{user}")
    end
  end

  context 'with streaming disabled' do
    let(:config) { {} }

    it 'does not print streaming logs' do
      allow(Bolt::Logger).to receive(:logger).with(any_args).and_call_original
      expect(Bolt::Logger).not_to receive(:logger).with(:stream)
      run_cli(%W[command run #{whoami} -t #{uri}] + config_flags, project: @project)
    end
  end
end
