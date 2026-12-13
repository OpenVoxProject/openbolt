# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      module Apply
        # Turns the task arguments of the apply helper tasks into the content
        # of plugins.tgz and arguments.json for each target. The tarball goes
        # to the node as raw bytes, and the arguments name that file in place
        # of the base64 tarball they contain.
        class Arguments
          # @param transport [Bolt::Transport::Choria] The transport, which unwraps Sensitive values
          # @param arguments_by_target [Hash{Bolt::Target => Hash}] The task arguments of each target, as
          #   the caller gave them
          def initialize(transport, arguments_by_target)
            @transport = transport
            @arguments_by_target = arguments_by_target
          end

          # @return [String] The raw bytes of the plugin tarball
          def plugins
            # Every caller in OpenBolt builds one plugin tarball per call, so the
            # tarball of the first target is the tarball of all targets.
            Base64.decode64(@transport.unwrap_sensitive_args(@arguments_by_target.values.first['plugins']))
          end

          # Yields each arguments JSON with the targets it goes to. Targets
          # that were given the same arguments object, as all targets of
          # batch_task are, share one JSON, and every other target gets its
          # own. Each JSON is built when it is yielded and is not kept, since
          # an apply block has a catalog per target.
          #
          # @yield [String, Array<Bolt::Target>] One arguments JSON and the targets it goes to
          def each_group
            @arguments_by_target.keys.group_by { |target| @arguments_by_target[target].object_id }.each_value do |group|
              arguments = @transport.unwrap_sensitive_args(@arguments_by_target[group.first])
              yield JSON.generate(arguments.except('plugins').merge('plugins_file' => 'plugins.tgz')), group
            end
          end
        end
      end
    end
  end
end
