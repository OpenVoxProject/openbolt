# Applies a command that writes its TMPDIR environment variable to the given path on the targets.
# A path with a drive letter is on a Windows node, where Windows PowerShell writes the file.
plan choria_apply::tmpdir(TargetSpec $targets, String $path) {
  return apply($targets, '_catch_errors' => true) {
    if $path =~ /\A[A-Za-z]:/ {
      exec { 'write TMPDIR':
        command => "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe -NoProfile -Command \"Set-Content -NoNewline -LiteralPath '${path}' -Value \$env:TMPDIR\"",
      }
    } else {
      exec { 'write TMPDIR':
        command  => "printf '%s' \"\$TMPDIR\" > ${path}",
        provider => shell,
      }
    }
  }
}
