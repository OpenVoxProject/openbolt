# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'bolt_spec/choria'

describe Bolt::Transport::Choria::Apply::Collector do
  include_context 'choria transport'
  include_context 'choria multi-target'

  let(:job) { '0123456789abcdef' }
  let(:collector) { described_class.new(transport, message_data_bytes: 4) }
  let(:status_requests) { [] }
  let(:output_requests) { [] }

  # Answers each status round with the next list of replies, or fails the
  # whole round for :failed. The last list answers every later round.
  def stub_status(*rounds)
    allow(mock_rpc_client).to receive(:status) do |request|
      status_requests << { job: request[:job], identities: mock_rpc_client.options[:filter]['identity'].dup }
      replies = rounds.size > 1 ? rounds.shift : rounds.first
      raise StandardError, 'broker went away' if replies == :failed

      replies
    end
  end

  # Answers each output request with a page of the streams of every addressed
  # target in streams, or with the reply that replies has for the target and stream.
  def stub_output(streams, replies = {})
    allow(mock_rpc_client).to receive(:output) do |request|
      identities = mock_rpc_client.options[:filter]['identity'].dup
      output_requests << request.merge(identities: identities)
      streams.filter_map do |each_target, content|
        next unless identities.include?(transport.choria_identity(each_target))
        next replies[[each_target, request[:stream]]] if replies.key?([each_target, request[:stream]])

        stream = content[request[:stream]]
        make_apply_output_result(each_target, stream.byteslice(request[:offset], request[:max_bytes]), size: stream.bytesize)
      end
    end
  end

  describe '#collect' do
    it 'makes no request and returns empty results for no targets' do
      expect(collector.collect([], job, 30)).to eq(outputs: {}, failures: {}, timed_out: [], unknown: [])
    end

    context 'while the runs go on' do
      it 'asks for the status of the job in rounds, each to the targets still running, until each reports completed' do
        stub_status(
          [make_apply_status_result(target, completed: false), make_apply_status_result(target2)],
          [make_apply_status_result(target, completed: false)],
          [make_apply_status_result(target, exitcode: 3)]
        )

        result = collector.collect([target, target2], job, 30)

        expect(status_requests).to eq([
                                        { job: job, identities: %w[node1.example.com node2.example.com] },
                                        { job: job, identities: %w[node1.example.com] },
                                        { job: job, identities: %w[node1.example.com] }
                                      ])
        expect(result[:outputs]).to eq(target => { stdout: '', stderr: '', exitcode: 3 },
                                       target2 => { stdout: '', stderr: '', exitcode: 0 })
      end

      it 'fails the targets still running at the deadline with the apply timeout and names them as timed out' do
        allow(Process).to receive(:clock_gettime).and_return(0, 0, 100)
        stub_status([make_apply_status_result(target, completed: false), make_apply_status_result(target2, completed: false)])

        result = collector.collect([target, target2], job, 30)

        expect(result[:failures][target]).to include(error: 'The run timed out after 30 seconds on choria://node1.example.com',
                                                     error_kind: 'bolt/choria-apply-timeout')
        expect(result[:failures][target2][:error_kind]).to eq('bolt/choria-apply-timeout')
        expect(result.values_at(:outputs, :timed_out, :unknown)).to eq([{}, [target, target2], []])
      end

      it 'fails the pending targets after 3 rounds in a row that fail as a whole and names them as unknown' do
        stub_status(:failed)

        result = collector.collect([target, target2], job, 30)

        expect(result[:failures].transform_values { |failure| failure[:error_kind] })
          .to eq(target => 'bolt/choria-poll-failed', target2 => 'bolt/choria-poll-failed')
        expect(result.values_at(:outputs, :timed_out, :unknown)).to eq([{}, [], [target, target2]])
        expect(status_requests.size).to eq(3)
      end

      it 'completes a target that answers after 1 round without a reply and 1 round with a failed reply' do
        stub_status([],
                    [make_rpc_result(sender: target, statuscode: 1, statusmsg: 'Could not run the agent')],
                    [make_apply_status_result(target)])

        result = collector.collect([target], job, 30)

        expect(result.values_at(:outputs, :failures)).to eq([{ target => { stdout: '', stderr: '', exitcode: 0 } }, {}])
      end

      it "fails a target after 3 rounds in a row without a usable reply with the third round's error and names it " \
         "as unknown, while the other target goes on" do
        running = make_apply_status_result(target2, completed: false)
        stub_status([running],
                    [running],
                    [make_rpc_result(sender: target, statuscode: 1, statusmsg: 'Could not run the agent'), running],
                    [make_apply_status_result(target2)])

        result = collector.collect([target, target2], job, 30)

        expect(result[:failures][target]).to include(error_kind: 'bolt/choria-rpc-error',
                                                     error: a_string_including('Could not run the agent'))
        expect(result.values_at(:timed_out, :unknown)).to eq([[], [target]])
        expect(result[:outputs].keys).to eq([target2])
        expect(status_requests.map { |request| request[:identities] })
          .to eq(([%w[node1.example.com node2.example.com]] * 3) + [%w[node2.example.com]])
      end

      it 'does not fail a target that misses 1 round, answers, and misses 2 more' do
        stub_status([], [make_apply_status_result(target, completed: false)], [], [], [make_apply_status_result(target)])

        result = collector.collect([target], job, 30)

        expect(result[:outputs].keys).to eq([target])
        expect(result[:failures]).to be_empty
      end

      it 'neither counts nor resets the missed rounds of a target in a round that fails as a whole' do
        stub_status([], [], :failed, [], [make_apply_status_result(target)])

        result = collector.collect([target], job, 30)

        expect(result[:failures][target][:error_kind]).to eq('bolt/choria-no-response')
        expect(result[:unknown]).to eq([target])
        expect(status_requests.size).to eq(4)
      end
    end

    context 'when a run has ended' do
      it 'returns the exit code and the output of a run that ended by itself' do
        stub_status([make_apply_status_result(target, exitcode: 2, stdout_size: 3, stderr_size: 4)])
        stub_output(target => { 'stdout' => 'out', 'stderr' => 'warn' })

        expect(collector.collect([target], job, 30)).to eq(
          outputs: { target => { stdout: 'out', stderr: 'warn', exitcode: 2 } }, failures: {}, timed_out: [], unknown: []
        )
      end

      it 'fails a run that ended with an error with its text and requests no output' do
        stub_status([make_apply_status_result(target, exitcode: nil, error: 'The supervisor was killed', stdout_size: 3)])
        stub_output(target => { 'stdout' => 'out', 'stderr' => '' })

        result = collector.collect([target], job, 30)

        expect(result[:failures][target]).to include(error: 'The supervisor was killed', error_kind: 'bolt/choria-apply-failed')
        expect(result.values_at(:outputs, :timed_out, :unknown)).to eq([{}, [], []])
        expect(output_requests).to be_empty
      end

      it 'fails a run that the node stopped at its deadline with the apply timeout and names it as timed out' do
        stub_status([make_apply_status_result(target, exitcode: nil, timed_out: true,
                                                      error: 'The helper was stopped after 30 seconds', stdout_size: 3)])

        result = collector.collect([target], job, 30)

        expect(result[:failures][target]).to include(error: 'The run timed out after 30 seconds on choria://node1.example.com',
                                                     error_kind: 'bolt/choria-apply-timeout')
        expect(result.values_at(:outputs, :timed_out, :unknown)).to eq([{}, [target], []])
      end

      it 'fails a completed run without an exit code, a timeout, or an error with a message that names the target' do
        stub_status([make_apply_status_result(target, exitcode: nil)])

        result = collector.collect([target], job, 30)

        expect(result[:failures][target]).to include(error: a_string_including('choria://node1.example.com'),
                                                     error_kind: 'bolt/choria-apply-failed')
        expect(result.values_at(:outputs, :timed_out, :unknown)).to eq([{}, [], []])
      end
    end

    context 'when it fetches the output' do
      it 'fetches each stream page by page from the targets whose stream reaches past the offset and puts it together in order' do
        stub_status([make_apply_status_result(target, stdout_size: 10),
                     make_apply_status_result(target2, stdout_size: 3, stderr_size: 5)])
        stub_output(target => { 'stdout' => 'abcdefghij', 'stderr' => '' }, target2 => { 'stdout' => 'out', 'stderr' => 'error' })

        result = collector.collect([target, target2], job, 30)

        expect(output_requests.map { |request| request.values_at(:stream, :offset, :identities) })
          .to eq([['stdout', 0, %w[node1.example.com node2.example.com]],
                  ['stdout', 4, %w[node1.example.com]],
                  ['stdout', 8, %w[node1.example.com]],
                  ['stderr', 0, %w[node2.example.com]],
                  ['stderr', 4, %w[node2.example.com]]])
        expect(output_requests.map { |request| request.values_at(:job, :max_bytes) }.uniq).to eq([[job, 4]])
        expect(result[:outputs]).to eq(target => { stdout: 'abcdefghij', stderr: '', exitcode: 0 },
                                       target2 => { stdout: 'out', stderr: 'error', exitcode: 0 })
      end

      it 'fetches both streams of 48 targets before it fetches those of the next targets' do
        targets = [target, target2] + (3..49).map { |number| inventory.get_target("choria://node#{number}.example.com") }
        stub_status(targets.map { |each_target| make_apply_status_result(each_target, stdout_size: 1, stderr_size: 1) })
        stub_output(targets.to_h { |each_target| [each_target, { 'stdout' => 'o', 'stderr' => 'e' }] })

        result = collector.collect(targets, job, 30)

        expect(output_requests.map { |request| [request[:stream], request[:identities].size] })
          .to eq([['stdout', 48], ['stderr', 48], ['stdout', 1], ['stderr', 1]])
        expect(output_requests.last[:identities]).to eq(['node49.example.com'])
        expect(result[:outputs].size).to eq(49)
      end

      it 'puts a character split across 2 pages back together and tags both streams as UTF-8' do
        # The page size of 4 splits the 2 bytes of the last character.
        stub_status([make_apply_status_result(target, stdout_size: 5, stderr_size: 2)])
        stub_output(target => { 'stdout' => 'abcé', 'stderr' => 'ü' })

        output = collector.collect([target], job, 30)[:outputs][target]

        expect(output.values_at(:stdout, :stderr)).to eq(%w[abcé ü])
        expect(output.values_at(:stdout, :stderr).map(&:encoding)).to eq([Encoding::UTF_8, Encoding::UTF_8])
      end

      it 'prints the output of each run with streaming enabled, from the same requests and with the same result as without it' do
        printed = []
        allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text }
        stub_status([make_apply_status_result(target, stdout_size: 11), make_apply_status_result(target2, exitcode: 1, stderr_size: 5)])
        stub_output(target => { 'stdout' => "{\n  \"a\": 1}", 'stderr' => '' }, target2 => { 'stdout' => '', 'stderr' => "oops\n" })
        without = [collector.collect([target, target2], job, 30), output_requests.dup]
        output_requests.clear
        Bolt::Logger.stream = true

        expect([collector.collect([target, target2], job, 30), output_requests]).to eq(without)
        expect(printed).to eq(["[choria://node1.example.com] out: {\n[choria://node1.example.com] out:   \"a\": 1}",
                               '[choria://node2.example.com] err: oops'])
      end

      it 'waits rpc-timeout for a status reply and file-transfer-timeout for an output page' do
        inventory.set_config(target, %w[choria rpc-timeout], 20)
        inventory.set_config(target, %w[choria file-transfer-timeout], 600)
        waits = []
        allow(mock_rpc_client).to receive(:timeout=) { |seconds| waits << seconds }
        stub_status([make_apply_status_result(target, stdout_size: 1)])
        stub_output(target => { 'stdout' => 'o', 'stderr' => '' })

        collector.collect([target], job, 30)

        expect(waits).to eq([20, 600])
      end

      it 'cuts a stream that has grown since the status reply at the size that the reply reported' do
        stub_status([make_apply_status_result(target, stdout_size: 2, stderr_size: 2)])
        stub_output({ target => { 'stdout' => 'ab', 'stderr' => 'ab' } },
                    { [target, 'stdout'] => make_apply_output_result(target, 'abc', size: 3) })

        result = collector.collect([target], job, 30)

        expect(result[:outputs]).to eq(target => { stdout: 'ab', stderr: 'ab', exitcode: 0 })
      end

      [
        ['a page with fewer bytes than asked for', { stdout_size: 5 }, ['ab', { size: 5 }], '2 bytes where 4 were expected'],
        ['a page that is not base64', { stdout_size: 2 }, ['ab', { size: 2, data: 'not base64' }], 'not base64'],
        ['a page without data', { stdout_size: 2 }, ['ab', { size: 2, data: nil }], 'not base64'],
        ['a stream size that is not an integer', { stdout_size: '2' }, nil, 'output size'],
        ['a negative stream size', { stdout_size: -1 }, nil, 'output size']
      ].each do |description, sizes, page, message|
        it "fails only the target with #{description} and requests nothing more from it" do
          stub_status([make_apply_status_result(target, stderr_size: 2, **sizes),
                       make_apply_status_result(target2, stdout_size: 4, stderr_size: 2)])
          replies = page ? { [target, 'stdout'] => make_apply_output_result(target, page[0], **page[1]) } : {}
          stub_output({ target => { 'stdout' => 'ab', 'stderr' => 'ab' }, target2 => { 'stdout' => 'fine', 'stderr' => 'ok' } },
                      replies)

          result = collector.collect([target, target2], job, 30)

          expect(result[:failures][target]).to include(error: a_string_including('choria://node1.example.com', message),
                                                       error_kind: 'bolt/choria-apply-failed')
          expect(result[:outputs]).to eq(target2 => { stdout: 'fine', stderr: 'ok', exitcode: 0 })
          expect(output_requests.drop(1).flat_map { |request| request[:identities] }).not_to include('node1.example.com')
        end
      end

      it "fails a target whose output request the agent refuses with the exit code of its run and the agent's message" do
        stub_status([make_apply_status_result(target, exitcode: 2, stdout_size: 2), make_apply_status_result(target2, stdout_size: 2)])
        refused = make_rpc_result(sender: target, statuscode: 1, statusmsg: 'The job 0123456789abcdef does not exist')
        stub_output({ target => { 'stdout' => 'ab', 'stderr' => '' }, target2 => { 'stdout' => 'ok', 'stderr' => '' } },
                    [target, 'stdout'] => refused)

        result = collector.collect([target, target2], job, 30)

        expect(result[:failures][target]).to include(
          error: 'The run on choria://node1.example.com ended with exit code 2, but its output could not be fetched: ' \
                 'The job 0123456789abcdef does not exist',
          error_kind: 'bolt/choria-apply-failed'
        )
        expect(result[:outputs].keys).to eq([target2])
      end

      it 'fails a target whose output request gets no reply as no response' do
        stub_status([make_apply_status_result(target, stdout_size: 2), make_apply_status_result(target2, stdout_size: 2)])
        stub_output(target2 => { 'stdout' => 'ok', 'stderr' => '' })

        result = collector.collect([target, target2], job, 30)

        expect(result[:failures][target][:error_kind]).to eq('bolt/choria-no-response')
        expect(result[:outputs].keys).to eq([target2])
      end
    end
  end
end
