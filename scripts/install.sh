#!/bin/sh
# Install metacodes on macOS or Linux: the TUI, TinyKG (CLI + daemon) and both
# Lean kernels, the AgentCore SDK, and a launcher on PATH. The standard
# release keeps its state in ~/.metacodes. Rerunning upgrades in place.
#
#   curl -fsSL https://raw.githubusercontent.com/metask-ai/metacodes/main/scripts/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/metask-ai/metacodes/main/scripts/install.sh | sh -s -- --version 0.3.0
#   scripts/install.sh --dev                   # build this checkout, install it as `metacodes-dev`
#   scripts/install.sh metacodes-<version>-<target>.tar.gz
#   scripts/install.sh --dev --uninstall       # remove what --dev installed from this checkout
#
# The install itself is `bin/metacodes install` inside the release unit
# (apps/cli/src/app/install.zig), the same code on every platform; this script only
# obtains a unit — a published release, an archive or directory you name, or
# one built from a checkout — and calls it (doc/INSTALL_DESIGN.md §4).
#
# Installs side by side are the default: the release is `metacodes`, the main
# checkout's build `metacodes-dev`, and a linked worktree's build
# `metacodes-dev-<worktree directory>`. They differ in prefix, launcher name and
# state root, so none sees another's config, credentials, KG store or sessions.
# An install is a copy: rebuilding, switching branches or deleting a worktree
# leaves it running until the next --dev replaces it.
set -eu

repo="metask-ai/metacodes"

usage() {
  cat <<'EOF'
usage: install.sh [options] [ARCHIVE|UNIT-DIR]

Where the release unit comes from (one of):
  (nothing)           the latest published release, downloaded and SHA-256 checked
  --version X.Y.Z     that published release instead of the latest
  --dev               build the checkout this script belongs to (needs zig, elan, python3
                      and cargo, which builds the statically linked Rust terminal interface)
  --source DIR        build the checkout at DIR (implies --dev; use it with curl | sh)

What to do:
  (default)           install, or upgrade the install at the prefix in place
  --uninstall         delegate to <prefix>/bin/metacodes uninstall when available;
                      otherwise stop TinyKG and remove the prefix only if it does
                      not overlap ~/.metask/$METASK_HOME or hold project-rules/sessions
  ARCHIVE|UNIT-DIR    a downloaded release archive (.tar.gz or .tar.xz) or an unpacked unit

Where it goes:
  --prefix DIR        install directory (default ~/.local/opt/<launcher name>; with
                      --dev ~/.local/opt/metacodes-dev[-<worktree directory>])
  --state-dir DIR     state root (standard release: ~/.metacodes; other
                      installs: <prefix>/state; explicit roots are retained)
  --link DIR          directory for the launcher (default ~/.local/bin)
  --link-name NAME    launcher name (default: the name this install's launcher
                      already has; else metacodes, and with --dev metacodes-dev
                      from the main checkout, metacodes-dev-<dir> from a worktree)
  --no-link           do not write a launcher
  --sdk ARCHIVE|DIR   use this AgentCore SDK instead of the matching one
  --with-sdk          install the AgentCore SDK: a published release does by
                      default, --dev only with this option (it builds the SDK)
  --no-sdk            do not install the AgentCore SDK
  --allow-downgrade   let a rerun replace a newer install with an older version
                      (without it that is refused: by the unit itself, or by
                      this script for releases up to 0.5.0, which predate the
                      check)
  --force             also replace foreign files at --prefix or another launcher
  --verbose           show the details: what is downloaded, the install's
                      paths and update source, the installed doctor's whole
                      report and, with --dev, the whole build output (without
                      it --dev writes the build to zig-out/dev-unit.log in the
                      checkout and prints its last 40 lines only when it fails)
  --release-base URL  releases base to download from (default
                      https://github.com/metask-ai/metacodes/releases), or, with an
                      ARCHIVE, the base an older unit (before 0.18.2) records. Nothing
                      is recorded for `metacodes update`, which reads CloudBase
                      (https://metacode.metask-ai.com/metacodes) unless it is given
                      --release-base itself
  -h, --help          this text

Rerunning over an install of this product replaces its version, never with an
older version unless --allow-downgrade; foreign files and other launchers are
never replaced without --force. Rerunning over a 0.16-style standard install
(default prefix, launcher `metacodes`, not a --dev install, recorded root
`state`, no --state-dir) moves <prefix>/state into ~/.metacodes and switches
to it (staying on <prefix>/state if it holds state and ~/.metacodes already
has another set, such as an older development build's). Pass --state-dir
<prefix>/state to this script to keep the install on the old root; afterwards
`metacodes --state-dir <prefix>/state` reopens it only when nothing was moved
(once moved, <prefix>/state is removed and the state lives in ~/.metacodes).
Other installs keep their state root.

An install without an SDK removes the one an earlier install left in
<prefix>/sdk/agentcore, unless a link or a running process still uses it
(--verbose says so); --sdk ARCHIVE|DIR installs one again.

Once installed, `metacodes update` brings the install up to date from CloudBase
(doc/UPDATE_DESIGN.md) and keeps the recorded state root, whatever it was
installed from. A --dev install is replaced by the published release;
`sh <checkout>/scripts/install.sh --dev` brings the development build back.
EOF
}

die() { echo "install.sh: $*" >&2; exit 1; }
note() { echo "install.sh: $*" >&2; }
detail() { if [ "$dev" = 1 ] || [ "$verbose" = 1 ]; then note "$@"; fi; }

# The "version" of a release manifest's release object or of an install
# record, or nothing: both are written two-space indented, one key a line.
json_version() { # <json file>
  sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -n 1
}

# BEGIN version order
# Whether version $1 precedes $2 in semantic-version order, as the installer
# itself orders them (apps/cli/src/app/install.zig isOlder over std.SemanticVersion):
# pre-releases before their release, build metadata ignored, and a version
# that does not parse is never older. install.ps1 Test-OlderVersion mirrors
# it; scripts/tests/test_install_scripts.py checks both against one table.
version_older() { # <candidate> <installed>
  LC_ALL=C awk -v a="$1" -v b="$2" '
    # A numeric identifier: no leading zero, and it fits in 64 bits.
    function number(s) {
      if (s !~ /^(0|[1-9][0-9]*)$/) return 0
      return length(s) < 20 || (length(s) == 20 && s "" <= "18446744073709551615")
    }
    # Without leading zeros, numbers order by length, then digit by digit
    # (awk would compare long ones as inexact doubles).
    function cmpnum(x, y) {
      if (length(x) != length(y)) return length(x) < length(y) ? -1 : 1
      return cmpstr(x, y)
    }
    function cmpstr(x, y) {
      x = x ""; y = y ""
      return x < y ? -1 : (x > y ? 1 : 0)
    }
    # Dot-separated identifiers of [0-9A-Za-z-], none empty.
    function idents(s,   n, i, part) {
      n = split(s, part, ".")
      if (n == 0 || s ~ /^\./ || s ~ /\.$/) return 0
      for (i = 1; i <= n; i++) if (part[i] !~ /^[0-9A-Za-z-]+$/) return 0
      return 1
    }
    # Fills CORE[k, 1..3], PRE[k] and HASPRE[k]; 0 when v does not parse.
    function parse(v, k,   cut, dash, plus, core, rest, n, i, part) {
      dash = index(v, "-"); plus = index(v, "+")
      cut = (dash && (!plus || dash < plus)) ? dash : plus
      core = cut ? substr(v, 1, cut - 1) : v
      HASPRE[k] = 0; PRE[k] = ""
      if (cut && substr(v, cut, 1) == "-") {
        rest = substr(v, cut + 1); plus = index(rest, "+")
        PRE[k] = plus ? substr(rest, 1, plus - 1) : rest
        HASPRE[k] = 1
        if (!idents(PRE[k])) return 0
        n = split(PRE[k], part, ".")
        for (i = 1; i <= n; i++) if (part[i] ~ /^[0-9]+$/ && !number(part[i])) return 0
        if (plus && !idents(substr(rest, plus + 1))) return 0
      } else if (cut && !idents(substr(v, cut + 1))) {
        return 0
      }
      if (split(core, part, ".") != 3 || core ~ /\.$/) return 0
      for (i = 1; i <= 3; i++) {
        if (!number(part[i])) return 0
        CORE[k, i] = part[i]
      }
      return 1
    }
    BEGIN {
      if (!parse(a, "a") || !parse(b, "b")) exit 1
      for (i = 1; i <= 3; i++) {
        d = cmpnum(CORE["a", i], CORE["b", i])
        if (d) exit (d < 0 ? 0 : 1)
      }
      if (HASPRE["a"] && !HASPRE["b"]) exit 0
      if (!HASPRE["a"]) exit 1
      na = split(PRE["a"], pa, "."); nb = split(PRE["b"], pb, ".")
      for (i = 1; i <= na && i <= nb; i++) {
        xn = pa[i] ~ /^[0-9]+$/; yn = pb[i] ~ /^[0-9]+$/
        # Numeric identifiers come before alphanumeric ones.
        if (xn != yn) exit (xn ? 0 : 1)
        d = xn ? cmpnum(pa[i], pb[i]) : cmpstr(pa[i], pb[i])
        if (d) exit (d < 0 ? 0 : 1)
      }
      # A shorter list of otherwise equal identifiers comes first.
      exit (na < nb ? 0 : 1)
    }'
}
# END version order

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# fetch <url> <file> [progress]
fetch() {
  bar=0
  if [ "${3:-}" = progress ] && [ -t 2 ]; then bar=1; fi
  if command -v curl >/dev/null 2>&1; then
    if [ "$bar" = 1 ]; then curl -fL --progress-bar --retry 3 -o "$2" "$1" </dev/null
    else curl -fsSL --retry 3 -o "$2" "$1" </dev/null; fi
  elif command -v wget >/dev/null 2>&1; then
    if [ "$bar" = 1 ] && wget --help 2>&1 </dev/null | grep -q -- --show-progress; then
      wget -q --show-progress -O "$2" "$1" </dev/null
    else
      wget -q -O "$2" "$1" </dev/null
    fi
  else die "need curl or wget to download a release"; fi
}

# The tag GitHub's /releases/latest redirects to (no API, no rate limit).
latest_tag() {
  if command -v curl >/dev/null 2>&1; then
    final=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$1/latest" </dev/null) || return 1
  else
    final=$(wget -q -S --spider "$1/latest" 2>&1 </dev/null | awk 'tolower($1)=="location:"{u=$2} END{print u}') || return 1
  fi
  final=${final%/}
  case "$final" in */tag/*) echo "${final##*/tag/}" ;; *) return 1 ;; esac
}

# The release target this host runs (release/LAYOUT.md). A shell running
# under Rosetta on Apple Silicon reports x86_64; that Mac gets the native
# arm64 unit.
host_target() {
  os=$(uname -s); arch=$(uname -m)
  case "$os:$arch" in
    Darwin:arm64|Darwin:aarch64) echo "aarch64-macos" ;;
    Darwin:x86_64)
      if [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then echo "aarch64-macos"; else echo "x86_64-macos"; fi ;;
    Linux:x86_64|Linux:amd64) echo "x86_64-linux-gnu" ;;
    Linux:aarch64|Linux:arm64) echo "aarch64-linux-gnu" ;;
    MINGW*|MSYS*|CYGWIN*) die "on Windows use scripts/install.ps1" ;;
    *) die "no metacodes release is built for $os $arch (macOS and Linux on x86_64 and aarch64 are; --dev builds one from source)" ;;
  esac
}

# An unpacked unit directory: the one holding manifest.json, at the given path
# or one level below it (the archive's metacodes-<version>-<target>/ root).
unit_root() {
  if [ -f "$1/manifest.json" ]; then echo "$1"; return; fi
  for candidate in "$1"/*/; do
    if [ -f "${candidate}manifest.json" ]; then echo "${candidate%/}"; return; fi
  done
  die "$1 holds no release manifest.json"
}

tar_has_xz() {
  tar --version 2>/dev/null </dev/null | grep -q liblzma
}

can_unpack_xz() {
  command -v xz >/dev/null 2>&1 || tar_has_xz
}

unpack() { # <archive-or-dir> <scratch-subdir>
  if [ -d "$1" ]; then unit_root "$1"; return; fi
  [ -f "$1" ] || die "$1 does not exist"
  if [ -f "$1.sha256" ]; then
    expected=$(awk '{print $1; exit}' "$1.sha256")
    actual=$(sha256_of "$1")
    [ "$expected" = "$actual" ] || die "$1: SHA-256 $actual does not match $1.sha256 ($expected)"
  fi
  mkdir -p "$work/$2"
  archive=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
  case "$archive" in
    *.tar.gz|*.tgz)
      tar -xzf "$archive" -C "$work/$2" || die "$1: tar could not unpack it; the file is damaged or incomplete, download it again" ;;
    *.tar.xz|*.txz)
      if command -v xz >/dev/null 2>&1; then
        xz -dc "$archive" > "$work/$2.tar" || die "$1: xz could not decompress it; the file is damaged or incomplete, download it again"
        tar -xf "$work/$2.tar" -C "$work/$2" || die "$1: tar could not unpack it; the file is damaged or incomplete, download it again"
        rm -f "$work/$2.tar"
      elif tar_has_xz; then
        tar -xJf "$archive" -C "$work/$2" || die "$1: tar could not unpack it; the file is damaged or incomplete, download it again"
      else
        die "$1: this host cannot unpack .tar.xz (no xz command, and tar has no xz support); use the .tar.gz release archive"
      fi ;;
    *.zip) (cd "$work/$2" && unzip -q "$archive") ;;
    *) die "$1: expected a .tar.gz or .tar.xz release archive" ;;
  esac
  unit_root "$work/$2"
}

# download_asset <base> <tag> <name> <sums-file>: the asset beside a sidecar
# taken from the release's SHA256SUMS, so unpack() checks it.
download_asset() {
  sum=$(awk -v n="$3" '$2==n {print $1}' "$4")
  [ -n "$sum" ] || die "release $2 lists no $3"
  fetch "$1/download/$2/$3" "$work/$3" progress || die "could not download $1/download/$2/$3"
  echo "$sum  $3" > "$work/$3.sha256"
  echo "$work/$3"
}

run_step() {
  what=$1; dir=$2; shift 2
  note "$what..."
  step_status=0
  if [ "$verbose" = 1 ]; then
    (cd "$dir" && "$@") </dev/null >&2 || step_status=$?
  else
    (cd "$dir" && "$@") </dev/null >>"$build_log" 2>&1 || step_status=$?
  fi
  return "$step_status"
}

build_step() {
  run_step "$@" && return
  if [ "$verbose" = 0 ]; then
    echo "install.sh: $what failed (exit $step_status); the last 40 lines of $build_log:" >&2
    tail -n 40 "$build_log" >&2
    note "the full build log is $build_log"
  fi
  exit "$step_status"
}

tui_targets() {
  case "$1" in
    aarch64-macos) echo "aarch64-apple-darwin aarch64-macos.13.0" ;;
    x86_64-macos) echo "x86_64-apple-darwin x86_64-macos.13.0" ;;
    x86_64-linux-gnu) echo "x86_64-unknown-linux-gnu x86_64-linux-gnu.2.31" ;;
    aarch64-linux-gnu) echo "aarch64-unknown-linux-gnu aarch64-linux-gnu.2.31" ;;
    *) die "no Rust interface is built for $1" ;;
  esac
}

plain_checkout_dir() {
  [ ! -L "$2" ] && mkdir -p "$2" 2>/dev/null &&
    [ "$(cd "$2" && pwd -P)" = "$(cd "$1" && pwd -P)/${2#"$1"/}" ]
}

# Build a release unit from a checkout, the way release.yml does: kernels
# first, their digests pinned into the executable, the Rust interface against
# the AgentCore bundle, then release:verify.
build_from_source() { # <checkout> <unit-dir> <target>
  command -v zig >/dev/null 2>&1 || die "--dev needs zig 0.16 on PATH"
  command -v python3 >/dev/null 2>&1 || die "--dev needs python3 on PATH"
  if ! command -v lake >/dev/null 2>&1; then
    [ -n "${HOME:-}" ] && [ -x "$HOME/.elan/bin/lake" ] || die "--dev needs elan (lake) for the Lean kernels: https://github.com/leanprover/elan"
    PATH="$HOME/.elan/bin:$PATH"; export PATH
  fi
  want_tui=0
  if [ -f "$1/apps/cli/tui-rs/scripts/release-build.sh" ]; then
    command -v cargo >/dev/null 2>&1 || die "--dev needs cargo on PATH to build the terminal interface; install Rust (https://rustup.rs) and rerun"
    want_tui=1
  fi
  out=$(dirname "$2")
  plain_checkout_dir "$1" "$out" || die "$out is not a plain directory of this checkout (it is a symlink or a file), and --dev builds into it; make it a plain directory, or remove it, and rerun"
  tui="$2-tui"
  if [ "$want_tui" = 1 ]; then
    plain_checkout_dir "$1" "$tui" || die "$tui is not a plain directory of this checkout (it is a symlink or a file), and --dev builds the terminal interface into it; make it a plain directory, or remove it, and rerun"
  fi
  lean_prefix="$2-lean"
  plain_checkout_dir "$1" "$lean_prefix" || die "$lean_prefix is not a plain directory of this checkout (it is a symlink or a file), and --dev builds the Lean kernel into it; make it a plain directory, or remove it, and rerun"
  build_log="$2.log"
  rm -rf "$2" "$lean_prefix" "$build_log"
  building="building $1 ($(git -C "$1" rev-parse --short HEAD 2>/dev/null || echo '?')) into $2"
  if [ "$verbose" = 1 ]; then
    note "$building"
  else
    : > "$build_log"
    note "$building; build log: $build_log"
  fi
  lean_os=${3#*-}; lean_os=${lean_os%%-*}
  dev_version=$(python3 "$1/scripts/release_version.py" --repo-root "$1")
  mkdir -p "$work/lean-dist"
  build_step "building the Lean kernels" "$1" sh -c 'zig build kernels:stage -Dlean-kernels=on -Doptimize=ReleaseSafe --prefix "$1" && python3 scripts/release_archive.py --kind lean-kernel "$1" "$2" --version "$3" --target-id "$4" --os "$5"' sh "$lean_prefix" "$work/lean-dist" "$dev_version" "$3" "$lean_os"
  lean_archive=""
  for candidate in "$work"/lean-dist/metacodes-lean-kernel-*-"$3".tar.xz; do
    [ -f "$candidate" ] && lean_archive=$candidate
  done
  [ -n "$lean_archive" ] || die "lean-kernel archive was not created for $3"
  pins=$(cd "$1" && python3 scripts/kernel_pins.py "$lean_prefix" --archive "$lean_archive" </dev/null)
  bin_pin=$(cd "$1" && python3 scripts/kernel_pins.py "$lean_prefix" </dev/null)
  build_sdk=0
  if [ -z "$sdk" ] && [ "$want_sdk" = 1 ]; then build_sdk=1; fi
  sdk_stage="$work/sdk-stage"
  if [ "$build_sdk" = 1 ]; then
    mkdir -p "$work/sdk-dist"
    # shellcheck disable=SC2086
    build_step "building the AgentCore SDK" "$1" zig build agentcore:archive -Dtarget="$3" -Doptimize=ReleaseSafe --prefix "$sdk_stage" -Dagentcore-archive-dir="$work/sdk-dist" $bin_pin
    for candidate in "$work"/sdk-dist/metask-agentcore-*-"$3".tar.gz; do
      [ -f "$candidate" ] && sdk=$candidate
    done
    [ -n "$sdk" ] || die "agentcore:archive produced no SDK archive for $3"
  fi
  if [ "$want_tui" = 1 ]; then
    targets=$(tui_targets "$3")
    build_step "building the Rust interface" "$1" env METACODES_TUI_WORK="$tui/work" sh apps/cli/tui-rs/scripts/release-build.sh --staticlib "${targets% *}" "${targets#* }" "$tui"
    set -- "$@" "-Dtui-lib=$tui/libmetacodes_tui.a" "-Dtui-notices=$tui/metacodes-tui-NOTICES.md"
  fi
  checkout=$1; unit_dir=$2; shift 3
  # $pins is two -D options; it is split on purpose.
  # shellcheck disable=SC2086
  build_step "building and verifying metacodes" "$checkout" zig build release:verify -Drelease-layout=true -Doptimize=ReleaseSafe --prefix "$unit_dir" $pins "$@"
}

probe_help() {
  for _ in 1 2; do
    if probe_out=$("$1" install --help 2>&1 </dev/null); then
      if [ -n "$probe_out" ]; then
        printf '%s\n' "$probe_out"
        return 0
      fi
      probe_status="exit 0 with no output"
    else
      probe_code=$?
      if [ "$probe_code" -gt 128 ]; then
        probe_status="killed by signal $((probe_code - 128))"
      else
        probe_status="exit code $probe_code"
      fi
    fi
  done
  printf '%s\n' "$probe_status"
  return 1
}

# The install a --dev from <checkout> produces is named after the checkout:
# the main checkout is `metacodes-dev`, a linked worktree adds its directory
# name, so testing a worktree never replaces the main checkout's install.
dev_name() { # <checkout>
  gitdir=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || { echo "metacodes-dev"; return; }
  common=$( (cd "$1" && cd "$(git rev-parse --git-common-dir)" && pwd -P) 2>/dev/null) || { echo "metacodes-dev"; return; }
  if [ "$(cd "$gitdir" && pwd -P)" = "$common" ]; then echo "metacodes-dev"; return; fi
  echo "metacodes-dev-$(basename "$1" | tr -c 'A-Za-z0-9._\n-' '-')"
}

# The name of the one launcher in <dir> that execs <prefix>'s executable, so a
# rerun without --link-name keeps the name the install was given (and
# --uninstall removes that launcher, not a default name that never existed).
existing_launcher() { # <prefix> <dir>
  [ -f "$1/etc/metacodes/install.json" ] && [ -d "$2" ] || return 0
  target="$(cd "$1" && pwd -P)/bin/metacodes"
  found=""
  for candidate in "$2"/*; do
    [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
    [ "$(basename "$candidate")" != "metacode" ] || continue
    grep -qF '# metacodes launcher written by `metacodes install`' "$candidate" 2>/dev/null || continue
    grep -qF "'$target'" "$candidate" || continue
    [ -z "$found" ] || return 0 # several: let the default stand
    found=$(basename "$candidate")
  done
  echo "$found"
}

prefix_processes() {
  P="$1/"; SELF="$$"; export P SELF
  ps -A -o pid= -o ppid= -o command= 2>/dev/null | awk '
    function starts_exe(cmd, exe,   n, nextc) {
      n = length(exe)
      if (substr(cmd, 1, n) != exe) return 0
      if (length(cmd) == n) return 1
      nextc = substr(cmd, n + 1, 1)
      return nextc == " " || nextc == "\t"
    }
    {
      if ($1 == ENVIRON["SELF"] || $2 == ENVIRON["SELF"]) next
      command = $0
      sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "", command)
      if (starts_exe(command, ENVIRON["P"] "vendor/tinykg/tinykgd")) daemon[$1] = $2
      else if (starts_exe(command, ENVIRON["P"] "bin/metacodes") || starts_exe(command, ENVIRON["P"] "bin/metacodes-runner")) candidate[$1] = 1
      else if (index(command, ENVIRON["P"])) session[$1] = 1
    }
    END {
      for (pid in daemon) {
        if (daemon[pid] in candidate) host[daemon[pid]] = 1
      }
      for (pid in candidate) {
        if (!(pid in host)) session[pid] = 1
      }
      for (pid in session) print "session", pid
      for (pid in host) print "root", pid
      for (pid in daemon) print ((daemon[pid] in host) ? "child" : "root"), pid
    }'
}

stop_tinykg_service() {
  roots=$(printf '%s\n' "$2" | awk '$1 == "root" {print $2}' | tr '\n' ' ')
  service=$(printf '%s\n' "$2" | awk '$1 == "root" || $1 == "child" {print $2}' | tr '\n' ' ')
  [ -n "$service" ] || return 0
  # shellcheck disable=SC2086
  kill -TERM $roots 2>/dev/null || true
  waited=0
  while :; do
    alive=""
    for pid in $service; do
      if kill -0 "$pid" 2>/dev/null; then alive="$alive $pid"; fi
    done
    [ -n "$alive" ] || break
    [ "$waited" -lt 10 ] || die "this install's TinyKG service did not stop within 10 s (pids:$alive)"
    sleep 1
    waited=$((waited + 1))
  done
  note "stopped this install's TinyKG service (pids: $service)"
}

normalize_posix_path() {
  P="$1" awk 'BEGIN {
    p = ENVIRON["P"]
    n = split(p, parts, "/")
    depth = 0
    for (i = 1; i <= n; i++) {
      seg = parts[i]
      if (seg == "" || seg == ".") continue
      if (seg == "..") {
        if (depth > 0) depth--
        continue
      }
      stack[++depth] = seg
    }
    if (depth == 0) { print "/"; exit 0 }
    out = ""
    for (i = 1; i <= depth; i++) out = out "/" stack[i]
    print out
  }'
}

path_inside() {
  pi_base=$1; pi_target=$2
  [ "$pi_base" = "$pi_target" ] && return 0
  if [ "$pi_base" = "/" ]; then
    case "$pi_target" in /*) return 0 ;; *) return 1 ;; esac
  fi
  case "$pi_target" in
    "$pi_base"/*) return 0 ;;
    *) return 1 ;;
  esac
}

paths_overlap() {
  path_inside "$1" "$2" || path_inside "$2" "$1"
}

resolve_physical_strict() {
  rps_cur=$(normalize_posix_path "$1") || return 1
  rps_tail=""
  while :; do
    if [ -d "$rps_cur" ]; then
      rps_resolved=$(cd "$rps_cur" 2>/dev/null && pwd -P) || return 1
      if [ -n "$rps_tail" ]; then
        if [ "$rps_resolved" = "/" ]; then
          normalize_posix_path "/$rps_tail"
        else
          normalize_posix_path "$rps_resolved/$rps_tail"
        fi
      else
        printf '%s\n' "$rps_resolved"
      fi
      return 0
    fi
    if [ -e "$rps_cur" ]; then
      if [ -L "$rps_cur" ]; then
        return 1
      fi
      rps_parent=$(dirname "$rps_cur")
      rps_base=$(basename "$rps_cur")
      rps_resolved=$(cd "$rps_parent" 2>/dev/null && pwd -P) || return 1
      if [ "$rps_resolved" = "/" ]; then
        rps_cur="/$rps_base"
      else
        rps_cur="$rps_resolved/$rps_base"
      fi
      if [ -n "$rps_tail" ]; then
        normalize_posix_path "$rps_cur/$rps_tail"
      else
        printf '%s\n' "$rps_cur"
      fi
      return 0
    fi
    if [ -L "$rps_cur" ]; then
      return 1
    fi
    rps_parent=$(dirname "$rps_cur")
    [ "$rps_parent" != "$rps_cur" ] || return 1
    if [ -d "$rps_parent" ] && [ ! -x "$rps_parent" ]; then
      return 1
    fi
    rps_base=$(basename "$rps_cur")
    if [ -n "$rps_tail" ]; then
      rps_tail="$rps_base/$rps_tail"
    else
      rps_tail="$rps_base"
    fi
    rps_cur="$rps_parent"
  done
}

check_protected_data() {
  cpd_root=$1
  cpd_status=0
  cpd_hits=$(find "$cpd_root" \( -name project-rules -o -name transcript.jsonl -o -name 'transcript.jsonl.*' -o -name projects -o -name sessions \) 2>/dev/null) || cpd_status=$?
  [ "$cpd_status" = 0 ] || die "cannot inspect $cpd_root for project rules or session data; fix permissions or inspect and remove $cpd_root manually"
  [ -n "$cpd_hits" ] || return 0
  while IFS= read -r cpd_hit; do
    [ -n "$cpd_hit" ] || continue
    cpd_leaf=$(basename "$cpd_hit")
    case "$cpd_leaf" in
      projects|sessions)
        if [ -d "$cpd_hit" ] && [ ! -L "$cpd_hit" ]; then
          cpd_entries=$(ls -Aq "$cpd_hit" 2>/dev/null) || die "cannot inspect $cpd_hit for project rules or session data; fix permissions or inspect and remove $cpd_root manually"
          [ -n "$cpd_entries" ] || continue
        fi
        ;;
    esac
    die "$cpd_root contains project rules or session data ($cpd_hit) and $cpd_root/bin/metacodes uninstall is unavailable; back up or move project-rules and session data out of $cpd_root before removing it manually"
  done <<EOF
$cpd_hits
EOF
}

json_string_field() {
  awk -v key="$2" '
    { text = text $0 "\n" }
    END {
      pat = "\"" key "\"[ \t\r\n]*:[ \t\r\n]*\"[^\"]*\""
      if (match(text, pat)) {
        s = substr(text, RSTART, RLENGTH)
        sub("^\"[^\"]*\"[ \t\r\n]*:[ \t\r\n]*\"", "", s)
        sub(/"$/, "", s)
        print s
      }
    }' "$1" 2>/dev/null || true
}

cleanup_metacode_alias_dir() {
  cma_phys=$1
  cma_dir=$2
  [ -d "$cma_dir" ] || return 0
  cma_alias="$cma_dir/metacode"
  cma_absent=0
  if [ -f "$cma_alias" ] && [ ! -L "$cma_alias" ]; then
    if grep -qF '# metacodes launcher written by `metacodes install`' "$cma_alias" 2>/dev/null &&
       grep -qF "'$cma_phys/bin/metacodes'" "$cma_alias" 2>/dev/null; then
      rm -f "$cma_alias"
      note "removed the alias $cma_alias"
      cma_absent=1
    else
      note "left $cma_alias alone: it is not this install's alias"
    fi
  elif [ -e "$cma_alias" ] || [ -L "$cma_alias" ]; then
    note "left $cma_alias alone: it is not this install's alias"
  else
    cma_absent=1
  fi
  [ "$cma_absent" = 1 ] || return 0

  cma_legacy="$cma_dir/metacode-legacy"
  cma_data="${METACODE_DATA_DIR:-${HOME:+$HOME/.metacode}}"
  cma_record="$cma_data/install.json"
  cma_proven=0
  cma_old_ver=""
  if [ -n "$cma_data" ] && [ -f "$cma_record" ] && [ ! -L "$cma_record" ]; then
    cma_size=$(wc -c < "$cma_record" 2>/dev/null || echo 999999)
    if [ "$cma_size" -le 65536 ]; then
      cma_old_source=$(json_string_field "$cma_record" source)
      cma_old_dir=$(json_string_field "$cma_record" install_dir)
      cma_old_ver=$(json_string_field "$cma_record" installed_version)
      case "$cma_old_dir" in /*) ;; *) cma_old_dir="" ;; esac
      case "$cma_old_ver" in ""|.|..|*..*|*/*|*\\*) cma_old_ver="" ;; esac
      if [ "$cma_old_source" = "website-install-script" ] && [ -n "$cma_old_dir" ] && [ -n "$cma_old_ver" ]; then
        cma_old_phys=$(cd "$cma_old_dir" 2>/dev/null && pwd -P || true)
        cma_dir_phys=$(cd "$cma_dir" 2>/dev/null && pwd -P || true)
        if [ -n "$cma_old_phys" ] && [ "$cma_old_phys" = "$cma_dir_phys" ]; then
          cma_proven=1
        fi
      fi
    fi
  fi

  if [ "$cma_proven" = 1 ]; then
    cma_needle="\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"$cma_old_ver\""
    for cma_cand in "$cma_legacy" "$cma_dir/metacode-legacy-$cma_old_ver"; do
      [ -f "$cma_cand" ] && [ ! -L "$cma_cand" ] || continue
      if LC_ALL=C grep -a -q -F "$cma_needle" "$cma_cand" 2>/dev/null; then
        if ln "$cma_cand" "$cma_alias" 2>/dev/null && rm -f "$cma_cand"; then
          note "restored $cma_alias from $cma_cand"
          return 0
        else
          note "could not restore $cma_alias from $cma_cand; the previous MetaCode CLI remains at $cma_cand"
        fi
      fi
    done
    return 0
  fi

  if [ -f "$cma_legacy" ] && [ ! -L "$cma_legacy" ]; then
    note "left $cma_legacy in place (no MetaCode CLI install record proves it); remove it yourself if you no longer need it"
  fi
}

cleanup_metacode_alias() {
  cma_root=$1
  cma_link=$2
  cma_name=$3
  cma_done=""
  if [ -n "$cma_link" ] && [ "$cma_name" = "metacodes" ]; then
    cleanup_metacode_alias_dir "$cma_root" "$cma_link"
    cma_done=$(cd "$cma_link" 2>/dev/null && pwd -P || printf '%s' "$cma_link")
  fi
  if [ -n "${HOME:-}" ]; then
    cma_default_prefix=$(resolve_physical_strict "$HOME/.local/opt/metacodes" 2>/dev/null || true)
    if [ -n "$cma_default_prefix" ] && [ "$cma_root" = "$cma_default_prefix" ]; then
      cma_default_bin="$HOME/.local/bin"
      cma_default_bin_phys=$(cd "$cma_default_bin" 2>/dev/null && pwd -P || printf '%s' "$cma_default_bin")
      if [ "$cma_default_bin_phys" != "$cma_done" ]; then
        cleanup_metacode_alias_dir "$cma_root" "$cma_default_bin"
      fi
    fi
  fi
}

uninstall() {
  [ -d "$prefix" ] || die "nothing is installed at $prefix"
  record="$prefix/etc/metacodes/install.json"
  grep -q '"schema_version": *"metacodes-install-v1"' "$record" 2>/dev/null ||
    die "$prefix holds no metacodes install record ($record); not removing it"
  phys=$(cd -- "$prefix" && pwd -P)
  [ "$phys" != "/" ] || die "refusing to remove filesystem root /"
  if [ ! -L "$phys/bin" ] && [ ! -L "$phys/bin/metacodes" ] && [ -f "$phys/bin/metacodes" ] && [ -x "$phys/bin/metacodes" ]; then
    if uninstall_help=$("$phys/bin/metacodes" uninstall --help 2>&1 </dev/null); then
      case "$uninstall_help" in
        *"usage: metacodes uninstall"*)
          case "$uninstall_help" in
            *"keeps its project-rules folder"*)
              delegate_launcher=""
              if [ -n "$link" ] && { [ -f "$link/$link_name" ] || [ -L "$link/$link_name" ]; }; then
                delegate_launcher="$link/$link_name"
              fi
              rc=0
              if [ -n "$delegate_launcher" ]; then
                (METACODES_LAUNCHER="$delegate_launcher"; export METACODES_LAUNCHER; exec "$phys/bin/metacodes" uninstall </dev/null) || rc=$?
              else
                (unset METACODES_LAUNCHER; exec "$phys/bin/metacodes" uninstall </dev/null) || rc=$?
              fi
              exit "$rc"
              ;;
          esac
          ;;
      esac
    fi
  fi
  canon_metask_home=""
  if [ -n "${METASK_HOME:-}" ]; then
    case "$METASK_HOME" in
      /*) ;;
      *) die "refused to uninstall: METASK_HOME ($METASK_HOME) is not a valid absolute path and cannot be verified safely" ;;
    esac
    canon_metask_home=$(resolve_physical_strict "$METASK_HOME") ||
      die "refused to uninstall $phys: could not safely verify overlap with the shared metask directory"
    if paths_overlap "$phys" "$canon_metask_home"; then
      die "refused to uninstall $phys: it overlaps the shared metask directory"
    fi
  fi
  canon_default_metask=""
  if [ -n "${HOME:-}" ]; then
    case "$HOME" in
      /*) ;;
      *) die "refused to uninstall: HOME ($HOME) is not a valid absolute path and cannot be verified safely" ;;
    esac
    canon_default_metask=$(resolve_physical_strict "$HOME/.metask") ||
      die "refused to uninstall $phys: could not safely verify overlap with the shared metask directory"
    if paths_overlap "$phys" "$canon_default_metask"; then
      die "refused to uninstall $phys: it overlaps the shared metask directory"
    fi
  fi
  processes=$(prefix_processes "$phys")
  sessions=$(printf '%s\n' "$processes" | awk '$1 == "session" {print $2}' | tr '\n' ' ')
  [ -z "$sessions" ] || die "processes still run from $phys (pids: $sessions); stop them first (open sessions)"
  recorded=$(sed -n 's/.*"state_root": *"\([^"]*\)".*/\1/p' "$record" | head -n 1)
  [ -n "$recorded" ] || die "refused to uninstall $phys: install record has an empty state_root; inspect and remove $phys manually"
  case "$recorded" in
    /*) state_norm=$(normalize_posix_path "$recorded") ;;
    *) state_norm=$(normalize_posix_path "$phys/$recorded") ;;
  esac
  if [ "$state_norm" = "/" ]; then
    state_entry_phys="/"
  else
    state_parent=$(dirname "$state_norm")
    state_leaf=$(basename "$state_norm")
    state_parent_phys=$(resolve_physical_strict "$state_parent") ||
      die "refused to uninstall $phys: could not safely resolve state_root ($recorded)"
    if [ "$state_parent_phys" = "/" ]; then
      state_entry_phys="/$state_leaf"
    else
      state_entry_phys="$state_parent_phys/$state_leaf"
    fi
  fi
  canon_state=$(resolve_physical_strict "$state_norm") ||
    die "refused to uninstall $phys: could not safely resolve state_root ($recorded)"
  if path_inside "$state_entry_phys" "$phys" || path_inside "$canon_state" "$phys"; then
    die "refused to uninstall $phys: state_root ($recorded) equals or contains the install prefix; inspect and remove $phys manually"
  fi
  outside_state=0
  inside_state=""
  if path_inside "$phys" "$state_entry_phys" || path_inside "$phys" "$canon_state"; then
    inside_state=$state_entry_phys
  else
    outside_state=1
  fi
  if [ -n "$inside_state" ]; then
    for shared_home in "$canon_metask_home" "$canon_default_metask"; do
      [ -n "$shared_home" ] || continue
      if paths_overlap "$canon_state" "$shared_home"; then
        die "refused to uninstall $phys: $inside_state overlaps the shared metask directory $shared_home; back up or unlink it before removing $phys manually"
      fi
    done
  fi
  if [ "$outside_state" = 1 ] && [ -d "$phys/state" ] && [ ! -L "$phys/state" ]; then
    legacy_entries=$(ls -Aq "$phys/state") || die "cannot inspect previous state in $phys/state; not removing the install"
    [ -z "$legacy_entries" ] || die "previous state remains in $phys/state; move it outside the install prefix or back it up and remove the original before uninstalling"
  fi
  check_protected_data "$phys"
  stop_tinykg_service "$phys" "$processes"
  running=$(P="$phys/"; SELF="$$"; export P SELF; ps -A -o pid= -o ppid= -o command= 2>/dev/null |
    awk '$1 != ENVIRON["SELF"] && $2 != ENVIRON["SELF"] && ENVIRON["P"] != "" && index($0, ENVIRON["P"]) {print $1}' | tr '\n' ' ')
  [ -z "$running" ] || die "processes still run from $phys (pids: $running); stop them first (open sessions)"
  if [ -n "$link" ]; then
    launcher="$link/$link_name"
    if [ -f "$launcher" ] && [ ! -L "$launcher" ] &&
       grep -qF '# metacodes launcher written by `metacodes install`' "$launcher" &&
       grep -qF "$phys/bin/metacodes" "$launcher"; then
      rm -f "$launcher"
      note "removed the launcher $launcher"
    elif [ -e "$launcher" ]; then
      note "left $launcher alone: it is not this install's launcher"
    fi
  fi
  cleanup_metacode_alias "$phys" "$link" "$link_name"
  rm -rf "$phys"
  if [ "$outside_state" = 1 ]; then
    note "removed $phys; its state root $recorded is outside it and kept"
  else
    note "removed $phys, including its state root"
  fi
}

main() {
  prefix=""
  link=""
  link_given=0
  link_name=""
  state_dir=""
  sdk=""
  want_sdk=""
  force=""
  allow_downgrade=""
  unit=""
  version=""
  dev=0
  uninstall=0
  source_dir=""
  base_given=0
  verbose=0
  base="https://github.com/$repo/releases"

  while [ $# -gt 0 ]; do
    case "$1" in
      --prefix) [ $# -ge 2 ] || die "--prefix needs a directory"; prefix=$2; shift 2 ;;
      --state-dir) [ $# -ge 2 ] || die "--state-dir needs a directory"; state_dir=$2; shift 2 ;;
      --sdk) [ $# -ge 2 ] || die "--sdk needs an archive or directory"; sdk=$2; shift 2 ;;
      --with-sdk) want_sdk=1; shift ;;
      --no-sdk) want_sdk=0; shift ;;
      --link) [ $# -ge 2 ] || die "--link needs a directory"; link=$2; link_given=1; shift 2 ;;
      --link-name) [ $# -ge 2 ] || die "--link-name needs a name"; link_name=$2; shift 2 ;;
      --no-link) link=""; link_given=1; shift ;;
      --force) force="--force"; shift ;;
      --allow-downgrade) allow_downgrade="--allow-downgrade"; shift ;;
      --version) [ $# -ge 2 ] || die "--version needs X.Y.Z"; version=$2; shift 2 ;;
      --dev) dev=1; shift ;;
      --uninstall) uninstall=1; shift ;;
      --verbose) verbose=1; shift ;;
      --source) [ $# -ge 2 ] || die "--source needs a checkout"; source_dir=$2; dev=1; shift 2 ;;
      --release-base) [ $# -ge 2 ] || die "--release-base needs a URL"; base=${2%/}; base_given=1; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option $1 (see --help)" ;;
      *) [ -z "$unit" ] || die "one release archive or unit, not two"; unit=$1; shift ;;
    esac
  done
  [ "$dev" = 0 ] || [ -z "$unit$version" ] || die "--dev builds from source; it takes no archive and no --version"
  [ -z "$unit" ] || [ -z "$version" ] || die "name an archive or a --version, not both"
  [ "$uninstall" = 0 ] || [ -z "$unit$version$sdk" ] || die "--uninstall takes no archive, --version or --sdk"
  if [ -z "$want_sdk" ]; then
    if [ "$dev" = 1 ] && [ -z "$sdk" ]; then want_sdk=0; else want_sdk=1; fi
  fi
  if [ "$dev" = 1 ]; then
    if [ -z "$source_dir" ]; then
      case "$0" in
        */*) source_dir=$(cd "$(dirname "$0")/.." && pwd) ;;
        *) die "--dev from a pipe needs --source <checkout>" ;;
      esac
    fi
    source_dir=$(cd "$source_dir" && pwd)
    [ -f "$source_dir/build.zig" ] && [ -f "$source_dir/release/manifest_contract.zig" ] || die "$source_dir is not a metacodes checkout"
    [ -f "$source_dir/scripts/kernel_pins.py" ] || die "$source_dir predates install.sh --dev (no scripts/kernel_pins.py); update it first"
    default_name=$(dev_name "$source_dir")
  else
    default_name="metacodes"
  fi
  if [ -z "${HOME:-}" ]; then
    [ -n "$prefix" ] && [ "$link_given" = 1 ] ||
      die "HOME is not set, so there is no default install directory or launcher directory; set HOME, or pass --prefix <dir> and --link <dir> (or --no-link)"
  fi
  [ "$link_given" = 1 ] || link="$HOME/.local/bin"
  link_name_given=${link_name:+1}
  : "${link_name:=$default_name}"
  # A development install is the checkout's: its prefix follows the checkout,
  # whatever the launcher is called, so a rerun finds it again. Side-by-side
  # releases are told apart by their launcher names instead.
  if [ "$dev" = 1 ]; then
    : "${prefix:=${HOME}/.local/opt/$default_name}"
  else
    : "${prefix:=${HOME}/.local/opt/$link_name}"
  fi
  if [ -z "$link_name_given" ] && [ -n "$link" ]; then
    kept_name=$(existing_launcher "$prefix" "$link")
    if [ -n "$kept_name" ] && [ "$kept_name" != "$link_name" ]; then
      [ "$uninstall" = 1 ] || note "keeping this install's launcher name \`$kept_name\` (--link-name to change it)"
      link_name=$kept_name
    fi
  fi

  if [ "$uninstall" = 1 ]; then
    uninstall
    return
  fi

  work=$(mktemp -d "${TMPDIR:-/tmp}/metacodes-install.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  trap 'exit 130' INT TERM

  # Plain assignments throughout: `set -e` stops on a failed command
  # substitution only there, not inside the arguments of another command.
  if [ "$dev" = 1 ]; then
    target=$(host_target)
    unit="$source_dir/zig-out/dev-unit"
    build_from_source "$source_dir" "$unit" "$target"
  elif [ -z "$unit" ]; then
    target=$(host_target)
    if [ -z "$version" ]; then
      version=$(latest_tag "$base") || die "could not find the latest release at $base (pass --version X.Y.Z)"
    fi
    if [ "$verbose" = 1 ]; then
      note "metacodes $version for $target from $base"
    else
      note "downloading metacodes $version..."
    fi
    fetch "$base/download/$version/metacodes-$version-SHA256SUMS" "$work/SHA256SUMS" ||
      die "release $version has no metacodes-$version-SHA256SUMS at $base"
    asset="metacodes-$version-$target.tar.gz"
    if can_unpack_xz && awk -v n="metacodes-$version-$target.tar.xz" '$2==n {found=1} END {exit !found}' "$work/SHA256SUMS"; then
      asset="metacodes-$version-$target.tar.xz"
    fi
    unit=$(download_asset "$base" "$version" "$asset" "$work/SHA256SUMS")
    if [ -z "$sdk" ] && [ "$want_sdk" = 1 ]; then
      sdk_name=$(awk -v t="-$target.tar.gz" '$2 ~ /^metask-agentcore-/ && substr($2, length($2) - length(t) + 1) == t {print $2; exit}' "$work/SHA256SUMS")
      if [ -n "$sdk_name" ]; then
        sdk=$(download_asset "$base" "$version" "$sdk_name" "$work/SHA256SUMS")
      else
        detail "release $version carries no AgentCore SDK for $target; installing without it"
      fi
    fi
  fi

  root=$(unpack "$unit" cli)
  [ -x "$root/bin/metacodes" ] || die "$root/bin/metacodes is missing; is this a metacodes release unit?"
  # Releases before the installer (manifest v1) have no `install` command, and
  # their executable would take the word as a prompt: refuse them here.
  if ! grep -q '"name": *"metacodes-cli"' "$root/manifest.json" ||
     ! grep -Eq '"schema_version": *2[,}[:space:]]' "$root/manifest.json"; then
    die "this release unit predates \`metacodes install\` (manifest v1); use a release that ships it, or --dev"
  fi
  sdk_root=""
  if [ -n "$sdk" ] && [ "$want_sdk" = 1 ]; then
    sdk_root=$(unpack "$sdk" sdk)
  fi

  # A unit refuses to replace a newer install with an older version, but only
  # units released after 0.5.0 carry that check (their `install --help` names
  # --allow-downgrade). For an earlier unit this script makes the same check;
  # a unit that carries it decides for itself. The same help says whether the
  # unit can record where it came from (--release-base, --checkout), which
  # releases up to 0.7.0 cannot.
  unit_help=$(probe_help "$root/bin/metacodes") ||
    die "the program in this package cannot run on this machine: \`metacodes install --help\` failed twice ($unit_help); nothing was changed"
  unit_guards=0
  case "$unit_help" in *--allow-downgrade*) unit_guards=1 ;; esac
  unit_sources=0
  case "$unit_help" in *--release-base*) unit_sources=1 ;; esac
  if [ "$unit_guards" = 0 ] && [ -f "$prefix/etc/metacodes/install.json" ]; then
    unit_version=$(json_version "$root/manifest.json")
    installed_version=$(json_version "$prefix/etc/metacodes/install.json")
    if [ -n "$unit_version" ] && [ -n "$installed_version" ] &&
       version_older "$unit_version" "$installed_version"; then
      [ -n "$allow_downgrade" ] || [ -n "$force" ] ||
        die "$prefix holds metacodes $installed_version, newer than $unit_version; pass --allow-downgrade to replace it with this older one, or choose another --prefix"
      note "replacing metacodes $installed_version with the older $unit_version"
    fi
  fi

  set -- install --prefix "$prefix" --upgrade
  if [ -n "$state_dir" ]; then
    set -- "$@" --state-dir "$state_dir"
  elif [ "$dev" = 0 ] && [ "$link_name" = metacodes ] && [ -n "${HOME:-}" ] && [ "$prefix" = "$HOME/.local/opt/metacodes" ]; then
    case "$unit_help" in *--shared-state*) set -- "$@" --shared-state ;; esac
  fi
  if [ -n "$sdk_root" ]; then
    set -- "$@" --sdk "$sdk_root"
  else
    case "$unit_help" in *--no-sdk*) set -- "$@" --no-sdk ;; esac
  fi
  if [ -n "$link" ]; then
    set -- "$@" --link "$link" --link-name "$link_name"
  else
    case "$unit_help" in *--no-alias*) set -- "$@" --no-alias ;; esac
  fi
  [ -n "$force" ] && set -- "$@" --force
  # Only a unit that knows the option gets it; an earlier one rejects it as
  # unknown (and was already checked above).
  [ -n "$allow_downgrade" ] && [ "$unit_guards" = 1 ] && set -- "$@" --allow-downgrade
  if [ "$verbose" = 1 ]; then
    case "$unit_help" in *--verbose*) set -- "$@" --verbose ;; esac
  fi
  if [ "$unit_sources" = 1 ]; then
    if [ "$dev" = 1 ]; then
      set -- "$@" --checkout "$source_dir"
    elif [ "$base_given" = 1 ]; then
      set -- "$@" --release-base "$base"
    fi
  fi

  "$root/bin/metacodes" "$@" </dev/null
  if [ "$dev" = 1 ] && [ ! -e "$prefix/libexec/metacodes/metacodes-lean-kernel" ]; then
    note "the Lean kernel is not installed; to add it, run: $prefix/bin/metacodes lean install --from $unit-lean"
  fi

  # An existing default state (from a development build or an older install)
  # is never merged in silently; say how to reuse it.
  if [ -z "$state_dir" ] && [ -n "${HOME:-}" ] && [ -f "$HOME/.metacodes/auth.json" ]; then
    installed_root=$(sed -n 's/.*"state_root": *"\([^"]*\)".*/\1/p' "$prefix/etc/metacodes/install.json" | head -n 1)
    case "$installed_root" in
      /*) ;;
      *) installed_root="$(cd "$prefix" && pwd -P)/${installed_root:-state}" ;;
    esac
    if [ ! -f "$installed_root/auth.json" ] && [ ! -f "$installed_root/config.json" ]; then
      detail "this install keeps its own state in $installed_root (empty, so sign in once)."
      detail "to reuse ~/.metacodes instead, rerun with --state-dir ~/.metacodes, or copy"
      detail "config.json, auth.json and models.toml from ~/.metacodes into $installed_root."
    fi
  fi
  if [ -n "$link" ]; then
    case ":${PATH}:" in
      *":${link}:"*) ;;
      *) note "to run \`$link_name\` by name, add $link to your PATH" ;;
    esac
    # Another command of the same name on PATH shadows this launcher or is
    # shadowed by it; either way the user should know which one runs.
    resolved=$(command -v "$link_name" 2>/dev/null || true)
    if [ -n "$resolved" ] && [ "$resolved" != "$link/$link_name" ]; then
      note "\`$link_name\` runs $resolved, which comes before $link on PATH"
    fi
    old_ifs=$IFS; IFS=:; set -f
    for entry in $PATH; do
      [ -n "$entry" ] && [ "$entry" != "$link" ] && [ "$entry/$link_name" != "$resolved" ] &&
        [ -x "$entry/$link_name" ] || continue
      detail "$entry/$link_name is also on PATH; \`$link_name\` does not run it"
    done
    set +f; IFS=$old_ifs
  fi
}

main "$@"
