# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      # Platform-aware command builders. These generate the right shell
      # commands based on whether the target is Windows (PowerShell) or
      # POSIX (sh). OS is detected during agent discovery via the
      # os.family fact.

      # Build a mkdir command for one or more directories.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param paths [Array<String>] Absolute directory paths to create
      # @return [String] Shell command
      def make_dir_command(target, *paths)
        if windows_target?(target)
          escaped = paths.map { |path| "'#{ps_escape(path)}'" }.join(', ')
          "New-Item -ItemType Directory -Force -Path #{escaped}"
        else
          escaped = paths.map { |path| Shellwords.shellescape(path) }.join(' ')
          "mkdir -m 700 -p #{escaped}"
        end
      end

      # Build the command that creates a tmpdir. On POSIX it is mkdir -m 700
      # without -p, so it fails when the directory the tmpdir goes into
      # doesn't exist, like it does with the SSH transport. The Windows
      # command leaves the tmpdir open only to the account the agent runs as
      # and to the Administrators group, which the directories and files in
      # it inherit, and it fails when it cannot set that.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param tmpdir [String] Absolute path to the tmpdir on the remote node
      # @return [String] Shell command
      def make_tmpdir_command(target, tmpdir)
        return "mkdir -m 700 #{Shellwords.shellescape(tmpdir)}" unless windows_target?(target)

        "$ErrorActionPreference = 'Stop'; $dir = '#{ps_escape(tmpdir)}'; " \
          '$null = New-Item -ItemType Directory -Force -Path $dir; ' \
          '$acl = Get-Acl -LiteralPath $dir; $acl.SetAccessRuleProtection($true, $false); ' \
          'foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, ' \
          "(New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))) { " \
          '$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, ' \
          "'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))) }; " \
          'Set-Acl -LiteralPath $dir -AclObject $acl'
      end

      # Build the command that makes the user the owner of a tmpdir and
      # everything in it, so that a command that runs as the user can read,
      # run, and remove its files. The group stays, unlike with the Bash
      # shell, since the tmpdir is open to its owner only and the run
      # removes it. Raises for a path that is not a tmpdir that the transport
      # built for the target.
      #
      # @param target [Bolt::Target] Target whose tmpdir config decides the path it accepts
      # @param user [String] The user to give the tmpdir to
      # @param tmpdir [String] Absolute path to the tmpdir on a POSIX node
      # @return [String] Shell command
      def chown_tmpdir_command(target, user, tmpdir)
        unless transport_tmpdir?(target, tmpdir)
          raise Bolt::Error.new(
            "Refusing to change the owner of #{tmpdir.inspect}, which is not a tmpdir that the Choria transport built for #{target.safe_name}",
            'bolt/choria-unexpected-path'
          )
        end

        "chown -R -- #{Shellwords.shellescape(user)} #{Shellwords.shellescape(tmpdir)}"
      end

      # Prepend the words that run a command as the user on a POSIX node.
      # Returns the command unchanged without a user.
      #
      # @param target [Bolt::Target] Target whose run-as-command and sudo-executable options decide the words
      # @param command [String] The command to run as the user
      # @param user [String, nil] The user to run as, from run_as_user
      # @return [String] Command with the words prepended
      def prepend_run_as(target, command, user)
        user ? "#{Bolt::Shell::Bash.run_as_prefix(target, user)} #{command}" : command
      end

      # Build a chmod +x command. Returns nil on Windows (not needed).
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param path [String] Absolute path to the file
      # @return [String, nil] Shell command or nil
      def make_executable_command(target, path)
        windows_target?(target) ? nil : "chmod u+x #{Shellwords.shellescape(path)}"
      end

      # Build a recursive removal command for a tmpdir that the transport
      # built for the target, and raise for any other path. On Windows it
      # names the exact path, since -Path would read [ and ] in the tmpdir
      # option as wildcards and could match another directory.
      #
      # @param target [Bolt::Target] Target whose platform and tmpdir config decide the command and the path it accepts
      # @param path [String] Absolute path to the tmpdir
      # @return [String] Shell command
      def cleanup_dir_command(target, path)
        unless transport_tmpdir?(target, path)
          raise Bolt::Error.new(
            "Refusing to remove #{path.inspect}, which is not a tmpdir that the Choria transport built for #{target.safe_name}",
            'bolt/choria-unexpected-path'
          )
        end

        windows_target?(target) ?
          "Remove-Item -LiteralPath '#{ps_escape(path)}' -Recurse -Force" :
          "rm -rf -- #{Shellwords.shellescape(path)}"
      end

      # Build a command that removes the shell agent's job directories for
      # the given handles, under the agent's default state path, and raise
      # for a handle that is not a UUID. A handle without a directory on the
      # target is skipped, so 1 command can contain the handles of every
      # target it goes to. On Windows a failed removal stops the command, so
      # it exits 1 like a failed rm does.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param handles [Array<String>] Job handles
      # @return [String] Shell command
      def remove_job_dirs_command(target, handles)
        unexpected = handles.grep_v(SHELL_HANDLE_PATTERN)
        unless unexpected.empty?
          raise Bolt::Error.new(
            "Refusing to remove the shell job directories of handles #{unexpected.inspect}, which are not UUIDs",
            'bolt/choria-unexpected-path'
          )
        end

        if windows_target?(target)
          paths = handles.map { |handle| "'C:/ProgramData/mcollective-shell/#{handle}'" }.join(', ')
          "foreach ($path in @(#{paths})) { if (Test-Path -LiteralPath $path) { " \
            'Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop } }'
        else
          "rm -rf -- #{handles.map { |handle| "/var/run/mcollective-shell/#{handle}" }.join(' ')}"
        end
      end

      # Build a command that writes base64-encoded content to a file
      # after decoding the content. Requires base64 CLI on POSIX targets.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param content_b64 [String] Base64-encoded file content
      # @param dest [String] Absolute destination path on the remote node
      # @param append [Boolean] Whether to add the content to the end of the file instead of replacing it
      # @return [String] Shell command
      def upload_file_command(target, content_b64, dest, append: false)
        if windows_target?(target) && append
          "$bytes = [Convert]::FromBase64String('#{content_b64}'); " \
            "$stream = [IO.File]::Open('#{ps_escape(dest)}', 'Append', 'Write'); " \
            'try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Close() }'
        elsif windows_target?(target)
          "[IO.File]::WriteAllBytes('#{ps_escape(dest)}', " \
            "[Convert]::FromBase64String('#{content_b64}'))"
        else
          "printf '%s' #{Shellwords.shellescape(content_b64)} | base64 -d #{append ? '>>' : '>'} #{Shellwords.shellescape(dest)}"
        end
      end

      # The path of the run file in a tmpdir. A script or task command can
      # contain arguments, env var values and task parameters, so it goes to
      # the nodes in this file instead of as the shell agent's start command,
      # which the agent keeps on disk and returns in shell.list replies.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param tmpdir [String] Absolute path to the tmpdir on the remote node
      # @return [String] Absolute path to the run file
      def run_file_path(target, tmpdir)
        join_path(target, tmpdir, windows_target?(target) ? 'bolt_run.ps1' : 'bolt_run.sh')
      end

      # Build the content of a run file. On POSIX it removes itself as soon
      # as sh starts reading it, which keeps reading from the open file. A
      # single command then replaces sh through exec, so shell.kill reaches
      # it. A pipeline doesn't, since exec would run printf as its own
      # process with the task input in its arguments. On Windows the content
      # runs in a script block, which would hide a failing last command from
      # powershell.exe, so it ends by exiting with that command's exit code.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param command [String] The command the run file contains
      # @param pipeline [Boolean] Whether the command is a pipeline, default is false
      # @return [String] File content
      def run_file_content(target, command, pipeline: false)
        return Bolt::Shell::Powershell::Snippets.exit_on_failure(command) if windows_target?(target)

        "rm -f -- \"$0\"\n#{'exec ' unless pipeline}#{command}\n"
      end

      # Build the start command that runs a run file. On Windows it reads the
      # file and removes it before running what was in it.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param path [String] Absolute path to the run file
      # @return [String] Shell command
      def run_file_command(target, path)
        if windows_target?(target)
          "$boltRunFile = '#{ps_escape(path)}'; $boltRunScript = [IO.File]::ReadAllText($boltRunFile); " \
            'Remove-Item -LiteralPath $boltRunFile -Force; & ([ScriptBlock]::Create($boltRunScript))'
        else
          "sh #{Shellwords.shellescape(path)}"
        end
      end

      # Prepend environment variables to a command string.
      # Returns the command unchanged if env_vars is nil or empty.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param command [String] The command to prepend env vars to
      # @param env_vars [Hash{String => Object}, nil] Variable names to values, which become strings
      # @param context [String] Description for error messages (e.g., 'task argument')
      # @return [String] Command with env vars prepended
      def prepend_env_vars(target, command, env_vars, context)
        return command unless env_vars&.any?

        env_vars.each_key { |key| validate_env_key!(key, context) }
        if windows_target?(target)
          statements = env_vars.map { |key, val| "$env:#{key} = '#{ps_escape(val.to_s)}'" }
          [*statements, command].join('; ')
        else
          env_str = env_vars.map { |key, val| "#{key}=#{Shellwords.shellescape(val)}" }.join(' ')
          "/usr/bin/env #{env_str} #{command}"
        end
      end

      # Join path segments using the target platform's separator.
      # Normalizes embedded forward slashes to backslashes on Windows. Raises
      # for a nil or empty segment, which only a missing value can give.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param parts [Array<String>] Path segments to join
      # @return [String] Joined path
      def join_path(target, *parts)
        if parts.any? { |part| part.nil? || part.empty? }
          raise Bolt::Error.new("Cannot build a path from #{parts.inspect}, which has a nil or empty part", 'bolt/choria-empty-path-part')
        end

        sep = windows_target?(target) ? '\\' : '/'
        parts = parts.map { |part| part.tr('/', sep) } if sep != '/'
        parts.join(sep)
      end

      # Wrap a PowerShell script for execution via shell agent. Uses
      # -EncodedCommand with Base64-encoded UTF-16LE (the encoding
      # Microsoft requires for -EncodedCommand) to avoid all quoting
      # issues with cmd.exe and PowerShell metacharacters. With an
      # encoded command and a redirected stderr, Windows PowerShell
      # writes progress records to stderr as CLIXML, so the script
      # first turns them off.
      #
      # @param script [String] PowerShell script to encode and wrap
      # @return [String] powershell.exe command with -EncodedCommand
      def powershell_cmd(script)
        quiet_script = "$ProgressPreference = 'SilentlyContinue'\n#{script}"
        "powershell.exe -NoProfile -NonInteractive -EncodedCommand #{Base64.strict_encode64(quiet_script.encode('UTF-16LE'))}"
      end

      # The command as the shell agent's run and start actions get it, which
      # on a Windows target is the powershell.exe call that contains it.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param command [String] The command in the syntax of the target's platform
      # @return [String] The text of the action's command input
      def shell_agent_command(target, command)
        windows_target?(target) ? powershell_cmd(command) : command
      end

      # Escape single quotes for use inside PowerShell single-quoted strings.
      #
      # @param str [String] String to escape
      # @return [String] String with every single quote character doubled
      def ps_escape(str)
        Bolt::Util.escape_powershell_single_quotes(str)
      end

      # Whether a task file runs inside the job's own PowerShell instead of in
      # a process of its own, which is a .ps1 file on a Windows target that
      # does not get its arguments on stdin, like with the PowerShell shell. A
      # task like that starts without an entry of the interpreters option.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param path [String] Path to the task file
      # @param input_method [String] The task's input method
      # @return [Boolean]
      def runs_in_powershell?(target, path, input_method)
        windows_target?(target) && powershell_file?(path) && !Bolt::Task::STDIN_METHODS.include?(input_method)
      end

      # Whether a file is a PowerShell script, by its extension.
      #
      # @param path [String] Path to the file
      # @return [Boolean]
      def powershell_file?(path)
        File.extname(path).casecmp?('.ps1')
      end

      # Build the full command string for script execution via the shell
      # agent. On Windows it is the text that the PowerShell shell builds.
      #
      # @param target [Bolt::Target] Used for platform detection
      # @param remote_path [String] Absolute path to the script on the remote node
      # @param arguments [Array] Arguments of the script, which become strings
      # @param interpreter [String, Array<String>, nil] Interpreter command, or nil to start the script without one
      # @param env_vars [Hash{String => Object}, nil] Variable names to values, which become strings
      # @param pwsh_params [Hash, nil] Named parameters, which only a .ps1 script on a Windows target gets
      # @return [String] The fully constructed shell command
      def build_script_command(target, remote_path, arguments, interpreter, env_vars, pwsh_params)
        unless windows_target?(target)
          command = Shellwords.shelljoin([*interpreter, remote_path, *arguments])
          return prepend_env_vars(target, command, env_vars, 'run_script env_vars')
        end

        command = if powershell_file?(remote_path) && pwsh_params
                    Bolt::Shell::Powershell::Snippets.ps_task(remote_path, pwsh_params)
                  elsif powershell_file?(remote_path)
                    Bolt::Shell::Powershell::Snippets.run_script(arguments, remote_path)
                  elsif interpreter
                    program, *program_args = [*interpreter, remote_path, *arguments]
                    Bolt::Shell::Powershell.execute_process(program, Bolt::Shell::Powershell.escape_arguments(program_args))
                  else
                    program, program_args = Bolt::Shell::Powershell.process_from_extension(remote_path)
                    Bolt::Shell::Powershell.execute_process(program, program_args + Bolt::Shell::Powershell.escape_arguments(arguments))
                  end
        command = prepend_env_vars(target, command, env_vars, 'run_script env_vars')
        pwsh_params ? "#{Bolt::Shell::Powershell::Snippets.shell_init}\r\n#{command}" : command
      end

      # Build the full command string for task execution via the shell agent,
      # handling interpreter selection, environment variable injection, and
      # stdin piping. On Windows it is the text that the PowerShell shell
      # builds.
      #
      # @param target [Bolt::Target] Target (used for platform detection)
      # @param tmpdir [String] Absolute path to the tmpdir on the remote node, where a task on Windows finds PowerShell modules
      # @param remote_task_path [String] Absolute path to the task executable on the remote node
      # @param arguments [Hash] Task parameter names to values
      # @param input_method [String] How to pass arguments: 'stdin', 'environment', 'both', or 'powershell'
      # @param interpreter_options [Hash{String => String}] File extension to interpreter path mapping
      # @return [String] The fully constructed shell command
      def build_task_command(target, tmpdir, remote_task_path, arguments, input_method, interpreter_options)
        interpreter = select_interpreter(remote_task_path, interpreter_options)
        env_vars = envify_params(arguments) if Bolt::Task::ENVIRONMENT_METHODS.include?(input_method)
        stdin = arguments.to_json if Bolt::Task::STDIN_METHODS.include?(input_method)

        unless windows_target?(target)
          command = prepend_env_vars(target, Shellwords.shelljoin([*interpreter, remote_task_path]), env_vars, 'task argument')
          return stdin ? "printf '%s' #{Shellwords.shellescape(stdin)} | #{command}" : command
        end

        command = if runs_in_powershell?(target, remote_task_path, input_method)
                    Bolt::Shell::Powershell.run_ps_task(remote_task_path, arguments, input_method)
                  elsif interpreter
                    program, *program_args = [*interpreter, remote_task_path]
                    Bolt::Shell::Powershell.execute_process(program, program_args, stdin)
                  else
                    Bolt::Shell::Powershell.execute_process(*Bolt::Shell::Powershell.process_from_extension(remote_task_path), stdin)
                  end
        [
          Bolt::Shell::Powershell::Snippets.shell_init,
          Bolt::Shell::Powershell::Snippets.append_ps_module_path(tmpdir),
          prepend_env_vars(target, command, env_vars, 'task argument')
        ].join("\n")
      end

      # Convert task arguments to PT_-prefixed environment variable hash.
      # Duplicated from Bolt::Shell#envify_params, since a shell object needs
      # a connection and the Choria transport has none.
      #
      # @param params [Hash{String => Object}] Task parameter names to values
      # @return [Hash{String => String}] Environment variables with PT_ prefix
      def envify_params(params)
        params.each_with_object({}) do |(key, val), env|
          val = val.to_json unless val.is_a?(String)
          env["PT_#{key}"] = val
        end
      end
    end
  end
end
