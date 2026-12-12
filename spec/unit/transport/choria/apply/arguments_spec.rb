# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'json'
require 'bolt/inventory'
require 'bolt/transport/choria'

describe Bolt::Transport::Choria::Apply::Arguments do
  let(:inventory) { Bolt::Inventory.empty }
  let(:first_target) { inventory.get_target('choria://node1.example.com') }
  let(:second_target) { inventory.get_target('choria://node2.example.com') }
  let(:third_target) { inventory.get_target('choria://node3.example.com') }
  let(:tarball) { 'first tarball' }
  let(:encoded) { Base64.encode64(tarball) }

  describe '#plugins' do
    it 'decodes a tarball that Base64.encode64 wrapped over several lines to the original bytes' do
      bytes = (0..255).to_a.pack('C*')
      files = described_class.new(first_target => { 'plugins' => Base64.encode64(bytes) })

      expect(files.plugins).to eq(bytes)
    end
  end

  describe '#groups' do
    it 'writes the arguments without plugins, with plugins_file, and with _task, _noop, and the other keys' do
      arguments = {
        'catalog' => { 'resources' => [] },
        'plugins' => encoded,
        'apply_settings' => { 'show_diff' => true },
        '_task' => 'apply_helpers::apply_catalog',
        '_noop' => true
      }
      json = described_class.new(first_target => arguments).groups.keys.first

      expect(JSON.parse(json)).to eq(
        'catalog' => { 'resources' => [] },
        'apply_settings' => { 'show_diff' => true },
        '_task' => 'apply_helpers::apply_catalog',
        '_noop' => true,
        'plugins_file' => 'plugins.tgz'
      )
    end

    it 'puts targets with equal arguments in 1 group and a target with another catalog in its own' do
      files = described_class.new(
        first_target => { 'catalog' => { 'name' => 'node1' }, 'plugins' => encoded },
        second_target => { 'catalog' => { 'name' => 'node2' }, 'plugins' => encoded },
        third_target => { 'catalog' => { 'name' => 'node1' }, 'plugins' => encoded }
      )

      expect(files.groups.values).to eq([[first_target, third_target], [second_target]])
    end
  end

  describe '.new' do
    it "leaves the caller's hashes unchanged" do
      arguments = { 'plugins' => encoded, '_task' => 'apply_helpers::custom_facts' }
      copy = JSON.parse(JSON.generate(arguments))
      described_class.new(first_target => arguments)

      expect(arguments).to eq(copy)
    end
  end
end
