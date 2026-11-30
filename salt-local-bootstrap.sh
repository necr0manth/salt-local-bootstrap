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
# or, for salt_dependency_manager schema 1:
#   dependency_pillars/<repo_name>/dependencies.sls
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

# Keep the controller-only Pillar configuration separate from the dependency
# manager drop-in so that neither rewrites the other on repeated preparation.
configure_salt_ssh_pillar() {
  local salt_call_path salt_python
  salt_call_path="$(readlink -f -- "$1")"
  salt_python="$(dirname -- "$salt_call_path")/bin/python3"
  [ -x "$salt_python" ] || salt_python=python3

  run_root "$salt_python" - "$2" "$TARGET_DIR" "$PILLAR_ROOT" "$EXTRA_PILLAR_ROOTS" <<'PY'
import json
import os
from pathlib import Path
import re
import sys
import tempfile

import salt.config
import salt.utils.yaml


def load_config(path):
    if not path.is_file():
        return {}
    return salt.utils.yaml.safe_load(path.read_text(encoding="utf-8")) or {}


def abort(message):
    raise SystemExit(f"[bootstrap] ERROR: {message}")


environment, checkout, primary, extras = sys.argv[1:]
config = Path("/etc/salt/master")
config_directory = config.parent / "master.d"
managed_config = config_directory / f"50-salt-dependency-manager-{environment}.conf"
if not managed_config.is_file():
    abort(f"dependency manager did not generate {managed_config}")

master = salt.config.master_config(str(config))
state_roots = {
    Path(path).resolve()
    for roots in master["file_roots"].values()
    for path in roots
}
pillar_roots = []
for entry in filter(None, [primary, *extras.split(":")]):
    path = Path(entry)
    if not path.is_absolute() or not path.is_dir():
        abort(f"external Pillar root must be an existing absolute directory: {path}")
    path = path.resolve()
    if any(path.is_relative_to(root) or root.is_relative_to(path) for root in state_roots):
        abort(f"external Pillar root overlaps a Salt file root: {path}")
    if str(path) not in pillar_roots:
        pillar_roots.append(str(path))

declared = load_config(managed_config)["pillar_roots"][environment]
protected = [
    Path(checkout) / "pillar",
    Path(checkout) / "dependency_pillars",
    *(Path(path) for path in declared),
]
for path in protected:
    if any(root.is_relative_to(path.resolve()) for root in state_roots):
        abort(f"Pillar directory contains a Salt file root: {path}")

# Salt's roots fileserver checks these filters on a direct salt:// lookup.
# Salt's Pillar client reads pillar_roots independently of those filters.
base_filters = load_config(config).get("file_ignore_regex") or []
filters = list(dict.fromkeys([
    *base_filters,
    *(f"^{re.escape(str(path))}(?:/|$)" for path in protected),
    *(f"^{re.escape(str(path.resolve()))}(?:/|$)" for path in protected),
]))
dropin_values = {"file_ignore_regex": filters}
if pillar_roots:
    dropin_values["pillar_roots"] = {environment: pillar_roots}
dropin = config_directory / f"70-salt-local-bootstrap-{environment}.conf"
contents = json.dumps(dropin_values, indent=2) + "\n"
previous = dropin.read_text(encoding="utf-8") if dropin.exists() else None


def install(new_contents):
    with tempfile.NamedTemporaryFile(
        dir=config_directory, mode="w", encoding="utf-8", delete=False
    ) as stream:
        temporary_path = Path(stream.name)
        try:
            stream.write(new_contents)
            stream.close()
            temporary_path.chmod(0o644)
            os.replace(temporary_path, dropin)
        finally:
            temporary_path.unlink(missing_ok=True)


if previous != contents:
    install(contents)
effective = salt.config.master_config(str(config))
if not set(filters).issubset(effective["file_ignore_regex"] or []) or not set(
    pillar_roots
).issubset(effective["pillar_roots"].get(environment, [])):
    if previous != contents:
        if previous is None:
            dropin.unlink()
        else:
            install(previous)
    abort(f"master includes override the Pillar protection for {environment}")
PY
}

run_schema1_dependencies() {
  local salt_call="$1"
  local side="${2:-minion}"
  local declaration declaration_dir declaration_sls repository_id environment
  local config_dir runtime_pillar_dir install_path dependency_pillar_root root controller_saltenv
  local -a declarations=()

  mapfile -d '' -t declarations < <(
    git -C "$TARGET_DIR" ls-files -z -- ':(glob)dependency_pillars/*/dependencies.sls'
  )

  if [ "${#declarations[@]}" -ne 1 ]; then
    fail "salt_dependency_manager requires exactly one tracked dependency_pillars/*/dependencies.sls; found ${#declarations[@]}"
  fi

  declaration="${declarations[0]}"
  declaration_dir="${declaration#dependency_pillars/}"
  declaration_dir="${declaration_dir%/dependencies.sls}"

  if [[ ! "$declaration_dir" =~ ^salt_[A-Za-z0-9_]+$ ]]; then
    fail "Invalid schema-1 dependency namespace: $declaration_dir"
  fi

  repository_id="${declaration_dir#salt_}"
  if [[ ! "$repository_id" =~ ^[A-Za-z0-9_]+$ ]]; then
    fail "Invalid schema-1 repository ID: $repository_id"
  fi

  declaration_sls="$declaration_dir.dependencies"
  environment="${repository_id}_dependencies"
  config_dir="$RUNTIME_DIR/schema-1-config"
  runtime_pillar_dir="$RUNTIME_DIR/schema-1-pillar"
  dependency_pillar_root="$TARGET_DIR/dependency_pillars"
  if [ "$side" = master ]; then
    # Each project may pin a different revision of the same Git dependency.
    # Keep these managed checkouts separate from working copies.
    install_path="/var/cache/salt-local-bootstrap/$repository_id"
    run_root install -d -m 700 "$install_path"
  else
    install_path="$(cd "$(dirname "$TARGET_DIR")" && pwd -P)"
  fi

  mkdir -p "$config_dir" "$runtime_pillar_dir/salt_local_bootstrap"
  chmod 700 "$config_dir" "$runtime_pillar_dir"

  {
    printf 'file_roots:\n'
    printf '  %s:\n' "$environment"
    for root in "${FILE_ROOTS[@]}"; do
      printf '    - %s\n' "$(yaml_single_quote "$root")"
    done
    printf 'pillar_roots:\n'
    printf '  %s:\n' "$environment"
    printf '    - %s\n' "$(yaml_single_quote "$runtime_pillar_dir")"
    printf '    - %s\n' "$(yaml_single_quote "$dependency_pillar_root")"
  } > "$config_dir/minion"

  {
    printf '%s:\n' "$environment"
    printf "  '*':\n"
    printf '    - %s\n' "$declaration_sls"
    printf '    - salt_local_bootstrap.runtime\n'
  } > "$runtime_pillar_dir/top.sls"

  {
    printf 'salt_dependency_manager:\n'
    printf '  sides: [%s]\n' "$side"
    printf '  install_path: %s\n' "$(yaml_single_quote "$install_path")"
    printf '  repositories:\n'
    printf '    %s:\n' "$repository_id"
    printf '      path: %s\n' "$(yaml_single_quote "$TARGET_DIR")"
  } > "$runtime_pillar_dir/salt_local_bootstrap/runtime.sls"

  if [ "$SYNC_SALT_EXTENSIONS" = "1" ]; then
    log "Syncing Salt extension modules from schema-1 file roots"
    run_root "$salt_call" --local --retcode-passthrough --id "$SALT_ID" \
      --config-dir "$config_dir" \
      saltutil.sync_all saltenv="$environment"
  fi

  log "Applying dependency state: salt_dependency_manager"
  if [ "$side" = master ]; then
    local result="$RUNTIME_DIR/controller-apply.json"
    run_root "$salt_call" --local --retcode-passthrough --out=json --id "$SALT_ID" \
      --config-dir "$config_dir" state.apply salt_dependency_manager \
      saltenv="$environment" pillarenv="$environment" > "$result" ||
      { cat "$result"; fail "Could not prepare the Salt controller"; }
    controller_saltenv="$(python3 - "$result" <<'PY'
import json
import re
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    states = json.load(stream)["local"]
state = next(value for value in states.values()
             if value.get("__id__") == "salt_dependency_manager_master_config")
pattern = r"/etc/salt/master[.]d/50-salt-dependency-manager-([A-Za-z0-9][A-Za-z0-9_.-]*)[.]conf"
match = re.fullmatch(pattern, state["name"])
if not match:
    raise SystemExit("Unexpected dependency manager drop-in name")
changed = sum(bool(value["changes"]) for value in states.values())
print(f"Succeeded: {len(states)} ({changed} changed)\nFailed: 0", file=sys.stderr)
print(match[1])
PY
)"
    configure_salt_ssh_pillar "$salt_call" "$controller_saltenv"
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
    run_schema1_dependencies "$salt_call"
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

verify_controller_dependency_manager() {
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
    fail "Dependency manager has local changes. Preserve them before preparing the controller."
}

prepare_salt_ssh() {
  local salt_call

  [ "$#" -eq 1 ] || fail "Usage: bash salt-local-bootstrap.sh --prepare-salt-ssh PROJECT_CHECKOUT"
  TARGET_DIR="$(cd -- "$1" && pwd -P)" || fail "Project checkout does not exist: $1"
  git -C "$TARGET_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    fail "Expected a Git checkout: $TARGET_DIR"
  salt_call="$(find_salt_call)" || fail "salt-call is required on the Salt SSH controller"
  command -v salt-ssh >/dev/null 2>&1 || fail "salt-ssh is required on the Salt SSH controller"
  [ -z "$(git -C "$TARGET_DIR" ls-files --others -- pillar dependency_pillars)" ] ||
    fail "Move local Pillar files out of the checkout and supply their directory with PILLAR_ROOT or EXTRA_PILLAR_ROOTS."

  verify_controller_dependency_manager
  build_salt_roots
  state_exists salt_dependency_manager || fail "The checkout does not provide salt_dependency_manager"
  run_schema1_dependencies "$salt_call" master
}

# -----------------------------
# Main
# -----------------------------

main() {
  RUNTIME_DIR="$(mktemp -d)"
  trap 'rm -rf "$RUNTIME_DIR"' EXIT

  if [ "${1:-}" = --prepare-salt-ssh ]; then
    shift
    prepare_salt_ssh "$@"
    return
  fi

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
