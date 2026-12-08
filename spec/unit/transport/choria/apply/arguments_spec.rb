# frozen_string_literal: true

require 'spec_helper'
require 'base64'
require 'json'
require 'bolt/inventory'
require 'bolt/transport/choria'
require 'bolt_spec/sensitive'

describe Bolt::Transport::Choria::Apply::Arguments do
  include BoltSpec::Sensitive

  let(:transport) { Bolt::Transport::Choria.new }
  let(:inventory) { Bolt::Inventory.empty }
  let(:first_target) { inventory.get_target('choria://node1.example.com') }
  let(:second_target) { inventory.get_target('choria://node2.example.com') }
  let(:third_target) { inventory.get_target('choria://node3.example.com') }
  let(:tarball) { 'first tarball' }
  let(:encoded) { Base64.encode64(tarball) }

  describe '#plugins' do
    it 'decodes a Sensitive tarball that Base64.encode64 wrapped over several lines to the original bytes' do
      bytes = (0..255).to_a.pack('C*')
      files = described_class.new(transport, first_target => { 'plugins' => make_sensitive(Base64.encode64(bytes)) })

      expect(files.plugins).to eq(bytes)
    end
  end

  describe '#each_group' do
    it 'writes the arguments without plugins, with plugins_file, with a Sensitive catalog unwrapped, and with _task, _noop, and the other keys' do
      arguments = {
        'catalog' => make_sensitive({ 'resources' => [] }),
        'plugins' => make_sensitive(encoded),
        'apply_settings' => { 'show_diff' => true },
        '_task' => 'apply_helpers::apply_catalog',
        '_noop' => true
      }
      jsons = []
      described_class.new(transport, first_target => arguments).each_group { |json, _group| jsons << json }

      expect(jsons.map { |json| JSON.parse(json) }).to contain_exactly(
        'catalog' => { 'resources' => [] },
        'apply_settings' => { 'show_diff' => true },
        '_task' => 'apply_helpers::apply_catalog',
        '_noop' => true,
        'plugins_file' => 'plugins.tgz'
      )
    end

    it 'yields 1 JSON for the targets given the same arguments object and 1 for each target with its own, also when the content is equal' do
      shared = { 'catalog' => { 'name' => 'node' }, 'plugins' => encoded }
      files = described_class.new(transport, first_target => shared, second_target => shared, third_target => shared.dup)
      groups = []
      files.each_group { |_json, group| groups << group }

      expect(groups).to eq([[first_target, second_target], [third_target]])
    end

    it 'builds each JSON when it is yielded and not before' do
      second_arguments = { 'catalog' => { 'name' => 'node2' }, 'plugins' => encoded }
      files = described_class.new(transport, first_target => { 'catalog' => { 'name' => 'node1' }, 'plugins' => encoded },
                                             second_target => second_arguments)
      catalogs = []
      # The second JSON contains the replaced catalog only when it is built after the first yield.
      files.each_group do |json, _group|
        catalogs << JSON.parse(json)['catalog']
        second_arguments['catalog'] = { 'name' => 'replaced' }
      end

      expect(catalogs).to eq([{ 'name' => 'node1' }, { 'name' => 'replaced' }])
    end
  end

  it "leaves the caller's hashes unchanged after plugins and each_group" do
    arguments = { 'catalog' => make_sensitive({ 'name' => 'node' }), 'plugins' => make_sensitive(encoded), '_task' => 'apply_helpers::apply_catalog' }
    values = arguments.values
    files = described_class.new(transport, first_target => arguments)
    files.plugins
    files.each_group { |_json, _group| nil }

    expect(arguments.keys).to eq(%w[catalog plugins _task])
    expect(arguments.values).to match(values.map { |value| be(value) })
  end
end
