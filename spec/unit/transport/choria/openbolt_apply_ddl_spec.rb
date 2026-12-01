# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'mcollective'

# The RPC client finds the DDL by name on $LOAD_PATH, like the shell agent's.
describe 'the bundled openbolt_apply DDL' do
  job = '0f5c1e2a3b4d4e6f'
  final_chunk = { job: job, offset: 0, data: Base64.strict_encode64('x' * 524_288), final: true, sha256: 'a' * 64 }

  let(:ddl) { MCollective::DDL.new('openbolt_apply') }

  accepted = {
    'a final chunk of the helper' => ['put', final_chunk.merge(name: 'helper')],
    'a final chunk of the arguments' => ['put', final_chunk.merge(name: 'arguments')],
    'a final chunk of the plugins' => ['put', final_chunk.merge(name: 'plugins')],
    'a run' => ['run', { job: job, timeout: 3600 }],
    'a status' => ['status', { job: job }],
    'a page of stdout' => ['output', { job: job, stream: 'stdout', offset: 0, max_bytes: 524_288 }],
    'a page of stderr' => ['output', { job: job, stream: 'stderr', offset: 0, max_bytes: 524_288 }],
    'a cleanup' => ['cleanup', { job: job }]
  }

  rejected = {
    'a file outside the list' => ['put', final_chunk.merge(name: 'catalog')],
    'a job with uppercase letters' => ['status', { job: job.upcase }]
  }

  accepted.each do |description, (action, arguments)|
    it "accepts #{description}" do
      expect { ddl.validate_rpc_request(action, arguments) }.not_to raise_error
    end
  end

  rejected.each do |description, (action, arguments)|
    it "rejects #{description}" do
      expect { ddl.validate_rpc_request(action, arguments) }.to raise_error(MCollective::DDLValidationError)
    end
  end
end
