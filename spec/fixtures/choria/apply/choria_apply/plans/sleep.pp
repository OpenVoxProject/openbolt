# Applies the given command to the targets. The command sleeps for 60 seconds,
# and it is fully qualified, since the exec has no path.
plan choria_apply::sleep(TargetSpec $targets, String $command) {
  return apply($targets, '_catch_errors' => true) {
    exec { $command: }
  }
}
