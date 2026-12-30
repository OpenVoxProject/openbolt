# Applies a command that writes its TMPDIR environment variable to the given path on the targets
plan choria_apply::tmpdir(TargetSpec $targets, String $path) {
  return apply($targets, '_catch_errors' => true) {
    exec { 'write TMPDIR':
      command  => "printf '%s' \"\$TMPDIR\" > ${path}",
      provider => shell,
    }
  }
}
