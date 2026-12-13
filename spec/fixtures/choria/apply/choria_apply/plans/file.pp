# Applies a file with the given content to the targets
plan choria_apply::file(TargetSpec $targets, String $path, String $content) {
  return apply($targets, '_catch_errors' => true) {
    file { $path:
      content => $content,
    }
  }
}
