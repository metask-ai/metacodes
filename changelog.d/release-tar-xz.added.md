- **macOS and Linux releases also ship a smaller `.tar.xz` archive** beside
  the `.tar.gz`. `metacodes update` downloads the `.tar.xz` when the release's
  `SHA256SUMS` lists it, and `install.sh` does when the sums list it and the
  machine has an `xz` command or a `tar` that reads xz; otherwise both take
  the `.tar.gz` as before. Windows keeps the `.zip`. A `.tar.xz` given to
  `install.sh` on a machine that cannot unpack it is refused with a message
  that says to use the `.tar.gz`, and an archive that `xz` or `tar` cannot
  unpack stops `install.sh` with a message that the file is damaged or
  incomplete instead of going on with a partial unpack.
