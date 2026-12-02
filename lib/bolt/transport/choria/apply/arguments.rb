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
          # @return [String] The raw bytes of the plugin tarball
          attr_reader :plugins

          # @return [Hash{String => Array<Bolt::Target>}] Each arguments JSON and the targets it goes to
          attr_reader :groups

          # @param arguments_by_target [Hash{Bolt::Target => Hash}] The task arguments of each target, with
          #   Sensitive values unwrapped
          def initialize(arguments_by_target)
            # Every caller in OpenBolt builds one plugin tarball per call, so the
            # tarball of the first target is the tarball of all targets.
            @plugins = Base64.decode64(arguments_by_target.values.first['plugins'])

            @groups = arguments_by_target.keys.group_by do |target|
              JSON.generate(arguments_by_target[target].except('plugins').merge('plugins_file' => 'plugins.tgz'))
            end
          end
        end
      end
    end
  end
end
