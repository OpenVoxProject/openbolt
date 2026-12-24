# frozen_string_literal: true

module BoltSpec
  # A stand-in for the file_transfer client library that the agent's Puppet
  # module installs on a controller, MCollective::Util::FileTransfer, which
  # the transport requires at run time and the test suite does not have.
  # Specs stub the constant with this module and script what its clients
  # answer through the class-level settings below.
  module FakeFileTransfer
    class << self
      attr_reader :clients, :upload_script, :download_script

      def reset
        @clients = []
        @upload_script = nil
        @download_script = nil
      end

      # Scripts what upload answers, with the source, destination and
      # identities. Without a script every identity succeeds at the destination.
      def on_upload(&block)
        @upload_script = block
      end

      # Scripts what download answers, with the source and the directory per
      # identity. Without a script every identity succeeds at the source's
      # basename under its directory.
      def on_download(&block)
        @download_script = block
      end
    end

    Outcome = Data.define(:identity, :path, :error_kind, :error_message) do
      def self.success(identity, path)
        new(identity: identity, path: path, error_kind: nil, error_message: nil)
      end

      def self.failure(identity, error_kind, error_message)
        new(identity: identity, path: nil, error_kind: error_kind, error_message: error_message)
      end

      def success?
        error_kind.nil?
      end
    end

    class Client
      attr_reader :arguments, :uploads, :downloads

      # The arguments the library's client takes at this version, with its
      # defaults and its check on the settings, so a keyword it does not
      # know or a setting it refuses, nil included, is refused here as it
      # would be there.
      def initialize(options, mutex: nil, logger: nil, rpc_timeout: 300, message_data_size: 512, upload_batch_size: 256)
        { rpc_timeout: rpc_timeout, message_data_size: message_data_size, upload_batch_size: upload_batch_size }.each do |name, value|
          raise ArgumentError, "The #{name} setting must be an integer above 0, not #{value.inspect}" unless value.is_a?(Integer) && value.positive?
        end
        @arguments = { options: options, mutex: mutex, logger: logger, rpc_timeout: rpc_timeout, message_data_size: message_data_size,
                       upload_batch_size: upload_batch_size }
        @uploads = []
        @downloads = []
        FakeFileTransfer.clients << self
      end

      def upload(source, destination, identities, run_as: nil)
        @uploads << call_record([source, destination, identities.dup], run_as)
        hold_the_lock
        script = FakeFileTransfer.upload_script
        return script.call(source, destination, identities) if script

        identities.to_h { |identity| [identity, Outcome.success(identity, destination)] }
      end

      def download(source, destinations, run_as: nil)
        @downloads << call_record([source, destinations.dup], run_as)
        hold_the_lock
        script = FakeFileTransfer.download_script
        return script.call(source, destinations) if script

        destinations.to_h { |identity, directory| [identity, Outcome.success(identity, File.join(directory, File.basename(source)))] }
      end

      private

      # The arguments of a call, with its run_as keyword last when the call
      # names a user.
      def call_record(arguments, run_as)
        run_as ? arguments + [{ run_as: run_as }] : arguments
      end

      # The real client takes the transport's lock for every call, so a
      # caller that already holds it stops there, which a Mutex reports as
      # a ThreadError.
      def hold_the_lock
        @arguments[:mutex].synchronize {}
      end
    end

    # A client of the library before 1.1.0, whose upload and download take
    # no run_as. A spec stubs Client with it.
    class ClientWithoutRunAs < Client
      # rubocop:disable Lint/UselessMethodDefinition
      def upload(source, destination, identities)
        super
      end

      def download(source, destinations)
        super
      end
      # rubocop:enable Lint/UselessMethodDefinition
    end
  end
end

# Puts the stand-in where the transport requires the library, with the
# require itself answered as if the module's client files were installed.
RSpec.shared_context 'choria file transfer library' do
  before do
    BoltSpec::FakeFileTransfer.reset
    stub_const('MCollective::Util::FileTransfer', BoltSpec::FakeFileTransfer)
    allow(transport).to receive(:require).and_call_original
    allow(transport).to receive(:require).with('mcollective/util/file_transfer').and_return(true)
  end
end
