# Returns the facts that the facts step of apply_prep collects from the targets
plan choria_apply::facts(TargetSpec $targets) {
  return apply_prep($targets, '_catch_errors' => true)
}
