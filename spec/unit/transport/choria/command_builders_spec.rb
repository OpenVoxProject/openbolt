# frozen_string_literal: true

require 'spec_helper'
require 'bolt_spec/choria'

describe 'Bolt::Transport::Choria command builders' do
  include_context 'choria transport'

  describe 'run files (POSIX)' do
    it 'runs a single command in place of sh after removing the file, and keeps its exit code' do
      skip 'Needs a POSIX shell' if Bolt::Util.windows?

      Dir.mktmpdir do |dir|
        path = transport.run_file_path(target, dir)
        command = "sh -c 'if [ -e bolt_run.sh ]; then echo kept; else echo removed; fi > output; echo $$ > pid; exit 3'"
        File.write(path, transport.run_file_content(target, command))

        expect(system('sh', path, chdir: dir)).to be false
        expect(Process.last_status.exitstatus).to eq(3)
        expect(File.read(File.join(dir, 'pid')).to_i).to eq(Process.last_status.pid)
        expect(File.read(File.join(dir, 'output'))).to eq("removed\n")
        expect(File.exist?(path)).to be false
      end
    end

    it 'runs a pipeline after removing the file, and keeps its exit code' do
      skip 'Needs a POSIX shell' if Bolt::Util.windows?

      Dir.mktmpdir do |dir|
        path = transport.run_file_path(target, dir)
        command = "printf '%s' hello | sh -c 'cat > output; exit 4'"
        File.write(path, transport.run_file_content(target, command, pipeline: true))

        expect(system('sh', path, chdir: dir)).to be false
        expect(Process.last_status.exitstatus).to eq(4)
        expect(File.read(File.join(dir, 'output'))).to eq('hello')
        expect(File.exist?(path)).to be false
      end
    end
  end

  describe '#join_path (POSIX)' do
    it 'uses forward slash as separator' do
      result = transport.join_path(target, '/tmp', 'bolt-dir', 'mytask.sh')
      expect(result).to eq('/tmp/bolt-dir/mytask.sh')
    end

    [nil, ''].each do |part|
      it "raises for a #{part.inspect} part" do
        expect { transport.join_path(target, '/tmp', part) }.to raise_error(Bolt::Error, /Cannot build a path from/)
      end
    end
  end

  describe '#cleanup_dir_command (POSIX)' do
    [nil, '', '/', '/tmp', '/tmp/', '/var/tmp/bolt-choria-test-uuid', '/tmp/bolt-choria-test-uuid/../x', '/tmp/bolt-choria-',
     '/tmp/bolt-choria-a b'].each do |path|
      it "refuses to build a removal of #{path.inspect}" do
        expect { transport.cleanup_dir_command(target, path) }.to raise_error(Bolt::Error, /Refusing to remove/)
      end
    end

    { nil => '/bolt-choria-test-uuid', 'reltmp' => 'reltmp/bolt-choria-test-uuid' }.each do |tmpdir, path|
      it "refuses to build a removal of #{path.inspect} when the tmpdir option is #{tmpdir.inspect}" do
        inventory.set_config(target, %w[choria tmpdir], tmpdir)

        expect { transport.cleanup_dir_command(target, path) }.to raise_error(Bolt::Error, /Refusing to remove/)
      end
    end
  end

  describe '#chown_tmpdir_command' do
    it 'refuses to build a chown of a path that is not a tmpdir of the transport' do
      expect { transport.chown_tmpdir_command(target, 'deploy', '/tmp') }.to raise_error(Bolt::Error, /Refusing to change the owner/)
    end
  end

  describe '#remove_job_dirs_command (POSIX)' do
    let(:handle) { '0f8fad5b-d9cb-469f-a165-70867728950e' }

    ['', '../x', 'a/b'].each do |bad_handle|
      it "refuses to build a removal for the handle #{bad_handle.inspect}" do
        expect { transport.remove_job_dirs_command(target, [handle, bad_handle]) }.to raise_error(Bolt::Error, /Refusing to remove/)
      end
    end
  end

  describe '#make_dir_command (POSIX)' do
    it 'generates a mkdir command with mode 700' do
      cmd = transport.make_dir_command(target, '/tmp/bolt-choria-test')
      expect(cmd).to eq('mkdir -m 700 -p /tmp/bolt-choria-test')
    end

    it 'joins multiple paths into a space-separated list' do
      cmd = transport.make_dir_command(target, '/tmp/bolt-dir', '/tmp/bolt-dir/lib')
      expect(cmd).to eq('mkdir -m 700 -p /tmp/bolt-dir /tmp/bolt-dir/lib')
    end
  end

  describe '#make_tmpdir_command (POSIX)' do
    it 'creates the tmpdir with mode 700' do
      skip 'Needs a POSIX shell' if Bolt::Util.windows?

      Dir.mktmpdir do |dir|
        tmpdir = File.join(dir, 'bolt-choria-test')

        expect(system(transport.make_tmpdir_command(target, tmpdir))).to be true
        expect(File.stat(tmpdir).mode & 0o777).to eq(0o700)
      end
    end

    it 'fails when the directory the tmpdir goes into does not exist, and creates nothing' do
      skip 'Needs a POSIX shell' if Bolt::Util.windows?

      Dir.mktmpdir do |dir|
        tmpdir = File.join(dir, 'missing', 'bolt-choria-test')

        expect(system(transport.make_tmpdir_command(target, tmpdir), err: File::NULL)).to be false
        expect(Dir.children(dir)).to be_empty
      end
    end
  end

  describe '#build_script_command (POSIX)' do
    it 'escapes the interpreter, the path, and every argument, an empty one and one that is not a string included' do
      cmd = transport.build_script_command(target, '/tmp/my script.rb', ["it's", '', 5], ['/usr/bin/env', 'my ruby'], nil, nil)
      expect(cmd).to eq("/usr/bin/env my\\ ruby /tmp/my\\ script.rb it\\'s '' 5")
    end
  end

  describe '#prepend_env_vars' do
    it 'returns command unchanged when env_vars is nil' do
      result = transport.prepend_env_vars(target, 'echo hello', nil, 'test')
      expect(result).to eq('echo hello')
    end

    it 'returns command unchanged when env_vars is empty' do
      result = transport.prepend_env_vars(target, 'echo hello', {}, 'test')
      expect(result).to eq('echo hello')
    end

    it 'prepends /usr/bin/env with escaped variables' do
      result = transport.prepend_env_vars(target, 'mycommand', { 'FOO' => 'bar baz' }, 'test')
      expect(result).to eq('/usr/bin/env FOO=bar\ baz mycommand')
    end

    it 'handles multiple variables' do
      result = transport.prepend_env_vars(target, 'cmd', { 'A' => '1', 'B' => '2' }, 'test')
      expect(result).to eq('/usr/bin/env A=1 B=2 cmd')
    end

    it 'refuses an unsafe variable name' do
      expect { transport.prepend_env_vars(target, 'cmd', { 'BAD;id' => '1' }, 'run_command env_vars') }
        .to raise_error(Bolt::Error, /Unsafe environment variable name 'BAD;id' in run_command env_vars/)
    end
  end

  describe '#build_task_command' do
    it 'builds a command with stdin piping when input_method is stdin' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', { 'key' => 'value' }, 'stdin', nil)
      expect(cmd).to eq("printf '%s' \\{\\\"key\\\":\\\"value\\\"\\} | /tmp/mytask.sh")
    end

    it 'builds a command with environment variables when input_method is environment' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', { 'key' => 'value' }, 'environment', nil)
      expect(cmd).to eq('/usr/bin/env PT_key=value /tmp/mytask.sh')
    end

    it 'builds a command with both stdin and environment when input_method is both' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', { 'key' => 'value' }, 'both', nil)
      expect(cmd).to eq("printf '%s' \\{\\\"key\\\":\\\"value\\\"\\} | /usr/bin/env PT_key=value /tmp/mytask.sh")
    end

    it 'JSON-serializes non-string argument values for environment variables' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh',
                                         { 'config' => { 'nested' => true }, 'count' => 42 },
                                         'environment', nil)
      expect(cmd).to eq('/usr/bin/env PT_config=\{\"nested\":true\} PT_count=42 /tmp/mytask.sh')
    end

    it 'uses configured interpreter for the task file extension' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', {}, 'both', { '.sh' => '/opt/bash5/bin/bash' })
      expect(cmd).to match(%r{/opt/bash5/bin/bash\s.*/mytask\.sh})
    end

    it 'uses interpreter with multiple path elements' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', {}, 'both', { '.sh' => ['/usr/bin/env', 'bash'] })
      expect(cmd).to match(%r{/usr/bin/env bash\s.*/mytask\.sh})
    end

    it 'escapes the interpreter and the path of the task file' do
      cmd = transport.build_task_command(target, '/tmp/my dir', '/tmp/my dir/mytask.sh', {}, 'environment', { '.sh' => '/opt/my tools/bash' })
      expect(cmd).to eq('/opt/my\ tools/bash /tmp/my\ dir/mytask.sh')
    end

    it 'uses no interpreter when none is configured' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', {}, 'both', nil)
      expect(cmd).to eq("printf '%s' \\{\\} | /tmp/mytask.sh")
    end

    it 'runs a Ruby task file directly when no interpreter is configured' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.rb', { 'key' => 'value' }, 'environment', nil)
      expect(cmd).to eq('/usr/bin/env PT_key=value /tmp/mytask.rb')
    end

    it 'runs the task without arguments for the powershell input_method' do
      cmd = transport.build_task_command(target, '/tmp', '/tmp/mytask.ps1', { 'key' => 'value' }, 'powershell', nil)
      expect(cmd).to eq('/tmp/mytask.ps1')
    end

    it 'refuses an unsafe parameter name for the environment input_method' do
      expect { transport.build_task_command(target, '/tmp', '/tmp/mytask.sh', { 'a;id' => 'value' }, 'environment', nil) }
        .to raise_error(Bolt::Error, /Unsafe environment variable name 'PT_a;id' in task argument/)
    end
  end

  describe 'Windows command builders' do
    before(:each) do
      stub_agents(target, %w[rpcutil shell], os_family: 'windows')
      transport.configure_client(target)
      transport.discover_agents([target])
    end

    describe '#make_dir_command' do
      it 'generates a PowerShell New-Item command' do
        cmd = transport.make_dir_command(target, 'C:\Windows\Temp\bolt-test')
        expect(cmd).to eq("New-Item -ItemType Directory -Force -Path 'C:\\Windows\\Temp\\bolt-test'")
      end

      it 'joins multiple paths into a comma-separated list' do
        cmd = transport.make_dir_command(target, 'C:\temp\bolt-dir', 'C:\temp\bolt-dir\lib')
        expect(cmd).to eq("New-Item -ItemType Directory -Force -Path 'C:\\temp\\bolt-dir', 'C:\\temp\\bolt-dir\\lib'")
      end
    end

    describe '#make_tmpdir_command' do
      it 'creates the tmpdir and leaves it open only to the agent account and Administrators' do
        cmd = transport.make_tmpdir_command(target, "C:\\Windows\\Temp\\bolt-it's")
        expect(cmd).to eq(
          "$ErrorActionPreference = 'Stop'; $dir = 'C:\\Windows\\Temp\\bolt-it''s'; " \
          '$null = New-Item -ItemType Directory -Force -Path $dir; ' \
          '$acl = Get-Acl -LiteralPath $dir; $acl.SetAccessRuleProtection($true, $false); ' \
          'foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, ' \
          "(New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))) { " \
          '$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, ' \
          "'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))) }; " \
          'Set-Acl -LiteralPath $dir -AclObject $acl'
        )
      end
    end

    describe '#make_executable_command' do
      it 'returns nil because Windows does not need chmod' do
        result = transport.make_executable_command(target, 'C:\temp\mytask.ps1')
        expect(result).to be_nil
      end
    end

    describe '#cleanup_dir_command' do
      it 'generates a PowerShell Remove-Item command for the literal path' do
        cmd = transport.cleanup_dir_command(target, 'C:\Windows\Temp\bolt-choria-test-uuid')
        expect(cmd).to eq("Remove-Item -LiteralPath 'C:\\Windows\\Temp\\bolt-choria-test-uuid' -Recurse -Force")
      end

      it 'removes a generated tmpdir under a configured tmpdir with forward slashes' do
        inventory.set_config(target, %w[choria tmpdir], 'D:/bolt/tmp')

        expect(transport.cleanup_dir_command(target, 'D:\bolt\tmp\bolt-choria-test-uuid'))
          .to eq("Remove-Item -LiteralPath 'D:\\bolt\\tmp\\bolt-choria-test-uuid' -Recurse -Force")
      end

      ['C:\Windows\Temp'].each do |path|
        it "refuses to build a removal of #{path.inspect}" do
          expect { transport.cleanup_dir_command(target, path) }.to raise_error(Bolt::Error, /Refusing to remove/)
        end
      end
    end

    describe '#remove_job_dirs_command' do
      it 'refuses to build a removal for a handle that is not a UUID' do
        expect { transport.remove_job_dirs_command(target, ['../x']) }.to raise_error(Bolt::Error, /Refusing to remove/)
      end
    end

    describe '#upload_file_command' do
      it 'generates a PowerShell IO.File WriteAllBytes command' do
        content_b64 = Base64.strict_encode64('test content')
        cmd = transport.upload_file_command(target, content_b64, 'C:\temp\myfile.txt')
        expect(cmd).to eq("[IO.File]::WriteAllBytes('C:\\temp\\myfile.txt', " \
                          "[Convert]::FromBase64String('#{content_b64}'))")
      end
    end

    describe '#prepend_env_vars' do
      it 'generates $env: syntax before the unchanged command' do
        cmd = transport.prepend_env_vars(target, 'mycommand', { 'FOO' => 'bar' }, 'test')
        expect(cmd).to eq("$env:FOO = 'bar'; mycommand")
      end

      it 'handles multiple environment variables' do
        cmd = transport.prepend_env_vars(target, 'cmd', { 'A' => '1', 'B' => '2' }, 'test')
        expect(cmd).to eq("$env:A = '1'; $env:B = '2'; cmd")
      end

      it 'refuses an unsafe variable name' do
        expect { transport.prepend_env_vars(target, 'cmd', { 'BAD;id' => '1' }, 'test') }
          .to raise_error(Bolt::Error, /Unsafe environment variable name 'BAD;id' in test/)
      end
    end

    describe '#join_path' do
      it 'uses backslash as separator' do
        result = transport.join_path(target, 'C:\temp', 'bolt-dir', 'mytask.ps1')
        expect(result).to eq('C:\temp\bolt-dir\mytask.ps1')
      end

      [nil, ''].each do |part|
        it "raises for a #{part.inspect} part" do
          expect { transport.join_path(target, 'C:\temp', part) }.to raise_error(Bolt::Error, /Cannot build a path from/)
        end
      end
    end

    describe '#powershell_cmd' do
      it 'uses -EncodedCommand with Base64-encoded UTF-16LE' do
        cmd = transport.powershell_cmd('Write-Host "hello"')
        expect(cmd).to start_with('powershell.exe -NoProfile -NonInteractive -EncodedCommand ')
        encoded_part = cmd.split('-EncodedCommand ').last
        decoded = Base64.decode64(encoded_part).force_encoding('UTF-16LE').encode('UTF-8')
        expect(decoded).to end_with('Write-Host "hello"')
      end

      it 'turns progress records off in front of the script' do
        encoded = transport.powershell_cmd('hostname').split.last
        decoded = Base64.decode64(encoded).force_encoding('UTF-16LE').encode('UTF-8')
        expect(decoded).to eq("$ProgressPreference = 'SilentlyContinue'\nhostname")
      end
    end

    # The transport has to build the text that the PowerShell shell of the
    # other transports sends its connection for the same file in the same
    # directory.
    describe 'the text of the PowerShell shell' do
      let(:tmpdir) { 'C:\my tmp' }
      let(:sent) { [] }
      let(:shell) do
        connection = double('connection', max_command_length: nil, upload_file: nil)
        allow(connection).to receive(:execute) do |command|
          sent << command
          [StringIO.new, StringIO.new(+''), StringIO.new(+''), instance_double(Thread, value: 0)]
        end
        Bolt::Shell::Powershell.new(target, connection)
      end

      before(:each) do
        allow(shell).to receive(:make_tmpdir).and_return(tmpdir)
        inventory.set_config(target, %w[choria interpreters], { '.py' => ['python.exe', '-m', 'my module'], '.ps1' => 'pwsh.exe' })
        inventory.set_config(target, %w[choria extensions], ['bat'])
      end

      # The text of the shell's run, which it sends between its version check and the removal of the tmpdir. The
      # transport sets env vars with other statements, so the shell's are replaced by those.
      def shell_text
        sent.fetch(1).delete_prefix("\r\n")
            .gsub(/^\[Environment\]::SetEnvironmentVariable\('(\w+)', .*FromBase64String\('(.*)'\)\)\)\r?\n/) do
          value = Base64.decode64(Regexp.last_match(2)).force_encoding('UTF-8')
          "$env:#{Regexp.last_match(1)} = #{Bolt::Shell::Powershell.quote_string(value)}; "
        end
      end

      {
        'a .ps1 script with arguments' => ['script.ps1', ['plain', 'with space', "it's"], {}],
        'a .ps1 script with env vars and an entry of the interpreters option' =>
          ['script.ps1', [], { env_vars: { 'FIRST' => "it's", 'SECOND' => 5 }, script_interpreter: true }],
        'a .ps1 script with pwsh_params and env vars' =>
          ['script.ps1', [], { pwsh_params: { 'Name' => "it's" }, env_vars: { 'MY_VAR' => 'v' } }],
        'a .rb script with arguments' => ['my script.rb', ['plain', 'with space', "it's"], {}],
        'a .rb script with pwsh_params, which only prepare the PATH for it' => ['script.rb', [], { pwsh_params: { 'Name' => 'v' } }],
        'a .pp script' => ['script.pp', [], {}],
        'a script whose extension is in the extensions option' => ['script.bat', ['plain'], {}],
        'a script with its interpreter' => ['my script.py', ['plain', 'with space'], { script_interpreter: true }]
      }.each do |description, (script, arguments, options)|
        it "is what #build_script_command builds for #{description}" do
          interpreter = target.options['interpreters'][File.extname(script)] if options[:script_interpreter]
          text = transport.build_script_command(target, "#{tmpdir}\\#{script}", arguments, interpreter, options[:env_vars], options[:pwsh_params])
          shell.run_script("/scripts/#{script}", arguments, options)

          expect(text).to eq(shell_text)
        end
      end

      {
        'a .ps1 task that gets its arguments as parameters' => ['task.ps1', 'powershell'],
        'a .ps1 task that gets its arguments in the environment' => ['task.ps1', 'environment'],
        'a .rb task that gets its arguments on stdin' => ['task.rb', 'stdin'],
        'a .rb task that gets its arguments on stdin and in the environment' => ['task.rb', 'both'],
        'a .rb task that gets no arguments' => ['task.rb', 'powershell'],
        'a .pp task' => ['task.pp', 'stdin'],
        'a task with an interpreter' => ['my task.py', 'both'],
        'a .ps1 task that reads stdin, with an interpreter' => ['task.ps1', 'both']
      }.each do |description, (file, input_method)|
        it "is what #build_task_command builds for #{description}" do
          arguments = { 'name' => "it's \u{2019}", 'config' => { 'nested' => [1, nil] }, 'count' => 5 }
          task = Bolt::Task.new('mymod::mytask', { 'input_method' => input_method }, [{ 'name' => file, 'path' => "/tasks/#{file}" }])
          text = transport.build_task_command(target, tmpdir, "#{tmpdir}\\#{file}", arguments, input_method, target.options['interpreters'])
          shell.run_task(task, arguments)

          expect(text).to eq(shell_text)
        end
      end

      it 'is what #build_task_command builds for a .ps1 task that reads stdin, without an interpreter' do
        inventory.set_config(target, %w[choria interpreters], {})
        text = transport.build_task_command(target, tmpdir, "#{tmpdir}\\task.ps1", {}, 'stdin', target.options['interpreters'])
        shell.run_task(Bolt::Task.new('mymod::mytask', { 'input_method' => 'stdin' }, [{ 'name' => 'task.ps1', 'path' => '/tasks/task.ps1' }]), {})

        expect(text).to eq(shell_text)
      end
    end

    describe '#build_script_command' do
      it 'passes arguments that are not strings as strings' do
        cmd = transport.build_script_command(target, 'C:\temp\script.rb', [5, true], nil, nil, nil)
        expect(cmd).to include(%(& 'ruby.exe' '-S' '"C:\\temp\\script.rb"' '5' 'true'\n))
      end
    end

    describe '#build_task_command' do
      it 'matches the .ps1 extension in any case for the powershell input_method' do
        cmd = transport.build_task_command(target, 'C:\temp', 'C:\temp\MYTASK.PS1', { 'name' => 'value' }, 'powershell', nil)
        expect(cmd).to include('& "C:\temp\MYTASK.PS1" @taskArgs')
      end

      it 'refuses an unsafe parameter name for the both input_method' do
        expect { transport.build_task_command(target, 'C:\temp', 'C:\temp\mytask.ps1', { 'a b' => 'value' }, 'both', nil) }
          .to raise_error(Bolt::Error, /Unsafe environment variable name 'PT_a b' in task argument/)
      end
    end
  end
end
