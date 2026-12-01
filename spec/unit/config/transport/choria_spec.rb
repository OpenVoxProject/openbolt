# frozen_string_literal: true

require 'spec_helper'
require 'bolt/config/transport/choria'
require 'shared_examples/transport_config'

describe Bolt::Config::Transport::Choria do
  let(:transport) { Bolt::Config::Transport::Choria }
  let(:data) { { 'host' => 'node1.example.com' } }
  let(:merge_data) { { 'tmpdir' => '/var/tmp' } }

  include_examples 'transport config'
  include_examples 'filters options'

  context 'using plugins' do
    let(:plugin_data)   { { 'host' => { '_plugin' => 'foo' } } }
    let(:resolved_data) { { 'host' => 'foo' } }

    include_examples 'plugins'
  end

  context 'validating' do
    include_examples 'interpreters'

    %w[task-agent config-file collective host mcollective-certname puppet-environment run-as ssl-ca ssl-cert ssl-key tmpdir].each do |opt|
      it "#{opt} rejects non-string value" do
        data[opt] = 100
        expect { transport.new(data) }.to raise_error(Bolt::ValidationError)
      end
    end

    %w[command-timeout broker-timeout rpc-timeout file-transfer-timeout task-timeout apply-timeout message-data-size
       upload-batch-size].each do |opt|
      it "#{opt} rejects non-integer value" do
        data[opt] = 'not_an_integer'
        expect { transport.new(data) }.to raise_error(Bolt::ValidationError)
      end
    end

    %w[command-timeout broker-timeout rpc-timeout file-transfer-timeout task-timeout apply-timeout].each do |opt|
      it "#{opt} accepts 2147483647 but not 2147483648" do
        data[opt] = 2_147_483_647
        expect { transport.new(data) }.not_to raise_error
        data[opt] = 2_147_483_648
        expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /maximum of 2147483647/)
      end
    end

    it 'apply-timeout defaults to 3600 seconds' do
      expect(transport.new(data)['apply-timeout']).to eq(3600)
    end

    it 'apply-timeout rejects zero' do
      data['apply-timeout'] = 0
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /minimum of 1/)
    end

    it 'file-transfer-timeout has no default, so the library\'s own wait applies' do
      expect(transport.new(data)['file-transfer-timeout']).to be_nil
    end

    it 'file-transfer-timeout rejects zero' do
      data['file-transfer-timeout'] = 0
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /minimum of 1/)
    end

    it 'message-data-size rejects zero' do
      data['message-data-size'] = 0
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /minimum of 1\b/)
    end

    it 'message-data-size accepts one kibibyte' do
      data['message-data-size'] = 1
      expect { transport.new(data) }.not_to raise_error
    end

    it 'message-data-size has no default, so the library sizes messages from the broker limit' do
      expect(transport.new(data)['message-data-size']).to be_nil
    end

    it 'upload-batch-size rejects zero' do
      data['upload-batch-size'] = 0
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /minimum of 1/)
    end

    it 'upload-batch-size has no default, so the library\'s own batch size applies' do
      expect(transport.new(data)['upload-batch-size']).to be_nil
    end

    it 'brokers accepts a string' do
      data['brokers'] = 'broker:4222'
      expect { transport.new(data) }.not_to raise_error
    end

    it 'brokers accepts an array' do
      data['brokers'] = ['broker1:4222', 'broker2:4222']
      expect { transport.new(data) }.not_to raise_error
    end

    it 'brokers errors with wrong type' do
      data['brokers'] = 12345
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError)
    end

    it 'run-as keeps its value and is an option the command line passes to the transport' do
      data['run-as'] = 'deploy'
      expect(transport.new(data)['run-as']).to eq('deploy')
      expect(transport.options).to include('run-as')
    end

    it 'cleanup errors with wrong type' do
      data['cleanup'] = 'true'
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError)
    end

    it 'task-agent rejects invalid values' do
      data['task-agent'] = 'not-an-agent'
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /task-agent must be one of/)
    end

    %w[bolt_tasks shell].each do |agent|
      it "task-agent accepts '#{agent}'" do
        data['task-agent'] = agent
        expect { transport.new(data) }.not_to raise_error
      end
    end

    it 'rejects partial SSL overrides (only ssl-ca)' do
      data['ssl-ca'] = '/path/to/ca.pem'
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /ssl-cert, ssl-key/)
    end

    it 'rejects partial SSL overrides (missing ssl-key)' do
      data['ssl-ca'] = '/path/to/ca.pem'
      data['ssl-cert'] = '/path/to/cert.pem'
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /ssl-key/)
    end

    it 'accepts complete SSL overrides' do
      data['ssl-ca'] = '/path/to/ca.pem'
      data['ssl-cert'] = '/path/to/cert.pem'
      data['ssl-key'] = '/path/to/key.pem'
      expect { transport.new(data) }.not_to raise_error
    end

    it 'tmpdir rejects relative paths' do
      data['tmpdir'] = 'relative/path'
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /absolute path/)
    end

    it 'tmpdir accepts absolute paths' do
      data['tmpdir'] = '/var/tmp/bolt'
      expect { transport.new(data) }.not_to raise_error
    end

    it 'tmpdir accepts Windows absolute paths with C: drive' do
      data['tmpdir'] = 'C:\temp'
      expect { transport.new(data) }.not_to raise_error
    end

    it 'tmpdir rejects relative backslash paths' do
      data['tmpdir'] = 'relative\path'
      expect { transport.new(data) }.to raise_error(Bolt::ValidationError, /absolute path/)
    end
  end
end
