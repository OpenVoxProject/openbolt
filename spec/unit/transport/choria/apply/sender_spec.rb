# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'digest/sha2'
require 'bolt_spec/choria'

describe Bolt::Transport::Choria::Apply::Sender do
  include_context 'choria transport'
  include_context 'choria multi-target'

  let(:sender) { described_class.new(transport, message_data_bytes: 4, upload_batch_size: 50) }
  let(:job) { '0123456789abcdef' }
  let(:content) { 'abcdefghij' }
  let(:requests) { [] }
  let(:recipients) { [] }
  let(:started_message) { "The job #{job} has started, so it takes no more files" }

  before(:each) do
    allow(mock_rpc_client).to receive(:batch_size=)
    allow(mock_rpc_client).to receive(:batch_sleep_time=)
  end

  # Records each put and the identities it went to. Every identity answers
  # with success unless the example gives the replies for that offset.
  def stub_put(replies_by_offset = {})
    allow(mock_rpc_client).to receive(:put) do |**request|
      identities = mock_rpc_client.options[:filter]['identity']
      requests << request
      recipients << identities
      replies_by_offset.fetch(request[:offset]) { identities.map { |identity| make_rpc_result(sender: identity) } }
    end
  end

  describe '#put' do
    it 'sends a file larger than the chunk size in 1 request per chunk, with final and the digest of the whole file on the last only' do
      stub_put

      expect(sender.put([target], job, 'helper', content)).to eq({})
      expect(requests).to eq([
                               { job: job, name: 'helper', offset: 0, data: Base64.strict_encode64('abcd') },
                               { job: job, name: 'helper', offset: 4, data: Base64.strict_encode64('efgh') },
                               { job: job, name: 'helper', offset: 8, data: Base64.strict_encode64('ij'),
                                 final: true, sha256: Digest::SHA256.hexdigest(content) }
                             ])
    end

    it 'sends a file of exactly 2 chunk sizes in 2 requests, the second one final' do
      stub_put

      sender.put([target], job, 'arguments', 'abcdefgh')

      expect(requests.map { |request| [request[:offset], Base64.strict_decode64(request[:data]), request[:final]] })
        .to eq([[0, 'abcd', nil], [4, 'efgh', true]])
    end

    it 'waits file-transfer-timeout for every request, with the batch size and no pause set on the client before the put' do
      inventory.set_config(target, %w[choria file-transfer-timeout], 600)
      calls = []
      waits = []
      allow(mock_rpc_client).to receive(:timeout=) { |seconds| waits << seconds }
      allow(mock_rpc_client).to receive(:batch_size=) { |size| calls << "batch_size = #{size}" }
      allow(mock_rpc_client).to receive(:batch_sleep_time=) { |seconds| calls << "batch_sleep_time = #{seconds}" }
      allow(mock_rpc_client).to receive(:put) do |**request|
        calls << "put at #{request[:offset]}"
        [make_rpc_result(sender: target)]
      end

      sender.put([target], job, 'helper', 'abcdefgh')

      expect(waits).to eq([600, 600])
      expect(calls).to eq(['batch_size = 50', 'batch_sleep_time = 0', 'put at 0',
                           'batch_size = 50', 'batch_sleep_time = 0', 'put at 4'])
    end

    it "fails a target whose chunk the agent refuses with the agent's message and no later chunk, while the other target gets the whole file" do
      stub_put(4 => [make_rpc_result(sender: target), make_rpc_result(sender: target2, statuscode: 1, statusmsg: started_message)])

      failures = sender.put([target, target2], job, 'plugins', content)

      expect(failures.keys).to eq([target2])
      expect(failures[target2]).to include(error: started_message, error_kind: 'bolt/choria-apply-failed')
      both = %w[node1.example.com node2.example.com]
      expect(recipients).to eq([both, both, ['node1.example.com']])
    end

    it 'fails a target as a checksum mismatch when the refusal contains another digest than the one sent' do
      digest = Digest::SHA256.hexdigest('abc')
      message = "Checksum mismatch for /opt/puppetlabs/mcollective/openbolt_apply-jobs/#{job}/helper.rb: " \
                "expected #{digest}, got #{'f' * 64}"
      stub_put(0 => [make_rpc_result(sender: target, statuscode: 1, statusmsg: message, data: { sha256: 'f' * 64 })])

      failures = sender.put([target], job, 'helper', 'abc')

      expect(failures[target]).to include(error: message, error_kind: 'bolt/choria-checksum-mismatch')
    end

    it 'fails a target that does not answer as no response and sends it no later chunk' do
      stub_put(0 => [make_rpc_result(sender: target)])

      failures = sender.put([target, target2], job, 'arguments', 'abcdefgh')

      expect(failures.keys).to eq([target2])
      expect(failures[target2][:error_kind]).to eq('bolt/choria-no-response')
      expect(recipients).to eq([%w[node1.example.com node2.example.com], ['node1.example.com']])
    end

    it 'sends nothing and returns no failures without targets' do
      expect(transport).not_to receive(:rpc_request)

      expect(sender.put([], job, 'helper', content)).to eq({})
    end

    it 'fails 2 targets behind 1 identity with its 1 refusal and sends nothing more once no target is left' do
      twin = inventory.get_target('twin')
      inventory.set_config(twin, 'transport', 'choria')
      inventory.set_config(twin, %w[choria host], 'node1.example.com')
      expect(transport).to receive(:rpc_request).once.and_call_original
      stub_put(0 => [make_rpc_result(sender: target, statuscode: 1, statusmsg: started_message)])

      failures = sender.put([target, twin], job, 'helper', 'abcdefgh')

      expect(failures.keys).to eq([target, twin])
      expect(failures.values.map { |failure| failure[:error] }).to eq([started_message, started_message])
      expect(recipients).to eq([['node1.example.com']])
    end
  end
end
