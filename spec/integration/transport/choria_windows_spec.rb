# frozen_string_literal: true

require 'spec_helper'
require 'bolt_spec/choria_acceptance'
require 'bolt/inventory'
require 'bolt/transport/choria'
require 'digest'
require 'securerandom'
require 'tmpdir'

require 'shared_examples/transport'

# Runs on the Windows machine that acceptance:choria:windows:up sets up. The machine is the node choria_windows,
# which has the shell, file_transfer, bolt_tasks, and openbolt_apply agents. It also runs the broker.
describe Bolt::Transport::Choria do
  include_context 'choria acceptance'

  let(:os_context) { windows_context }
  let(:target) { choria_target('choria_windows') }
  # The error of the 2 examples with a job past its timeout
  let(:timeout_error) do
    { 'kind' => 'bolt/choria-command-timeout',
      'msg' => 'Command timed out after 2 seconds on choria://choria_windows. ' \
               'The shell agent cannot always stop a command, so it may still be running.' }
  end

  # Ruby reports the user ID 0 for every user on Windows, and the Choria client refuses to connect as root
  before { allow(Process).to receive(:uid).and_return(1000) }

  include_examples 'transport api'

  it 'sets environment variables for a script' do
    with_tempfile_containing('script', 'Write-Output $env:BOLT_TEST_VAR', '.ps1') do |file|
      result = runner.batch_script([target], file.path, [], env_vars: { 'BOLT_TEST_VAR' => 'hello world' }).first
      expect(result['stdout']).to eq("hello world\n")
    end
  end

  it 'gives a command and a script merged_output, with stdout followed by stderr' do
    # PowerShell decides the form of the error line
    command = 'Write-Output hello; $host.ui.WriteErrorLine("goodbye")'
    expect(runner.run_command(target, command)['merged_output']).to match(/\Ahello\n.*goodbye/m)
    with_tempfile_containing('script', command, '.ps1') do |file|
      expect(runner.batch_script([target], file.path, []).first['merged_output']).to match(/\Ahello\n.*goodbye/m)
    end
  end

  it 'passes on the exit code of a native program that a command runs' do
    expect(runner.run_command(target, 'cmd.exe /c exit 5')['exit_code']).to eq(5)
  end

  it 'runs a script that takes several upload commands, with its content intact' do
    # The padding takes the script past what fits in 1 upload command
    padding = "# a line that pads the script\n" * 700
    script = "#{padding}(Get-FileHash -Algorithm SHA256 -LiteralPath $PSCommandPath).Hash.ToLower()\n"
    with_tempfile_containing('script', script, '.ps1') do |file|
      result = runner.batch_script([target], file.path, []).first
      expect(result['stdout']).to eq("#{Digest::SHA256.hexdigest(script)}\n")
    end
  end

  it 'runs a task with the interpreter configured for its extension' do
    # A .rb file runs without an interpreters entry too, so the task has an extension that only the entry enables
    set_config(target, 'interpreters' => { '.rbx' => 'C:/Program Files/Puppet Labs/Puppet/puppet/bin/ruby.exe' })
    with_task_containing('tasks_test', 'puts RUBY_VERSION', 'environment', '.rbx') do |task|
      result = runner.batch_task([target], task, {}).first
      expect(result.message).to match(/\A\d+\.\d+\.\d+\n\z/)
    end
  end

  it 'runs a script with named parameters' do
    contents = <<~PS
      [CmdletBinding()]
      Param(
        [Parameter(Mandatory = $True)]
        [String]
        $Name
      )

      Write-Output "Hello $Name"
    PS
    with_tempfile_containing('script', contents, '.ps1') do |file|
      result = runner.batch_script([target], file.path, [], pwsh_params: { 'Name' => 'BoltyMcBoltface' }).first
      expect(result['stdout']).to eq("Hello BoltyMcBoltface\n")
    end
  end

  it 'passes the parameters of a .ps1 task without an input method as named parameters' do
    contents = "param ($message_one, $message_two)\nWrite-Output \"$message_one $message_two\""
    # The order differs from the order of the parameters
    arguments = { 'message_two' => 'Goodbye', 'message_one' => 'Hello from task' }
    with_task_containing('tasks_test', contents, nil, '.ps1') do |task|
      expect(runner.batch_task([target], task, arguments).first.message).to eq("Hello from task Goodbye\n")
    end
  end

  it 'reports a task that exits non-zero with its output and the error the other transports report' do
    with_task_containing('tasks_test', "Write-Output failing\nexit 3", 'environment', '.ps1') do |task|
      result = runner.batch_task([target], task, {}).first

      expect(result['_output']).to eq("failing\n")
      expect(result.error_hash).to include('kind' => 'puppetlabs.tasks/task-error', 'msg' => 'The task failed with exit code 3',
                                           'details' => { 'exit_code' => 3 })
    end
  end

  context 'file extensions' do
    let(:extension_error) do
      { 'kind' => 'puppetlabs.tasks/task_file_error', 'issue_code' => 'FILETYPE_ERROR',
        'msg' => "File extension .py is not enabled, to run it please add to 'choria: extensions'" }
    end

    it 'refuses a script whose extension is not enabled' do
      with_tempfile_containing('script', 'print(42)', '.py') do |file|
        expect(runner.batch_script([target], file.path, []).first.error_hash).to include(extension_error)
      end
    end

    it 'runs a script whose extension the extensions option enables' do
      set_config(target, 'extensions' => ['.bat'])
      with_tempfile_containing('script', "@echo off\r\necho hello\r\n", '.bat') do |file|
        expect(runner.batch_script([target], file.path, []).first['stdout']).to eq("hello\n")
      end
    end

    it 'fails a task whose file has an extension that is not enabled' do
      with_task_containing('tasks_test', 'print(42)', 'stdin', '.py') do |task|
        expect(runner.batch_task([target], task, {}).first.error_hash).to include(extension_error)
      end
    end
  end

  context 'with run_as' do
    it 'runs a command as the user of the Choria server when run-as names another user' do
      server_user = runner.run_command(target, 'whoami')['stdout']
      result = runner.batch_command([target], 'whoami', run_as: 'nobody').first

      expect(result).to be_ok
      expect(result['stdout']).to eq(server_user)
    end
  end

  context 'batch_connected?' do
    it 'is true when the node answers' do
      expect(runner.batch_connected?([target])).to eq(true)
    end
  end

  context 'tmpdir cleanup' do
    let(:tmpdir_pattern) { /\AC:\\Windows\\Temp\\bolt-choria-\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/ }

    it 'removes the directory a script was uploaded to' do
      with_tempfile_containing('script', os_context[:identity_script], '.ps1') do |file|
        result = runner.batch_script([target], file.path, []).first
        expect(result).to be_ok
        script_dir = result['stdout'].chomp
        expect(script_dir).to match(tmpdir_pattern)
        expect(runner.run_command(target, "Test-Path -LiteralPath '#{script_dir}'")['stdout']).to eq("False\n")
      end
    end

    it "keeps the directory a script was uploaded to, open only to the Choria server's account and the Administrators group, " \
       'when cleanup is off' do
      set_config(target, 'cleanup' => false)
      with_tempfile_containing('script', os_context[:identity_script], '.ps1') do |file|
        result = runner.batch_script([target], file.path, []).first
        expect(result).to be_ok
        script_dir = result['stdout'].chomp
        expect(script_dir).to match(tmpdir_pattern)
        access = runner.run_command(target, <<~PS)
          [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
          $acl = Get-Acl -LiteralPath '#{script_dir}'
          $acl.AreAccessRulesProtected
          $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object {
            "$($_.IdentityReference) $($_.AccessControlType) $($_.FileSystemRights) $($_.InheritanceFlags)"
          }
        PS
        server_account, protected, *rules = access['stdout'].lines(chomp: true)
        expect(protected).to eq('True')
        expect(rules).to contain_exactly("#{server_account} Allow FullControl ContainerInherit, ObjectInherit",
                                         'S-1-5-32-544 Allow FullControl ContainerInherit, ObjectInherit')
        runner.run_command(target, "Remove-Item -LiteralPath '#{script_dir}' -Recurse -Force")
      end
    end

    it 'removes the directory a task was uploaded to' do
      with_task_containing('tasks_test', os_context[:identity_script], 'environment', '.ps1') do |task|
        result = runner.batch_task([target], task, {}).first
        expect(result).to be_ok
        task_dir = result.message.chomp
        expect(task_dir).to match(tmpdir_pattern)
        expect(runner.run_command(target, "Test-Path -LiteralPath '#{task_dir}'")['stdout']).to eq("False\n")
      end
    end
  end

  context 'shell job directories' do
    # The shell agent keeps a directory per job. The count includes the one of the job that counts
    def job_directory_count(node)
      Integer(runner.run_command(node, "(Get-ChildItem -Force -LiteralPath 'C:/ProgramData/mcollective-shell').Count")['stdout'])
    end

    it 'removes the directory of each finished job' do
      initial_count = job_directory_count(target)
      3.times { runner.run_command(target, 'echo hello') }

      expect(initial_count).to be >= 1
      expect(job_directory_count(target)).to eq(initial_count)
    end
  end

  # The shell agent cannot stop a job on Windows, so the sleep of these examples goes on after the
  # timeout. It changes nothing on the node, so it cannot change the result of another example.
  context 'with a command that runs past command-timeout' do
    it 'fails the command' do
      set_config(target, 'command-timeout' => 2)

      result = runner.batch_command([target], 'Start-Sleep -Seconds 10').first
      expect(result.error_hash).to include(timeout_error)
    end
  end

  context 'with a task that runs past task-timeout' do
    it 'fails the task' do
      set_config(target, 'task-timeout' => 2)

      with_task_containing('tasks_test', 'Start-Sleep -Seconds 10', 'environment', '.ps1') do |task|
        result = runner.batch_task([target], task, {}).first
        expect(result.error_hash).to include(timeout_error)
      end
    end
  end

  # PowerShell decides what it writes to stderr, so these examples look at the lines of stdout
  context 'with streaming enabled' do
    before { Bolt::Logger.stream = true }

    it 'prints the lines of a task through the shell agent' do
      printed = record_streamed_output
      with_task_containing('tasks_test', "Write-Output 'In like a lion'\nWrite-Output 'Out like a lamb'", 'environment', '.ps1') do |task|
        expect(runner.batch_task([target], task, {})).to all(be_ok)
      end

      # A poll can come between the 2 lines, which then print 1 at a time
      expect(printed.grep(/\] out: /).join("\n")).to eq("[choria://choria_windows] out: In like a lion\n" \
                                                         '[choria://choria_windows] out: Out like a lamb')
    end

    it 'prints a line while the command still runs' do
      events = record_streamed_output
      results = runner.batch_command([target], 'Write-Output one; Start-Sleep -Seconds 3; Write-Output two') { |event| events << event[:type] }

      expect(results).to all(be_ok)
      expect(events.grep_v(/\] err: /)).to eq([:node_start, '[choria://choria_windows] out: one', '[choria://choria_windows] out: two',
                                               :node_result])
    end
  end

  context 'with the file_transfer agent' do
    let(:remote_dir) { "C:/Windows/Temp/choria-transfer-#{SecureRandom.hex(4)}" }

    before { runner.run_command(target, "New-Item -ItemType Directory -Path '#{remote_dir}'") }
    after { runner.run_command(target, "Remove-Item -LiteralPath '#{remote_dir}' -Recurse -Force") }

    it 'uploads a file of several messages with its content and no temporary file' do
      Dir.mktmpdir do |dir|
        source = File.join(dir, 'random.bin')
        File.binwrite(source, Random.new(1).bytes(3_000_000))
        destination = File.join(remote_dir, 'random.bin')

        expect(runner.batch_upload([target], source, destination)).to all(be_ok)
        listing = runner.run_command(target, "(Get-FileHash -Algorithm SHA256 -LiteralPath '#{destination}').Hash.ToLower(); " \
                                             "Get-ChildItem -Force -Name -LiteralPath '#{remote_dir}'")
        expect(listing['stdout']).to eq("#{Digest::SHA256.file(source).hexdigest}\nrandom.bin\n")
      end
    end

    it 'downloads a file of several messages with its content' do
      source = File.join(remote_dir, 'random.bin')
      write = "$bytes = [byte[]]::new(3000000); [Random]::new().NextBytes($bytes); [IO.File]::WriteAllBytes('#{source}', $bytes)"
      expect(runner.run_command(target, write)).to be_ok

      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], source, destination).first

        expect(result).to be_ok
        checksum = runner.run_command(target, "(Get-FileHash -Algorithm SHA256 -LiteralPath '#{source}').Hash.ToLower()")
        expect(checksum).to be_ok
        expect(File.size(result['path'])).to eq(3_000_000)
        expect(Digest::SHA256.file(result['path']).hexdigest).to eq(checksum['stdout'].chomp)
      end
    end

    it 'fails a node whose destination directory does not exist and leaves nothing there' do
      with_tempfile_containing('upload', 'content') do |file|
        result = runner.batch_upload([target], file.path, File.join(remote_dir, 'missing', 'file')).first
        expect(result.error_hash).to include('kind' => 'bolt/choria-file-transfer-failed',
                                             'msg' => %r{Errno::ENOENT.*#{Regexp.escape(remote_dir)}/missing/})
      end
      listing = runner.run_command(target, "Get-ChildItem -Force -Name -LiteralPath '#{remote_dir}'")
      expect(listing).to be_ok
      expect(listing['stdout']).to eq('')
    end

    it 'fails a node that does not have the file to download and writes nothing' do
      source = File.join(remote_dir, 'missing')
      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], source, destination).first
        expect(result.error_hash).to include('kind' => 'bolt/choria-file-transfer-failed',
                                             'msg' => "#{source} does not exist on choria_windows")
        expect(Dir.children(destination)).to be_empty
      end
    end

    it 'downloads the file of the node into the directory of its target' do
      host = target.host
      source = File.join(remote_dir, 'hostname')
      expect(runner.run_command(target, "[IO.File]::WriteAllText('#{source}', '#{host}')")).to be_ok

      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], source, destination).first

        expect(result).to be_ok
        target_dir = File.join(destination, "choria%3A%2F%2F#{host}")
        expect(result.message).to eq("Downloaded '#{host}:#{source}' to '#{target_dir}'")
        expect([result.action, result.object]).to eq(['download', source])
        expect(result['path']).to eq(File.join(target_dir, 'hostname'))
        expect(Dir.children(target_dir)).to eq(['hostname'])
        expect(File.binread(result['path'])).to eq(host)
      end
    end

    it 'downloads the directory of the node into the directory of its target' do
      host = target.host
      tree = File.join(remote_dir, 'tree')
      setup = "$null = New-Item -ItemType Directory -Force -Path '#{tree}/sub'; " \
              "[IO.File]::WriteAllText('#{tree}/top.txt', '#{host}'); [IO.File]::WriteAllText('#{tree}/sub/inner.txt', 'inner')"
      expect(runner.run_command(target, setup)).to be_ok

      Dir.mktmpdir do |destination|
        result = runner.batch_download([target], tree, destination).first

        expect(result).to be_ok
        target_dir = File.join(destination, "choria%3A%2F%2F#{host}")
        expect(result.message).to eq("Downloaded '#{host}:#{tree}' to '#{target_dir}'")
        expect(result['path']).to eq(File.join(target_dir, 'tree'))
        expect(Dir.children(result['path'])).to contain_exactly('top.txt', 'sub')
        expect(Dir.children(File.join(result['path'], 'sub'))).to eq(['inner.txt'])
        expect(File.binread(File.join(result['path'], 'top.txt'))).to eq(host)
        expect(File.binread(File.join(result['path'], 'sub', 'inner.txt'))).to eq('inner')
      end
    end
  end

  context 'with the openbolt_apply agent' do
    let(:job_root) { 'C:/ProgramData/PuppetLabs/choria/openbolt_apply-jobs' }

    # The names of the job directories on the node. Their root exists once the node had its first job
    def job_directories(node)
      runner.run_command(node, "Get-ChildItem -Force -Name -LiteralPath '#{job_root}'")['stdout'].split
    end

    it 'collects the facts of the node, with a custom fact from a module that only the local project has' do
      results = run_apply_plan('facts', [target])

      expect(results).to contain_exactly(include('status' => 'success',
                                                 'value' => include('os' => include('family' => 'windows'),
                                                                    'choria_apply_project' => 'from the local project')))
    end

    it 'gets a resource from the node' do
      path = 'C:/Windows/System32/drivers/etc/hosts'
      results = run_apply_plan('resources', [target], params: { 'path' => path })

      expect(results).to contain_exactly(include('status' => 'success',
                                                 'value' => { 'resources' => [include('type' => 'File', 'title' => path)] }))
    end

    it 'fails a run past apply-timeout and removes its job directory also when cleanup is off' do
      jobs_before = job_directories(target)
      command = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -Command Start-Sleep -Seconds 60'
      # The node can still be stopping the run when the cleanup comes, and the cleanup waits rpc-timeout for that
      results = run_apply_plan('sleep', [target], params: { 'command' => command },
                                                  config: { 'apply-timeout' => 5, 'cleanup' => false, 'rpc-timeout' => 30 })

      expect(results).to contain_exactly(
        include('status' => 'failure', 'value' => include('_error' => include('kind' => 'bolt/choria-apply-timeout')))
      )
      expect(job_directories(target)).to eq(jobs_before)
    end

    context 'with a file to apply' do
      let(:path) { "C:/Windows/Temp/choria-apply-#{SecureRandom.hex(4)}" }

      after { runner.run_command(target, "Remove-Item -LiteralPath '#{path}' -Force") }

      def file_digest
        runner.run_command(target, "(Get-FileHash -Algorithm SHA256 -LiteralPath '#{path}').Hash.ToLower()")['stdout'].chomp
      end

      it 'applies the file, returns a report, and leaves no job directory' do
        jobs_before = job_directories(target)
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => "applied\n" })

        expect(results).to contain_exactly(include('status' => 'success',
                                                   'value' => include('report' => include('resource_statuses' => include("File[#{path}]")))))
        expect(file_digest).to eq(Digest::SHA256.hexdigest("applied\n"))
        expect(job_directories(target)).to eq(jobs_before)
      end

      it 'keeps the job directory of a completed run without its arguments and plugins when cleanup is off' do
        jobs_before = job_directories(target)
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => "kept\n" }, config: { 'cleanup' => false })

        expect(results).to contain_exactly(include('status' => 'success'))
        kept_jobs = job_directories(target) - jobs_before
        expect(kept_jobs.size).to eq(1)
        job_directory = File.join(job_root, kept_jobs.first)
        kept_files = runner.run_command(target, "Get-ChildItem -Force -Name -LiteralPath '#{job_directory}'")['stdout'].split
        expect(kept_files).to include('helper.rb', 'result.json')
        expect(kept_files & %w[arguments.json plugins.tgz]).to be_empty
        runner.run_command(target, "Remove-Item -LiteralPath '#{job_directory}' -Recurse -Force")
      end

      it 'applies a catalog larger than message-data-size' do
        # The catalog contains the content, so it takes several requests of 1 KiB
        content = "A line that takes the catalog past 1 KiB\n" * 100
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => content }, config: { 'message-data-size' => 1 })

        expect(results).to contain_exactly(include('status' => 'success'))
        expect(file_digest).to eq(Digest::SHA256.hexdigest(content))
      end

      it 'applies a catalog with characters outside ASCII and writes them intact' do
        content = "Grüße aus Köln, 東京 ✓\n"
        results = run_apply_plan('file', [target], params: { 'path' => path, 'content' => content })

        expect(results).to contain_exactly(include('status' => 'success'))
        expect(file_digest).to eq(Digest::SHA256.hexdigest(content))
      end

      it 'gives the commands of the apply the tmpdir option as their TMPDIR' do
        # Not C:\Windows\Temp, which the agent also sets without the option
        tmpdir = "C:/Windows/Temp/choria-apply-tmpdir-#{SecureRandom.hex(4)}"
        runner.run_command(target, "New-Item -ItemType Directory -Path '#{tmpdir}' | Out-Null")
        results = run_apply_plan('tmpdir', [target], params: { 'path' => path }, config: { 'tmpdir' => tmpdir })

        expect(results).to contain_exactly(include('status' => 'success'))
        expect(runner.run_command(target, "Get-Content -Raw -LiteralPath '#{path}'")['stdout'].chomp).to eq(tmpdir)
        runner.run_command(target, "Remove-Item -LiteralPath '#{tmpdir}' -Recurse -Force")
      end
    end
  end
end
