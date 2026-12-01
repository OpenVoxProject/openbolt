# frozen_string_literal: true

# Only the local project has this module, so the nodes get the fact only from the plugins apply_prep sends
Facter.add(:choria_apply_project) do
  setcode { 'from the local project' }
end
