#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# mirte-docker installer. Detects host environment, generates .env, builds the
# image, starts the container, clones MIRTE source into the host-mounted
# workspace, runs the first colcon build. Idempotent — safe to re-run.

set -euo pipefail

# --- Logging ---------------------------------------------------------------

log_info()  { printf '[info] %s\n' "$*"; }
log_warn()  { printf '[warn] %s\n' "$*" >&2; }
log_error() { printf '[error] %s\n' "$*" >&2; }
die()       { log_error "$*"; exit "${2:-1}"; }

# --- Usage -----------------------------------------------------------------

usage() {
    cat <<'USAGE'
Usage: ./install.sh [OPTIONS]

  --clean                 Tear down container + volumes before reinstalling.
  --no-cache              Force docker buildx --no-cache on the image build.
  --gpu MODE              Override GPU detection (nvidia | integrated | software).
  --workspace-dir PATH    Override WORKSPACE_DIR auto-detection.
  --help, -h              Show this message.

Exit codes:
  0    Success.
  1    Generic failure.
  2    Docker not installed or daemon unreachable.
  3    Unsupported platform (e.g. WSL2).
  4    GPU mode requested but prerequisites missing.
USAGE
}

# --- Arg parsing -----------------------------------------------------------

CLEAN=0
NO_CACHE=0
GPU_OVERRIDE=""
WORKSPACE_DIR_OVERRIDE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --clean)         CLEAN=1; shift ;;
        --no-cache)      NO_CACHE=1; shift ;;
        --gpu)           GPU_OVERRIDE="${2:-}"; shift 2 ;;
        --workspace-dir) WORKSPACE_DIR_OVERRIDE="${2:-}"; shift 2 ;;
        --help|-h)       usage; exit 0 ;;
        *)               usage >&2; die "unknown option: $1" 1 ;;
    esac
done

# --- Locate ourselves ------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# --- Host platform ---------------------------------------------------------

if [ -f /proc/version ] && grep -qi microsoft /proc/version; then
    die "WSL2 is not supported by mirte-docker. See README." 3
fi

command -v docker >/dev/null 2>&1 || die "docker not installed." 2
docker info >/dev/null 2>&1 || \
    die "docker daemon not reachable; is the service running?" 2

# --- Identity --------------------------------------------------------------

HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

# --- Render-group GID (for integrated GPU mode) ---------------------------

RENDER_GID="$(getent group render 2>/dev/null | cut -d: -f3 || true)"
if [ -z "$RENDER_GID" ]; then
    RENDER_GID="$(getent group video 2>/dev/null | cut -d: -f3 || true)"
fi

# --- DISPLAY ---------------------------------------------------------------

DISPLAY="${DISPLAY:-:0}"

# --- GPU detection ---------------------------------------------------------

detect_gpu() {
    if [ -n "$GPU_OVERRIDE" ]; then
        echo "$GPU_OVERRIDE"
        return
    fi
    if [ -n "${MIRTE_GPU:-}" ]; then
        echo "$MIRTE_GPU"
        return
    fi
    if command -v nvidia-smi >/dev/null 2>&1 \
        && docker info 2>/dev/null | grep -qi 'runtimes.*nvidia'; then
        echo "nvidia"
        return
    fi
    if [ -e /dev/dri/renderD128 ]; then
        echo "integrated"
        return
    fi
    echo "software"
}

MIRTE_GPU="$(detect_gpu)"
case "$MIRTE_GPU" in
    nvidia|integrated|software) ;;
    *) die "invalid MIRTE_GPU value: $MIRTE_GPU (expected nvidia|integrated|software)" 4 ;;
esac

case "$MIRTE_GPU" in
    nvidia)
        command -v nvidia-smi >/dev/null 2>&1 || \
            die "nvidia-smi not found. Install NVIDIA Container Toolkit:
  https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html" 4
        docker info 2>/dev/null | grep -qi 'runtimes.*nvidia' || \
            die "nvidia runtime not registered with Docker. Run:
  sudo nvidia-ctk runtime configure --runtime=docker
  sudo systemctl restart docker" 4
        ;;
    integrated)
        [ -e /dev/dri/renderD128 ] || \
            die "no /dev/dri/renderD128 device. Integrated GPU mode needs a DRI render device." 4
        [ -n "$RENDER_GID" ] || \
            die "no render or video group on host; cannot determine RENDER_GID for /dev/dri access." 4
        ;;
    software) ;;
esac

log_info "Host: UID=$HOST_UID GID=$HOST_GID DISPLAY=$DISPLAY"
log_info "GPU mode: $MIRTE_GPU"

# --- Mode detection (standalone vs submodule) -----------------------------

SUPER="$(git rev-parse --show-superproject-working-tree 2>/dev/null || true)"
if [ -n "$WORKSPACE_DIR_OVERRIDE" ]; then
    WORKSPACE_DIR="$WORKSPACE_DIR_OVERRIDE"
elif [ -n "${WORKSPACE_DIR:-}" ]; then
    : # already in env
elif [ -n "$SUPER" ]; then
    WORKSPACE_DIR="$SUPER/ros2_ws"
    log_info "Submodule mode (parent: $SUPER)"
else
    WORKSPACE_DIR="$SCRIPT_DIR/ros2_ws"
    log_info "Standalone mode"
fi

WORKSPACE_DIR="$(realpath -m "$WORKSPACE_DIR")"
log_info "WORKSPACE_DIR: $WORKSPACE_DIR"

# --- .env writer with key preservation ------------------------------------

write_env() {
    local env_file="$SCRIPT_DIR/.env"
    declare -A new_kv
    local kv k v
    for kv in "$@"; do
        k="${kv%%=*}"
        v="${kv#*=}"
        new_kv["$k"]="$v"
    done

    declare -A merged_kv
    if [ -f "$env_file" ]; then
        # Preserve existing keys (notably user-edited MIRTE_REF, RMW_IMPLEMENTATION).
        while IFS='=' read -r k v; do
            [[ "$k" =~ ^[A-Z_]+$ ]] || continue
            merged_kv["$k"]="$v"
        done < "$env_file"
    elif [ -f "$SCRIPT_DIR/.env.example" ]; then
        # First run — seed user-controlled keys from .env.example so MIRTE_REF
        # and RMW_IMPLEMENTATION get defaults.
        while IFS='=' read -r k v; do
            [[ "$k" =~ ^[A-Z_]+$ ]] || continue
            merged_kv["$k"]="$v"
        done < "$SCRIPT_DIR/.env.example"
    fi

    # Auto-detected keys win.
    for k in "${!new_kv[@]}"; do
        merged_kv["$k"]="${new_kv[$k]}"
    done

    {
        echo "# Generated by install.sh — auto-detected values are refreshed every run."
        echo "# User-edited values (MIRTE_REF, RMW_IMPLEMENTATION) are preserved across re-runs."
        local sorted_keys
        sorted_keys=$(printf '%s\n' "${!merged_kv[@]}" | sort)
        for k in $sorted_keys; do
            echo "${k}=${merged_kv[$k]}"
        done
    } > "${env_file}.tmp"
    mv "${env_file}.tmp" "$env_file"
}

# --- X11 cookie setup -----------------------------------------------------

setup_x11() {
    local xauth_file="$SCRIPT_DIR/.docker.xauth"
    if command -v xauth >/dev/null 2>&1; then
        rm -f "$xauth_file"
        touch "$xauth_file"
        if xauth nlist "$DISPLAY" 2>/dev/null \
            | sed -e 's/^..../ffff/' \
            | xauth -f "$xauth_file" nmerge - 2>/dev/null; then
            chmod a+r "$xauth_file"
            write_env "XAUTHORITY=$xauth_file"
            log_info "X11 cookie written to $xauth_file"
            return
        fi
        log_warn "xauth cookie generation failed; falling back to xhost."
    else
        log_warn "xauth not installed; using xhost fallback (looser security)."
    fi
    xhost +local:docker >/dev/null 2>&1 || \
        log_warn "xhost +local:docker failed; GUI may not display."
    write_env "XAUTHORITY=${XAUTHORITY:-${HOME}/.Xauthority}"
}

# --- Write .env first (before docker compose needs it) --------------------

write_env \
    "HOST_UID=$HOST_UID" \
    "HOST_GID=$HOST_GID" \
    "WORKSPACE_DIR=$WORKSPACE_DIR" \
    "MIRTE_GPU=$MIRTE_GPU" \
    "RENDER_GID=$RENDER_GID" \
    "DISPLAY=$DISPLAY" \
    "COMPOSE_FILE=compose.yml:compose.gpu.${MIRTE_GPU}.yml" \
    "COMPOSE_PROJECT_NAME=mirte"

setup_x11

# --- Tear down (--clean) --------------------------------------------------

if [ "$CLEAN" -eq 1 ]; then
    log_info "Tearing down previous container + volumes (--clean)"
    docker compose down -v 2>/dev/null || true
    rm -rf "$WORKSPACE_DIR/build" "$WORKSPACE_DIR/install" "$WORKSPACE_DIR/log"
fi

# --- Ensure workspace dir exists BEFORE compose mounts it ----------------
# If the dir doesn't exist, Docker auto-creates it as root:root, which
# breaks subsequent host-side mkdir/clone operations. Create as host user
# first so the bind mount inherits correct ownership.
WS_SRC="$WORKSPACE_DIR/src"
mkdir -p "$WS_SRC"

# --- Bring up the container ----------------------------------------------

# `docker compose up` does not accept --no-cache; it must be passed to a
# separate `docker compose build` invocation, which is then re-used by `up`.
if [ "$NO_CACHE" -eq 1 ]; then
    log_info "Forcing image rebuild from scratch (--no-cache)"
    docker compose build --no-cache
fi

log_info "Bringing up container (image build on first run, ~8-15 min cold)"
docker compose up -d --build

# --- First-time MIRTE workspace setup -------------------------------------

if [ ! -d "$WS_SRC/mirte-gazebo" ]; then
    log_info "Cloning MIRTE source into $WS_SRC"

    command -v envsubst >/dev/null 2>&1 || \
        die "envsubst not installed. On Debian/Ubuntu: 'sudo apt install gettext-base'." 1

    # 1. Clone mirte-gazebo (top-level repo containing the launch files).
    #    Our sources.repos only lists the *imports* (gazebo_grasp_fix and
    #    mirte-ros-packages); mirte-gazebo itself must be cloned directly.
    docker compose exec -T mirte_sim bash -lc \
        "cd /ros2_ws/src && git clone --branch main https://github.com/mirte-robot/mirte-gazebo.git"

    # 2. Expand MIRTE_REF in our sources.repos and vcs-import the siblings.
    expanded_repos="$(mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f '$expanded_repos'" EXIT

    MIRTE_REF_VAL="$(grep '^MIRTE_REF=' "$SCRIPT_DIR/.env" | cut -d= -f2)"
    # shellcheck disable=SC2016  # single quotes intentional: envsubst variable list
    MIRTE_REF="$MIRTE_REF_VAL" envsubst '$MIRTE_REF' \
        < "$SCRIPT_DIR/sources.repos" > "$expanded_repos"

    # vcstool may not be on host, but it IS in the image — exec there.
    docker cp "$expanded_repos" mirte_sim:/tmp/sources.repos.expanded
    docker compose exec -T mirte_sim bash -lc \
        "cd /ros2_ws && vcs import src/ < /tmp/sources.repos.expanded"
else
    log_info "MIRTE source already present at $WS_SRC/mirte-gazebo — skipping clone"
fi

# --- COLCON_IGNORE the trim list (idempotent) ----------------------------

# These five packages are upstream parts of mirte-ros-packages that are not
# needed for the simulation and break the build (notably mirte_telemetrix_cpp,
# whose tmx-cpp submodule is not initialised — see mirte-gazebo issue #4).
for pkg in mirte_bringup mirte_telemetrix_cpp mirte_teleop mirte_test mirte_zenoh_setup; do
    pkg_dir="$WS_SRC/mirte-ros-packages/$pkg"
    if [ -d "$pkg_dir" ]; then
        touch "$pkg_dir/COLCON_IGNORE"
    fi
done

# --- First colcon build ---------------------------------------------------

if [ ! -d "$WORKSPACE_DIR/install" ]; then
    log_info "Running first colcon build (this takes a few minutes)"
    docker compose exec -T mirte_sim bash -lc \
        "cd /ros2_ws && colcon build --symlink-install"
else
    log_info "Workspace already built — skipping initial colcon build"
fi

# --- Done -----------------------------------------------------------------

cat <<DONE

[info] Done.

Try:
  docker compose exec mirte_sim bash -lc \\
    'ros2 launch mirte_gazebo gazebo_mirte_master_empty.launch.xml'

To open a shell in the container:
  docker compose exec mirte_sim bash

To stop the container:
  docker compose stop

To tear down + remove volumes:
  ./install.sh --clean
DONE
