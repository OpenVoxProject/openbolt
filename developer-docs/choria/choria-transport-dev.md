# Choria Transport: Developer Guide

This document orients developers to the Choria transport codebase. It covers
architecture, design patterns, threading, and data flow. For function-level
detail, see the code comments in each file.

For user-facing documentation, see the
[Choria transport user guide](https://docs.openvoxproject.org/openbolt/latest/choria-transport.html).
For the project roadmap, see [choria-transport-plan.md](choria-transport-plan.md).
For test environment setup, see [choria-transport-testing.md](choria-transport-testing.md).

## Architecture Overview

### Why Base, Not Simple

`Bolt::Transport::Choria` extends `Transport::Base` directly, not `Simple`.
The `Simple` base class assumes persistent connections and a shell abstraction
(open connection, run command, close connection). Choria doesn't work that
way. It's fire-and-forget messaging with no persistent connections. Every RPC
call creates a fresh client, publishes a request, waits for replies, and is
done.

### How Choria RPC Works

```
OpenBolt Controller                    NATS Broker                Target Node
     |                                     |                         |
     |-- RPC Request (JSON) -->            |                         |
     |   (via MCollective::RPC::Client)    |-- message -->           |
     |                                     |                    [Choria Server]
     |                                     |                    [Agent receives]
     |                                     |                    [Agent executes]
     |                                     |<-- reply --             |
     |<-- RPC Response (JSON) --           |                         |
```

Key points:
- **No persistent connections.** Each RPC call is a request/reply over NATS
  pub/sub.
- **Multi-target by default.** One RPC call addresses many targets of a
  batch, and NATS pub/sub delivers it in parallel. Targets whose requests
  differ get separate calls, such as the targets of each platform, task
  implementation, or set of task arguments. The `shell.statuses` calls and
  the job directory removals grow with their target count, so they go out
  in chunks of targets (see Batched polling and Job directories).
- **DDLs are mandatory.** `MCollective::RPC::Client.new(agent)` loads the
  agent's DDL at construction time. DDLs for `rpcutil` and `bolt_tasks` ship
  with the `choria-mcorpc-support` gem. The shell and openbolt_apply DDLs are
  bundled with OpenBolt in `lib/mcollective/agent/`.
- **MCollective::Config is a singleton.** `loadconfig` must only be called
  once. The transport guards this with `@config_mutex` and checks
  `MCollective::Config.instance.configured`.

The Ruby library that implements this RPC client is the `choria-mcorpc-support`
gem, which provides `MCollective::RPC::Client`. Despite the MCollective name
(historical legacy), this is the current Choria client library.

### Key Agents

- **rpcutil**: Built into every Choria node. Provides `ping` and
  `agent_inventory` (what agents are installed).
- **bolt_tasks**: A separate plugin (the `choria-mcollective_agent_bolt_tasks`
  module on the Puppet Forge), which Choria does not install by default.
  Downloads task files from an OpenVox/Puppet Server and executes them. Can
  only run tasks, not arbitrary commands.
- **shell**: A separate plugin
  ([choria-plugins/shell-agent](https://github.com/choria-plugins/shell-agent)).
  Provides synchronous (`run`) and asynchronous (`start`/`list`/`statuses`/`kill`)
  command execution. Version 1.2.1+ required for the batched `statuses` action.
- **file_transfer**: A separate plugin
  ([overlookinfra/file_transfer-agent](https://github.com/overlookinfra/file_transfer-agent)),
  a Choria external agent written in Ruby. Provides `put`, `abort`,
  `get`, `stat`, `list`, and `mkdir` for chunked transfers with
  whole-file SHA-256 verification. Version 1.1.0+ required. The agent
  design, its semantics, and its own specs live in that repository. The
  client side of the protocol, `MCollective::Util::FileTransfer`, ships in
  the same module as client files and has to be installed on the controller
  (`mcollective_agent_file_transfer` with `client => true`). The transport
  is an adapter over it.
- **openbolt_apply**: A separate plugin
  ([overlookinfra/openbolt_apply-agent](https://github.com/overlookinfra/openbolt_apply-agent)),
  a Choria external agent written in Ruby. Provides `put`, `run`, `status`,
  `output`, and `cleanup` to run the helper scripts behind apply blocks,
  `apply_prep`, and `get_resources`. Version 1.1.0+ required. It runs on the
  Ruby of the OpenVox agent. Its semantics and its own specs live in that
  repository. The controller needs no part of the module.

## File Layout

| File | Responsibility |
|------|---------------|
| `lib/bolt/transport/choria.rb` | Main transport class. Entry point for OpenBolt's executor. Batching, task routing, connectivity checks, and the single-target methods. |
| `lib/bolt/transport/choria/client.rb` | MCollective client configuration, RPC client creation, `rpc_request` pipeline, and `prepare_targets`. One-time setup, NATS/TLS overrides. |
| `lib/bolt/transport/choria/agent_discovery.rb` | Agent detection and OS discovery with per-target caching. |
| `lib/bolt/transport/choria/helpers.rb` | Shared utilities: result builders, polling, and security validators. |
| `lib/bolt/transport/choria/output_streamer.rb` | Prints the new output of the jobs of one poll when streaming is enabled. |
| `lib/bolt/transport/choria/shell.rb` | Shell agent execution: commands, scripts, shell-path tasks. Batched polling architecture. |
| `lib/bolt/transport/choria/bolt_tasks.rb` | bolt_tasks agent execution: download, async start, status polling, stdout unwrapping. |
| `lib/bolt/transport/choria/file_transfer.rb` | upload and download through the file_transfer client library: targets to identities, options, outcomes to results, and the connection and logger the library calls back into. |
| `lib/bolt/transport/choria/apply/run.rb` | Apply route: runs a helper on the targets of a batch as one job, from the uploads to the removal of the job directories. |
| `lib/bolt/transport/choria/apply/arguments.rb` | Splits the arguments of a helper into the plugin tarball and the arguments JSON of each group of targets. |
| `lib/bolt/transport/choria/apply/sender.rb` | Sends one file of a job to its targets in chunks. |
| `lib/bolt/transport/choria/apply/collector.rb` | Polls the status of a job until its runs end, then fetches their stdout and stderr in pages. |
| `lib/bolt/transport/choria/command_builders.rb` | Platform-aware command generation for POSIX and Windows (PowerShell). |
| `lib/bolt/shell/powershell.rb`, `lib/bolt/shell/powershell/snippets.rb` | The PowerShell shell of the other transports. Its class methods and snippets build the text that starts a script or a task on a Windows target. |
| `lib/bolt/config/transport/choria.rb` | Config class: option declarations, defaults, validation. |
| `lib/bolt/config/transport/options.rb` | Shared option schema definitions (Choria entries added alongside other transports). |
| `lib/mcollective/agent/shell.ddl` | Bundled shell agent DDL for client-side validation. The file_transfer DDL is not bundled, since the agent module's client files bring it with the library. |
| `lib/mcollective/agent/openbolt_apply.ddl` | Bundled openbolt_apply agent DDL for client-side validation. |

See code comments in each file for function-level detail.

## Key Abstractions

### Agent Discovery and Caching

On first contact with a target, two RPC calls discover what's available:

1. `rpcutil.agent_inventory` returns the list of installed agents with versions
2. `rpcutil.get_fact(fact: 'os.family')` returns the OS family for platform dispatch

Results are cached in `@agent_cache`, a `Concurrent::Map` keyed by Choria
identity. Each entry stores `{ agents: [...], os: 'redhat'|'windows'|... }`.
The cache lives for the transport instance's lifetime. Non-responding targets
are not cached (intentional, to allow retry on transient failures).

Each operation sends `rpcutil.agent_inventory` again to every target that is
not known to have the agent it needs, so an agent that a plan installs counts
from the next operation on. The new agent list is merged into the target's
entry, which keeps the platform, and a target that was asked again and did
not answer reports the failed discovery.

Agent versions are checked against `AGENT_MIN_VERSIONS` (e.g., shell >= 1.2.1).
Agents below the minimum are excluded from the cache and logged as warnings.

### RPC Request Pipeline

All RPC calls flow through `rpc_request` in `client.rb`. This method:

1. Creates an `MCollective::RPC::Client` via `create_rpc_client`
2. Yields it to the caller's block
3. Splits results into successes and failures via `index_results_by_sender`
4. Handles error classification (see deep dive below)

The method is serialized by `@rpc_mutex` (see Threading Model).

### Batching Model

`batches(targets)` groups targets by their Choria collective and by the
values of their other options. A batch method reads the options of a batch
from its first target, and every target of the batch has the same values.
The grouping leaves out `host`, which is read for each target, and the
options that configure the client once for the process: `brokers`,
`config-file`, `mcollective-certname`, `ssl-ca`, `ssl-cert`, and `ssl-key`.
A target without a host, or with options that fail validation, gets a batch
of its own, so its error fails only that target. Each group runs in its own
OpenBolt batch thread with a single RPC client scope.

The `prepare_targets` helper combines the common setup pattern used by every
batch method:

1. `configure_client(target)` for one-time MCollective setup
2. `discover_agents(targets)` for agent detection
3. Partition targets into capable and incapable based on agent availability
4. Emit error results for incapable targets immediately
5. Return `[capable_targets, error_results]`

**Same-path trick for tmpdir:** The targets of a batch that run the same
script or task implementation on one platform get the same tmpdir path
(e.g., `/tmp/bolt-choria-abc`). Since they are different machines, this
is fine, and it means every infrastructure command (mkdir, chmod, upload) can
be batched with identical arguments.

On a POSIX node the directory that the `tmpdir` option names has to exist.
The tmpdir is created with `mkdir -m 700`, without `-p`, so a node without
that directory fails with `Could not make tmpdir`, like it does with the SSH
transport.

A `tmpdir` option that is missing or not an absolute path fails each target
of a script or a shell-path task before the first shell agent call. A
recursive removal is built only for a tmpdir that the transport built, which
is the tmpdir base joined with one generated `bolt-choria-` name
(`transport_tmpdir?`), and a job directory removal only for handles that are
UUIDs. Both builders raise for anything else, and `join_path` raises for a
nil or empty part.

A preparation command that exits non-zero on a node is reported as the file
error the other transports report for that step. It has kind
`puppetlabs.tasks/task_file_error` and a message that starts with `Could not`,
for example `Could not make file '/tmp/bolt-choria-abc/script.sh' executable`.

A shell agent job that exits with 126 on a POSIX node, which usually means a
tmpdir mounted `noexec`, gets the noexec hint in its stderr, like it does
with the SSH transport.

## Threading Model

OpenBolt runs batches in parallel threads sharing the same transport instance. The
transport handles this with:

- **`@config_mutex`**: Protects `configure_client` from concurrent access.
  Uses double-checked locking: the `@client_configured` flag is checked before
  and inside the lock for fast-path efficiency.

- **`@rpc_mutex`**: Serializes all RPC calls. This is necessary because
  MCollective's NATS connector is a PluginManager singleton with a single
  receive queue, and `MCollective::Client` uses a non-atomic
  `@@request_sequence` class variable for reply-to NATS subjects. Concurrent
  RPC calls cause response misrouting: threads can get duplicate sequence
  numbers (reply subject collision) and pop each other's messages from the
  shared queue (message loss). Two concurrent clients are enough to break
  it. The mutex ensures only one RPC call is in flight at a
  time while allowing non-RPC work (file I/O, result processing, cache
  lookups) to run in parallel across batch threads.

- **`@agent_cache`**: A `Concurrent::Map` (thread-safe without GIL
  dependency). Multiple batch threads write to it concurrently when targets
  span multiple batches (see Batching Model).

- **Per-target collective read**: `create_rpc_client` reads the collective
  from target options, not from shared transport state.

## Data Flow

### run_command on N targets

```
batch_command(N targets, "hostname")
  prepare_targets(targets)             # configure_client + 2 RPC calls: agent_inventory + get_fact
  shell_start(capable, cmd)            # 1 RPC call: shell.start -> N handles
  wait_for_shell_results(pending, 60s)
    [loop every 1 second]:
      shell_list(remaining)            # 1 RPC call: shell.list -> which are done?
      shell_statuses(completed)        # 1 RPC call per 200 targets: shell.statuses -> output
    kill_timed_out_processes(...)       # sequential shell.kill calls (only on timeout)
    remove_job_dirs(finished)          # 1 RPC call per 40 targets: shell.run
```

Best-case total: 2 discovery + 1 start + 1 list + 1 statuses + 1 job directory
removal = **6 RPC calls**.

With streaming enabled, the poll rounds of a command, a script, or a task
through the shell agent differ (see [Streaming](#streaming)).

### run_task via bolt_tasks on N targets

```
batch_task(N targets, task, args)
  prepare_targets(targets)              # configure_client + 2 RPC calls
  run_task_via_bolt_tasks(capable, ...)
    bolt_tasks.download(file_specs)     # 1 RPC call (nodes download from OpenVox/Puppet Server)
    bolt_tasks.run_no_wait(task, args)  # 1 RPC call -> 1 shared task_id
    poll_task_status(targets, task_id)
      [loop every 1 second]:
        bolt_tasks.task_status(id)      # 1 RPC call per round
```

Best-case total: 2 discovery + 1 download + 1 run + 1 status = **5 RPC calls**.
The bolt_tasks path is inherently batched because task_status uses a shared task_id.

### run_task via shell on N targets

```
batch_task(N targets, task, args)
  prepare_targets(targets)              # configure_client + 2 RPC calls
  run_task_via_shell(capable, ...)
    shell_run: mkdir                     # 1 RPC call
    upload_file_content: task            # 1 RPC call per chunk of each file
    shell_run: chmod                     # 1 RPC call
    upload_file_content: run file        # 1 RPC call per chunk
    shell_start(capable, run file)       # 1 RPC call
    wait_for_shell_results(pending, 300s)
      [loop every 1 second]:
        shell_list                       # 1 RPC call per round
        shell_statuses                   # 1 RPC call per 200 targets per round with completions
      remove_job_dirs                    # 1 RPC call per 40 targets
    cleanup_tmpdir                      # 1 RPC call
```

Best-case total (single file task): 2 discovery + 1 mkdir + 1 upload + 1 chmod
\+ 1 run file + 1 start + 1 list + 1 statuses + 1 job directory removal + 1
cleanup = **11 RPC calls**. A Windows target needs no chmod.

The task's command, with its arguments, goes to the nodes in a run file (see
Run files), so `shell.start` gets only a command that runs that file. Task
files and the run file go up in chunks that each fit the shell agent's 10,240
character command limit. The shell path does not use the file_transfer agent,
so each agent works on its own wherever a deployment allows only one of them.

### upload on N targets

```
batch_upload(N targets, source, destination)
  prepare_targets(targets)              # configure_client + 2 RPC calls
  Client#upload(source, destination, identities)   # the client library from here on
    file_transfer.stat(destination)     # 1 RPC call: directory or not
    [per chunk of message-data-size, 512 KiB by default]:
      file_transfer.put(destination, token, ...)   # 1 RPC call per landing path in batches of upload-batch-size, N copies published
    file_transfer.put(... final, sha256, mode)     # verify and rename into place
    file_transfer.abort(destination, token)        # 1 RPC call, only to the targets that did not finish
  one Bolt::Result per target from the outcome per identity
```

Every chunk is one RPC call whatever the target count, but the client
publishes one copy per target, so the controller's connection carries N
times the chunk. The call goes out to `upload-batch-size` targets at a
time through MCollective's batched requests, each batch with its own
publish and reply windows, so `file-transfer-timeout` has to cover one
batch on the wire rather than the whole fleet. Every request carries that
wait as its TTL, since a target drops a request older than its TTL and the
copies at the end of a batch arrive last. A directory adds one `mkdir` per
directory and the loop above per file. A link to a file is sent as the
file it points at, and a link to a directory is skipped with a warning, so
the walk cannot loop. The agent writes each file under a temporary name
beside its destination, so the `tmpdir` option has no effect on an upload.
A `tmpdir` that differs from the default gets the `choria_upload_tmpdir`
warning.

### download on N targets

```
batch_download(N targets, source, destination)
  prepare_targets(targets)              # configure_client + 2 RPC calls
  Client#download(source, directory per identity)   # the client library from here on
    file_transfer.stat(source, checksum)  # 1 RPC call: size and digest per target
    [per round of targets bounded by the broker's backlog, per offset of message-data-size]:
      file_transfer.get(source, offset, max_bytes)   # 1 RPC call, replies written when it returns
    verify digests, apply the reported modes, rename the copies into place
  one Bolt::Result per target from the outcome per identity
```

Each reply is written to a temporary file beside its destination under
`<destination>/<target>/`, which is renamed into place only after the
digest matches and gets the permission bits the target reported with the
owner's bits added under the umask, as net-scp gives a downloaded file,
and without the setuid, setgid and sticky bits. A copy that fails is
removed, and a directory already standing at the destination is a
per-target error rather than somewhere to hide the file. A directory
source is listed recursively first, then fetched file
by file from the targets that have it, each directory made with the
permission bits the target listed under the umask, special bits stripped.

What the node says about a download is checked before it is used. A reply
larger than the round asked for fails that target, a reply reaching past the
size the node reported for the file is cut at that size, and a reply from a
target whose size the rounds already covered is passed over.
A listed entry path becomes part of a local path only after every
component of it is checked to be one plain name in a valid encoding, so
it stays inside that target's download directory. A listing without the
size, digest and mode the download needs, or with a file the node could
not read for its digest, fails that target before anything is written for
it, and an entry that is neither a regular file nor a directory, a linked
directory included, is skipped with a warning. A directory is listed in
download batches of targets, each answering its whole tree under
`message-data-size`, and a target whose tree lists larger fails with the
agent's message. A reply that is not the shape the DDL promises fails
that one target and not the batch, except one the gem itself cannot
convert, with null or a string for data, which fails the whole call as
any exception in it does.

### apply on N targets

OpenBolt hands an apply block, `apply_prep`, and `get_resources` to the
transport as tasks whose file is a helper script in its own `libexec`. These
tasks take the apply route whatever `task-agent` says (`apply_helper?`). A
task of the same name from a module is an ordinary task.

```
batch_task_with(N targets, helper task, arguments per target)
  Apply::Run#run(targets, ...)
    prepare_targets(targets, 'openbolt_apply')  # configure_client + 2 RPC calls
    Sender#put(targets, job, 'helper')          # 1 RPC call per chunk of message-data-size
    Sender#put(targets, job, 'plugins')         # 1 RPC call per chunk
    Sender#put(group, job, 'arguments')         # 1 RPC call per chunk for each group of targets with the same arguments
    openbolt_apply.run(job, timeout)            # 1 RPC call
    Collector#collect(targets, job, 3600s)
      [loop every 1 second]:
        openbolt_apply.status(job)              # 1 RPC call per round
      [per 48 targets, for stdout and stderr, per page of message-data-size]:
        openbolt_apply.output(job, stream, offset, max_bytes)   # 1 RPC call
    openbolt_apply.cleanup(job)                 # 1 RPC call
```

Best-case total for `apply_prep` and `get_resources` on up to 48 targets: 2
discovery + 3 files + 1 run + 1 status + 1 output + 1 cleanup = **9 RPC
calls**. An apply block has a catalog for each target, so it sends N arguments
files and needs **8 + N RPC calls**.

All targets of a batch share one job ID, 16 hex characters that name the job
directory on each node. The directory is under
`/opt/puppetlabs/mcollective/openbolt_apply-jobs` or
`C:\ProgramData\PuppetLabs\choria\openbolt_apply-jobs`. `Arguments` takes the
plugin tarball out of the task arguments, so that all targets get it in the
same calls and as raw bytes. A chunk goes to `upload-batch-size` targets at a
time and waits `file-transfer-timeout` for their replies, like a chunk of an
upload. The agent checks the SHA-256 digest of a file with its last chunk. A
target that fails a chunk drops out of the job.

`run` starts a supervisor on the node and returns. The supervisor runs the
helper with the arguments on stdin. It removes the arguments and the plugins
when the run ends, so the catalog does not stay on the node.

The transport removes the job directory of each target whose `cleanup` option
is on. It also removes the directory of a run that timed out, whatever the
option says, since the `cleanup` action stops a helper that still runs. When
no reply shows that a run has ended, the directory stays and OpenBolt logs a
warning that names it.

A `tmpdir` option that differs from its default goes to the node as the
`tmpdir` input of `run`. The agent sets the temporary directory variables of
the helper's environment to it, so the helper and the commands that it runs
keep their temporary files there. The directory has to exist on the node. On a
node where it does not exist, the `run` request fails. The default sends no
`tmpdir`. A `tmpdir` that is missing or not an absolute path fails each target
before the first `put`, like it fails a script.

An `interpreters` entry for `.rb` files has no effect on the route and gets the
`choria_apply_options` warning. The agent runs the helper with the Ruby of the
OpenVox agent.

## Platform Support

OS is detected during agent discovery via the `os.family` fact.
`command_builders.rb` contains all platform-aware logic:

- **POSIX**: `/usr/bin/env` for env vars, `Shellwords.shellescape` for
  escaping, `printf '%s'` for stdin piping, `base64 -d` for file uploads,
  `mkdir -m 700` for temp dirs
- **Windows**: the PowerShell shell's text for commands, scripts, and tasks
  (see PowerShell text on Windows), PowerShell `$env:` for env vars,
  `[Convert]::FromBase64String` for uploads, `New-Item` for temp dirs with an
  ACL that leaves them open only to the agent's account and the
  Administrators group, `powershell.exe -EncodedCommand` for every command
  that the shell agent gets, with progress records turned off, since Windows
  PowerShell would write them to stderr as CLIXML

`select_implementation` in `choria.rb` picks `.ps1` task files for Windows
targets and `.sh` for POSIX, supporting mixed-platform batches.

The apply route sends the same requests to every platform. The openbolt_apply
agent contains the platform logic for running a helper.

Inside a batch, the shell path builds commands, scripts, and tasks for each
platform (POSIX or Windows). Every platform is built, and its files are
staged, before the first start. `start_and_poll` then starts the jobs of all
platforms and polls them in one loop. A platform that started before the
next one was built or staged would run with nobody polling it if that step
raised.

### PowerShell text on Windows

On the shell path, a Windows target gets the PowerShell text that the
PowerShell shell of the other transports builds for the same command, script,
or task. A shell object needs a connection, which the transport does not have,
so `command_builders.rb` calls the class methods of `Bolt::Shell::Powershell`
and its `Snippets` module:

| What runs | Text |
|-----------|------|
| A command | The command with `Snippets.exit_on_failure`, which exits with the exit code of a failing native program |
| A `.ps1` script | `Snippets.run_script`, which reports the execution policy that stops a script |
| A `.ps1` script with `pwsh_params`, or a `.ps1` task with the `powershell` input method | `Snippets.ps_task`, which passes named parameters, with Sensitive values unwrapped |
| A `.ps1` task with the `environment` input method | `Snippets.try_catch` |
| Any other script or task, and a `.ps1` task that reads stdin | `execute_process`, which starts a process of its own, pipes stdin to it in the console's output encoding, with no byte order mark from a UTF-8 console, and exits with its exit code |

The process of a file is its entry of the `interpreters` option or the program
for its extension (`process_from_extension`): `ruby.exe -S` for `.rb`,
`puppet.bat apply` for `.pp`, `powershell.exe` for `.ps1`, and `cmd.exe /c`
for the rest. A script uses the entry only with `script_interpreter`.

`Snippets.shell_init` runs before every task and before a script with
`pwsh_params`. It adds the directories of the OpenVox agent to `PATH` and
`RUBYLIB` and defines the functions that parse the parameters. A task also
gets its tmpdir in `PSModulePath`, so that it finds the PowerShell modules
among its files.

The `powershell.exe` call of the transport has no `-ExecutionPolicy` argument.
The execution policy of the machine decides whether a `.ps1` file runs, like
with the WinRM transport. A `.ps1` task that reads stdin is the exception,
since `process_from_extension` starts it with `-ExecutionPolicy Bypass`.

The transport keeps its own text for env vars, whose names it validates, for
run files (see Run files), and for the tmpdir and its removal.

### File extensions on Windows

A Windows target runs `.ps1`, `.rb`, and `.pp` files and the types that the
`extensions` or `interpreters` option adds. The controller checks a script and
the executable of a task before any upload, on the shell path and on the
bolt_tasks route, with the PowerShell shell's `validate_extensions`. When the
check fails, the Windows targets of the batch get the error that the other
transports give, with kind `puppetlabs.tasks/task_file_error` and issue code
`FILETYPE_ERROR`, and the POSIX targets of the batch run the file.

## Key Function Deep Dives

### bolt_tasks stdout encoding chain (`unwrap_bolt_tasks_stdout`)

The bolt_tasks agent has a multi-layer encoding chain that requires careful
unwrapping:

1. **Task runs**, produces raw stdout
2. **`create_task_stdout`** (in `tasks_support.rb`) wraps it:
   - If valid JSON hash: returns the hash object
   - If valid JSON but not hash: wraps in `{"_output": raw_string}`
   - If not valid JSON: wraps in `{"_output": raw_string}`
   - If the exit code is not 0 and the hash has no `_error`: adds one of kind
     `choria.tasks/task-error`
   - If wrapper error: returns `{"_error": {...}}.to_json` (a JSON **string**)
3. **`reply_task_status`** calls `.to_json` on that result:
   - Normal case: hash.to_json = proper JSON string
   - Wrapper error case: string.to_json = **double-encoded** JSON string
4. **OpenBolt receives** `result[:data][:stdout]` as a JSON string

The `unwrap_bolt_tasks_stdout` method handles this:
- Parses the outer JSON layer
- If that gives a string (double-encoding from the wrapper error case), returns
  the inner JSON string
- If that gives a hash with the agent's `choria.tasks/task-error`, takes the
  error out and returns what the task printed: the `_output` text when nothing
  else is left, the rest of the hash as JSON otherwise
- Returns any other stdout as-is. That covers stdout that is not JSON and a
  task that prints its own `_error`, since the agent adds its error only when
  the task has none
- `Bolt::Result.for_task` then does its own JSON parsing and builds the task
  error for a non-zero exit code, the way it does for the other transports

### wait_for_shell_results / shell_list / shell_statuses

The shell polling loop is the heart of asynchronous command execution:

**`wait_for_shell_results`** is the outer loop. It:
1. Sleeps `POLL_INTERVAL_SECONDS` (1 second)
2. Calls `shell_list` for one round of polling
3. Calls `shell_statuses` for any targets that completed this round
4. Tracks consecutive RPC failures (3 in a row = fail all remaining targets)
5. On timeout, calls `kill_timed_out_processes` to clean up remote processes
6. Calls `remove_job_dirs` for the jobs that finished (see Job directories)

**`shell_list`** does a single round:
1. Sends one batched `shell.list` RPC call to all remaining targets
2. For each target, matches its handle against the returned job list
3. Returns `[finished, failed, rpc_failed]`, where finished contains the
   targets whose process ended (status in `SHELL_DONE_STATUSES`: `stopped` or
   `failed`) and failed contains an error hash for each target whose poll failed

**`shell_statuses`** retrieves results for completed targets:
1. Sends one batched `shell.statuses` RPC call per `SHELL_STATUSES_BATCH_SIZE`
   (200) completed targets, with their handles. Every target answers for each
   handle of its call, so smaller calls keep each reply small.
2. Returns `{ target => output_hash }` with stdout, stderr, exitcode

**`shell_stream_round`** can take the place of both in a round with streaming
enabled (see [Streaming](#streaming)).

The result of a command or script gets `merged_output` as stdout followed by
stderr, since the agent returns the two separately.

Output is fetched immediately when targets complete, not deferred to after the
loop. This means completed targets have their results retrieved promptly.

### Streaming

With the `stream` option or the `--stream` flag, the transport prints the output
of a job to the console, each line with its target and stream. `OutputStreamer`
does this for every route, through the functions of `Bolt::Logger` that the Bash
and PowerShell shells call. Each poll has its own streamer. A reply contains all
the output of a job so far, so the streamer keeps the text that it has printed
of each stream of each target and prints only what is new.

When a route prints depends on what the replies of its poll contain:

| Route | While a job runs | When the job has ended |
|-------|------------------|------------------------|
| Shell agent, up to 48 running jobs | The new lines of each round | The rest |
| Shell agent, more than 48 running jobs, or after live output stopped | Nothing | What is not printed yet |
| bolt_tasks agent | The new lines of each round | The rest, or a JSON object |
| openbolt_apply agent | Nothing | All output, once every run of the batch has ended |

- **Complete lines:** A round cuts the output at any point, so an unfinished
  last line is printed when a later round completes it, when the job ends, when
  the job times out, or when the poll fails for its target before the job has
  ended. The Bash shell prints what the pipe delivers and can split a line.
- **More than 48 running jobs:** A poll that starts with more jobs logs the
  `choria_stream_live_limit` warning.
- **Order:** In each round, the stdout of a target comes before its stderr,
  since the agents return the two separately.
- **Only the job:** The transport's own commands, such as the ones that stage a
  script, print nothing.
- **JSON objects of the bolt_tasks agent:** The agent returns text as
  `{"_output": text}`, and a JSON object as that object once it is complete. So
  stdout that starts with `{` is printed once, when the task has completed.

**Calls:** Streaming adds no call to a round. While at most 48 jobs of the poll
run, `shell_stream_round` makes 1 `shell.statuses` call in place of the
`shell.list` call. The reply of a finished job contains its output, so no other
call fetches it. While more jobs run, the rounds are the ones without streaming.
The calls of the bolt_tasks and openbolt_apply routes are the same with and
without streaming.

**Load on the broker:** Every node answers a `shell.statuses` call with the
whole output of its job so far, and with an entry for each handle in the call.
2 limits bound the load of these replies:

- A stream round asks at most 48 nodes (`LARGE_REPLY_BATCH_SIZE`). A reply is at
  most 1 MiB, and 48 of them stay within 3/4 of the 64 MiB that the broker
  buffers for the client's connection. Past that, the broker stalls the senders.
  The openbolt_apply route fetches output from as many nodes at a time.
- Live output stops when the stdout and stderr in the replies of 1 round add up
  to more than 4 MiB (`STREAM_ROUND_MAX_BYTES`), since each round fetches all
  of it again.

**Results:** Streaming must never cause a failure, so a stream round fails no
target. Live output also stops when the request of a round fails, and when a
target does not answer it with its output. A reply does not arrive when the
output makes it larger than the broker's 1 MiB limit, and the shell agent
answers with an error while the output ends inside a multibyte character.

When live output stops, the transport logs 1 warning with the reason. The poll
goes on with `shell.list`, so a target fails only when that call fails for it as
well. The rest of the output is printed as each job ends, from the call that
fetches it for the result.

The [last round](#last-poll-round) always uses `shell.list`, since no round
follows that could take over from it. No call fetches the output of a job that
times out, so what the job printed after the last stream round is not shown.

### rpc_request

The central RPC helper through which every MCollective call flows. Key
behaviors:

**Serialization**: Acquires `@rpc_mutex` before any RPC call. See Threading
Model for why this is necessary.

**Error classification**: Splits results into three categories:
- **Success** (statuscode 0, or 1 when the caller passes `accept_aborted:
  true`): The agent responded. The `bolt_tasks` calls accept statuscode 1,
  which that agent answers for a task that ran and failed. So do the ping
  behind `batch_connected?` and the `put` and `output` calls of the apply
  route. The status message of such a reply is returned under `:aborted`.
- **Agent error** (statuscode >= 2, or 1 for every other call): The action
  did not run or failed, as when an action policy denies the caller. Returned
  as failures with `bolt/choria-rpc-error`.
- **No response**: Target did not reply. Returned as failures with
  `bolt/choria-no-response`.

**Absorption of StandardError**: If the RPC call raises a `StandardError`
(but not a `Bolt::Error`, which is re-raised), the error is absorbed and all
targets are returned as failures with `bolt/choria-rpc-failed`. This prevents
a single NATS hiccup from crashing the entire batch.

### prepare_targets

The common setup pattern used by every batch method. Combines four steps into
one call:

1. `configure_client(target)` for one-time MCollective setup
2. `discover_agents` for the targets that are not known to have the agent
   (see Agent Discovery and Caching)
3. Partition targets by agent availability using `has_agent?`
4. Emit error results (via callback) for targets missing the required agent
   and the discovery error for each target discovery failed for

Returns `[capable_targets, error_results]`. The caller proceeds with only
capable targets while error results are already emitted to the user.

### Run-as

The run-as user of an operation is the call's `run_as` option, which a
plan's `_run_as` sets, and otherwise the `run-as` option, which the
`--run-as` flag and the transport config set (`run_as_user`). This is the
order the Bash shell of the other transports uses. Every target of a batch
has the same `run-as` (see Batching Model). `root` counts as no user, since
the Choria server runs as root, and a Windows target ignores the user, like
the PowerShell shell that the other transports use for Windows.

The transport takes `run-as-command` and `sudo-executable` but no
`sudo-password`, since sudo asks root for no password. The `--sudo-password`
and `--sudo-password-prompt` flags get the `choria_sudo_password` warning
under the same conditions as `--concurrency` (see OpenBolt concurrency vs.
Choria concurrency). Each route handles the user in its own way:

- The shell path runs the job through sudo (see Run-as on the shell path).
- The bolt_tasks route passes the user to the bolt_tasks agent (see
  bolt_tasks route limits).
- An upload or a download passes the user to the file_transfer agent (see
  The file_transfer client library).
- An apply block, `apply_prep`, and `get_resources` run as root and get the
  `choria_apply_run_as` warning.

### run_task_via_shell input_method handling

The shell path for task execution must handle four input methods:

- **`environment`**: Arguments become `PT_`-prefixed environment variables
  (via `envify_params`). Injected with `/usr/bin/env` on POSIX, `$env:` on
  Windows. Non-string values are JSON-serialized.
- **`stdin`**: Arguments are JSON-serialized and piped via `printf '%s'` on
  POSIX, PowerShell here-strings on Windows. On Windows the task runs in a
  process of its own, a `.ps1` file in a new `powershell.exe`, since a script
  cannot read stdin inside the PowerShell that runs it.
- **`both`**: Both mechanisms are used simultaneously.
- **`powershell`**: A `.ps1` task on Windows gets the arguments as named
  parameters, through the same snippets the WinRM transport uses
  (`Bolt::Shell::Powershell::Snippets`): base64 JSON that is splatted onto
  the parameters the script declares. Any other task runs without
  arguments, as it does with the SSH and WinRM transports.

A task without an `input_method` gets `both`, except a `.ps1` file on a
Windows target, which gets `powershell`, like it does with the WinRM
transport. `select_implementation` in `choria.rb` sets it for the shell path
and the bolt_tasks path.

**Why `printf '%s'` instead of `echo`**: `echo` interprets backslash escape
sequences on some platforms (e.g., `\n` becomes a newline). `printf '%s'`
passes the string through literally. This matters when task arguments contain
backslashes.

### The file_transfer client library

`MCollective::Util::FileTransfer` holds the whole transfer protocol: a
chunk of 512 KiB by default, half the Choria broker's 1 MiB limit, which
has no setting, a publish guard that refuses a request over that limit
before it leaves the controller, the
temporary file beside each destination, the chunk loops, download rounds,
directory walks, and the checks
on what a node says. Its README and the design document in the agent
repository describe it. The transport gives it three things and gets
outcomes back:

- **The client options and the RPC mutex**: the options this transport
  gives its own clients (`client_options`: verbose off, the broker
  timeout, the collective) and the transport's RPC mutex, from which the
  library builds its own connection, so a chunk call takes the same lock
  as every other RPC call in the process, one call at a time. The library
  builds its RPC clients itself, pins `threaded` to false, since the
  threaded publisher never joins its thread and an exception raised in it
  would never reach the caller, and finds the connector's wrapper on its
  own to prepend its publish guard.
- **A logger**: the transport's own, so the library's debug and warn
  lines land in OpenBolt's log.
- **Options** from the batch's first target (`file-transfer-timeout`,
  `message-data-size`, `upload-batch-size`), each with the transport's
  default when unset.

An outcome per identity becomes a `Bolt::Result` per target, with the
library's failure kinds mapped onto the transport's error kinds
(`FILE_TRANSFER_ERROR_KINDS`), so a chunk the broker's limit refuses is
`bolt/choria-payload-too-large` and a digest that differs is
`bolt/choria-checksum-mismatch`. A kind a later library adds is reported
as `bolt/choria-file-transfer-failed`, so a library update never breaks
the mapping. Two targets behind one identity get the same outcome of one
upload, and a download gives both the last one's directory, since the
library takes one directory per identity.

The library is required at run time from the Choria libdir, which loading
the client config put on the load path. When it is missing, every capable
target of the call gets a `bolt/choria-file-transfer-library` result naming
the module to apply.

A transfer with a run-as user passes it to the library as `run_as:`, and the
agent does its file system work on the node as that user. The Windows
targets of the batch get a transfer of their own without the user, since the
agent refuses `run_as` there. A library that does not take `run_as:` is
older than 1.1.0. It fails every transfer with
`bolt/choria-file-transfer-library`, also one without a user, since it sends
some paths that the agent refuses, such as a path with a trailing separator.
`run-as-command` and `sudo-executable` have no effect on a transfer, and a
transfer with a user gets the `choria_transfer_run_as_options` warning when
one of them is set.

## Architectural Decisions

### Async execution to avoid DDL timeouts

The transport starts tasks, commands, scripts, and applies asynchronously
(`bolt_tasks.run_no_wait`, `shell.start`, `openbolt_apply.run`) instead of
with synchronous calls. The bolt_tasks DDL has a hardcoded 60-second timeout
on `run_and_wait`. The shell agent's `run` action has a 180-second DDL
timeout, and the openbolt_apply DDL has a 120-second one. Starting
asynchronously and polling avoids these limits entirely.

Synchronous `shell.run` is used for infrastructure operations (mkdir, chmod,
upload) that complete in sub-second times, where the DDL timeout is not a
concern.

### Fixed poll interval

Polling uses a fixed 1-second interval (`POLL_INTERVAL_SECONDS`). Exponential backoff
would add complexity without clear benefit. Without streaming, each shell poll
round makes 1 `shell.list` call, plus 1 `shell.statuses` call per 200 targets
that finished in that round. One second provides reasonable responsiveness
without excessive polling.

### Deterministic agent selection

Agent selection for `run_task` is explicit via the `task-agent` config
option (default `bolt_tasks`). There is no automatic fallback between agents.
If the selected agent is not available on a target, that target gets a clear
error. This is simpler and more predictable than a try-and-fallback approach.
`task-agent` has no effect on the apply route (see apply on N targets).

### bolt_tasks route limits

The bolt_tasks agent decides how to start a task and keeps its files in its
own spool directory. Before the download, the route fails each target whose
task the agent cannot run as asked, with kind `bolt/choria-unsupported-task`
and the hint to use the shell agent:

- The `interpreters` option has an entry for the task's file type. A `.ps1`
  task on a Windows target that does not read its arguments from stdin is
  exempt, since it starts without the entry on the shell path and over WinRM
  as well.
- The file list or the arguments are longer as JSON than the agent's DDL
  accepts. `ddl_input_limit` reads the limit, and a limit of 0 means none.
- The target is a POSIX target, and the run-as user is longer than the
  agent's DDL accepts. `ddl_input_limit` reads this limit as well.
- The task takes its input from the environment only and gets a parameter
  that the agent would not pass as JSON, such as a non-empty hash.

With the `both` and `environment` input methods, the agent sets each `PT_`
variable from the value's `to_s`, where the shell path and the other
transports set JSON for a value that is not a string. A `both` task also
gets its input as JSON on stdin, so the route refuses only an
environment-only task, and an undefined value reaches that task as an empty
string. A `tmpdir` or `cleanup` that differs from its default gets the
`choria_bolt_tasks_options` warning. An RPC error of the download or the
start gets a sentence about the task on the OpenVox server and the hint to
use the shell agent.

The agent's `run_no_wait` action takes no environment for the task, so on
Windows a task on this route misses 2 things that the shell path sets:

- `PSModulePath` does not contain the directory with the task's files.
- `RUBYLIB` is not set, and `PATH` gets only the `puppet\bin` directory of the
  OpenVox agent, which the bolt_tasks agent adds itself.

The bolt_tasks agent starts every `.ps1` task with `-ExecutionPolicy Bypass`.
On the shell path, a `.ps1` task runs under the execution policy of the
machine, unless it reads stdin (see PowerShell text on Windows).

The route passes the run-as user to the agent's `run_no_wait` action as
`run_as`, and the agent switches to the user itself. A Windows target gets
a start request of its own without the user. `run-as-command` and
`sudo-executable` have no effect on the route, and a task with a user and a
POSIX target gets the `choria_bolt_tasks_run_as_options` warning when one of
them is set. The bolt_tasks agent of choria-mcorpc-support 2.28.0 does not
start a task for a run-as user that cannot enter its spool directory. The
agent creates that directory for root and root's group only, and it opens
the task's output files there after it has switched to the user. The start
request then gets no reply, and each of its targets fails with kind
`bolt/choria-no-response` after `rpc-timeout`. With `task-agent: shell`, the
task runs as the user.

### Batched shell polling

Shell polling uses `shell.list` + `shell.statuses` instead of per-handle
`shell.status` calls. This reduces RPC overhead from O(N) per round to O(1)
per target node, making it feasible at scale. Version 1.2.1 of the shell
agent is required because it is the first version with `shell.statuses`.

### Kill on timeout

When `wait_for_shell_results` times out, it kills background processes via
`shell.kill` to prevent orphans on target nodes. The kill is a TERM to 1
process, which does not always reach a command behind a shell or sudo, so
the timeout error says that the command may still be running. This does NOT
apply to bolt_tasks (which has no kill mechanism). A bolt_tasks task that
times out may still be running on the node, and its
`bolt/choria-task-timeout` error says so.

The `kill` action of shell agent 1.2.1 has no effect on a Windows node, since
Ruby on Windows cannot send TERM to another process. So a job that runs past
its timeout keeps running there. The transport sends the same request to every
platform.

On the apply route, the node stops the run itself. The supervisor of the
openbolt_apply agent ends the helper after `apply-timeout`, with TERM and 5
seconds later with KILL, or with `taskkill` on Windows. The target fails with
`bolt/choria-apply-timeout`. On a POSIX node, commands that OpenVox started
can keep running, because each runs in a session of its own. On Windows,
`taskkill` ends them with the helper.

### Job directories

The shell agent's `start` action keeps a directory per job, with the command
and its output, under `/var/run/mcollective-shell` or
`C:/ProgramData/mcollective-shell`, and `shell.list` returns every one of
them. Only its `run` action removes its own directory. So once
`wait_for_shell_results` has the output of the jobs that finished,
`remove_job_dirs` deletes their directories through `shell.run`, on each
target whose `cleanup` option is on. One call contains the handles of up to
40 targets, each checked to be a UUID, and every target deletes only the one
it has. A job that timed out, or whose node stopped answering, keeps its
directory, since its process may still be running. Directories from earlier
OpenBolt versions, from runs with `cleanup` off and from other clients stay
until someone removes them on the node. A node whose
`plugin.shell.state_path` points elsewhere keeps its directories, since the
client cannot read that setting.

### Run files

A script or task command contains the script arguments, the env var values
and the task parameters, Sensitive ones included. The shell agent keeps every
`shell.start` command on disk in its job directory and returns it in
`shell.list` replies. So the shell path writes the command to `bolt_run.sh`,
or `bolt_run.ps1` on Windows, in the tmpdir through `shell.run`, and starts
only a command that runs that file. `shell.run` writes each upload command to
a job directory too, but it removes that directory when the command finishes.
The run file removes itself as soon as it starts. It stays in the tmpdir only
when its job never starts and `cleanup` is false.

On POSIX the run file's first line is `rm -f -- "$0"`, and `sh` keeps reading
the open file. A single command then replaces `sh` through `exec`, so
`shell.kill` reaches it. A task that takes its input from stdin stays a
pipeline under `sh`, since `exec` would run `printf` as its own process with
the task input in its arguments. For such a task `shell.kill` stops only `sh`.
On Windows the start command reads the file into memory and removes it before
it runs the content as a script block. A script block would hide a failing
last command from `powershell.exe`, so the content ends with the line of
`Snippets.exit_on_failure`, which exits with the exit code of the failing
script or program, or with 1 when there is none. A script or task that runs in
a process of its own exits with that process's exit code before this line.
`run_command` uploads nothing, so its command and env vars still go through
`shell.start`.

### Run-as on the shell path

On a POSIX target with a run-as user, the shell path puts the Bash shell's
sudo words, `sudo -S -H -u USER -p PROMPT` with `sudo-executable` in place
of `sudo`, or `run-as-command` followed by the user, in front of what the
agent starts (`prepend_run_as`). A command runs in `sh -c` behind them, so
every command of the line runs as the user. A script or task is staged as
root, `chown -R` then gives the user the tmpdir, and the run file starts
through sudo. Unlike with the Bash shell over SSH, the tmpdir keeps its
group, the command gets no `cd` to the user's home, and cleanup runs as
root. Nothing answers a password prompt, since sudo asks root for no
password.

### Consecutive failure tracking

All polling loops (`wait_for_shell_results`, `poll_task_status`, and
`Collector#collect`) track consecutive RPC failures. Three failures in a row
triggers a fail-all for remaining targets with `bolt/choria-poll-failed`. This
prevents infinite retry loops when the NATS broker goes down mid-operation. A
failed [stream round](#streaming) does not count, since `shell.list` takes over
from it.

An apply can run for an hour, so the apply route fails a single target only
after 3 rounds in a row without a usable reply. The other 2 loops fail a
target at its first error.

### Last poll round

The last round of a poll begins after the timeout. A round waits all of
`rpc-timeout` for a node that does not answer. If the poll ended with a round
that began before the timeout, a job that finished during that wait would count
as timed out.

## Scalability

The transport is built to run across thousands of nodes, potentially split
across a handful of collectives.

### Batch-only architecture

All operations use batch methods. The single-target methods, `run_command`,
`run_script`, `run_task`, `upload`, `download` and `connected?`, run their
batch counterparts with a batch of 1. This ensures the same code path handles
1 target and 10,000 targets. The remote transport calls `run_task` for its
run-on target. The single-target methods differ from a batch in 3 ways:

- `run_task` raises `Bolt::NoImplementationError` when no implementation of
  the task suits the target, like it does with the other transports. A batch
  reports that as the target's result.
- `run_script` and `run_task` raise `Bolt::Node::FileError` when a
  preparation step fails on the node, or when a Windows target does not
  accept the file's extension, like they do with the other transports. A
  batch reports that as the target's result.
- `download` puts the file into the destination itself. A batch gives each
  target a directory of its own under the destination.

### Direct addressing

The transport passes the whole list of identities to
`client.discover(nodes: ...)` in 1 call, which is O(N) and bypasses broadcast
discovery. MCollective's `identity_filter` method takes 1 identity per call
and builds a new list each time, so N calls are O(N^2). For 10,000 targets,
this is millions of operations.

### Batched polling

Shell polling uses one `shell.list` call per poll round, regardless of target
count, plus one `shell.statuses` call per 200 targets that finished in it.
[Streaming](#streaming) adds no call. bolt_tasks polling uses one
`task_status` call per round with a shared task_id. The apply route uses one
`openbolt_apply.status` call per round with a shared job ID.

### OpenBolt concurrency vs. Choria concurrency

OpenBolt's `--concurrency` setting controls parallel target processing in
SSH/WinRM transports. For Choria, it bounds only how many batches run at the
same time. The Choria transport handles its own concurrency: `batches()`
groups targets by collective and by option values (typically 1 group, see
Batching Model), and each batch uses MCollective's native multi-node RPC.
The CLI warns when `--concurrency` is set and a target of the command uses
Choria (`choria_concurrency`), except for a plan run, which resolves its own
targets.

### Known scaling limitations

- **Shell agent at extreme scale (5,000+ targets):** Even with batched
  polling, 5,000 shell targets create significant polling overhead. The
  bolt_tasks path is preferred for large deployments.
- **Agent discovery for offline nodes:** Non-responding targets are not cached
  (to allow retry), so each operation re-queries offline nodes, and it asks a
  node without the agent it needs again too. At 10,000 targets with many of
  them, this adds discovery overhead.
- **Per-target options in batches:** Targets whose option values differ go
  into separate batches (see Batching Model), up to one batch per target
  when every target has its own values. Each batch makes its own RPC calls,
  and `@rpc_mutex` serializes the calls of all batches, so a run makes more
  serialized RPC calls with every distinct set of values.
- **Shell uploads in chunks:** `upload_file_content` embeds base64 file
  content in `shell.run` commands, and the shell agent DDL caps `command` at
  10,240 characters. A file whose whole upload command fits that limit takes
  1 call. Any other file takes 1 call per chunk of 6,000 bytes of raw content
  on POSIX targets and 2,000 on Windows, where the PowerShell wrapper
  re-encodes the command as UTF-16 base64.
  `run_command` sends its command and env vars in `shell.start`, so the limit
  still bounds them. The transport measures the command as the agent receives
  it (`shell_agent_command`), which on Windows is the `powershell.exe` call
  that contains it. The targets of a platform whose command is longer than
  the limit fail before anything starts, with kind
  `bolt/choria-command-too-long`.
- **One catalog per target:** every target of an apply block has its own
  catalog, so the apply route sends the arguments files one target after the
  other, with at least 1 RPC call per target. The helper, the plugins, the
  run, and the status polls go to all targets of a batch in the same calls.
- **One publish per target:** the client publishes every request once per
  target, so a chunk to 1,000 targets leaves the controller 1,000 times.
  Uploads to a large fleet are bounded by the controller's connection to the
  broker, and `publish_timeout` is raised to `file-transfer-timeout` for
  those calls.
  The copies wait in nats-pure's outbound queue, bounded by count and not
  by bytes, until its flusher writes them, so a chunk goes to
  `upload-batch-size` targets at a time, 256 by default, which keeps one
  batch's copies under 256 MiB at the broker's 1 MiB limit.
  Nothing on the upload side meets a 64 MB limit: the broker buffers per
  connection, and each target's connection carries one copy per batch.
- **Download reply backlog:** every reply of a round lands on the
  controller's one broker connection, and nats-server closes a connection
  whose unread backlog passes 64 MiB after stalling the senders above
  three quarters of that. The library bounds a download round so that its
  replies at their wire size stay under the stall threshold, 48 targets
  at a 1 MiB limit, with no option to raise it. nats-pure's subscription
  buffer of the same size sits behind a callback that only queues
  replies, so it is not what a fleet-wide round meets. The apply route
  fetches the output of its runs from 48 targets at a time as well.

## Testing

### Test file layout

| File | Coverage |
|------|---------|
| `spec/unit/transport/choria_spec.rb` | Main transport: batching, task routing, connectivity |
| `spec/unit/transport/choria/client_spec.rb` | Client config, RPC client creation, RPC pipeline, and prepare_targets |
| `spec/unit/transport/choria/agent_discovery_spec.rb` | Agent detection, caching, version checks |
| `spec/unit/transport/choria/helpers_spec.rb` | Result builders, polling, and security validators |
| `spec/unit/transport/choria/shell_spec.rb` | Shell execution, polling, streaming, uploads, cleanup |
| `spec/unit/transport/choria/bolt_tasks_spec.rb` | bolt_tasks execution, polling, streaming, stdout unwrapping |
| `spec/unit/transport/choria/output_streamer_spec.rb` | Streamed output that replaces earlier output while a job runs, and an unfinished last line |
| `spec/unit/transport/choria/file_transfer_spec.rb` | The adapter over the file_transfer client library against a stand-in for it: options, identities, outcomes to results, the connection and logger, the missing library |
| `spec/unit/transport/choria/apply/run_spec.rb` | The job of a helper from the uploads to the cleanup, refused targets, run-as, options without effect |
| `spec/unit/transport/choria/apply/arguments_spec.rb` | The plugin tarball and the arguments JSON of each group of targets |
| `spec/unit/transport/choria/apply/sender_spec.rb` | Chunked upload of a job file |
| `spec/unit/transport/choria/apply/collector_spec.rb` | Status polling, how runs end, output pages |
| `spec/unit/transport/choria/openbolt_apply_ddl_spec.rb` | Requests that the bundled openbolt_apply DDL accepts and rejects |
| `spec/unit/transport/choria/command_builders_spec.rb` | POSIX/Windows command generation |
| `spec/unit/config/transport/choria_spec.rb` | Config options, defaults, validation |
| `spec/lib/bolt_spec/choria.rb` | Shared test helpers, config file writer, stub helpers |
| `spec/lib/bolt_spec/choria_file_transfer.rb` | The stand-in for the file_transfer client library, which the test suite does not have, with scripted outcomes |
| `spec/lib/bolt_spec/choria_acceptance.rb` | The `choria acceptance` shared context of the container suite and the Windows suite: the client config, the transport, the targets, and the helpers of their examples |
| `spec/integration/transport/choria_spec.rb` | The container suite: the shared transport and streaming examples plus the agent, batch, cleanup, timeout, streaming, file transfer, bolt_tasks, and apply cases, against real nodes |
| `spec/integration/transport/choria_windows_spec.rb` | The Windows suite: the shared transport examples plus the command, script, task, file extension, run-as, cleanup, timeout, streaming, file transfer, and apply cases, against a Windows node |
| `spec/Dockerfile.choria`, `spec/docker-compose.choria.yml`, `spec/fixtures/choria/` | The Choria broker and node containers, built the way the testing guide sets up a cluster, and the OpenVox server the bolt_tasks agent downloads tasks from |

### Mocking pattern

Tests use the real `choria-mcorpc-support` gem for `MCollective::Config`,
`MCollective::Util`, and `MCollective::RPC::Result`. The only stub of the
gem is `RPC::Client.new` (to avoid NATS TCP connections). The file transfer
specs also replace the client library, `MCollective::Util::FileTransfer`,
with the stand-in in `spec/lib/bolt_spec/choria_file_transfer.rb` and
answer its `require`. A fresh Tempfile
config is written per test via `write_choria_config`. The standard pattern:

```ruby
# In bolt_spec/choria.rb shared context:
let(:mock_rpc_client) { double('MCollective::RPC::Client') }

before(:each) do
  @choria_config_file = write_choria_config
  MCollective::Config.instance.set_config_defaults(@choria_config_file.path)
  allow(MCollective::RPC::Client).to receive(:new).and_return(mock_rpc_client)
end
```

A plain `double` is used (not `instance_double`) because the real RPC client
dispatches agent actions via `method_missing`.

### Running tests

```bash
bundle exec rspec spec/unit/transport/choria/
bundle exec rspec spec/unit/config/transport/choria_spec.rb
```

For the full suite:

```bash
bundle exec rspec spec/unit/transport/choria/ spec/unit/config/transport/choria_spec.rb
```

For a cluster set up by hand, see
[choria-transport-testing.md](choria-transport-testing.md).

### Container suite

`spec/integration/transport/choria_spec.rb` runs against a Choria broker, 3
nodes and an OpenVox server from `spec/docker-compose.choria.yml`. The image,
`spec/Dockerfile.choria`, installs the OpenVox agent and then applies the
Puppetfile, Hiera data and site manifest under `spec/fixtures/choria/`, the way
the testing guide sets up a cluster. `choria_node1` and `choria_node2` have the
shell, file_transfer, bolt_tasks, and openbolt_apply agents, and `choria_node3`
has only the agents Choria installs, for the agent error cases. `boltserver`
runs the OpenVox server image with the fixture certificate and with
`spec/fixtures/modules` as the modules of its production environment, which is
where the bolt_tasks agent downloads task files from. The host connects as
`bolt.mcollective`, with the file_transfer client library that
`acceptance:choria:up` installs from the Forge into
`spec/fixtures/choria/modules` and with certificates it signs with the fixture
CA into `spec/fixtures/choria/ssl`. Git ignores both directories.

The suite runs the shared transport and streaming examples and its own examples:
a script's environment variables, a script of several upload commands, the
`interpreters` and `host` options, a node without the agents, run-as, batches,
`connected?`, `cleanup`, the shell job directories, the command and task
timeouts, streaming, file transfers, tasks through the bolt_tasks agent, and
apply blocks, facts, and resources through the openbolt_apply agent. It covers
Linux nodes. The shared transport examples write their tasks to temporary files,
which the server does not have, so they run with `task-agent` set to `shell`.
The bolt_tasks examples and the shared streaming examples run tasks from
`spec/fixtures/modules`, and the apply examples run plans from
`spec/fixtures/choria/apply`.

```bash
bundle exec rake acceptance:choria        # start the containers and run the suite
bundle exec rake acceptance:choria:up     # start the containers
bundle exec rake ci:choria_transport      # run the suite
bundle exec rake acceptance:choria:logs   # print the container logs
bundle exec rake acceptance:choria:down   # remove the containers, certificates and module
```

`BOLT_CHORIA_FILE_TRANSFER_LIBDIR` points the suite at the `files` directory of
a file_transfer agent checkout instead of the installed module. The nodes keep
the Forge release the image installs. CI runs the suite in the
`choria_transport` job of `.github/workflows/tests.yaml`.

### Windows node

`spec/integration/transport/choria_windows_spec.rb` runs against a Windows node
named `choria_windows`. The node is the machine that runs the suite, and the
Choria broker runs on it as well. `acceptance:choria:windows:up` sets the
machine up in these steps:

1. Install the OpenVox agent from its MSI, with the agent service disabled.
2. Build `choria.exe` from the go-choria repository, since Choria publishes no
   Windows download.
3. Sign certificates for the node and for `bolt.mcollective` with the fixture
   CA. The broker and the server share the node's certificate.
4. Apply the Puppetfile, Hiera data, and site manifest under
   `spec/fixtures/choria/` with `puppet apply`, like the container image does.
   `data/nodes/choria_windows.yaml` contains the values that differ on Windows.
5. Copy the file_transfer module, which the Puppetfile installed in step 4,
   into `spec/fixtures/choria/modules` for its client library.
6. Start the broker as a background process on `127.0.0.1:4222`.
7. Create and start the `choria-server` service. It runs as LocalSystem, like
   the service that Choria's own MSI installs.
8. Check with `choria ping` that the shell, bolt_tasks, file_transfer, and
   openbolt_apply agents answer.

The suite runs the shared transport examples and its own examples: a script's
environment variables and merged output, the exit code of a failing command
and of a failing task, a script of several upload commands,
the `interpreters` and `extensions` options, the named parameters of a script
and of a task, run-as, `connected?`, `cleanup` with the access list of the
tmpdir, the shell job directories, the command and task timeouts, streaming,
file transfers, and apply blocks, facts, and resources through the
openbolt_apply agent. Every task runs through the shell agent, with
`task-agent` set to `shell`. The apply examples run the same plans as the
container suite.

```bash
bundle exec rake acceptance:choria:windows        # set the node up and run the suite
bundle exec rake acceptance:choria:windows:up     # set the node up
bundle exec rake ci:choria_windows_transport      # run the suite
bundle exec rake acceptance:choria:windows:logs   # print the broker and server logs
bundle exec rake acceptance:choria:windows:down   # uninstall the agent and remove the node
```

Run the tasks from an elevated shell with `git`, `curl`, `openssl`, and Go 1.26
on the PATH. `up` stops on a machine that already has an OpenVox agent or
Choria, because `down` removes both with their data. `down` does nothing on a
machine that `up` has not set up. While the node is up, any local process can
run commands on the machine as LocalSystem through it, since the broker
listens on `127.0.0.1`, the private key of the fixture CA is in the
repository, and the fixture's policy allows every caller. The tasks are
written for the CI job, whose runner is discarded afterward, so run them
elsewhere only on a machine that is discarded afterward too.

The OpenVox agent version and the go-choria tag are set at the top of the
`windows` namespace in `rakelib/acceptance.rake`. The MSI, the go-choria clone,
and `choria.exe` are in `spec/fixtures/choria/windows`, which Git ignores. CI
runs the suite in the `choria_transport_windows` job of
`.github/workflows/tests.yaml` and caches `choria.exe`.

The suite has 4 limits:

- It has no OpenVox server, which runs only on Linux, so it does not cover the
  bolt_tasks route or the shared streaming examples, whose task runs through
  that route.
- The controller runs on the node's machine. The Choria client refuses to
  connect as root, and Ruby reports the user ID 0 for every user on Windows, so
  1 line of the spec's setup reports another user ID.
- It has 1 node, so it has no examples with 2 nodes or with a node without the
  agents.
- A job past its timeout keeps running on Windows (see
  [Kill on timeout](#kill-on-timeout)), so the timeout examples check the error
  only.
