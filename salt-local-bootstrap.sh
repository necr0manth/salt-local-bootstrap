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
#   9. Runs the repository's dependencies.sh when dependency_pillars/local.sls
#      is configured.
#
# Typical use:
#   mkdir -p /srv/salt-project
#   cd /srv/salt-project
#   bash /tmp/salt-local-bootstrap.sh
#
# Non-interactive use:
#   REPO_URL=https://github.com/you/salt-project.git \
#   bash /tmp/salt-local-bootstrap.sh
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
# Dependencies
# -----------------------------

run_dependencies() {
  local script="$TARGET_DIR/dependencies.sh"
  local local_override="$TARGET_DIR/dependency_pillars/local.sls"
  local example="$TARGET_DIR/dependency_pillars/local.sls.example"

  [ -f "$script" ] || fail "Repository does not provide dependencies.sh: $script"
  if [ ! -f "$local_override" ]; then
    if [ -f "$example" ]; then
      log "Configure $local_override from $example, then run ./dependencies.sh"
      return 0
    fi
    fail "Repository requires $local_override"
  fi

  log "Applying repository dependencies"
  run_root bash "$script"
}

install_checkout_dependencies() {
  local option="$1"
  shift
  [ "$#" -eq 1 ] || fail "Usage: bash salt-local-bootstrap.sh $option PROJECT_CHECKOUT"
  TARGET_DIR="$(cd -- "$1" && pwd -P)" || fail "Project checkout does not exist: $1"
  git -C "$TARGET_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    fail "Expected a Git checkout: $TARGET_DIR"
  run_dependencies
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
  run_dependencies

  log "Done"
  log "Next usual step: deploy with Salt after dependencies.sh completes"
}

main "$@"
