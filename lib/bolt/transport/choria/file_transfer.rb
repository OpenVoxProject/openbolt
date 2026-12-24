# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      # Upload and download through the file_transfer agent. The transfers
      # themselves are done by the client library the agent's Puppet module
      # installs on the controller, MCollective::Util::FileTransfer. This file
      # maps targets, options and results onto it.

      # The library's outcome kinds as this transport's error kinds. A kind
      # a later library adds is reported as a transfer failure.
      FILE_TRANSFER_ERROR_KINDS = {
        no_response: 'bolt/choria-no-response',
        rpc_error: 'bolt/choria-rpc-error',
        rpc_failed: 'bolt/choria-rpc-failed',
        transfer_failed: 'bolt/choria-file-transfer-failed',
        payload_too_large: 'bolt/choria-payload-too-large',
        checksum_mismatch: 'bolt/choria-checksum-mismatch'
      }.freeze

      # Upload one file to the capable targets through the library.
      def batch_upload(targets, source, destination, options = {}, position = [], &callback)
        result_opts = { action: 'upload', name: source, position: position }
        with_batch_results(targets, result_opts, callback) do |recorder|
          capable, results = prepare_targets(targets, 'file_transfer', result_opts, &recorder)
          next results if capable.empty?

          if tmpdir_set?(capable.first)
            Bolt::Logger.warn_once('choria_upload_tmpdir', 'The tmpdir option has no effect on an upload over the Choria transport. ' \
                                                           'The file_transfer agent writes a file under a temporary name next to ' \
                                                           'its destination.')
          end
          results + transfer_groups(capable, options[:run_as]).flat_map do |user, group|
            logger.debug { "Uploading #{source} to #{destination} on #{target_count(group)}#{" as #{user}" if user}" }
            transfer(group, result_opts, recorder) do |client|
              outcomes = client.upload(source, destination, identities_of(group), **run_as_keyword(client, :upload, user))
              file_transfer_results(group, outcomes, result_opts, recorder) do |target|
                Bolt::Result.for_upload(target, source, destination)
              end
            end
          end
        end
      end

      # Download a path from each capable target into its own directory.
      def batch_download(targets, source, destination, options = {}, position = [], &callback)
        directories = targets.to_h { |target| [target, download_dir(destination, target)] }
        download_into(directories, source, position, run_as: options[:run_as], &callback)
      end

      # Download a path from each capable target into the directory given
      # for it.
      #
      # @param directories [Hash{Bolt::Target => String}] Each target and the local directory its download goes into
      # @param source [String] The path to download from each target
      # @param position [Array] Positional info for result tracking
      # @param run_as [String, nil] The user the call names
      # @param callback [Proc] Called with :node_start and :node_result events
      # @return [Array<Bolt::Result>]
      def download_into(directories, source, position, run_as:, &callback)
        result_opts = { action: 'download', name: source, position: position }
        with_batch_results(directories.keys, result_opts, callback) do |recorder|
          capable, results = prepare_targets(directories.keys, 'file_transfer', result_opts, &recorder)
          next results if capable.empty?

          results + transfer_groups(capable, run_as).flat_map do |user, group|
            logger.debug { "Downloading #{source} from #{target_count(group)}#{" as #{user}" if user}" }
            # The library takes one directory per identity, so targets behind one
            # identity share the last one's directory.
            destination_dirs = group.to_h { |target| [choria_identity(target), directories.fetch(target)] }
            transfer(group, result_opts, recorder) do |client|
              outcomes = client.download(source, destination_dirs, **run_as_keyword(client, :download, user))
              file_transfer_results(group, outcomes, result_opts, recorder) do |target, outcome|
                Bolt::Result.for_download(target, source, destination_dirs.fetch(choria_identity(target)), outcome.path)
              end
            end
          end
        end
      end

      # The capable targets of a batch by the user that their transfer runs
      # as, or nil for the Choria server's user. The file_transfer agent
      # refuses a user on Windows, so the Windows targets of a batch with a
      # user get a transfer of their own. A batch with a user and a POSIX
      # target also gets the warning that run-as-command and sudo-executable
      # do not apply to a transfer, when one of them is set.
      def transfer_groups(targets, run_as)
        groups = targets.group_by { |target| run_as_user(target, run_as) }
        if groups.keys.any? && (targets.first.options['run-as-command'] || targets.first.options['sudo-executable'])
          Bolt::Logger.warn_once('choria_transfer_run_as_options',
                                 'The run-as-command and sudo-executable options have no effect on an upload or a download over the ' \
                                 'Choria transport. The file_transfer agent switches to the run-as user itself.')
        end
        groups
      end

      # The run_as keyword of a library call. A library that does not take it
      # is older than 1.1.0 and is refused for every transfer, since it sends
      # some paths that the agent refuses, like one with a trailing separator.
      def run_as_keyword(client, library_method, user)
        return { run_as: user } if client.method(library_method).parameters.include?(%i[key run_as])

        raise Bolt::Error.new('The file_transfer client library on this host is older than 1.1.0, which the Choria transport requires. ' \
                              'Update the mcollective_agent_file_transfer module to 1.1.0 or later where OpenBolt runs.',
                              'bolt/choria-file-transfer-library')
      end

      # Runs one transfer for the targets with a library client and returns a
      # result per target. A library that isn't installed on this host or is
      # older than 1.1.0, or an error raised for what the controller contains,
      # such as a source that can't be read, is a result for each of the
      # targets.
      #
      # @param targets [Array<Bolt::Target>] The capable targets of one batch that get one library call
      # @param result_opts [Hash] Options passed through to emit_results (:action, :name, :position)
      # @param callback [Proc, nil] Called with :node_result events
      # @yield [MCollective::Util::FileTransfer::Client] The client for the targets
      # @return [Array<Bolt::Result>]
      def transfer(targets, result_opts, callback)
        yield file_transfer_client(targets)
      rescue Bolt::Error => e
        failures = targets.to_h { |target| [target, error_output(e.message, e.kind)] }
        emit_results(failures, **result_opts, &callback)
      rescue SystemCallError, ArgumentError => e
        logger.warn { "The file transfer raised #{e.class} on the controller: #{e.message}" }
        logger.debug { e.backtrace.join("\n") }
        message = "#{e.message} (#{e.class} on the controller)"
        failures = targets.to_h { |target| [target, error_output(message, FILE_TRANSFER_ERROR_KINDS[:transfer_failed])] }
        emit_results(failures, **result_opts, &callback)
      end

      # A library client for the targets, with the batch's options. The
      # library builds its connection from the options this transport's own
      # clients get and the RPC mutex every other call in the process takes.
      def file_transfer_client(targets)
        load_file_transfer_library
        options = targets.first.options
        settings = { rpc_timeout: options['file-transfer-timeout'], message_data_size: options['message-data-size'],
                     upload_batch_size: options['upload-batch-size'] }
        MCollective::Util::FileTransfer::Client.new(client_options(targets), mutex: @rpc_mutex, logger: logger, **settings)
      end

      # The library is a client file of the agent's Puppet module under the
      # libdir the Choria client config names, which loading that config in
      # configure_client put on the load path.
      def load_file_transfer_library
        require 'mcollective/util/file_transfer'
      rescue LoadError => e
        raise Bolt::Error.new(
          'The file_transfer client library is not installed on this host. Apply the mcollective_agent_file_transfer ' \
          "module with client => true where OpenBolt runs, which installs it under the Choria libdir (#{e.class}: #{e.message}).",
          'bolt/choria-file-transfer-library'
        )
      end

      # A result per target from the outcomes by identity, firing
      # node_result for each. The block builds the result of a success.
      def file_transfer_results(targets, outcomes, result_opts, callback)
        targets.map do |target|
          outcome = outcomes.fetch(choria_identity(target))
          result = if outcome.success?
                     yield(target, outcome)
                   else
                     kind = FILE_TRANSFER_ERROR_KINDS.fetch(outcome.error_kind, FILE_TRANSFER_ERROR_KINDS[:transfer_failed])
                     build_result(target, error_output(outcome.error_message, kind), **result_opts)
                   end
          callback&.call(type: :node_result, result: result)
          result
        end
      end
    end
  end
end
