node 'choria_broker' {
  include choria
  include choria::broker
}

# The broker runs on this machine too, but choria::broker makes root the owner
# of its files, so acceptance:choria:windows:up writes the broker's config
node 'choria_windows' {
  include choria
}

node default {
  include choria
  file { '/root/.choria':
    ensure  => file,
    content => "plugin.security.provider = puppet\nplugin.security.certname = ${trusted['certname']}\n",
    owner   => 'root',
    group   => 'root',
    mode    => '0600',
  }
}
