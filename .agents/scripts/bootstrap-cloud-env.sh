#!/usr/bin/env bash
# Idempotent environment bootstrap for Antigravity Remote/Cloud Agent VMs (Ubuntu 24.04).
# Invoked automatically on cloud VM boot via `.agents/environment.json`.
# Safe no-op for OS packages and ~/.bashrc on local developer workstations.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

OTP_VERSION="OTP-27.3.4"
OTP_AMD64_SHA256="dfdcfc20c36dd049ae89f77d55c36a5b0630018f09c7142c073c366a5cf55e66"
ELIXIR_VERSION="v1.19.7-otp-27"
ELIXIR_SHA256="b0b714f6c2d402134611166c7859226ca061f932479d5a8e50d0563f5c829fe0"

is_cloud_vm=false
if [ "${USER:-}" = "antigravity" ] && [ "$(uname -s)" = "Linux" ] && command -v apt-get >/dev/null 2>&1; then
  is_cloud_vm=true
fi

persist_bashrc_line() {
  local line="$1"
  touch "$HOME/.bashrc"
  grep -qxF "$line" "$HOME/.bashrc" || printf '%s\n' "$line" >> "$HOME/.bashrc"
}

if [ "$is_cloud_vm" = true ]; then
  # Allow non-interactive Antigravity `run_command` shells (which source ~/.bashrc via BASH_ENV)
  # to inherit PATH and ephemeral test environment variables.
  sed -i '/case \$- in/,/esac/d' "$HOME/.bashrc" 2>/dev/null || true

  OTP_DIR="$HOME/.local/opt/otp"
  ELIXIR_DIR="$HOME/.local/opt/elixir"
  PATH_LINE='export PATH="$HOME/.local/opt/elixir/bin:$HOME/.local/opt/otp/bin:$PATH"'
  persist_bashrc_line "$PATH_LINE"
  export PATH="$ELIXIR_DIR/bin:$OTP_DIR/bin:$PATH"

  need_apt=false
  for cmd in unzip psql openssl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      need_apt=true
    fi
  done

  if [ "$need_apt" = true ]; then
    echo "[bootstrap] Installing OS packages (postgresql, unzip, openssl)..."
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      ca-certificates curl libncurses6 openssl postgresql postgresql-client unzip
  fi

  # Install digest-verified precompiled Erlang/OTP 27 + Elixir 1.19 from Hex.pm builds
  if ! command -v elixir >/dev/null 2>&1 || ! elixir --version | grep -q "Elixir 1\.19\."; then
    arch="$(uname -m)"
    case "$arch" in
      x86_64) otp_arch="amd64" ;;
      aarch64|arm64) otp_arch="arm64" ;;
      *)
        echo "[bootstrap] Unsupported CPU architecture: $arch" >&2
        exit 1
        ;;
    esac

    tmp_dir="$(mktemp -d)"
    trap 'rm -rf "$tmp_dir"' EXIT

    echo "[bootstrap] Installing Erlang/${OTP_VERSION} (${otp_arch})..."
    otp_url="https://builds.hex.pm/builds/otp/${otp_arch}/ubuntu-24.04/${OTP_VERSION}.tar.gz"
    curl -fsSL "$otp_url" -o "$tmp_dir/otp.tar.gz"

    if [ "$otp_arch" = "amd64" ]; then
      expected_otp_sha="$OTP_AMD64_SHA256"
    else
      expected_otp_sha="$(curl -fsSL "https://builds.hex.pm/builds/otp/${otp_arch}/ubuntu-24.04/builds.txt" \
        | awk -v ver="$OTP_VERSION" '$1 == ver { print $4; exit }')"
    fi
    printf '%s  %s\n' "$expected_otp_sha" "$tmp_dir/otp.tar.gz" | sha256sum -c - >/dev/null

    rm -rf "$OTP_DIR"
    mkdir -p "$OTP_DIR"
    tar -xzf "$tmp_dir/otp.tar.gz" -C "$OTP_DIR" --strip-components=1
    "$OTP_DIR/Install" -minimal "$OTP_DIR"

    echo "[bootstrap] Installing Elixir ${ELIXIR_VERSION}..."
    elixir_url="https://builds.hex.pm/builds/elixir/${ELIXIR_VERSION}.zip"
    curl -fsSL "$elixir_url" -o "$tmp_dir/elixir.zip"
    printf '%s  %s\n' "$ELIXIR_SHA256" "$tmp_dir/elixir.zip" | sha256sum -c - >/dev/null

    rm -rf "$ELIXIR_DIR"
    mkdir -p "$ELIXIR_DIR"
    unzip -q "$tmp_dir/elixir.zip" -d "$ELIXIR_DIR"
  fi

  # Ensure local PostgreSQL is running and configured for dev/test defaults
  if ! pg_isready -h localhost -p 5432 >/dev/null 2>&1; then
    echo "[bootstrap] Starting PostgreSQL..."
    sudo service postgresql start
  fi

  sudo -u postgres psql -tAc "ALTER USER postgres WITH PASSWORD 'postgres';" >/dev/null
  for db_name in finance_smith_dev finance_smith_test; do
    if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${db_name}'" | grep -q 1; then
      echo "[bootstrap] Creating database ${db_name}..."
      sudo -u postgres createdb -O postgres "$db_name"
    fi
  done

  # Generate ephemeral per-VM dev/test encryption and signing keys in ~/.bashrc
  # when no .env exists (never hardcoded; required by config/dev.exs and config/test.exs).
  ensure_ephemeral_secret() {
    local var_name="$1"
    local num_bytes="$2"
    if [ -z "${!var_name:-}" ] && ! grep -q "^export ${var_name}=" "$HOME/.bashrc"; then
      local generated
      generated="$(openssl rand -base64 "$num_bytes" | tr -d '\n')"
      printf 'export %s="%s"\n' "$var_name" "$generated" >> "$HOME/.bashrc"
      export "${var_name}=${generated}"
    elif [ -z "${!var_name:-}" ]; then
      # shellcheck disable=SC1090
      source "$HOME/.bashrc"
    fi
  }

  if [ ! -f "$REPO_ROOT/.env" ]; then
    ensure_ephemeral_secret "CLOAK_KEY" 32
    ensure_ephemeral_secret "CLOAK_KEY_TEST" 32
    ensure_ephemeral_secret "SECRET_KEY_BASE" 64
    ensure_ephemeral_secret "SECRET_KEY_BASE_TEST" 64
  fi
fi

if ! command -v elixir >/dev/null 2>&1 || ! command -v mix >/dev/null 2>&1; then
  echo "[bootstrap] Elixir/Mix not found on local workstation; skipping dependency setup."
  exit 0
fi

echo "[bootstrap] Installing Hex, Rebar, Mix dependencies, and frontend assets..."
mix local.hex --force --if-missing
mix local.rebar --force --if-missing
mix deps.get

if [ -f "$REPO_ROOT/assets/package-lock.json" ] && [ ! -d "$REPO_ROOT/assets/node_modules" ]; then
  npm --prefix "$REPO_ROOT/assets" ci --no-audit --no-fund
fi

if pg_isready -h "${POSTGRES_HOST:-localhost}" -p "${POSTGRES_PORT:-5432}" >/dev/null 2>&1; then
  echo "[bootstrap] Preparing test database schema..."
  MIX_ENV=test mix ash.setup --quiet
fi

echo "[bootstrap] Environment ready."
