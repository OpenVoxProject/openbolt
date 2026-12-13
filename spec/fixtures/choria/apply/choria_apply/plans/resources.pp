# Returns the file resource /etc/hostname of the targets
plan choria_apply::resources(TargetSpec $targets) {
  return get_resources($targets, 'File[/etc/hostname]')
}
