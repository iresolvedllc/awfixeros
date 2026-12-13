#!/usr/bin/env bash
# Build: 631.1-4ae206fc3d8ab3d1495f8fa2a436f0852ab325e8
# Installs the Linear local coding worker from a release channel and runs it in the background
# whenever you log in. Run it again to update or to switch channels.
#
#   curl -fsSL https://releases.linear.app/local-coding-worker/install.sh | bash
#   curl -fsSL https://releases.linear.app/local-coding-worker/install.sh | bash -s -- --channel beta
#
# The release publish job uploads this file, and the same bytes in installer.json, a signed envelope
# that the desktop app verifies before it runs them. This script verifies the channel manifest's
# ECDSA signature against the pinned Cloud KMS public key, checks the downloaded archive's size and
# SHA-256, and verifies the unpacked executable: Linear's Developer ID signature on macOS, or the
# detached Cloud KMS signature on Linux.
#
# The script owns the install. While it holds the installation lock, it logs in, stops the
# background worker, moves the installed app aside, puts the new app in place (~/Applications on
# macOS, ~/.local/share on Linux), and has the worker in it save the settings and register its
# background service: a LaunchAgent on macOS, a systemd user service on Linux. If a step after the
# stop fails, it puts the earlier app back and starts the earlier worker again. The worker's
# `installer` steps run the parts that need the worker's own code. Once the install is in place, the
# script waits for the new worker to connect to Linear and shows the errors from its log, so a
# worker that Linear refuses, such as for a disabled feature flag, does not fail out of sight.
#
# Every manifest value is still checked against a strict pattern before use, because Bash runs
# command substitutions it finds in arithmetic. System tools for downloading, verifying, hashing,
# and unpacking are resolved from standard OS directories rather than $PATH.

set -euo pipefail

releases_url=https://releases.linear.app/local-coding-worker
# Cloud KMS signing key version and its pinned EC P-256 public key (must match ReleaseMetadata.ts).
release_key_id='projects/linear-1/locations/us-east1/keyRings/code-signing-keyring/cryptoKeys/local-coding-worker-manifests/cryptoKeyVersions/1'
release_public_key='-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE4fvAn5V7ZHGyB0r5c02/sjpKbw4I
Re8l8JyN0pab0DGWsfNiiIZKNKj6EEdycOXjKw1xTV6flZ3Ix0gDfKb4Tg==
-----END PUBLIC KEY-----'
# Developer ID Application certificates from Linear's Apple team.
requirement='anchor apple generic and certificate leaf[subject.OU] = "7VZ2S3V9RV"'
# How long the script waits for the new background worker to connect to Linear before it leaves it to keep trying.
start_timeout=60

# Where the platform keeps its app, set by `detect_platform`.
os=
app_name=
apps_dir=
worker_path=
archive_extension=
# The background worker's log, at the path that its WorkerPlatform names.
log_file=

# State that `finish` reads when the script exits.
work_dir=
worker=
app=
staged=
# Set from the stop of the earlier worker until the new background service is registered.
installing=
was_running=
app_backup=
# Exit status for a signal that arrived while signals were deferred.
canceled=

fail() {
  echo "error: $1" >&2
  exit 1
}

system_path=/usr/bin:/bin:/usr/sbin:/sbin

# Prints the absolute path to a system tool in standard OS directories rather than searching $PATH,
# or returns 1 if it is not installed there.
system_tool() {
  local name=$1 dir
  for dir in /usr/bin /bin /usr/sbin /sbin; do
    if [[ -x $dir/$name ]]; then
      printf '%s\n' "$dir/$name"
      return 0
    fi
  done
  return 1
}

# Runs a system tool resolved from standard OS directories with PATH restricted to those
# directories so helper binaries it spawns (such as gzip under tar) cannot come from an untrusted $PATH.
run_system() {
  local name=$1 cmd
  shift
  cmd=$(system_tool "$name") || fail "Required system tool not found: $name"
  PATH=$system_path "$cmd" "$@"
}

# Puts the earlier installation back after a failed install. The installation lock on descriptor 3
# lasts until the script exits.
finish() {
  local status=$?
  [[ -z $canceled ]] || status=$canceled
  # Puts back whatever it can, and a second Ctrl-C does not cut that short.
  set +e
  trap '' HUP INT TERM
  if [[ -n $installing ]] && ! roll_back; then
    echo "error: The install failed, and the earlier installation could not be put back" >&2
  fi
  [[ -z $staged ]] || run_system rm -rf "$staged"
  [[ -z $work_dir ]] || run_system rm -rf "$work_dir"
  exit "$status"
}

# Ends the script through `finish` when a signal arrives.
cancel_on_signals() {
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# Records a signal instead of acting on it. Bash runs a trap only after the step it waits for
# exits, so a step that stops the earlier worker or registers the new one always finishes, and
# the script updates what `finish` puts back before it acts on the signal.
defer_signals() {
  trap 'canceled=129' HUP
  trap 'canceled=130' INT
  trap 'canceled=143' TERM
}

# Acts on a signal that arrived while signals were deferred.
honor_signals() {
  cancel_on_signals
  [[ -z $canceled ]] || exit "$canceled"
}

# Stops a background service that the failed install may have registered, puts the earlier app back,
# and starts the earlier worker again if it was running. The new app may fail to launch, so the
# earlier app comes back either way. Returns failure if the new app's service may still be registered.
roll_back() {
  local stopped=
  installer "$worker" stop >/dev/null && stopped=1
  restore "$app" "$app_backup" || return
  if [[ $was_running == stopped ]]; then
    # Registers the earlier app from scratch, which also replaces the new app's registration.
    installer "$worker" restart
  elif [[ -z $stopped ]]; then
    # The earlier app, if any, can unregister what the new app may have registered.
    [[ $app_backup != absent ]] && installer "$worker" stop >/dev/null
  fi
}

# Runs an `installer` step of executable $1 without the descriptor that holds the installation
# lock, so a process that a step starts cannot keep the lock after the script exits.
installer() {
  "$1" installer "${@:2}" 3>&-
}

# Prints the device of the script's controlling terminal, such as /dev/ttys003, or returns 1 if it has none that it can
# read. The worker gets the terminal by this name, not as /dev/tty: macOS kqueue rejects a descriptor opened through
# that alias with EINVAL, and the worker, a Bun program, polls its standard input with kqueue.
terminal_device() {
  local name
  name=$(run_system ps -o tty= -p $$ 2>/dev/null) || return 1
  name=${name//[[:space:]]/}
  [[ -n $name && $name != \?* ]] || return 1
  [[ $name == /dev/* ]] || name=/dev/$name
  [[ -c $name ]] && (exec <"$name") 2>/dev/null || return 1
  printf '%s\n' "$name"
}

# Moves app $1 into a new directory in the worker's state and prints the directory, or `absent` if
# the app does not exist. A worker that runs from the app keeps running.
back_up() {
  if [[ ! -e $1 ]]; then
    echo absent
    return
  fi
  local copy
  copy=$(run_system mktemp -d "$root/backup.XXXXXX") && run_system mv "$1" "$copy/" && printf '%s\n' "$copy"
}

# Puts app $1 back as `back_up` found it, from the directory $2. Does nothing if no copy was taken.
restore() {
  case $2 in
    '') ;;
    absent) run_system rm -rf "$1" ;;
    *) run_system rm -rf "$1" && run_system mv "$2/${1##*/}" "$1" && run_system rmdir "$2" ;;
  esac
}

# Removes directory $1 that `back_up` made. A leftover copy is harmless, so this never fails an
# install that succeeded.
discard() {
  case $1 in
    '' | absent) ;;
    *) run_system rm -rf "$1" || true ;;
  esac
}

# Returns success if dotted version $1 is at least $2.
version_at_least() {
  local IFS=.
  local -a have=($1) need=($2)
  local index
  for index in 0 1 2; do
    if ((${have[index]:-0} != ${need[index]:-0})); then
      ((${have[index]:-0} > ${need[index]:-0}))
      return
    fi
  done
}

# Prints a value from a JSON file if it matches the extended regular expression $3, or fails.
field() {
  local value label=${4:-The release manifest}
  if [[ $os == darwin ]]; then
    value=$(/usr/bin/plutil -extract "$2" raw -o - "$1" 2>/dev/null) || fail "$label has no $2"
  else
    value=$(manifest_value "$1" "$2") || fail "$label has no $2"
  fi
  [[ $value =~ $3 ]] || fail "$label has an invalid $2"
  printf '%s\n' "$value"
}

# Fails unless file $1 is a signed envelope from the pinned Cloud KMS key, writes its verified
# payload bytes to file $2, and fails with a message naming $3 otherwise.
#
# Checks that the envelope has one payload, signature, and keyId, in the order that the release
# tooling writes them. JSON readers differ on a repeated or escaped key: plutil and the desktop app
# take the last payload, `manifest_value` the first. An envelope with two could pass one check with
# one payload and install from the other.
verify_envelope() {
  local envelope_file=$1 payload_out=$2 label=$3
  local text quoted='"[A-Za-z0-9+/]+=*"' gap='[[:space:]]*'
  local pattern="^\\{$gap\"payload\"$gap:$gap$quoted$gap,$gap\"signature\"$gap:$gap$quoted$gap,$gap\"keyId\"$gap:$gap\"[A-Za-z0-9/._-]+\"$gap\\}$gap\$"
  text=$(<"$envelope_file")
  [[ $text =~ $pattern ]] || fail "$label isn't a signed release manifest"

  local key_id decode=-d openssl_cmd sig_file key_file
  key_id=$(field "$envelope_file" keyId '^[A-Za-z0-9/._-]+$' "$label")
  [[ $key_id == "$release_key_id" ]] || fail "$label is signed with an unexpected key"

  [[ $os == linux ]] || decode=-D
  sig_file="$work_dir/envelope.sig"
  key_file="$work_dir/release-key.pem"
  field "$envelope_file" payload '^[A-Za-z0-9+/]+=*$' "$label" | run_system base64 "$decode" >"$payload_out" ||
    fail "$label has an invalid payload"
  field "$envelope_file" signature '^[A-Za-z0-9+/]+=*$' "$label" | run_system base64 "$decode" >"$sig_file" ||
    fail "$label has an invalid signature"
  printf '%s\n' "$release_public_key" >"$key_file"

  openssl_cmd=$(system_tool openssl) || fail "openssl is required to verify $label"
  "$openssl_cmd" dgst -sha256 -verify "$key_file" -signature "$sig_file" "$payload_out" >/dev/null 2>&1 ||
    fail "$label has an invalid signature"
  run_system rm -f "$sig_file"
}

# Verifies the unpacked Linux worker executable and its detached Cloud KMS signature.
verify_linux_app() {
  local app_dir=$1
  local bin="$app_dir/$worker_path"
  local sig="$app_dir/linear-local-coding-worker.sig"
  [[ ! -L $bin && -f $bin && -x $bin ]] || fail "The downloaded worker executable is missing or invalid"
  [[ ! -L $sig && -f $sig ]] || fail "The worker executable's signature is missing or invalid"
  local sig_payload="$work_dir/executable-signature.json"
  local sig_label="The worker executable's signature"
  verify_envelope "$sig" "$sig_payload" "$sig_label"
  local sig_kind sig_schema sig_sha256 sig_size
  sig_kind=$(field "$sig_payload" kind '^[a-z]+$' "$sig_label")
  [[ $sig_kind == executable ]] || fail "$sig_label has an invalid kind"
  sig_schema=$(field "$sig_payload" schemaVersion '^[0-9]+$' "$sig_label")
  [[ $sig_schema == 1 ]] || fail "Unsupported worker executable signature; download a newer install script"
  sig_sha256=$(field "$sig_payload" sha256 '^[0-9a-f]{64}$' "$sig_label")
  sig_size=$(field "$sig_payload" size '^[1-9][0-9]{0,11}$' "$sig_label")
  [[ $(run_system wc -c <"$bin" | run_system tr -d ' ') == "$sig_size" ]] ||
    fail "The worker executable does not have the signed size"
  [[ $(sha256_of "$bin") == "$sig_sha256" ]] ||
    fail "The worker executable does not have the signed SHA-256"
}

# Prints a value from the channel envelope or manifest in file $1, with the path names that plutil
# takes. `release.artifacts` prints the array's length, as plutil does. Linux has no tool that every
# distribution installs for this, so this reads only what these files hold: `field` then checks the
# value, and artifacts are the only objects in the array and hold no other objects.
manifest_value() {
  local text path=$2 artifact_pattern='\{[^{}]*\}' count=0
  text=$(<"$1")
  if [[ $path == release.* ]]; then
    text=${text#*\"release\":}
    path=${path#release.}
  fi
  if [[ $path == artifacts* ]]; then
    text=${text#*\"artifacts\":[}
    text=${text%%]*}
    local wanted= rest=${path#artifacts}
    rest=${rest#.}
    [[ -z $rest ]] || wanted=${rest%%.*}
    while [[ $text =~ $artifact_pattern ]]; do
      if [[ $count == "$wanted" ]]; then
        text=${BASH_REMATCH[0]}
        path=${rest#*.}
        count=found
        break
      fi
      text=${text#*"${BASH_REMATCH[0]}"}
      count=$((count + 1))
    done
    if [[ -z $rest ]]; then
      printf '%s\n' "$count"
      return
    fi
    [[ $count == found ]] || return 1
  fi
  local value_pattern="\"$path\"[[:space:]]*:[[:space:]]*(\"([^\"]*)\"|([0-9]+))"
  [[ $text =~ $value_pattern ]] || return 1
  printf '%s\n' "${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
}

# Returns an XDG base directory when set to an absolute path, otherwise the default.
xdg_dir() {
  local value=$1 fallback=$2
  if [[ $value == /* ]]; then
    value=${value%/}
    printf '%s\n' "${value:-/}"
  else
    printf '%s\n' "$fallback"
  fi
}

# Sets the platform's release name in `platform`, and what the rest of the script needs to know
# about it, or fails if the worker can't run here.
detect_platform() {
  case $(run_system uname -s) in
    Darwin)
      os=darwin
      app_name='Linear Coding Worker.app'
      apps_dir=$HOME/Applications
      worker_path=Contents/MacOS/linear-local-coding-worker
      archive_extension=zip
      log_file=$HOME/Library/Logs/Linear/local-coding-worker.log
      # A shell running under Rosetta on Apple silicon still gets the native build.
      if [[ $(run_system uname -m) == arm64 || $(/usr/sbin/sysctl -n sysctl.proc_translated 2>/dev/null) == 1 ]]; then
        platform=darwin-arm64
      else
        platform=darwin-x64
      fi
      ;;
    Linux)
      os=linux
      app_name=linear-coding-worker
      apps_dir=$(xdg_dir "${XDG_DATA_HOME:-}" "$HOME/.local/share")
      worker_path=linear-local-coding-worker
      archive_extension=tar.gz
      local xdg_state_home
      xdg_state_home=$(xdg_dir "${XDG_STATE_HOME:-}" "$HOME/.local/state")
      log_file=$xdg_state_home/linear/local-coding-worker.log
      case $(run_system uname -m) in
        aarch64 | arm64) platform=linux-arm64 ;;
        x86_64) platform=linux-x64 ;;
        *) fail "The local coding worker runs only on arm64 and x64, not $(run_system uname -m)" ;;
      esac
      system_version >/dev/null
      command -v systemctl >/dev/null || fail "The background worker needs systemd, which this computer does not have"
      # Shells from su or sudo leave this out, though the user's service manager still runs at this path.
      export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(run_system id -u)}
      systemctl --user show-environment >/dev/null 2>&1 ||
        fail "Could not reach your systemd user session. Log in as this user directly rather than with su or sudo, or run: sudo loginctl enable-linger $(run_system id -un)"
      ;;
    *) fail "The local coding worker runs only on macOS and Linux" ;;
  esac
}

# Prints the version that a release's minimumOsVersion applies to: glibc's on Linux, since release
# builds run on any distribution with a new enough one.
system_version() {
  if [[ $os == darwin ]]; then
    /usr/bin/sw_vers -productVersion
    return
  fi
  local getconf_cmd version
  getconf_cmd=$(system_tool getconf) && version=$("$getconf_cmd" GNU_LIBC_VERSION 2>/dev/null) &&
    [[ $version =~ ^glibc\ ([0-9]+(\.[0-9]+)*)$ ]] ||
    fail "The local coding worker needs glibc. Distributions that use musl, such as Alpine, are not supported."
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# Prints the SHA-256 of file $1.
sha256_of() {
  if [[ $os == darwin ]]; then
    /usr/bin/shasum -a 256 "$1" | run_system cut -d ' ' -f 1
  else
    run_system sha256sum "$1" | run_system cut -d ' ' -f 1
  fi
}

# Copies app directory $1 to the path $2, which does not exist yet.
copy_app() {
  if [[ $os == darwin ]]; then
    /usr/bin/ditto "$1" "$2"
  else
    run_system cp -pR "$1" "$2"
  fi
}

# Everything runs from main, so a partly downloaded script runs nothing.
main() {
  local channel=prod manifest_file= non_interactive=
  while (($# > 0)); do
    case $1 in
      --channel)
        (($# > 1)) || fail "--channel needs a value"
        channel=$2
        shift 2
        ;;
      --config)
        # Ignored. Desktop builds that shipped before the worker dropped custom settings files pass the file an earlier
        # install saved. Remove this once those builds are gone.
        (($# > 1)) || fail "--config needs a value"
        shift 2
        ;;
      --manifest)
        # A channel envelope that the caller downloaded and checked, used instead of downloading one.
        (($# > 1)) && [[ -n $2 ]] || fail "--manifest needs a value"
        manifest_file=$2
        shift 2
        ;;
      --non-interactive)
        non_interactive=1
        shift
        ;;
      -h | --help)
        echo "Usage: install.sh [--channel alpha|beta|prod] [--manifest <channel envelope>] [--non-interactive]"
        return
        ;;
      *) fail "Unknown argument: $1" ;;
    esac
  done
  [[ $channel == alpha || $channel == beta || $channel == prod ]] || fail "Unknown channel $channel; expected alpha, beta, or prod"

  local platform
  detect_platform

  trap finish EXIT
  cancel_on_signals
  if [[ $os == darwin ]]; then
    work_dir=$(run_system mktemp -d)
  else
    # The script runs the downloaded worker, and /tmp may not allow that on a hardened server.
    (umask 077 && run_system mkdir -p "$HOME/.linear/local-coding-worker")
    work_dir=$(run_system mktemp -d "$HOME/.linear/local-coding-worker/download.XXXXXX")
  fi

  echo "Checking the $channel channel..."
  if [[ -n $manifest_file ]]; then
    run_system cp "$manifest_file" "$work_dir/channel.json" || fail "Could not read the manifest $manifest_file"
  else
    run_system curl -fsSL "$releases_url/channels/$channel.json" -o "$work_dir/channel.json" ||
      fail "Could not download the $channel channel. It may not have a release yet."
  fi
  local manifest="$work_dir/manifest.json"
  verify_envelope "$work_dir/channel.json" "$manifest" "The $channel channel's manifest"
  local schema_version manifest_channel
  schema_version=$(field "$manifest" schemaVersion '^[0-9]+$')
  [[ $schema_version == 1 ]] || fail "Unsupported release manifest; download a newer install script"
  manifest_channel=$(field "$manifest" channel '^[a-z]+$')
  [[ $manifest_channel == "$channel" ]] || fail "The $channel channel points at a manifest for another channel"

  local count index artifact=
  # The array's length. A manifest can list platforms that this script doesn't know, with any name. Their other
  # values go unread.
  count=$(field "$manifest" release.artifacts '^[0-9]{1,2}$')
  for ((index = 0; index < count; index++)); do
    if [[ $(field "$manifest" "release.artifacts.$index.platform" '^[A-Za-z0-9._/-]+$') == "$platform" ]]; then
      artifact=release.artifacts.$index
    fi
  done
  [[ -n $artifact ]] || fail "The $channel release has no $platform build"

  local build_id archive sha256 size minimum_os
  build_id=$(field "$manifest" release.buildId '^[1-9][0-9]*\.[1-9][0-9]*-[0-9a-f]{40}$')
  archive=$(field "$manifest" "$artifact.path" "^linear-local-coding-worker-$platform\.${archive_extension//./\\.}$")
  sha256=$(field "$manifest" "$artifact.sha256" '^[0-9a-f]{64}$')
  size=$(field "$manifest" "$artifact.size" '^[1-9][0-9]{0,11}$')
  minimum_os=$(field "$manifest" "$artifact.minimumOsVersion" '^(0|[1-9][0-9]{0,3})(\.(0|[1-9][0-9]{0,3})){0,2}$')
  local system_name=macOS
  [[ $os == darwin ]] || system_name=glibc
  version_at_least "$(system_version)" "$minimum_os" ||
    fail "This release needs $system_name $minimum_os or later"

  echo "Downloading build $build_id for $platform..."
  local download="$work_dir/worker.$archive_extension"
  run_system curl -fsSL "$releases_url/releases/$build_id/$archive" -o "$download"
  [[ $(run_system wc -c <"$download" | run_system tr -d ' ') == "$size" ]] ||
    fail "The download does not have the expected size"
  [[ $(sha256_of "$download") == "$sha256" ]] ||
    fail "The download does not have the expected SHA-256"
  run_system mkdir "$work_dir/worker"
  if [[ $os == darwin ]]; then
    /usr/bin/ditto -x -k "$download" "$work_dir/worker"
  else
    run_system tar -xzf "$download" -C "$work_dir/worker"
  fi
  local downloaded="$work_dir/worker/$app_name"
  # A channel can point at a build from before the app, such as after a rollback.
  [[ -d $downloaded ]] ||
    fail "Build $build_id on the $channel channel is too old to install this way. Try again after the channel moves to a newer build."
  if [[ $os == darwin ]]; then
    # Checks the app's own signature and every executable in it.
    /usr/bin/codesign --verify --deep --strict -R="$requirement" "$downloaded" 2>/dev/null ||
      fail "The app does not carry Linear's signature"
  else
    verify_linux_app "$downloaded"
  fi
  worker="$downloaded/$worker_path"
  "$worker" --help >/dev/null || fail "The downloaded worker does not run on this computer"

  install_worker "$downloaded" "$channel" "$non_interactive"
}

# Installs the downloaded app $1 for channel $2 and registers its background service.
install_worker() {
  local root="$HOME/.linear/local-coding-worker"
  app="$apps_dir/$app_name"

  # The script keeps the lock file open on descriptor 3 until it exits, and the lock step locks
  # that open file. The lock belongs to the open file, so it outlasts the step. Installs,
  # uninstalls, and updates take the same lock. The file is never removed or replaced.
  (umask 077 && run_system mkdir -p "$root" && run_system touch "$root/install.lock")
  exec 3>>"$root/install.lock"
  local lock_status
  lock_status=$(installer "$worker" lock <&3) || fail "Could not lock the local coding worker's installation"
  case $lock_status in
    locked) ;;
    busy) fail "Another install or uninstall of the local coding worker is running. Try again once it finishes." ;;
    *) fail "Could not lock the local coding worker's installation" ;;
  esac

  # Logs in and runs interactive agent setup before anything changes, so a canceled setup leaves the earlier worker
  # running. When piped from curl, stdin is the script, so attach the terminal if the caller is in an interactive one.
  local terminal
  if [[ -n ${3:-} || -n ${LINEAR_NON_INTERACTIVE:-} ]]; then
    installer "$worker" prepare --no-tui
  elif [[ -t 0 ]]; then
    installer "$worker" prepare
  elif [[ -t 1 && -t 2 ]] && terminal=$(terminal_device); then
    installer "$worker" prepare <"$terminal"
  else
    installer "$worker" prepare
  fi

  defer_signals
  installer "$worker" stop >"$work_dir/stop"
  read -r was_running <"$work_dir/stop" || true
  installing=1
  honor_signals

  app_backup=$(back_up "$app")

  run_system mkdir -p "$apps_dir"
  staged=$(run_system mktemp -d "$root/staged.XXXXXX")
  copy_app "$1" "$staged/$app_name"
  run_system mv "$staged/$app_name" "$app"

  # The new background worker starts as soon as it is registered, and only what it adds to the log is its own.
  local log_offset log_start_ms
  log_offset=$(run_system wc -c 2>/dev/null <"$log_file" | run_system tr -d ' ') || log_offset=0
  log_start_ms=$(run_system date +%s 2>/dev/null) && log_start_ms=$((log_start_ms * 1000)) || log_start_ms=0
  run_system rm -f "$root/startup-status"

  defer_signals
  local registered=
  installer "$app/$worker_path" register --channel "$2" >"$work_dir/register" &&
    registered=1
  if [[ -n $registered ]]; then
    installing=
    discard "$app_backup"
  fi
  # Shows the step's report, or its error, once the script knows whether it keeps the install.
  # Output that fails, such as to a closed terminal, does not change that.
  run_system cat "$work_dir/register" >&2 || true
  honor_signals
  [[ -n $registered ]] || exit 1

  await_start "${log_offset:-0}" "${log_start_ms:-0}"
}

# Waits for the background worker that the install started to connect to Linear. Prefers the worker's startup-status
# file (which works regardless of LOG_LEVEL or log rotation) and falls back to reading what the worker adds to its log
# after byte $1. Shows any errors logged since start. Fails when the worker exits with an error, or
# when it has not connected after `start_timeout` seconds. Either way the install stays and the background service keeps
# starting the worker again.
await_start() {
  local offset=$1 start_ms=${2:-0}
  local output='' outcome='' waited=0 current_size=0 startup_status=''
  local status_file="$HOME/.linear/local-coding-worker/startup-status"
  say "Waiting for the worker to connect to Linear. Press Ctrl-C to stop waiting; the worker stays installed."
  # Checks once more after the last wait, so a worker that connects during it counts.
  while true; do
    current_size=$(run_system wc -c 2>/dev/null <"$log_file" | run_system tr -d ' ') || current_size=0
    if ((current_size < offset)); then
      if ((start_ms > 0)); then
        output=$(filter_log_since "$start_ms" <"$log_file" 2>/dev/null) || output=
      else
        output=$(run_system tail -c +1 "$log_file" 2>/dev/null) || output=
      fi
    else
      output=$(run_system tail -c "+$((offset + 1))" "$log_file" 2>/dev/null) || output=
    fi
    if [[ -r $status_file ]]; then
      read -r startup_status <"$status_file" || startup_status=
      case $startup_status in
        connected | failed)
          outcome=$startup_status
          break
          ;;
      esac
    fi
    if has_log_entry "local coding worker exited with an error" <<<"$output"; then
      outcome=failed
      break
    fi
    if has_log_entry "worker registered" <<<"$output"; then
      outcome=connected
      break
    fi
    ((waited < start_timeout)) || break
    sleep 1
    waited=$((waited + 1))
  done

  local errors
  errors=$(error_entries <<<"$output")
  case $outcome in
    failed)
      say "error: The worker is installed, but it stopped with this error. It starts again on its own, and logs to $log_file"
      say "$errors"
      exit 1
      ;;
    connected) say "The worker connected to Linear." ;;
    *)
      say "error: The worker is installed, but it did not connect to Linear within $start_timeout seconds. It keeps trying in the background, and logs to $log_file"
      [[ -z $errors ]] || say "It logged these errors:"$'\n'"$errors"
      exit 1
      ;;
  esac
  [[ -z $errors || $outcome == failed ]] || say "It logged these errors:"$'\n'"$errors"
}

# Keeps only JSON log entries written at or after $1 milliseconds since the Unix epoch. Used when startup log
# truncation shrinks the log below the pre-register byte offset, so retained historical entries cannot match.
filter_log_since() {
  local start_ms=$1
  run_system awk -v start_ms="$start_ms" '
    /^[{]"level":[0-9]+,"time":[0-9]+,/ {
      line = $0
      sub(/^[{]"level":[0-9]+,"time":/, "", line)
      sub(/,.*/, "", line)
      if (line + 0 >= start_ms + 0) {
        print
      }
    }
  '
}

# Returns success if the log on standard input has an entry with message $1. The worker writes JSON lines, with `msg`
# last. Builds that another channel may still serve write pino-pretty entries like `[12:34:56.789] INFO (123): message`.
has_log_entry() {
  run_system grep -qE -e "\"msg\":\"$1\"}\$" -e "^\[[^]]*\] [A-Z]+ \([0-9]+\): $1\$"
}

# Prints the error entries of the log on standard input. JSON entries are shown without their time, process, and host;
# pino-pretty entries with the indented fields that follow their first line.
error_entries() {
  run_system awk '
    /^[{]"level":(50|60),"time":[0-9]+,"pid":[0-9]+,"hostname":"[^"]*",/ {
      sub(/^[{]"level":[0-9]+,"time":[0-9]+,"pid":[0-9]+,"hostname":"[^"]*",/, "{")
      print
    }
    /^\[[^]]*\] [A-Z]+ \(/ { shown = $0 ~ /^\[[^]]*\] (ERROR|FATAL) \(/ }
    !/^\[/ && !/^[[:space:]]/ { shown = 0 }
    shown
  '
}

# Shows a line to the user. Output that fails, such as to a closed terminal, does not change the install's outcome.
say() {
  printf '%s\n' "$1" >&2 || true
}

main "$@"
