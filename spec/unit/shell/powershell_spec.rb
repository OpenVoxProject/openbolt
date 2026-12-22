# frozen_string_literal: true

require 'spec_helper'
require 'bolt/inventory'
require 'bolt/shell/powershell'

describe Bolt::Shell::Powershell do
  let(:inventory) { Bolt::Inventory.empty }
  let(:target) { inventory.get_target('winrm://foo.example.com') }
  let(:connection) { double('connection', user: 'Administrator') }
  let(:shell) { Bolt::Shell::Powershell.new(target, connection) }
  let(:status) { double('status', alive: false?, value: 0) }
  let(:ps_version) { double('node_output', stdout: StringIO.new("2\n")) }

  def mock_result(stdout: "", stderr: "", exitcode: 0)
    _, in_w = IO.pipe
    out_r, out_w = IO.pipe
    err_r, err_w = IO.pipe
    th = Thread.new do
      out_w.write(stdout)
      err_w.write(stderr)
      out_w.close
      err_w.close
      exitcode
    end
    [in_w, out_r, err_r, th]
  end

  before :each do
    allow(connection).to receive(:execute).and_return(mock_result)
    allow(connection).to receive(:max_command_length).and_return(256)
  end

  it "provides the 'powershell' feature" do
    expect(shell.provided_features).to eq(['powershell'])
  end

  describe "#default_input_method" do
    it "defaults to 'powershell' for a .ps1 file" do
      expect(shell.default_input_method('foo.ps1')).to eq('powershell')
    end

    it "defaults to 'both' for other files" do
      expect(shell.default_input_method('foo')).to eq('both')
      expect(shell.default_input_method('foo.rb')).to eq('both')
      expect(shell.default_input_method('foo.py')).to eq('both')
    end
  end

  describe ".quote_string" do
    it "doubles every single quote character, the curly ones included" do
      expect(described_class.quote_string("it's \u{2018}a\u{2019}")).to eq("'it''s \u{2018}\u{2018}a\u{2019}\u{2019}'")
    end
  end

  def base64_value(text)
    Base64.decode64(text[/FromBase64String\('([^']*)'\)/, 1]).force_encoding('UTF-8')
  end

  describe "#env_declarations" do
    it "sends each value as base64, so a line that would end a here-string stays in the value" do
      value = "first\n'@\nWrite-Output '\u{0451}'"
      declaration = shell.env_declarations('PT_message' => value).first

      expect(declaration).to start_with("[Environment]::SetEnvironmentVariable('PT_message', ")
      expect(declaration).not_to include("'@")
      expect(base64_value(declaration)).to eq(value)
    end

    it "quotes the variable name and sends a value that is not a string as a string" do
      declaration = shell.env_declarations("it's" => 5).first

      expect(declaration).to start_with("[Environment]::SetEnvironmentVariable('it''s', ")
      expect(base64_value(declaration)).to eq('5')
    end

    it "sends the bytes of a binary value, as a command-line argument under the C locale is" do
      declaration = shell.env_declarations('PT_message' => "it's \u{0451}".b).first

      expect(base64_value(declaration)).to eq("it's \u{0451}")
    end
  end

  describe ".process_from_extension" do
    it "starts a .ps1 file in a powershell.exe that bypasses the execution policy, whatever the case of the extension" do
      expect(described_class.process_from_extension('C:\my dir\task.PS1')).to eq(
        ['powershell.exe', ['-NoProfile', '-NonInteractive', '-NoLogo', '-ExecutionPolicy', 'Bypass', '-File', 'C:\my dir\task.PS1']]
      )
    end

    it "starts a .pp file with puppet.bat apply" do
      expect(described_class.process_from_extension('C:\my dir\task.pp')).to eq(['puppet.bat', ['apply', '"C:\my dir\task.pp"']])
    end

    it "starts any other file through cmd.exe, which runs it by its file type association" do
      expect(described_class.process_from_extension('C:\my dir\task.py')).to eq(['cmd.exe', ['/c', '"C:\my dir\task.py"']])
    end
  end

  describe ".execute_process" do
    # The text around the command, which sets up the console and exits with the program's exit code
    def process_script(command)
      <<~PS
        if ([Console]::InputEncoding -eq [System.Text.Encoding]::UTF8) {
          [Console]::InputEncoding = New-Object System.Text.UTF8Encoding $False
        }
        if ([Console]::OutputEncoding -eq [System.Text.Encoding]::UTF8) {
          [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $False
        }
        $OutputEncoding = [Console]::OutputEncoding
        #{command}
        if (-not $? -and ($LASTEXITCODE -eq $null)) { exit 1 }
        exit $LASTEXITCODE
      PS
    end

    it "calls the program with every argument in single quotes" do
      expect(described_class.execute_process('ruby.exe', ['-S', "it's.rb"])).to eq(process_script("& 'ruby.exe' '-S' 'it''s.rb'"))
    end

    it "pipes stdin to the program from a here-string that starts and ends on lines of its own" do
      expect(described_class.execute_process('ruby.exe', ['task.rb'], '{"name":"it\'s"}')).to eq(
        process_script("$command_stdin = @'\n{\"name\":\"it's\"}\n'@\n\n$command_stdin | & 'ruby.exe' 'task.rb'\n")
      )
    end

    it "keeps the quotes of a program path that is already quoted" do
      expect(described_class.execute_process("'C:\\my dir\\ruby.exe'", ['task.rb'])).to eq(process_script("& 'C:\\my dir\\ruby.exe' 'task.rb'"))
      expect(described_class.execute_process('"C:\my dir\ruby.exe"', ['task.rb'])).to eq(process_script("& \"C:\\my dir\\ruby.exe\" 'task.rb'"))
    end
  end

  describe ".run_ps_task" do
    it "gives a task its arguments as named parameters only for the powershell input method" do
      arguments = { 'name' => "it's" }

      text = described_class.run_ps_task('C:\my tmp\task.ps1', arguments, 'powershell')
      expect(text).to include('& "C:\my tmp\task.ps1" @taskArgs')
      expect(JSON.parse(base64_value(text))).to eq(arguments)
      expect(described_class.run_ps_task('C:\my tmp\task.ps1', arguments, 'environment'))
        .to eq('try { & "C:\my tmp\task.ps1" } catch { Write-Error $_.Exception; exit 1 }')
    end
  end

  describe "#execute" do
    it "sends a command that is too long for the connection in a file that exits with the exit code of a failing program" do
      allow(shell).to receive(:make_tmpdir).and_return('C:\temp\abc')
      allow(SecureRandom).to receive(:uuid).and_return('test-uuid')
      wrapper = nil
      allow(connection).to receive(:upload_file) { |file, _destination| wrapper = file.read }
      expect(connection).to receive(:execute)
        .with('powershell.exe -NoProfile -NonInteractive -NoLogo -ExecutionPolicy Bypass -File C:\temp\abc/test-uuid_wrapper.ps1')
        .and_return(mock_result)

      shell.execute('x' * 257)

      expect(wrapper).to eq("#{'x' * 257}\r\nif (!$?) { if($LASTEXITCODE) { exit $LASTEXITCODE } else { exit 1 } }")
    end

    context "with streaming enabled" do
      it "prints the output with the target and the name of the stream before each line" do
        Bolt::Logger.stream = true
        printed = []
        allow(Bolt::Logger.logger(:stream)).to receive(:warn) { |text| printed << text }
        # The first command gets the PowerShell version
        allow(connection).to receive(:execute).and_return(mock_result, mock_result(stdout: "one\ntwo\n", stderr: "oops\n"))

        shell.execute('my cool command')
        expect(printed).to contain_exactly("[winrm://foo.example.com] out: one\n[winrm://foo.example.com] out: two",
                                           "[winrm://foo.example.com] err: oops")
      end
    end
  end

  context "with a script or a task" do
    let(:executed) { [] }
    let(:ruby_task) { Bolt::Task.new('sample::task', { 'input_method' => 'stdin' }, [{ 'name' => 'task.rb', 'path' => '/modules/sample/tasks/task.rb' }]) }

    before(:each) do
      allow(connection).to receive_messages(max_command_length: nil, upload_file: nil)
      allow(connection).to receive(:execute) do |command|
        executed << command
        mock_result
      end
      allow(shell).to receive(:make_tmpdir).and_return('C:\my tmp')
    end

    it "starts a script by its extension, with quotes around the arguments that contain a space" do
      shell.run_script('/scripts/script.rb', ['plain', 'with space'])

      expect(executed).to include(a_string_including(%(\n& 'ruby.exe' '-S' '"C:\\my tmp\\script.rb"' 'plain' '"with space"'\n)))
    end

    it "starts a script with its interpreter, with quotes around the interpreter's arguments and the script's path that contain a space" do
      inventory.set_config(target, %w[winrm interpreters], { 'rb' => ['ruby.exe', '-r', 'my lib'] })

      shell.run_script('/scripts/script.rb', ['plain'], { script_interpreter: true })

      expect(executed).to include(a_string_including(%(\n& 'ruby.exe' '-r' '"my lib"' '"C:\\my tmp\\script.rb"' 'plain'\n)))
    end

    it "refuses a script whose extension is not enabled and uploads nothing" do
      expect(connection).not_to receive(:upload_file)

      expect { shell.run_script('/scripts/script.py', []) }.to raise_error(Bolt::Node::FileError, /File extension \.py is not enabled/)
    end

    it "starts a task by its extension and pipes the arguments to it as JSON" do
      shell.run_task(ruby_task, { 'name' => 'value' })

      expect(executed).to include(
        a_string_including(%($command_stdin = @'\n{"name":"value"}\n'@\n\n$command_stdin | & 'ruby.exe' '-S' '"C:\\my tmp\\task.rb"'\n))
      )
    end

    it "starts a task with its interpreter, without quotes of its own around the task's path" do
      inventory.set_config(target, %w[winrm interpreters], { 'rb' => ['ruby.exe', '-r', 'my lib'] })

      shell.run_task(ruby_task, {})

      expect(executed).to include(a_string_including(%($command_stdin | & 'ruby.exe' '-r' 'my lib' 'C:\\my tmp\\task.rb'\n)))
    end
  end

  describe "Snippets.run_script" do
    it "sends each argument as base64, so a line that would end a here-string stays in the argument" do
      argument = "first\n'@\nWrite-Output 'second'"
      script = Bolt::Shell::Powershell::Snippets.run_script([argument], 'C:\temp\script.ps1')

      expect(script).not_to include("'@")
      expect(base64_value(script[/^\$invokeArgs\.ArgumentList \+= .*$/])).to eq(argument)
    end
  end

  describe "#validate_ps_version" do
    it "warns when PSVersionTable reports less than 3" do
      allow(shell).to receive(:execute)
        .with("$PSVersionTable.PSVersion.Major")
        .and_return(ps_version)

      shell.validate_ps_version
      expect(@log_output.readlines).to include(/Detected PowerShell 2 on/)
    end
  end

  describe "#with_tmpdir" do
    it "warns with the skip_cleanup ID when cleanup is off" do
      inventory.set_config(target, %w[winrm cleanup], false)
      allow(shell).to receive(:make_tmpdir).and_return('C:\temp\abc')

      shell.with_tmpdir { |_dir| nil }
      expect(@log_output.readlines).to include(/Skipping cleanup of tmpdir 'C:\\temp\\abc' \[ID: skip_cleanup\]/)
    end
  end

  describe ".validate_extensions" do
    it "fails if the extension isn't in the list" do
      ext = File.extname('foo.bar')
      expect { described_class.validate_extensions(target, ext) }.to raise_error(/File extension \.bar is not enabled/)
    end

    it "fails if there is no extension" do
      ext = File.extname('foo')
      expect { described_class.validate_extensions(target, ext) }.to raise_error(/File extension  is not enabled/)
    end

    it "names the option of the target's own transport in the error" do
      { target => 'winrm', inventory.get_target('ssh://bar.example.com') => 'ssh' }.each do |each_target, transport|
        expect { described_class.validate_extensions(each_target, '.py') }.to raise_error(Bolt::Node::FileError) { |error|
          expect(error.message).to eq("File extension .py is not enabled, to run it please add to '#{transport}: extensions'")
          expect(error.issue_code).to eq('FILETYPE_ERROR')
        }
      end
    end

    it "allows the extension if it's in the list" do
      ext = File.extname('foo.rb')
      expect(described_class.validate_extensions(target, ext)).to be_nil
    end

    it "allows the extension if it's in the list without a dot" do
      inventory.set_config(target, [target.transport, 'extensions'], ['py'])
      ext = File.extname('foo.py')
      expect(described_class.validate_extensions(target, ext)).to be_nil
    end

    it "allows the extension if an interpreter is specified for it" do
      inventory.set_config(target, [target.transport, 'interpreters'], '.py' => 'C:\python.exe')
      ext = File.extname('foo.py')
      expect(described_class.validate_extensions(target, ext)).to be_nil
    end
  end

  context "with a file that is not a .ps1 file" do
    let(:programs) { [] }

    before :each do
      allow(shell).to receive(:make_tmpdir).and_return('C:\temp\abc')
      allow(connection).to receive(:max_command_length).and_return(nil)
      allow(connection).to receive(:upload_file)
      # Collects the part of each command that starts a program
      allow(connection).to receive(:execute) do |command|
        programs.concat(command.scan(/& '.*'/))
        mock_result
      end
    end

    describe "#run_script" do
      it "uses the whole interpreter array each time and leaves the option as it was" do
        inventory.set_config(target, %w[winrm interpreters], '.rb' => %w[ruby.exe -r mylib])
        2.times { shell.run_script('/path/to/script.rb', [], script_interpreter: true) }

        expect(programs).to eq(["& 'ruby.exe' '-r' 'mylib' 'C:\\temp\\abc\\script.rb'"] * 2)
        expect(target.options['interpreters']).to eq('.rb' => %w[ruby.exe -r mylib])
      end

      it "passes arguments that are not strings as strings" do
        shell.run_script('/path/to/script.rb', [5, true])

        expect(programs.first).to end_with(" '5' 'true'")
      end
    end

    describe "#run_task" do
      it "uses the whole interpreter array each time and leaves the option as it was" do
        inventory.set_config(target, %w[winrm interpreters], '.rb' => %w[ruby.exe -r mylib])
        task = Bolt::Task.new('sample', {}, [{ 'name' => 'task.rb', 'path' => '/path/to/task.rb' }])
        2.times { shell.run_task(task, {}) }

        expect(programs).to eq(["& 'ruby.exe' '-r' 'mylib' 'C:\\temp\\abc\\task.rb'"] * 2)
        expect(target.options['interpreters']).to eq('.rb' => %w[ruby.exe -r mylib])
      end
    end
  end
end
