# Returns the file resource at the given path on the targets
plan choria_apply::resources(TargetSpec $targets, String $path) {
  return get_resources($targets, "File[${path}]")
}
