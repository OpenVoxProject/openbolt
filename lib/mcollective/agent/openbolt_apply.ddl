metadata :name        => "openbolt_apply",
         :description => "Runs apply blocks from OpenBolt plans",
         :author      => "Overlook InfraTech",
         :license     => "Apache-2.0",
         :version     => "1.1.0",
         :url         => "https://github.com/overlookinfra/openbolt_apply-agent",
         :provider    => "external",
         :timeout     => 120

action "cleanup", :description => "Stop the job's helper if it is still running and remove the job directory" do
  display :always

  input :job,
        :prompt      => "Job",
        :description => "The job, 16 lowercase hex characters chosen by the caller",
        :type        => :string,
        :validation  => '\A[0-9a-f]{16}\z',
        :maxlength   => 16,
        :optional    => false

  output :removed,
         :description => "Whether the job directory existed and was removed",
         :type        => "boolean",
         :display_as  => "Removed"
end

action "output", :description => "Read a page of the helper's stdout or stderr as base64" do
  display :failed

  input :job,
        :prompt      => "Job",
        :description => "The job, 16 lowercase hex characters chosen by the caller",
        :type        => :string,
        :validation  => '\A[0-9a-f]{16}\z',
        :maxlength   => 16,
        :optional    => false

  input :max_bytes,
        :prompt      => "Max Bytes",
        :description => "Maximum number of raw bytes to read",
        :type        => :integer,
        :optional    => false

  input :offset,
        :prompt      => "Offset",
        :description => "Byte offset to read from",
        :type        => :integer,
        :optional    => false

  input :stream,
        :prompt      => "Stream",
        :description => "The output stream of the helper to read",
        :type        => :list,
        :list        => ["stdout", "stderr"],
        :optional    => false

  output :bytes,
         :description => "Raw bytes in the page",
         :type        => "integer",
         :display_as  => "Bytes"

  output :data,
         :description => "The page, base64 encoded",
         :type        => "string",
         :display_as  => "Data"

  output :size,
         :description => "Stream size in bytes at the time of the read",
         :type        => "integer",
         :display_as  => "Size"
end

action "put", :description => "Write a chunk of a job file, verifying the file, and renaming it to its final name on the final chunk" do
  display :failed

  input :data,
        :prompt      => "Data",
        :description => "The chunk, base64 encoded",
        :type        => :string,
        :validation  => '\A[A-Za-z0-9+/]*={0,2}\z',
        :maxlength   => 67108864,
        :optional    => false

  input :final,
        :prompt      => "Final",
        :description => "Whether this is the last chunk of the file",
        :type        => :boolean,
        :optional    => true

  input :job,
        :prompt      => "Job",
        :description => "The job, 16 lowercase hex characters chosen by the caller",
        :type        => :string,
        :validation  => '\A[0-9a-f]{16}\z',
        :maxlength   => 16,
        :optional    => false

  input :name,
        :prompt      => "Name",
        :description => "The job file the chunk belongs to",
        :type        => :list,
        :list        => ["helper", "arguments", "plugins"],
        :optional    => false

  input :offset,
        :prompt      => "Offset",
        :description => "Byte offset to write at, where 0 creates the file",
        :type        => :integer,
        :optional    => false

  input :sha256,
        :prompt      => "SHA-256",
        :description => "Expected SHA-256 hex digest of the whole file, required with final",
        :type        => :string,
        :validation  => '\A[0-9a-f]{64}\z',
        :maxlength   => 64,
        :optional    => true

  output :bytes,
         :description => "Raw bytes written by this call",
         :type        => "integer",
         :display_as  => "Bytes"

  output :sha256,
         :description => "SHA-256 hex digest computed on the final chunk",
         :type        => "string",
         :display_as  => "SHA-256"

  output :size,
         :description => "File size in bytes after the write",
         :type        => "integer",
         :display_as  => "Size"
end

action "run", :description => "Start the job's helper under a supervisor that stops it at its deadline" do
  display :always

  input :job,
        :prompt      => "Job",
        :description => "The job, 16 lowercase hex characters chosen by the caller",
        :type        => :string,
        :validation  => '\A[0-9a-f]{16}\z',
        :maxlength   => 16,
        :optional    => false

  input :timeout,
        :prompt      => "Timeout",
        :description => "Seconds the helper may run before the supervisor stops it, at least 1 and at most 2147483647",
        :type        => :integer,
        :optional    => false

  input :tmpdir,
        :prompt      => "Temporary directory",
        :description => "An existing directory, as an absolute path, that the helper and the commands it runs use for temporary files",
        :type        => :string,
        :validation  => '\A(/|[A-Za-z]:[\\\\/])[^\x00]*\z',
        :maxlength   => 4096,
        :optional    => true

  output :started,
         :description => "Unix time at which the supervisor was started",
         :type        => "integer",
         :display_as  => "Started"
end

action "status", :description => "Report whether the job's run has ended and how" do
  display :always

  input :job,
        :prompt      => "Job",
        :description => "The job, 16 lowercase hex characters chosen by the caller",
        :type        => :string,
        :validation  => '\A[0-9a-f]{16}\z',
        :maxlength   => 16,
        :optional    => false

  output :completed,
         :description => "Whether the run has ended",
         :type        => "boolean",
         :display_as  => "Completed"

  output :error,
         :description => "Why a completed run has no exit code",
         :type        => "string",
         :display_as  => "Error"

  output :exitcode,
         :description => "Exit code of a helper that ended by itself",
         :type        => "integer",
         :display_as  => "Exit Code"

  output :runtime,
         :description => "Seconds from the start of the run to its result, or to now while it runs",
         :type        => "number",
         :display_as  => "Runtime"

  output :stderr_size,
         :description => "Size of the helper's stderr in bytes",
         :type        => "integer",
         :display_as  => "Stderr Size"

  output :stdout_size,
         :description => "Size of the helper's stdout in bytes",
         :type        => "integer",
         :display_as  => "Stdout Size"

  output :timed_out,
         :description => "Whether the supervisor stopped the helper at its deadline",
         :type        => "boolean",
         :display_as  => "Timed Out"
end
