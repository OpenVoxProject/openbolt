# Applies a command that sleeps for 60 seconds to the targets
plan choria_apply::sleep(TargetSpec $targets) {
  return apply($targets, '_catch_errors' => true) {
    exec { 'sleep 60':
      path => ['/usr/bin', '/bin'],
    }
  }
}
