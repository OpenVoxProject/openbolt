# frozen_string_literal: true

require 'bundler'
require 'socket'

# Starts and stops the Linux test containers from spec/docker-compose.yml and
# runs the test groups that need them. CI brings the containers up with
# acceptance:up in its Linux jobs. The Windows jobs configure the runner itself
# and don't use these tasks, except for the Choria job, which uses the
# acceptance:choria:windows tasks. acceptance:local runs the local transport
# tests inside a Linux container that has the runner user the sudo examples
# need. The acceptance:choria tasks manage the Choria broker and nodes from
# spec/docker-compose.choria.yml, and the acceptance:choria:windows tasks set
# up the Windows machine they run on as a Choria broker and node.

# Signs a certificate for one Choria identity with the fixture CA, into a
# directory of its own under ssl_dir. Server and client usage, since the
# broker serves TLS and the nodes and the host connect to it.
def choria_certificate(ssl_dir, identity, alt_names, ca_dir)
  dir = File.join(ssl_dir, identity)
  mkdir_p dir
  cert = File.join(dir, 'cert.pem')
  key = File.join(dir, 'key.pem')
  request = File.join(dir, 'request.pem')
  extensions = File.join(dir, 'extensions.cnf')
  File.write(extensions, <<~EXTENSIONS)
    basicConstraints = CA:FALSE
    keyUsage = digitalSignature, keyEncipherment
    extendedKeyUsage = serverAuth, clientAuth
    subjectAltName = #{alt_names.join(', ')}
  EXTENSIONS
  sh 'openssl', 'req', '-new', '-sha256', '-nodes', '-newkey', 'rsa:2048',
     '-keyout', key, '-out', request, '-subj', "/CN=#{identity}"
  sh 'openssl', 'x509', '-req', '-in', request, '-out', cert, '-days', '365', '-sha256',
     '-CA', File.join(ca_dir, 'ca.pem'), '-CAkey', File.join(ca_dir, 'ca_key.pem'), '-passin', 'pass:bolt',
     '-CAcreateserial', '-CAserial', File.join(ssl_dir, 'ca.srl'), '-extfile', extensions
  rm_f [request, extensions]
end

# Runs the block every second until it returns true. When that takes longer than
# the timeout in seconds, it raises the failure, which says what did not happen.
def wait_until(timeout, failure)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  until yield
    raise "#{failure} within #{timeout} seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    sleep 1
  end
end

# Downloads the OpenVox agent's MSI and installs it with the agent service disabled
def install_windows_agent(version, certname, msi)
  url = "https://downloads.voxpupuli.org/windows/openvox9/openvox-agent-#{version}-x64.msi"
  sh 'curl', '--fail', '--silent', '--show-error', '--location', '--output', msi, url

  log = "#{msi}.log"
  certname_property = "PUPPET_AGENT_CERTNAME=#{certname}"
  sh 'msiexec', '/i', msi, '/qn', '/norestart', '/log', log, 'PUPPET_AGENT_STARTUP_MODE=Disabled', certname_property do |ok, _status|
    next if ok

    # msiexec writes its log in UTF-16 and ends it with a long list of properties
    puts File.read(log, mode: 'rb:BOM|UTF-16LE:UTF-8').lines.grep_v(/^Property\(/).last(50)
    raise 'The OpenVox agent could not be installed. The lines above are the end of the msiexec log.'
  end
end

# Builds choria.exe from the go-choria repository, since Choria publishes no Windows download
def build_choria_exe(tag, source_dir, exe)
  # The repository has no .gitattributes, so Git for Windows would change its line endings
  sh 'git', '-c', 'core.autocrlf=false', 'clone', '--depth', '1', '--branch', tag, 'https://github.com/choria-io/go-choria', source_dir
  commit = IO.popen(['git', '-C', source_dir, 'rev-parse', '--short', 'HEAD'], &:read).chomp

  no_cgo = { 'CGO_ENABLED' => '0' }
  # Generates the code that loads the agent providers. A server without them does not start.
  sh no_cgo, 'go', 'generate', '--run', 'plugin', chdir: source_dir
  build_package = 'github.com/choria-io/go-choria/build'
  linker_flags = "-s -w -X #{build_package}.Version=#{tag.delete_prefix('v')} -X #{build_package}.SHA=#{commit}"
  # The build must not write to exe directly. On Windows, go build writes its output in place, so a build that is
  # cut off would leave a half-written choria.exe, which CI's cache would save and later runs would restore.
  partial_exe = "#{exe}.partial"
  sh no_cgo, 'go', 'build', '-o', partial_exe, '-ldflags', linker_flags, '.', chdir: source_dir
  mv partial_exe, exe
end

namespace :acceptance do
  compose_file = File.expand_path('../spec/docker-compose.yml', __dir__)
  runner_compose_file = File.expand_path('../spec/docker-compose.runner.yml', __dir__)
  ssh_key = File.expand_path('../spec/fixtures/keys/id_rsa', __dir__)
  fixture_ssl_dir = File.expand_path('../spec/fixtures/ssl', __dir__)
  choria_dir = File.expand_path('../spec/fixtures/choria', __dir__)
  choria_ssl_dir = File.join(choria_dir, 'ssl')
  choria_module_dir = File.join(choria_dir, 'modules')
  choria_compose = ['docker', 'compose', '-f', File.expand_path('../spec/docker-compose.choria.yml', __dir__)]
  # The broker also answers to the names the nodes and the host connect with
  choria_identities = {
    'choria_broker' => %w[DNS:choria_broker DNS:localhost IP:127.0.0.1],
    'choria_node1' => %w[DNS:choria_node1],
    'choria_node2' => %w[DNS:choria_node2],
    'choria_node3' => %w[DNS:choria_node3],
    'bolt.mcollective' => %w[DNS:bolt.mcollective]
  }

  desc 'Build and start the test containers and wait until they are healthy'
  task :up do
    # Git checks the key out world readable and the OpenSSH client refuses it that way
    File.chmod(0o600, ssh_key)
    sh 'docker', 'compose', '-f', compose_file, 'up', '-d', '--build', '--wait'
  end

  desc 'Stop and remove the test containers with their network and volumes'
  task :down do
    sh 'docker', 'compose', '-f', compose_file, 'down', '--volumes'
  end

  desc 'Print the logs of the test containers'
  task :logs do
    sh 'docker', 'compose', '-f', compose_file, 'logs', '--no-color'
  end

  desc 'Start the test containers and run the SSH transport tests'
  task ssh: %w[up ci:ssh_transport]

  desc 'Start the test containers and run the Docker transport tests'
  task docker: %w[up ci:docker_transport]

  desc 'Start the test containers and run the Linux integration tests'
  task integration: %w[up ci:linux:integration]

  desc 'Start the test containers and run the Linux apply tests'
  task apply: %w[up tests:install_modules ci:apply:linux]

  desc 'Start the test containers and run the BoltSpec tests'
  task boltspec: %w[up ci:boltspec:linux]

  namespace :local do
    desc 'Build and start the runner container and install the gems in it'
    task :up do
      sh 'docker', 'compose', '-f', runner_compose_file, 'up', '-d', '--build', '--wait'
      sh 'docker', 'compose', '-f', runner_compose_file, 'exec', 'runner', 'bundle', 'install'
    end

    desc 'Stop and remove the runner container and its gems volume'
    task :down do
      sh 'docker', 'compose', '-f', runner_compose_file, 'down', '--volumes'
    end
  end

  desc 'Start the runner container and run the local transport tests, sudo ones included, in it'
  task local: 'local:up' do
    compose_exec = ['docker', 'compose', '-f', runner_compose_file, 'exec']
    compose_exec += ['-e', 'SPEC'] if ENV['SPEC']
    sh(*compose_exec, 'runner', 'bundle', 'exec', 'rake', 'ci:local_transport:linux')
  end

  namespace :choria do
    desc 'Install the file_transfer client library, sign the certificates and start the Choria containers'
    task :up do
      # The transport loads the client library from the agent module, installed here from the Forge
      sh 'bundle', 'exec', 'puppet', 'module', 'install', 'overlookinfra-mcollective_agent_file_transfer',
         '--target-dir', choria_module_dir, '--ignore-dependencies', '--force'
      choria_identities.each do |identity, alt_names|
        choria_certificate(choria_ssl_dir, identity, alt_names, fixture_ssl_dir)
      end
      # Fresh containers every time, so nothing an earlier run left on the nodes affects this one
      sh(*choria_compose, 'up', '-d', '--build', '--wait', '--force-recreate')
    end

    desc 'Stop and remove the Choria containers with their network and volumes, the certificates and the installed module'
    task :down do
      sh(*choria_compose, 'down', '--volumes')
      rm_rf [choria_ssl_dir, choria_module_dir]
    end

    desc 'Print the logs of the Choria containers'
    task :logs do
      sh(*choria_compose, 'logs', '--no-color')
    end

    namespace :windows do
      agent_version = '9.5.0'
      go_choria_tag = 'v0.30.4'
      identity = 'choria_windows'

      agent_dir = 'C:/Program Files/Puppet Labs/Puppet'
      agent_data_dir = 'C:/ProgramData/PuppetLabs'
      choria_program_dir = 'C:/Program Files/choria'
      choria_data_dir = 'C:/ProgramData/choria'
      # windows:down removes these, so windows:up refuses a machine that already has one of them
      node_dirs = [agent_dir, agent_data_dir, choria_program_dir, choria_data_dir, 'C:/ProgramData/mcollective-shell']
      choria_exe = File.join(choria_program_dir, 'bin', 'choria.exe')
      log_dir = File.join(choria_data_dir, 'var', 'log')
      broker_log = File.join(log_dir, 'broker.log')

      build_dir = File.join(choria_dir, 'windows')
      # msiexec accepts only backslashes in a path
      msi = File.join(build_dir, 'openvox-agent.msi').tr('/', '\\')
      broker_pid_file = File.join(build_dir, 'broker.pid')

      desc 'Install the OpenVox agent and Choria on this Windows machine and start the Choria broker and server'
      task :up do
        existing_dirs = node_dirs.select { |dir| File.exist?(dir) }
        unless existing_dirs.empty?
          abort "The Choria node needs a machine without an OpenVox agent or Choria, and this one has #{existing_dirs.join(', ')}. " \
                'When an earlier run of this task created them, run acceptance:choria:windows:down, which uninstalls the agent ' \
                'and deletes these directories.'
        end

        mkdir_p build_dir
        install_windows_agent(agent_version, identity, msi)

        # CI restores this file from a cache
        built_exe = File.join(build_dir, 'choria.exe')
        build_choria_exe(go_choria_tag, File.join(build_dir, 'go-choria'), built_exe) unless File.exist?(built_exe)
        # The Choria module writes its agent shim into this directory but does not create it
        mkdir_p File.dirname(choria_exe)
        cp built_exe, choria_exe

        choria_certificate(choria_ssl_dir, identity, %W[DNS:#{identity} IP:127.0.0.1], fixture_ssl_dir)
        choria_certificate(choria_ssl_dir, 'bolt.mcollective', choria_identities['bolt.mcollective'], fixture_ssl_dir)
        # The broker and the server share the node's certificate
        agent_ssl_dir = File.join(agent_data_dir, 'puppet', 'etc', 'ssl')
        mkdir_p [File.join(agent_ssl_dir, 'certs'), File.join(agent_ssl_dir, 'private_keys')]
        cp File.join(choria_ssl_dir, identity, 'cert.pem'), File.join(agent_ssl_dir, 'certs', "#{identity}.pem")
        cp File.join(choria_ssl_dir, identity, 'key.pem'), File.join(agent_ssl_dir, 'private_keys', "#{identity}.pem")
        cp File.join(fixture_ssl_dir, 'ca.pem'), File.join(agent_ssl_dir, 'certs')
        cp File.join(fixture_ssl_dir, 'crl.pem'), agent_ssl_dir

        # The same steps as in spec/Dockerfile.choria, which also explains the exit codes, with r10k from the bundle
        environment_dir = File.join(agent_data_dir, 'code', 'environments', 'production')
        cp_r %w[Puppetfile hiera.yaml data manifests].map { |entry| File.join(choria_dir, entry) }, environment_dir
        sh 'bundle', 'exec', 'r10k', 'puppetfile', 'install',
           '--puppetfile', File.join(environment_dir, 'Puppetfile'), '--moduledir', File.join(environment_dir, 'modules')
        # With Bundler's variables in its environment, the agent's Ruby would load OpenBolt's bundle
        Bundler.with_unbundled_env do
          sh File.join(agent_dir, 'bin', 'puppet.bat'), 'apply', '--environment', 'production', '--detailed-exitcodes',
             File.join(environment_dir, 'manifests', 'site.pp') do |_ok, status|
            raise "Applying the Choria fixture failed with exit code #{status.exitstatus}" unless [0, 2].include?(status.exitstatus)
          end
        end

        # The transport loads the client library from the agent module, which r10k installed above for the node
        mkdir_p choria_module_dir
        cp_r File.join(environment_dir, 'modules', 'mcollective_agent_file_transfer'), choria_module_dir

        broker_config = File.join(choria_data_dir, 'etc', 'broker.conf')
        File.write(broker_config, <<~CONFIG)
          identity = #{identity}
          logfile = stdout
          loglevel = warn
          plugin.choria.broker_network = true
          plugin.choria.network.listen_address = 127.0.0.1
          plugin.choria.network.client_port = 4222
          plugin.choria.use_srv = false
          plugin.choria.ssldir = #{agent_ssl_dir}
        CONFIG
        # Choria can run only its server as a Windows service, so the broker is a background process. In a process
        # group of its own, it keeps running when someone presses Ctrl+C in this console.
        broker_pid = spawn(choria_exe, 'broker', 'run', '--config', broker_config, %i[out err] => broker_log, new_pgroup: true)
        File.write(broker_pid_file, broker_pid)
        wait_until(60, 'The Choria broker did not accept a connection on 127.0.0.1:4222') do
          TCPSocket.new('127.0.0.1', 4222).close
          true
        rescue Errno::ECONNREFUSED
          false
        end

        server_command = %("#{choria_exe}" server run --config "#{File.join(choria_data_dir, 'etc', 'server.conf')}").tr('/', '\\')
        sh 'sc.exe', 'create', 'choria-server', 'binPath=', server_command, 'start=', 'demand'

        client_config = File.join(build_dir, 'client.conf')
        File.write(client_config, <<~CONFIG)
          identity = bolt.mcollective
          loglevel = warn
          plugin.choria.middleware_hosts = 127.0.0.1:4222
          plugin.choria.use_srv = false
          plugin.security.provider = file
          plugin.security.file.certificate = #{File.join(choria_ssl_dir, 'bolt.mcollective', 'cert.pem')}
          plugin.security.file.key = #{File.join(choria_ssl_dir, 'bolt.mcollective', 'key.pem')}
          plugin.security.file.ca = #{File.join(fixture_ssl_dir, 'ca.pem')}
        CONFIG
        status_file = File.join(log_dir, 'choria-status.json')
        missing_agents = []
        3.times do |restarts|
          sh 'net', 'stop', 'choria-server' if restarts.positive?
          # The status check would accept the file from an earlier start
          rm_f status_file
          sh 'sc.exe', 'start', 'choria-server'
          wait_until(60, 'The Choria server did not connect to the broker') do
            system(choria_exe, 'tool', 'status', '--status-file', status_file)
          end
          # The server connects before it checks the external agents, file_transfer and openbolt_apply. An agent that
          # does not answer is therefore asked a second time. The server gives each check 2 seconds and does not
          # repeat it, so an agent whose check took longer answers only after a restart.
          missing_agents = %w[shell bolt_tasks file_transfer openbolt_apply].reject do |agent|
            2.times.any? do
              system(choria_exe, 'ping', '--config', client_config, '-I', identity, '-A', agent, '--expect', '1', '--timeout', '5')
            end
          end
          break if missing_agents.empty?
        end
        raise "The Choria node did not answer for these agents: #{missing_agents.join(', ')}" unless missing_agents.empty?
      end

      desc 'Stop the Choria broker and server, uninstall the OpenVox agent, and remove what acceptance:choria:windows:up created'
      task :down do
        # On a developer's machine, only windows:up creates build_dir, after it found no OpenVox agent and no Choria there.
        # CI's cache step creates it too, on a runner that has neither. Without the directory, the agent and the directories
        # that this task removes belong to the machine.
        unless File.directory?(build_dir)
          puts 'Nothing to remove, since acceptance:choria:windows:up has not set this machine up'
          next
        end

        # An earlier windows:up can have stopped at any step, so each step looks first whether there is something to undo
        if system('sc.exe', 'query', 'choria-server', out: File::NULL)
          # Fails when the service is not running, which is fine here
          system('net', 'stop', 'choria-server')
          sh 'sc.exe', 'delete', 'choria-server'
        end
        if File.exist?(broker_pid_file)
          # Another process can have this ID after a reboot, so the name has to match too
          pid_filter = "PID eq #{File.read(broker_pid_file)}"
          sh 'taskkill', '/F', '/FI', pid_filter, '/FI', 'IMAGENAME eq choria.exe'
        end
        # The mcollective module creates this task, which runs the agent's Ruby
        facts_task = 'mcollective_facts_yaml_refresh'
        if system('schtasks', '/Query', '/TN', facts_task, %i[out err] => File::NULL)
          sh 'schtasks', '/Delete', '/F', '/TN', facts_task
        end
        sh 'msiexec', '/x', msi, '/qn', '/norestart' if File.exist?(agent_dir)

        created_dirs = node_dirs + [choria_ssl_dir, choria_module_dir]
        # Windows does not delete an open file, and a stopped process can take a moment to close its files
        wait_until(60, 'The directories of the Choria node could not be removed') do
          rm_rf created_dirs
          created_dirs.none? { |dir| File.exist?(dir) }
        end
        # build_dir must go only after the wait above, since the guard reads it. If it went in the same pass and a
        # file stayed open in another directory, the wait would fail with build_dir gone, the next run of this task
        # would remove nothing, and windows:up would refuse the machine.
        rm_rf build_dir
      end

      desc 'Print the logs of the Choria broker and server on this Windows machine'
      task :logs do
        [broker_log, File.join(log_dir, 'choria-mcorpc.log')].each do |log|
          puts "#{log}:", File.read(log) if File.exist?(log)
        end
        # The server runs as a service, so it logs to the event log
        sh 'wevtutil', 'qe', 'Application', "/q:*[System[Provider[@Name='choria-server']]]", '/f:text'
      end
    end

    desc 'Set this Windows machine up as a Choria broker and node and run the Choria transport tests against it'
    task windows: %w[windows:up ci:choria_windows_transport]
  end

  desc 'Start the Choria containers and run the Choria transport tests'
  task choria: %w[choria:up ci:choria_transport]
end
