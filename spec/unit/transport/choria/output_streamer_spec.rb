# frozen_string_literal: true

require 'spec_helper'
require 'bolt/inventory'
require 'bolt/transport/choria'

describe Bolt::Transport::Choria::OutputStreamer do
  let(:target) { Bolt::Inventory.empty.get_target('choria://node1.example.com') }
  let(:printed) { [] }

  before(:each) do
    Bolt::Logger.stream = true
    allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text }
  end

  it 'prints shorter, equally long, and longer output from its start when it has replaced earlier output, ' \
     'like after a redirect to /dev/stderr in the job' do
    streamer = described_class.new

    streamer.print(target, '', "a long first line\n", ended: false)
    streamer.print(target, '', "Step 1\n", ended: false)
    streamer.print(target, '', "Step 2\n", ended: false)
    streamer.print(target, '', "ERROR: cannot reach the database\n", ended: false)
    streamer.print(target, '', "ERROR: cannot reach the database\nlast", ended: true)

    expect(printed).to eq(['[choria://node1.example.com] err: a long first line',
                           '[choria://node1.example.com] err: Step 1',
                           '[choria://node1.example.com] err: Step 2',
                           '[choria://node1.example.com] err: ERROR: cannot reach the database',
                           '[choria://node1.example.com] err: last'])
  end

  it 'prints the unfinished last line of each stream when print_unfinished is called, and only once' do
    streamer = described_class.new

    streamer.print(target, "step 1\nPass", '', ended: false)
    streamer.print(target, "step 1\nPassword: ", 'still waiting', ended: false)
    expect(printed).to eq(['[choria://node1.example.com] out: step 1'])

    2.times { streamer.print_unfinished(target) }
    expect(printed).to eq(['[choria://node1.example.com] out: step 1', '[choria://node1.example.com] out: Password: ',
                           '[choria://node1.example.com] err: still waiting'])
  end
end
