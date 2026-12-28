#!/usr/bin/env bash
set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Salt machine bootstrap
# -----------------------------------------------------------------------------
# What it does:
#   1. Downloads a pinned Salt bootstrap script.
#   2. Verifies it against a hardcoded SHA256 checksum.
#   3. Installs Salt.
#   4. Installs git through Salt pkg.installed, not through apt/yum directly.
#   5. Creates or reuses an SSH key and prints the public key.
#   6. Waits for a repository URL.
#   7. Converts HTTPS Git URLs to SSH-style URLs.
#   8. Clones the repo into the current directory and initializes submodules.
#   9. Resolves and runs a dependency state for the cloned repo.
#
# Expected repo convention:
#   salt/<repo_name>/dependencies.sls
# or:
#   salt/<repo_name>/dependencies/init.sls
# or, for salt_dependency_manager schema 2:
#   dependency_pillars/dependencies.sls
#
# Optional explicit metadata file inside repo:
#   .salt-bootstrap-state
# containing for example:
#   salt_vps1.dependencies
#
# Typical use:
#   mkdir -p /srv/salt-vps1
#   cd /srv/salt-vps1
#   bash /tmp/salt-machine-bootstrap.sh
#
# Non-interactive use:
#   REPO_URL=https://github.com/you/salt-vps1.git \
#   INSTALL_STATE=salt_vps1.dependencies \
#   bash /tmp/salt-machine-bootstrap.sh
# -----------------------------------------------------------------------------

# -----------------------------
# Configurable defaults
# -----------------------------

# v2026.07.10 fixes Salt APT key format and Signed-By paths on Ubuntu 26.04.
SALT_BOOTSTRAP_VERSION="${SALT_BOOTSTRAP_VERSION:-v2026.07.10}"
SALT_BOOTSTRAP_SHA256="${SALT_BOOTSTRAP_SHA256:-e70543075fbf7240313066e48ce145d128fb26acf262116306bbd38b98ea47c1}"
SALT_BOOTSTRAP_URL="${SALT_BOOTSTRAP_URL:-https://github.com/saltstack/salt-bootstrap/releases/download/${SALT_BOOTSTRAP_VERSION}/bootstrap-salt.sh}"

# -X = do not start daemons after installation.
# -P = allow pip fallback when packages are unavailable.
# stable = install stable Salt.
SALT_BOOTSTRAP_ARGS="${SALT_BOOTSTRAP_ARGS:--X -P stable}"

# Ask for target directory in interactive mode unless TARGET_DIR is set.
TARGET_DIR="${TARGET_DIR:-}"

# auto       -> resolve automatically from repo convention / metadata / prompt
# none|skip  -> skip dependency state
# anything else -> exact state name, e.g. salt_vps1.dependencies
INSTALL_STATE="${INSTALL_STATE:-auto}"
BOOTSTRAP_STATE_FILE="${BOOTSTRAP_STATE_FILE:-.salt-bootstrap-state}"

SALT_ID="${SALT_ID:-$(hostname -f 2>/dev/null || hostname)}"

# Default pillar root inside the cloned repo.
PILLAR_ROOT="${PILLAR_ROOT:-}"

# Extra roots are colon-separated.
# Example:
#   EXTRA_FILE_ROOTS=/srv/salt-lib:/srv/salt-formula
EXTRA_FILE_ROOTS="${EXTRA_FILE_ROOTS:-}"
EXTRA_PILLAR_ROOTS="${EXTRA_PILLAR_ROOTS:-}"

# Sync custom _states, _modules, etc. before applying the dependency state.
SYNC_SALT_EXTENSIONS="${SYNC_SALT_EXTENSIONS:-1}"

# Convert submodule HTTPS URLs from the same host to SSH using local git config.
CONVERT_SUBMODULE_HTTPS_TO_SSH="${CONVERT_SUBMODULE_HTTPS_TO_SSH:-1}"

CURRENT_USER="$(id -un)"
DEFAULT_HOME="${HOME:-$(eval echo "~$CURRENT_USER")}"

SSH_KEY="${SSH_KEY:-$DEFAULT_HOME/.ssh/id_ed25519}"
SSH_KEY_COMMENT="${SSH_KEY_COMMENT:-${CURRENT_USER}@$(hostname)-salt-bootstrap}"

REPO_URL="${REPO_URL:-}"

RUNTIME_DIR=""

# -----------------------------
# Logging and command helpers
# -----------------------------

log() {
  printf '[bootstrap] %s\n' "$*" >&2
}

fail() {
  printf '[bootstrap] ERROR: %s\n' "$*" >&2
  exit 1
}

run_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    command -v sudo >/dev/null 2>&1 || fail "sudo is required when not running as root"
    sudo "$@"
  fi
}

trim_text() {
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

prompt_tty() {
  local __var_name="$1"
  local prompt_text="$2"
  local value=""

  if [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
    fail "No interactive TTY available. Pass the required value through an environment variable."
  fi

  while [ -z "$value" ]; do
    printf '%s' "$prompt_text" > /dev/tty
    IFS= read -r value < /dev/tty
    value="$(printf '%s' "$value" | trim_text)"
  done

  printf -v "$__var_name" '%s' "$value"
}

# -----------------------------
# Download and checksum helpers
# -----------------------------

download_file() {
  local url="$1"
  local out="$2"

  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --proto '=https' --tlsv1.2 -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$out" "$url"
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$url" "$out" <<'PY'
import sys
import urllib.request

url, out = sys.argv[1], sys.argv[2]
with urllib.request.urlopen(url) as response:
    data = response.read()
with open(out, "wb") as f:
    f.write(data)
PY
  else
    fail "Need curl, wget, or python3 to download files"
  fi
}

sha256_file() {
  local file="$1"

  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $2}'
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$file" <<'PY'
import hashlib
import sys

path = sys.argv[1]
h = hashlib.sha256()
with open(path, "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
print(h.hexdigest())
PY
  else
    fail "Need sha256sum, shasum, openssl, or python3 to verify SHA256"
  fi
}

# -----------------------------
# Salt installation
# -----------------------------

find_salt_call() {
  local path

  if path="$(command -v salt-call 2>/dev/null)"; then
    printf '%s\n' "$path"
    return 0
  fi

  for path in \
    /usr/bin/salt-call \
    /usr/local/bin/salt-call \
    /opt/saltstack/salt/bin/salt-call
  do
    if [ -x "$path" ]; then
      printf '%s\n' "$path"
      return 0
    fi
  done

  return 1
}

repair_salt_apt_keyring() {
  local keyring_dir="$1" sources_file="$2" tmpdir="$3"
  local legacy_keyring="$keyring_dir/salt-archive-keyring.pgp"
  local keyring="$keyring_dir/salt-archive-keyring.gpg"
  local input_keyring migrate_source=0
  local legacy_source='^Signed-By:[[:space:]]+/etc/apt/keyrings/salt-archive-keyring\.pgp[[:space:]]*$'
  local current_source='^Signed-By:[[:space:]]+/etc/apt/keyrings/salt-archive-keyring\.gpg[[:space:]]*$'

  # A failed older bootstrap can leave an unusable keyring. Upstream runs
  # apt-get update before refreshing it, so repair that existing setup first.
  [ -f "$sources_file" ] || return 0
  grep -Eq '^URIs:[[:space:]]+https://packages\.broadcom\.com/artifactory/saltproject-deb/?[[:space:]]*$' "$sources_file" || return 0
  [ "$(grep -c '^Signed-By:' "$sources_file")" -eq 1 ] || return 0
  if grep -Eiq '^Enabled:[[:space:]]+no[[:space:]]*$' "$sources_file"; then
    return 0
  fi

  if grep -Eq "$legacy_source" "$sources_file"; then
    input_keyring="$legacy_keyring"
    migrate_source=1
  elif grep -Eq "$current_source" "$sources_file"; then
    input_keyring="$keyring"
  else
    return 0
  fi

  # Prefer the key selected by Signed-By; fall back only if it is missing.
  if [ ! -s "$input_keyring" ]; then
    if [ -s "$legacy_keyring" ]; then
      input_keyring="$legacy_keyring"
    elif [ -s "$keyring" ]; then
      input_keyring="$keyring"
    else
      return 0
    fi
  fi

  if grep -q '^-----BEGIN PGP PUBLIC KEY BLOCK-----' "$input_keyring"; then
    command -v gpg >/dev/null 2>&1 || fail "gpg is required to repair the existing Salt APT keyring"
    log "Converting existing Salt APT keyring to binary .gpg format"
    gpg --batch --yes --dearmor --output "$tmpdir/salt-archive-keyring.gpg" "$input_keyring" \
      || fail "Could not convert the existing Salt APT keyring"
    run_root install -m 644 "$tmpdir/salt-archive-keyring.gpg" "$keyring" \
      || fail "Could not install the repaired Salt APT keyring"
  elif [ "$input_keyring" != "$keyring" ]; then
    log "Migrating existing Salt APT keyring to .gpg"
    run_root install -m 644 "$input_keyring" "$keyring" \
      || fail "Could not install the migrated Salt APT keyring"
  fi

  if [ "$migrate_source" -eq 1 ]; then
    log "Updating existing Salt APT repository to use the .gpg keyring"
    sed '/^Signed-By:/s/salt-archive-keyring\.pgp/salt-archive-keyring.gpg/' \
      "$sources_file" > "$tmpdir/salt.sources" \
      || fail "Could not prepare the Salt APT repository configuration"
    run_root install -m 644 "$tmpdir/salt.sources" "$sources_file" \
      || fail "Could not update the Salt APT repository configuration"
  fi
}

install_salt() {
  if find_salt_call >/dev/null 2>&1; then
    log "salt-call is already installed"
    return
  fi

  local tmpdir script actual expected
  tmpdir="$(mktemp -d)"
  script="$tmpdir/bootstrap-salt.sh"

  log "Downloading Salt bootstrap: $SALT_BOOTSTRAP_URL"
  download_file "$SALT_BOOTSTRAP_URL" "$script"

  actual="$(sha256_file "$script" | tr '[:upper:]' '[:lower:]')"
  expected="$(printf '%s' "$SALT_BOOTSTRAP_SHA256" | tr '[:upper:]' '[:lower:]')"

  if [ "$actual" != "$expected" ]; then
    fail "Salt bootstrap checksum mismatch. Expected $expected, got $actual"
  fi

  log "Salt bootstrap checksum is valid"

  chmod 700 "$script"

  # Split SALT_BOOTSTRAP_ARGS intentionally. This variable is meant to contain shell-like words.
  # shellcheck disable=SC2206
  local args=( $SALT_BOOTSTRAP_ARGS )

  log "Installing Salt with args: ${args[*]}"
  repair_salt_apt_keyring /etc/apt/keyrings /etc/apt/sources.list.d/salt.sources "$tmpdir"
  run_root sh "$script" "${args[@]}"

  rm -rf "$tmpdir"

  hash -r || true
  find_salt_call >/dev/null 2>&1 || fail "Salt installation finished, but salt-call was not found"
}

# -----------------------------
# Git and SSH setup
# -----------------------------

install_git() {
  if command -v git >/dev/null 2>&1; then
    log "git is already installed"
    return
  fi

  local salt_call
  salt_call="$(find_salt_call)" || fail "salt-call is required to install git"

  log "Installing git through Salt pkg.installed"
  run_root "$salt_call" --local --retcode-passthrough \
    state.single pkg.installed name=git refresh=True

  hash -r || true
  command -v git >/dev/null 2>&1 || fail "git installation finished, but git was not found"
}

ensure_ssh_keygen() {
  if command -v ssh-keygen >/dev/null 2>&1; then
    return
  fi

  local salt_call pkg
  salt_call="$(find_salt_call)" || fail "salt-call is required to install ssh-keygen"

  log "ssh-keygen is missing; trying common OpenSSH client package names"

  for pkg in openssh-client openssh-clients openssh; do
    if run_root "$salt_call" --local --retcode-passthrough \
      state.single pkg.installed name="$pkg" refresh=True
    then
      hash -r || true
      if command -v ssh-keygen >/dev/null 2>&1; then
        return
      fi
    fi
  done

  fail "Could not install ssh-keygen automatically"
}

ensure_ssh_key() {
  ensure_ssh_keygen

  mkdir -p "$(dirname "$SSH_KEY")"
  chmod 700 "$(dirname "$SSH_KEY")"

  if [ ! -f "$SSH_KEY" ]; then
    log "Generating SSH key: $SSH_KEY"
    ssh-keygen -t ed25519 -C "$SSH_KEY_COMMENT" -f "$SSH_KEY" -N ""
  fi

  if [ ! -f "$SSH_KEY.pub" ]; then
    log "Regenerating public key from private key"
    ssh-keygen -y -f "$SSH_KEY" > "$SSH_KEY.pub"
  fi

  chmod 600 "$SSH_KEY" || true
  chmod 644 "$SSH_KEY.pub" || true
}

setup_git_ssh_wrapper() {
  [ -n "$RUNTIME_DIR" ] || fail "RUNTIME_DIR is not initialized"

  local wrapper="$RUNTIME_DIR/git-ssh"

  cat > "$wrapper" <<EOF
#!/usr/bin/env sh
exec ssh -i "${SSH_KEY}" -o IdentitiesOnly=yes "\$@"
EOF

  chmod 700 "$wrapper"
  export GIT_SSH="$wrapper"
}

show_pubkey_and_get_repo_url() {
  ensure_ssh_key
  setup_git_ssh_wrapper

  if [ -n "$REPO_URL" ]; then
    log "Using REPO_URL from environment"
    return
  fi

  {
    printf '\n'
    printf 'Add this SSH public key to GitHub/GitLab/etc. as a deploy key or user key:\n'
    printf '\n'
    cat "$SSH_KEY.pub"
    printf '\n\n'
    printf 'After granting repository access, paste the repository URL.\n'
    printf 'HTTPS URLs like https://github.com/user/repo.git will be converted to SSH style.\n'
    printf '\n'
  } > /dev/tty

  prompt_tty REPO_URL "Repository URL: "
}

default_target_dir_from_repo_url() {
  local url name

  url="$(printf '%s' "$REPO_URL" | trim_text)"
  url="${url%%\?*}"
  url="${url%%#*}"
  url="${url%/}"
  url="${url%.git}"

  name="${url##*/}"
  name="${name##*:}"

  [ -n "$name" ] || name="repo"

  printf '%s/%s\n' "$PWD" "$name"
}

prompt_target_dir() {
  local default_dir value

  if [ -n "$TARGET_DIR" ]; then
    return
  fi

  if [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
    TARGET_DIR="$PWD"
    return
  fi

  default_dir="$(default_target_dir_from_repo_url)"

  printf 'Target directory [%s]: ' "$default_dir" > /dev/tty
  IFS= read -r value < /dev/tty
  value="$(printf '%s' "$value" | trim_text)"

  TARGET_DIR="${value:-$default_dir}"
}

# -----------------------------
# Git URL conversion and cloning
# -----------------------------

to_ssh_url() {
  local url="$1"
  local host path

  url="$(printf '%s' "$url" | trim_text)"

  if [[ "$url" =~ ^https?://([^/]+)/(.+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    path="${BASH_REMATCH[2]}"

    # Drop possible username from https://user@host/org/repo form.
    host="${host#*@}"

    # Remove query, fragment, and trailing slash.
    path="${path%%\?*}"
    path="${path%%#*}"
    path="${path%/}"

    if [[ "$path" != *.git ]]; then
      path="${path}.git"
    fi

    # host:port needs ssh:// form. Plain host can use scp-like Git syntax.
    if [[ "$host" == *:* ]]; then
      printf 'ssh://git@%s/%s\n' "$host" "$path"
    else
      printf 'git@%s:%s\n' "$host" "$path"
    fi
  else
    printf '%s\n' "$url"
  fi
}

git_host_from_url() {
  local url="$1"
  local host

  url="$(printf '%s' "$url" | trim_text)"

  if [[ "$url" =~ ^https?://([^/]+)/ ]]; then
    host="${BASH_REMATCH[1]}"
    host="${host#*@}"
    printf '%s\n' "$host"
    return 0
  fi

  if [[ "$url" =~ ^git@([^:]+): ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi

  if [[ "$url" =~ ^ssh://git@([^/]+)/ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi

  return 1
}

configure_submodule_url_rewrites() {
  [ "$CONVERT_SUBMODULE_HTTPS_TO_SSH" = "1" ] || return 0

  local host
  host="$(git_host_from_url "$REPO_URL" 2>/dev/null || true)"

  [ -n "$host" ] || return 0

  # Keep it simple: for host:port, leave submodules untouched.
  if [[ "$host" == *:* ]]; then
    return 0
  fi

  log "Configuring repo-local Git rewrite: https://$host/... -> git@$host:..."
  git -C "$TARGET_DIR" config "url.git@$host:.insteadOf" "https://$host/"
}

is_empty_dir() {
  local dir="$1"
  [ -d "$dir" ] || return 1
  [ -z "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit)" ]
}

clone_repo() {
  local ssh_url
  ssh_url="$(to_ssh_url "$REPO_URL")"

  mkdir -p "$TARGET_DIR"
  TARGET_DIR="$(cd "$TARGET_DIR" && pwd -P)"
  PILLAR_ROOT="${PILLAR_ROOT:-$TARGET_DIR/pillar}"

  log "Target directory: $TARGET_DIR"
  log "Repository URL: $ssh_url"

  if [ -d "$TARGET_DIR/.git" ]; then
    log "Target is already a Git repository; updating it"

    if git -C "$TARGET_DIR" remote get-url origin >/dev/null 2>&1; then
      git -C "$TARGET_DIR" remote set-url origin "$ssh_url"
    fi

    configure_submodule_url_rewrites
    git -C "$TARGET_DIR" pull --ff-only
    git -C "$TARGET_DIR" submodule sync --recursive
    git -C "$TARGET_DIR" submodule update --init --recursive
    return
  fi

  if ! is_empty_dir "$TARGET_DIR"; then
    fail "Target directory is not empty and is not a Git repository: $TARGET_DIR"
  fi

  log "Cloning repository"
  git clone "$ssh_url" "$TARGET_DIR"

  configure_submodule_url_rewrites

  log "Initializing submodules"
  git -C "$TARGET_DIR" submodule sync --recursive
  git -C "$TARGET_DIR" submodule update --init --recursive
}

# -----------------------------
# Salt root discovery
# -----------------------------

FILE_ROOTS=()
PILLAR_ROOTS=()
FILE_ROOT_ARGS=()
PILLAR_ROOT_ARGS=()

_SEEN_FILE_ROOTS=""
_SEEN_PILLAR_ROOTS=""

add_file_root() {
  local dir="$1"

  [ -d "$dir" ] || return 0
  dir="$(cd "$dir" && pwd -P)"

  case ":$_SEEN_FILE_ROOTS:" in
    *":$dir:"*) return 0 ;;
  esac

  _SEEN_FILE_ROOTS="${_SEEN_FILE_ROOTS}:$dir"
  FILE_ROOTS+=("$dir")
  FILE_ROOT_ARGS+=(--file-root "$dir")
}

add_pillar_root() {
  local dir="$1"

  [ -d "$dir" ] || return 0
  dir="$(cd "$dir" && pwd -P)"

  case ":$_SEEN_PILLAR_ROOTS:" in
    *":$dir:"*) return 0 ;;
  esac

  _SEEN_PILLAR_ROOTS="${_SEEN_PILLAR_ROOTS}:$dir"
  PILLAR_ROOTS+=("$dir")
  PILLAR_ROOT_ARGS+=(--pillar-root "$dir")
}

build_salt_roots() {
  local path extra empty_pillar

  # Prefer the conventional layout:
  #   repo/salt/<state>.sls
  # Fall back to repo root if repo/salt does not exist.
  if [ -d "$TARGET_DIR/salt" ]; then
    add_file_root "$TARGET_DIR/salt"
  else
    add_file_root "$TARGET_DIR"
  fi

  # Add every submodule path as a file root.
  # This makes vendored salt-formula / bootstrap-lib states visible.
  if [ -f "$TARGET_DIR/.gitmodules" ]; then
    while IFS= read -r path; do
      add_file_root "$TARGET_DIR/$path"
    done < <(
      git -C "$TARGET_DIR" config --file .gitmodules \
        --get-regexp 'submodule\..*\.path' 2>/dev/null \
        | awk '{print $2}'
    )
  fi

  if [ -n "$EXTRA_FILE_ROOTS" ]; then
    IFS=':' read -r -a extra_file_roots <<< "$EXTRA_FILE_ROOTS"
    for extra in "${extra_file_roots[@]}"; do
      add_file_root "$extra"
    done
  fi

  if [ -d "$PILLAR_ROOT" ]; then
    add_pillar_root "$PILLAR_ROOT"
  else
    # Passing an explicit empty pillar root prevents accidental use of /srv/pillar.
    empty_pillar="$RUNTIME_DIR/empty-pillar"
    mkdir -p "$empty_pillar"
    add_pillar_root "$empty_pillar"
  fi

  if [ -n "$EXTRA_PILLAR_ROOTS" ]; then
    IFS=':' read -r -a extra_pillar_roots <<< "$EXTRA_PILLAR_ROOTS"
    for extra in "${extra_pillar_roots[@]}"; do
      add_pillar_root "$extra"
    done
  fi

  if [ "${#FILE_ROOTS[@]}" -eq 0 ]; then
    fail "No Salt file roots found"
  fi
}

# -----------------------------
# Dependency state resolver
# -----------------------------

normalize_state_name() {
  local state="$1"

  state="$(printf '%s' "$state" | trim_text)"

  # Accept user input like:
  #   salt://foo/bar.sls
  #   foo/bar.sls
  #   foo/bar/init.sls
  #   foo.bar
  state="${state#salt://}"
  state="${state%.sls}"
  state="${state%/init}"
  state="${state//\//.}"

  # Remove accidental leading/trailing dots.
  state="${state#.}"
  state="${state%.}"

  printf '%s\n' "$state"
}

state_to_relpath() {
  local state="$1"
  printf '%s\n' "${state//./\/}"
}

state_exists() {
  local state="$1"
  local rel root

  state="$(normalize_state_name "$state")"
  [ -n "$state" ] || return 1

  rel="$(state_to_relpath "$state")"

  for root in "${FILE_ROOTS[@]}"; do
    if [ -f "$root/$rel.sls" ]; then
      return 0
    fi

    if [ -f "$root/$rel/init.sls" ]; then
      return 0
    fi
  done

  return 1
}

show_state_search_paths() {
  local state="$1"
  local rel root

  state="$(normalize_state_name "$state")"
  rel="$(state_to_relpath "$state")"

  for root in "${FILE_ROOTS[@]}"; do
    printf '  %s\n' "$root/$rel.sls" >&2
    printf '  %s\n' "$root/$rel/init.sls" >&2
  done
}

repo_name_from_origin() {
  local url name

  url="$(git -C "$TARGET_DIR" remote get-url origin 2>/dev/null || true)"

  if [ -z "$url" ]; then
    name="$(basename "$TARGET_DIR")"
  else
    url="${url%/}"
    url="${url%.git}"
    url="${url%%\?*}"
    url="${url%%#*}"
    name="${url##*/}"
    name="${name##*:}"
  fi

  printf '%s\n' "$name"
}

safe_state_namespace_from_repo() {
  local name="$1"

  # Dots are awkward in Salt state-tree names because dots separate path components.
  # Keep hyphens, but also test an underscore variant separately.
  printf '%s\n' "$name" \
    | sed \
      -e 's/[.]/_/g' \
      -e 's/[^A-Za-z0-9_-]/_/g'
}

read_bootstrap_state_file() {
  local file="$TARGET_DIR/$BOOTSTRAP_STATE_FILE"

  [ -f "$file" ] || return 1

  # First non-empty, non-comment line.
  grep -v '^[[:space:]]*$' "$file" \
    | grep -v '^[[:space:]]*#' \
    | head -n 1 \
    | trim_text
}

try_state() {
  local state="$1"

  state="$(normalize_state_name "$state")"

  if state_exists "$state"; then
    printf '%s\n' "$state"
    return 0
  fi

  return 1
}

resolve_state_from_prompt() {
  local input="$1"
  local state

  state="$(normalize_state_name "$input")"
  [ -n "$state" ] || return 1

  # If user already entered something ending with .dependencies, treat it as exact.
  if [[ "$state" == *.dependencies ]]; then
    try_state "$state" && return 0
    return 1
  fi

  # User-requested behavior:
  #   prompt "foo" -> first try foo.dependencies, then foo itself.
  try_state "$state.dependencies" && return 0
  try_state "$state" && return 0

  return 1
}

resolve_install_state() {
  local explicit declared repo safe_repo underscore_repo candidate resolved input

  case "$INSTALL_STATE" in
    none|skip|false|0)
      printf '%s\n' ""
      return 0
      ;;
  esac

  # 1. Environment override.
  if [ -n "${INSTALL_STATE:-}" ] && [ "$INSTALL_STATE" != "auto" ]; then
    explicit="$(normalize_state_name "$INSTALL_STATE")"

    if state_exists "$explicit"; then
      printf '%s\n' "$explicit"
      return 0
    fi

    printf 'INSTALL_STATE was set to "%s", but the state was not found.\n' "$explicit" >&2
    printf 'Searched:\n' >&2
    show_state_search_paths "$explicit"
    fail "Explicit INSTALL_STATE does not exist"
  fi

  # 2. Repo metadata file.
  if declared="$(read_bootstrap_state_file)"; then
    declared="$(normalize_state_name "$declared")"

    if state_exists "$declared"; then
      printf '%s\n' "$declared"
      return 0
    fi

    printf '%s contains "%s", but the state was not found.\n' \
      "$BOOTSTRAP_STATE_FILE" "$declared" >&2
    printf 'Searched:\n' >&2
    show_state_search_paths "$declared"
    fail "Bootstrap state declared by repo does not exist"
  fi

  # 3. Convention: <git_repo_name>.dependencies.
  repo="$(repo_name_from_origin)"
  safe_repo="$(safe_state_namespace_from_repo "$repo")"
  underscore_repo="${safe_repo//-/_}"

  for candidate in \
    "$repo.dependencies" \
    "$safe_repo.dependencies" \
    "$underscore_repo.dependencies"
  do
    if resolved="$(try_state "$candidate")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
  done

  # 4. Interactive fallback.
  if [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
    fail "Could not auto-detect dependency state and no TTY is available. Set INSTALL_STATE."
  fi

  {
    printf '\n'
    printf 'Could not auto-detect dependency state.\n'
    printf 'Expected one of these by convention:\n'
    printf '  %s.dependencies\n' "$repo"
    printf '  %s.dependencies\n' "$safe_repo"
    printf '  %s.dependencies\n' "$underscore_repo"
    printf '\n'
    printf 'You can enter either a namespace, like:\n'
    printf '  salt_vps1\n'
    printf 'or an exact state, like:\n'
    printf '  salt_vps1.dependencies\n'
    printf '  bootstrap.install\n'
    printf '\n'
  } > /dev/tty

  while true; do
    printf 'Dependency state or namespace: ' > /dev/tty
    IFS= read -r input < /dev/tty

    if resolved="$(resolve_state_from_prompt "$input")"; then
      printf '%s\n' "$resolved"
      return 0
    fi

    input="$(normalize_state_name "$input")"

    {
      printf 'State not found for "%s". Searched:\n' "$input"
      show_state_search_paths "$input.dependencies"
      show_state_search_paths "$input"
      printf '\n'
    } > /dev/tty
  done
}

# -----------------------------
# Run repo dependency state
# -----------------------------

yaml_single_quote() {
  local value="$1"
  value="${value//\'/\'\'}"
  printf "'%s'" "$value"
}

# The dependency manager generates its configuration in an isolated /etc/salt.
# Publish validated drop-ins with an immutable fileserver view for the master.
publish_dependency_config() {
  local salt_call_path salt_python
  salt_call_path="$(readlink -f -- "$1")"
  salt_python="$(dirname -- "$salt_call_path")/bin/python3"
  [ -x "$salt_python" ] || salt_python=python3

  run_root "$salt_python" - "$2" "${3:-}" "$TARGET_DIR" "$PILLAR_ROOT" "$EXTRA_PILLAR_ROOTS" <<'PY'
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import shutil
import subprocess
import sys
import tempfile

import salt.config
import salt.fileserver
import salt.utils.yaml


def read_config(path):
    return salt.utils.yaml.safe_load(path.read_text(encoding="utf-8")) or {}


def abort(message):
    raise SystemExit(f"[bootstrap] ERROR: {message}")


def inside(path, roots):
    return any(path.is_relative_to(root) for root in roots)


def atomic_write(path, contents, mode=0o644):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary_path = Path(stream.name)
        try:
            stream.write(contents)
            stream.close()
            temporary_path.chmod(mode)
            os.replace(temporary_path, path)
        finally:
            temporary_path.unlink(missing_ok=True)


def publish_files(roots, protected, master, cache, pillar_uid=None, external=()):
    # Serving live checkouts would expose newly added symbolic links.
    with tempfile.TemporaryDirectory(dir=cache) as temporary:
        temporary = Path(temporary)
        digest = hashlib.sha256()
        if pillar_uid is not None:
            # The published path is visible in the master configuration.
            # Keep content digests of secret Pillar files private.
            key = cache / ".cache-key"
            if not key.exists():
                atomic_write(key, os.urandom(32), mode=0o600)
            digest.update(key.read_bytes())
            digest.update(f"uid {pillar_uid}\0".encode())
        for index, source_root in enumerate(roots):
            target_root = temporary / str(index)
            target_root.mkdir(mode=0o755)
            digest.update(f"root {index}\0".encode())
            if source_root in external:
                files = [
                    (b"100644", os.fsencode(path.relative_to(source_root)))
                    for path in sorted(source_root.rglob("*"))
                    if ".git" not in path.relative_to(source_root).parts
                    and (path.is_file() or path.is_symlink())
                ]
            else:
                files = tracked_files(source_root)
            for mode, name in files:
                source = source_root / os.fsdecode(name)
                resolved = source.resolve()
                if inside(source, protected) or inside(resolved, protected):
                    continue
                if not resolved.is_relative_to(source_root):
                    if source.is_symlink():
                        continue
                    abort(f"state file escapes its checkout: {source}")
                if pillar_uid is None and salt.fileserver.is_file_ignored(master, str(source)):
                    continue
                target = target_root / source.relative_to(source_root)
                if source.is_symlink():
                    link = os.path.relpath(resolved, source.parent)
                    if not resolved.exists():
                        continue
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.symlink_to(link)
                    digest.update(b"link\0" + name + b"\0" + os.fsencode(link) + b"\0")
                elif resolved.is_file():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    digest.update(b"file\0" + name + b"\0" + mode + b"\0")
                    file_digest = hashlib.sha256()
                    with resolved.open("rb") as original, target.open("wb") as copy:
                        while chunk := original.read(1024 * 1024):
                            copy.write(chunk)
                            file_digest.update(chunk)
                    target.chmod(0o755 if mode == b"100755" else 0o644)
                    digest.update(file_digest.digest())
                elif source.exists():
                    abort(f"state file is not a regular file: {source}")
        published = cache / digest.hexdigest()
        if not published.exists():
            if pillar_uid is None:
                temporary.chmod(0o755)
            else:
                if shutil.which("setfacl") is None:
                    abort("setfacl is required for a non-root Salt Master (install the acl package)")
                subprocess.run(["setfacl", "-R", "-m", f"u:{pillar_uid}:rX", "--", str(temporary)], check=True)
            os.rename(temporary, published)
        return [str(published / str(index)) for index in range(len(roots))]


def tracked_files(root):
    tracked = subprocess.check_output(
        ["git", "-C", str(root), "ls-files", "--stage", "-z", "--recurse-submodules"]
    )
    for record in filter(None, tracked.split(b"\0")):
        metadata, name = record.split(b"\t", 1)
        mode, _, stage = metadata.split()
        if stage != b"0":
            abort(f"unmerged file: {root / os.fsdecode(name)}")
        if mode != b"160000":
            yield mode, name


generated, minion, checkout, primary, extras = sys.argv[1:]
generated = Path(generated)
config = Path("/etc/salt/master")
config_directory = config.parent / "master.d"
declaration = read_config(generated)
if minion and read_config(Path(minion)) != declaration:
    abort("dependency manager generated different master and minion roots")
environment, = declaration["file_roots"]
source_roots = [Path(path).resolve() for path in declaration["file_roots"][environment]]
declared = declaration["pillar_roots"][environment]
master = salt.config.master_config(str(config))
other_roots = [
    Path(path).resolve()
    for env, roots in master["file_roots"].items() if env != environment
    for path in roots
]
protected = {
    path.resolve()
    for path in [Path(checkout) / "pillar", Path(checkout) / "dependency_pillars",
                 *(Path(path) for path in declared)]
}
if any(inside(root, protected) for root in source_roots):
    abort("Pillar directory contains a Salt file root")

external = []
for entry in filter(None, [primary, *extras.split(":")]):
    path = Path(entry)
    if not path.is_absolute() or not path.is_dir():
        abort(f"external Pillar root must be an existing absolute directory: {path}")
    path = path.resolve()
    if any(path.is_relative_to(root) or root.is_relative_to(path)
           for root in [*source_roots, *other_roots]):
        abort(f"external Pillar root overlaps a Salt file root: {path}")
    if str(path) not in external:
        external.append(str(path))

os.umask(0o022)
cache = Path("/var/cache/salt-local-bootstrap/state-files") / environment
cache.mkdir(parents=True, exist_ok=True, mode=0o755)
config_directory.mkdir(parents=True, exist_ok=True, mode=0o755)
dropin = config_directory / generated.name
# Earlier unpublished controller builds stored Pillar overrides in a second drop-in.
legacy = config_directory / f"70-salt-local-bootstrap-{environment}.conf"
with (cache / ".publish.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    file_roots = publish_files(source_roots, protected, master, cache)
    pillar_roots = list(dict.fromkeys([*declared, *external]))
    master_pillar_roots = pillar_roots
    master_uid = pwd.getpwnam(master["user"]).pw_uid
    if pillar_roots and master_uid:
        private_cache = cache.parent.parent / "pillar-files" / environment
        if any(inside(private_cache.resolve(), [root]) or inside(root, [private_cache.resolve()])
               for root in [*source_roots, *other_roots]):
            abort("Pillar snapshot cache overlaps a Salt file root")
        private_cache.mkdir(parents=True, exist_ok=True, mode=0o711)
        master_pillar_roots = publish_files(
            [Path(path).resolve() for path in pillar_roots], [], master, private_cache,
            pillar_uid=master_uid, external=[Path(path) for path in external],
        )
    targets = [(config, salt.config.master_config, dropin, file_roots, master_pillar_roots)]
    if minion:
        minion_dropin = config.parent / "minion.d" / Path(minion).name
        minion_dropin.parent.mkdir(mode=0o755, exist_ok=True)
        targets.append((config.parent / "minion", salt.config.minion_config,
                        minion_dropin, declaration["file_roots"][environment], pillar_roots))

    files = [legacy, *(target[2] for target in targets)]
    for path in files:
        if path.is_symlink() or (path.exists() and not path.is_file()):
            abort(f"managed drop-in is not a regular file: {path}")
    previous = {p: (p.read_bytes(), p.stat().st_mode & 0o777) if p.exists() else None
                for p in files}
    changes = {}
    try:
        for config_path, read_effective, path, roots, target_pillar_roots in targets:
            contents = {
                "file_roots": {environment: roots},
                "pillar_roots": {environment: target_pillar_roots},
            }
            payload = (json.dumps(contents, indent=2) + "\n").encode()
            if previous[path] is None or previous[path][0] != payload:
                changes[path] = previous[path]
                atomic_write(path, payload)
            if path == dropin and previous[legacy] is not None:
                changes[legacy] = previous[legacy]
                legacy.unlink()
            effective = read_effective(str(config_path))
            if effective["file_roots"].get(environment) != roots or \
               effective["pillar_roots"].get(environment) != target_pillar_roots:
                abort(f"{config_path.name} includes override the configuration for {environment}")
    except BaseException:
        for path, saved in reversed(changes.items()):
            if saved is None:
                path.unlink(missing_ok=True)
            else:
                atomic_write(path, *saved)
        raise
    label = "Local dependency configuration" if minion else "Controller configuration"
    print(f"Updated {label.lower()}" if changes else f"{label} unchanged")
PY
}

run_schema2_dependencies() {
  local salt_call="$1"
  local mode="${2:-legacy}" sides=minion
  case "$mode" in
    controller) sides=master ;;
    local) sides='master, minion' ;;
  esac
  local declaration declaration_sls repository_id environment
  local config_dir runtime_pillar_dir dependency_pillar_root root salt_python
  local -a declarations=()

  mapfile -d '' -t declarations < <(
    git -C "$TARGET_DIR" ls-files -z -- 'dependency_pillars/dependencies.sls'
  )

  if [ "${#declarations[@]}" -ne 1 ]; then
    fail "salt_dependency_manager requires exactly one tracked dependency_pillars/dependencies.sls; found ${#declarations[@]}"
  fi

  declaration="${declarations[0]}"
  declaration_sls="dependencies"
  environment=base
  config_dir="$RUNTIME_DIR/schema-2-config"
  runtime_pillar_dir="$RUNTIME_DIR/schema-2-pillar"
  dependency_pillar_root="$TARGET_DIR/dependency_pillars"
  salt_python="$(dirname -- "$(readlink -f -- "$salt_call")")/bin/python3"
  [ -x "$salt_python" ] || salt_python=python3

  repository_id="$(run_root "$salt_python" - "$TARGET_DIR/$declaration" <<'PY'
import sys

import salt.utils.yaml

with open(sys.argv[1], encoding="utf-8") as stream:
    config = salt.utils.yaml.safe_load(stream)
repositories = config["salt_dependency_manager"]["repositories"]
local_repositories = [
    name for name, repository in repositories.items()
    if isinstance(repository, dict) and repository.get("source") == "local"
]
if len(local_repositories) != 1:
    raise SystemExit(
        "salt_dependency_manager requires exactly one local repository in the declaration"
    )
print(local_repositories[0])
PY
)" || fail "Cannot determine the local repository ID from $declaration"
  if [[ ! "$repository_id" =~ ^[A-Za-z0-9_]+$ ]]; then
    fail "Invalid schema-2 repository ID: $repository_id"
  fi

  mkdir -p "$config_dir" "$runtime_pillar_dir/salt_local_bootstrap"
  chmod 700 "$config_dir" "$runtime_pillar_dir"

  cp -- "$TARGET_DIR/$declaration" "$runtime_pillar_dir/dependencies.sls"
  if [ -f "$dependency_pillar_root/local.sls" ]; then
    cp -- "$dependency_pillar_root/local.sls" "$runtime_pillar_dir/local.sls"
  else
    run_root "$salt_python" - "$TARGET_DIR/$declaration" "$repository_id" "$TARGET_DIR" \
      > "$runtime_pillar_dir/local.sls" <<'PY'
import json
import sys

import salt.utils.yaml

declaration_path, repository_id, checkout = sys.argv[1:]
with open(declaration_path, encoding="utf-8") as stream:
    config = salt.utils.yaml.safe_load(stream)
repositories = config["salt_dependency_manager"]["repositories"]
generated = {}
for name, repository in repositories.items():
    path = repository.get("path")
    if name == repository_id:
        path = checkout
    elif not path:
        if repository.get("source") != "git":
            raise SystemExit(
                f"dependency_pillars/local.sls is required to set the path for {name}"
            )
        url = (repository.get("url") or "").strip().rstrip("/")
        basename = url.rsplit("/", 1)[-1].rsplit(":", 1)[-1]
        if basename.endswith(".git"):
            basename = basename[:-4]
        if not basename:
            raise SystemExit(f"cannot derive an install path for {name}")
        path = f"/root/{basename}"
    generated[name] = {"path": path}
print(json.dumps({"salt_dependency_manager": {"repositories": generated}}, indent=2))
PY
  fi

  {
    printf 'cachedir: %s\n' "$(yaml_single_quote "$RUNTIME_DIR/cache")"
    printf 'extension_modules: %s\n' "$(yaml_single_quote "$RUNTIME_DIR/cache/extmods")"
    printf 'pki_dir: %s\n' "$(yaml_single_quote "$RUNTIME_DIR/pki")"
    printf 'sock_dir: %s\n' "$(yaml_single_quote "$RUNTIME_DIR/sock")"
    printf 'log_file: %s\n' "$(yaml_single_quote "$RUNTIME_DIR/minion.log")"
    printf 'file_roots:\n'
    printf '  %s:\n' "$environment"
    for root in "${FILE_ROOTS[@]}"; do
      printf '    - %s\n' "$(yaml_single_quote "$root")"
    done
    printf 'pillar_roots:\n'
    printf '  %s:\n' "$environment"
    printf '    - %s\n' "$(yaml_single_quote "$runtime_pillar_dir")"
  } > "$config_dir/minion"

  {
    printf '%s:\n' "$environment"
    printf "  '*':\n"
    printf '    - %s\n' "$declaration_sls"
    printf '    - local\n'
    printf '    - salt_local_bootstrap.runtime\n'
  } > "$runtime_pillar_dir/top.sls"

  {
    printf 'salt_dependency_manager:\n'
    printf '  sides: [%s]\n' "$sides"
    printf '  repositories:\n'
    printf '    %s:\n' "$repository_id"
    printf '      path: %s\n' "$(yaml_single_quote "$TARGET_DIR")"
    printf '      source: local\n'
  } > "$runtime_pillar_dir/salt_local_bootstrap/runtime.sls"

  if [ "$SYNC_SALT_EXTENSIONS" = "1" ]; then
    log "Syncing Salt extension modules from schema-2 file roots"
    run_root "$salt_call" --local --retcode-passthrough --id "$SALT_ID" \
      --config-dir "$config_dir" \
      saltutil.sync_all saltenv="$environment"
  fi

  log "Applying dependency state: salt_dependency_manager"
  if [ "$mode" != legacy ]; then
    local staged="$RUNTIME_DIR/staged-salt"
    local result="$RUNTIME_DIR/controller-apply.json"
    local -a generated
    local minion_config=
    mkdir -p "$staged/master.d"
    run_root unshare --mount --propagation private bash -c '
      staged="$1"
      shift
      mount --bind -- "$staged" /etc/salt || exit
      exec "$@"
    ' _ "$staged" "$salt_call" --local --retcode-passthrough --out=json --id "$SALT_ID" \
      --config-dir "$config_dir" state.apply salt_dependency_manager \
      saltenv="$environment" pillarenv="$environment" > "$result" ||
      { cat "$result"; fail "Could not stage the Salt dependency configuration"; }
    generated=("$staged/master.d"/50-salt-dependency-manager-*.conf)
    [ "${#generated[@]}" -eq 1 ] && [ -f "${generated[0]}" ] ||
      fail "Dependency manager did not generate exactly one master drop-in"
    if [ "$mode" = local ]; then
      minion_config="$staged/minion.d/${generated[0]##*/}"
      [ -f "$minion_config" ] || fail "Dependency manager did not generate the minion drop-in"
    fi
    publish_dependency_config "$salt_call" "${generated[0]}" "$minion_config"
    python3 - "$result" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    states = json.load(stream)["local"]
staged_only = {
    "salt_dependency_manager_master_config",
    "salt_dependency_manager_minion_config",
    "salt_dependency_manager_minion_config_directory",
}
changed = sum(bool(state["changes"]) for state in states.values()
              if state.get("__id__") not in staged_only)
print(f"Succeeded: {len(states)} ({changed} dependency changes)\nFailed: 0", file=sys.stderr)
PY
    return
  fi

  run_root "$salt_call" --local --retcode-passthrough --id "$SALT_ID" \
    --config-dir "$config_dir" \
    state.apply salt_dependency_manager \
    saltenv="$environment" pillarenv="$environment"
}

run_repo_dependencies() {
  local salt_call resolved_install_state

  salt_call="$(find_salt_call)" || fail "salt-call is required to run dependency state"

  build_salt_roots

  log "Salt file roots:"
  for root in "${FILE_ROOTS[@]}"; do
    printf '  %s\n' "$root" >&2
  done

  log "Salt pillar roots:"
  for root in "${PILLAR_ROOTS[@]}"; do
    printf '  %s\n' "$root" >&2
  done

  resolved_install_state="$(resolve_install_state)"

  if [ -z "$resolved_install_state" ]; then
    log "Dependency state is disabled; skipping"
    return
  fi

  log "Resolved dependency state: $resolved_install_state"

  if [ "$resolved_install_state" = "salt_dependency_manager" ]; then
    run_schema2_dependencies "$salt_call"
    return
  fi

  if [ "$SYNC_SALT_EXTENSIONS" = "1" ]; then
    log "Syncing Salt extension modules from file roots"
    run_root "$salt_call" --local --retcode-passthrough --id "$SALT_ID" \
      "${FILE_ROOT_ARGS[@]}" \
      "${PILLAR_ROOT_ARGS[@]}" \
      saltutil.sync_all
  fi

  log "Applying dependency state: $resolved_install_state"
  run_root "$salt_call" --local --retcode-passthrough --id "$SALT_ID" \
    "${FILE_ROOT_ARGS[@]}" \
    "${PILLAR_ROOT_ARGS[@]}" \
    state.apply "$resolved_install_state"
}

verify_dependency_manager() {
  local path=salt-dependency-manager entry mode revision stage actual

  entry="$(git -C "$TARGET_DIR" ls-files --stage -- "$path")"
  if [ -z "$entry" ]; then
    return
  fi
  read -r mode revision stage _ <<< "$entry"
  if [[ "$entry" == *$'\n'* ]] || [ "$mode" != 160000 ] || [ "$stage" != 0 ]; then
    fail "Expected one resolved Git submodule entry at $path"
  fi

  if [ ! -e "$TARGET_DIR/$path/.git" ]; then
    git -C "$TARGET_DIR" submodule update --init --checkout -- "$path"
  fi
  actual="$(git -C "$TARGET_DIR/$path" rev-parse HEAD)" ||
    fail "Cannot determine the dependency manager revision at $path"
  [ "$actual" = "$revision" ] ||
    fail "Dependency manager is at $actual, expected $revision. Preserve your work before checking out the pinned revision."
  [ -z "$(git -C "$TARGET_DIR/$path" status --porcelain)" ] ||
    fail "Dependency manager has local changes. Preserve them before installing dependencies."
}

install_checkout_dependencies() {
  local option="$1" mode=local salt_call
  shift
  [ "$#" -eq 1 ] || fail "Usage: bash salt-local-bootstrap.sh $option PROJECT_CHECKOUT"
  if [ "$option" = --prepare-salt-ssh ]; then
    mode=controller
    command -v salt-ssh >/dev/null 2>&1 || fail "salt-ssh is required on the Salt SSH controller"
  fi
  TARGET_DIR="$(cd -- "$1" && pwd -P)" || fail "Project checkout does not exist: $1"
  git -C "$TARGET_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    fail "Expected a Git checkout: $TARGET_DIR"
  salt_call="$(find_salt_call)" || fail "salt-call is required to install dependencies"
  local untracked
  untracked="$(git -C "$TARGET_DIR" ls-files --others -- pillar dependency_pillars |
    grep -vxF 'dependency_pillars/local.sls' || true)"
  [ -z "$untracked" ] ||
    fail "Move local Pillar files out of the checkout and supply their directory with PILLAR_ROOT or EXTRA_PILLAR_ROOTS."

  verify_dependency_manager
  build_salt_roots
  state_exists salt_dependency_manager || fail "The checkout does not provide salt_dependency_manager"
  run_schema2_dependencies "$salt_call" "$mode"
}

# -----------------------------
# Main
# -----------------------------

main() {
  RUNTIME_DIR="$(mktemp -d)"
  trap 'rm -rf -- "$RUNTIME_DIR" 2>/dev/null || run_root rm -rf -- "$RUNTIME_DIR"' EXIT

  case "${1:-}" in
    --install-dependencies|--prepare-salt-ssh)
      install_checkout_dependencies "$@"
      return
      ;;
  esac

  if [ "$(id -u)" -eq 0 ]; then
    log "Running as root. SSH key and cloned repo will belong to root."
    log "For a normal admin-user-owned repo, run this script as that user and let it use sudo only when needed."
  fi

  install_salt
  install_git
  show_pubkey_and_get_repo_url
  prompt_target_dir
  clone_repo
  run_repo_dependencies

  log "Done"
  log "Next usual step: salt-call --local --retcode-passthrough state.apply"
}

main "$@"
