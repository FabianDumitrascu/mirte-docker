# mirte-docker

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

A Linux-only Docker environment for running the [MIRTE](https://mirte.org) educational robot's Gazebo Classic simulation. One command from clone to a running sim — no native ROS install, no Ubuntu version mismatches.

---

## Why this exists

MIRTE is an educational mobile robot platform from TU Delft. Its [official simulation install procedure](https://docs.mirte.org/0.2.0/doc/simulation/install_simulation.html) requires Ubuntu 22.04 with ROS 2 Humble and Gazebo Classic 11. That combination is hostile to install on any modern Linux distribution:

- **Gazebo Classic** reached upstream end-of-life in **January 2025** and is not packaged for Ubuntu 24.04 or newer.
- **ROS 2 Humble** is locked to Ubuntu 22.04 (Jammy).

So on a current laptop running Ubuntu 24.04, Fedora, Arch, or Debian 12, the canonical MIRTE install path simply doesn't work. This repo solves that by containerising the entire runtime — ROS 2 Humble, Gazebo Classic 11, MIRTE's system dependencies — while keeping a normal developer experience: source on the host, edited in your normal editor, GUI through your host X server, GPU acceleration where available, and files owned by you (not root).

The intent is twofold: a working sim for any Linux user, and a re-usable submodule that course projects can pin to a tagged release.

---

## Prerequisites

- **Linux host.** Ubuntu 22.04+, Debian 12+, Fedora 39+, Arch, or any other modern distro with Docker support. **WSL2 / Docker Desktop / Windows / macOS are not supported.**
- **Docker Engine** ≥ 20.10.
- **Docker Compose v2+** (the `docker compose` plugin, not legacy `docker-compose`).
- **Git** and **Bash**.
- **xauth** (`apt install xauth` on Debian/Ubuntu, `pacman -S xorg-xauth` on Arch). Recommended; install.sh falls back to `xhost +local:docker` if missing.
- **envsubst** (`apt install gettext-base` on Debian/Ubuntu).
- **NVIDIA users:** [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html) installed and registered as a Docker runtime. Verify with `docker info | grep -i nvidia`.

---

## Quickstart (standalone)

```bash
git clone https://github.com/<owner>/mirte-docker.git
cd mirte-docker
./install.sh
```

First run takes ~8–15 minutes (Docker image build + MIRTE source clone + first colcon build). Re-running is idempotent and fast.

Then launch the simulation:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_gazebo gazebo_mirte_master_empty.launch.xml'
```

Gazebo opens with the MIRTE Master robot in an empty world. Drive it from another terminal:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 run teleop_twist_keyboard teleop_twist_keyboard \
     --ros-args --remap cmd_vel:=/mirte_base_controller/cmd_vel_unstamped'
```

Plan and execute arm trajectories with MoveIt — in a third terminal, while the sim is running:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_moveit_config mirte_moveit.launch.py use_sim_time:=true'
```

RViz opens with the MotionPlanning panel. Drag the interactive marker on the arm tip, click "Plan", then "Execute" — the arm moves in Gazebo. The `use_sim_time:=true` override is required because the upstream launch file defaults to wall clock; without it `move_group` won't validate joint states from the sim and execution aborts. Inside the container the `ros2 control` CLI is also available — e.g. `docker compose exec mirte_sim bash -lc 'ros2 control list_controllers'` shows the live controllers (joint_state_broadcaster + arm + gripper + pid_wheels_controller; the upstream `mirte_base_controller` does not load because its mecanum-drive controller plugin is intentionally not installed in v0.2.x — see CLAUDE.md).

### Build a 2D map with SLAM

In a third terminal, while the sim is running:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch slam_toolbox online_async_launch.py use_sim_time:=true \
     slam_params_file:=/etc/mirte/slam.yaml'
```

The `slam_params_file:=/etc/mirte/slam.yaml` override is required: slam_toolbox's upstream default config has `base_frame: base_footprint`, but MIRTE's URDF only publishes `base_link` (no intermediate base_footprint). Without the override, slam_toolbox emits a "Failed to compute odom pose" warning loop and never builds a map. The image bakes in `/etc/mirte/slam.yaml` with `base_frame: base_link` and otherwise identical defaults.

`slam_toolbox` subscribes to `/scan` (the LIDAR) and `/odom` and publishes an OccupancyGrid on `/map` plus the `map → odom → base_link` TF chain. Drive the robot around with teleop (the second terminal in the Quickstart) — RViz's `/map` topic will fill in as the lidar sweeps the world. Save:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 run nav2_map_server map_saver_cli -f /ros2_ws/empty_world_map'
```

The map is written to your host workspace at `ros2_ws/empty_world_map.{pgm,yaml}`.

### Localize on a saved map with nav2

Stop `slam_toolbox`, then in the same third terminal:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch nav2_bringup bringup_launch.py use_sim_time:=true \
     map:=/ros2_ws/empty_world_map.yaml \
     params_file:=/etc/mirte/nav2.yaml'
```

The `params_file:=/etc/mirte/nav2.yaml` override is required for the same TF-tree reason as the SLAM one: AMCL's upstream default has `base_frame_id: "base_footprint"` which doesn't exist in MIRTE's URDF. Without it AMCL spams "Couldn't transform from lidar_link to base_footprint" forever and the particle filter never updates.

`AMCL` takes the saved map and tracks the robot's pose. In RViz, use "2D Pose Estimate" to seed AMCL near the robot's actual sim pose, then "Nav2 Goal" to plan a path. Costmap tuning (footprint, inflation radius, planner timeouts) is up to you — the defaults work for empty worlds, less well for cluttered ones.

---

## Quickstart (as a submodule)

If you have a parent project (e.g. an MDP course project) and want `mirte-docker` to live under it:

```bash
# In your parent project
git submodule add https://github.com/<owner>/mirte-docker.git docker
git submodule update --init --recursive

./docker/install.sh
```

The MIRTE workspace defaults to your parent project's root (`./ros2_ws/`), not inside the submodule. So your parent project's layout becomes:

```
parent/
├── docker/        ← mirte-docker (submodule)
├── ros2_ws/       ← MIRTE source, build/, install/, log/
└── ...your project files
```

Add `ros2_ws/` to your parent project's `.gitignore` (it's not gitignored automatically — only files inside the submodule are).

To pin to a specific release, check out the tag inside the submodule and commit the gitlink:

```bash
cd docker && git checkout v0.1.0 && cd ..
git add docker && git commit -m "pin mirte-docker to v0.1.0"
```

---

## GPU mode

`install.sh` auto-detects one of three modes:

| Mode | Detection | Performance |
|---|---|---|
| `nvidia` | `nvidia-smi` present AND `docker info` shows the `nvidia` runtime | Full hardware acceleration |
| `integrated` | `/dev/dri/renderD128` exists | Hardware-accelerated on Intel/AMD iGPU |
| `software` | Fallback when no GPU access | ~5–15 fps for empty worlds; usable for headless tests |

Override detection at install time:

```bash
./install.sh --gpu nvidia      # or integrated, or software
```

Or set `MIRTE_GPU` in `.env` after install:

```bash
echo "MIRTE_GPU=integrated" >> .env
docker compose up -d --force-recreate
```

---

## Common commands

```bash
# Open a shell in the running container
docker compose exec mirte_sim bash

# Rebuild the workspace after editing MIRTE source on the host
docker compose exec mirte_sim bash -lc 'cd /ros2_ws && colcon build --symlink-install'

# View container logs
docker compose logs -f mirte_sim

# Stop the container without removing it (state preserved)
docker compose stop

# Restart after a stop
docker compose start

# Tear down container + remove volumes (workspace contents preserved on host)
./install.sh --clean

# Rebuild the image from scratch
./install.sh --no-cache
```

You don't need to remember `-f compose.yml -f compose.gpu.<mode>.yml` flags — `install.sh` writes `COMPOSE_FILE` into `.env` so every `docker compose ...` invocation picks up the right chain automatically.

---

## Try also

The MIRTE Pioneer variant on a RoboCup-Junior course:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_gazebo gazebo_mirte_pioneer_robocupjunior.launch.xml'
```

A simpler differential-drive robot on a competition track with line-following IR sensors. Useful for educational use.

---

## Examples & verification recipes

Diagnostic commands and small recipes that go a level deeper than the Quickstart — useful for verifying things are working, inspecting state, and debugging.

### Verify GPU rendering

Confirm OpenGL inside the container is actually going through your GPU rather than falling back to software:

```bash
# What renderer is OpenGL using?
docker compose exec mirte_sim bash -lc 'glxinfo -B | grep -iE "vendor|renderer"'
# Want: "OpenGL renderer string: NVIDIA GeForce ..." (NVIDIA mode)
# Bad:  "OpenGL renderer string: llvmpipe ..."        (CPU software fallback)

# Is the NVIDIA GPU actually reachable?
docker compose exec mirte_sim nvidia-smi

# Quick FPS sanity check (opens a small spinning-gears window)
docker compose exec mirte_sim bash -lc 'vblank_mode=0 glxgears -info 2>&1 | head -5'
```

If `nvidia-smi` works but `glxinfo` says `llvmpipe`, you've hit the hybrid-laptop GLX dispatch issue — see the "single-digit FPS" troubleshooting section below.

### Inspect the live ROS 2 graph

```bash
# All active topics
docker compose exec mirte_sim bash -lc 'ros2 topic list'

# All active services
docker compose exec mirte_sim bash -lc 'ros2 service list'

# All active controllers (from ros2_control)
docker compose exec mirte_sim bash -lc 'ros2 control list_controllers'
# Expect: joint_state_broadcaster, mirte_master_arm_controller,
#         mirte_master_gripper_controller, pid_wheels_controller — all "active".
# mirte_base_controller is intentionally absent in v0.2.x (see CLAUDE.md).

# Snapshot of /odom (where the robot thinks it is)
docker compose exec mirte_sim bash -lc 'ros2 topic echo --once /odom'

# Lidar topic info
docker compose exec mirte_sim bash -lc 'ros2 topic info /scan -v'

# Generate a PDF of the full TF tree (then docker cp it out to view)
docker compose exec mirte_sim bash -lc 'cd /tmp && ros2 run tf2_tools view_frames'
docker compose cp mirte_sim:/tmp/frames.pdf ./frames.pdf

# Look up a specific transform live
docker compose exec mirte_sim bash -lc 'ros2 run tf2_ros tf2_echo map odom'
docker compose exec mirte_sim bash -lc 'ros2 run tf2_ros tf2_echo odom base_link'
```

### Verify SLAM is actually building a map

slam_toolbox emits very little log output once it's running — these checks confirm it's actually integrating scans:

```bash
# 1. Is something publishing on /map?
docker compose exec mirte_sim bash -lc 'ros2 topic info /map -v'
# Want: Publisher count: 1, Node name: slam_toolbox

# 2. Is the map growing? Run twice with ~30 s of teleop in between.
#    The width/height should be larger on the second probe.
docker compose exec mirte_sim bash -lc 'timeout 3 ros2 topic echo --once /map_metadata'

# 3. Does the map contain real data (not just unknown cells)?
docker compose exec mirte_sim bash -lc \
  'timeout 3 ros2 topic echo --once /map | grep -A1 "^data" | tr "," "\n" | sort -u | head'
# Want: a mix of -1 (unknown), 0 (free), 100 (occupied).
# If only -1: lidar isn't being integrated despite no errors.

# 4. Is slam_toolbox publishing the map → odom transform?
docker compose exec mirte_sim bash -lc 'timeout 3 ros2 run tf2_ros tf2_echo map odom'
# Want: a translation/rotation pair updated continuously. That's the
# pose-graph optimizer correcting accumulated odom drift.

# 5. The "is this broken?" one-liner — count "Failed to compute odom pose"
#    warnings over 15 s of slam launch. After v0.2.1 this should print 0.
docker compose exec mirte_sim bash -lc '
  nohup ros2 launch mirte_gazebo gazebo_mirte_master_empty.launch.xml gui:=False \
    >/tmp/sim.log 2>&1 &
  for i in $(seq 1 10); do sleep 2; grep -q "Successfully spawned entity" /tmp/sim.log && break; done
  timeout 15 ros2 launch slam_toolbox online_async_launch.py use_sim_time:=true \
    slam_params_file:=/etc/mirte/slam.yaml 2>&1 \
    | grep -cE "Failed to compute odom pose"
'
```

### Visualize SLAM in RViz

slam_toolbox ships an RViz config but its default view often points away from the actual map area. To see the map grow in real time:

```bash
docker compose exec mirte_sim bash -lc \
  'rviz2 -d /opt/ros/humble/share/slam_toolbox/config/slam_toolbox_default.rviz'
```

Then in the RViz UI:

1. **Displays panel → Global Options → Fixed Frame** = `map` (not `odom` or `base_link`).
2. **Add → By topic → /map → Map** if not already added; tick the checkbox.
3. **Add → By topic → /tf → TF** to see the frame tree as axis triads.
4. **Add → RobotModel** with `Description Topic = /robot_description` and `Visual Enabled` ticked — shows MIRTE in the scene.
5. **Views panel (right side) → Type: TopDownOrtho, Target Frame: base_link, Scale: 50** — locks the camera onto the robot from above so the map grows under it as you drive.

The `MergeMaps: Failed to merge maps, is service running?` warning at the bottom is harmless — it's the slam_toolbox panel trying to talk to a service that only exists in offline mode. Ignore.

### Drive a manual demo loop

Reproducible "drive forward 1 m, stop" without keyboard input:

```bash
# In one shell: launch the sim
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_gazebo gazebo_mirte_master_empty.launch.xml'

# In another: forward 0.4 m/s for 2.5 s, then a zero command to stop
docker compose exec mirte_sim bash -lc '
  timeout 2.5 ros2 topic pub -r 30 /cmd_vel geometry_msgs/msg/Twist "{linear: {x: 0.4}}"
  ros2 topic pub --once /cmd_vel geometry_msgs/msg/Twist "{linear: {x: 0.0}}"
'

# Confirm the robot moved by reading /odom before and after
docker compose exec mirte_sim bash -lc 'ros2 topic echo --once /odom | grep -A3 position'
```

### Plan an arm trajectory programmatically (no RViz)

```bash
# Sim must be running in another terminal first.
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_moveit_config mirte_moveit.launch.py use_sim_time:=true' &

# Send a named goal (defined in the SRDF) — moves the arm to its "home" pose
docker compose exec mirte_sim bash -lc '
  ros2 topic pub --once /move_group/goal moveit_msgs/msg/MoveGroupAction \
    "{}"  # actual goal serialization is non-trivial — use the moveit_py API
'

# Easier: drop into a Python REPL with rclpy + moveit_py
docker compose exec -it mirte_sim bash -lc 'python3 -i -c "
from moveit_py.core import MoveItPy
mirte = MoveItPy(node_name=\"mirte_repl\")
arm = mirte.get_planning_component(\"mirte_arm\")
print(\"groups:\", mirte.get_planning_components())
"'
```

### Killing stale processes inside the container

If a launch is hung after Ctrl-C and a re-launch errors with "topic already exists" or similar:

```bash
docker compose exec --user root mirte_sim bash -lc \
  'pkill -9 -f gzserver; pkill -9 -f gzclient; pkill -9 -f spawn_entity; pkill -9 -f spawner; pkill -9 -f robot_state_publisher; pkill -9 -f twist_mux; pkill -9 -f "ros2 launch"; pkill -9 -f rviz2'
```

If that's not enough, recreate the container from scratch:

```bash
docker compose up -d --force-recreate
```

This is the "have you tried turning it off and on again" of mirte-docker — fast and almost always fixes weirdness.

### Reset the host workspace

If `colcon build` is producing strange errors that don't match your source changes, blow away the build artifacts and rebuild from scratch:

```bash
# As root because Docker may have created some files as root inside ros2_ws/build
docker run --rm -v "$PWD":/host alpine sh -c 'rm -rf /host/ros2_ws/build /host/ros2_ws/install /host/ros2_ws/log'

docker compose exec mirte_sim bash -lc 'cd /ros2_ws && colcon build --symlink-install'
```

### End-to-end SLAM + localization demo

The image ships a small test world at `/etc/mirte/worlds/test_room.world` — a 6m × 6m enclosed room with four interior obstacles (a red cube, a green tilted box, a blue cylinder, a yellow long box) — designed to give slam_toolbox enough geometric variety to build a recognisable map and exercise loop closure when you drive a full lap. Use it to verify the SLAM stack end-to-end.

You'll want **five terminal panes** open at once. Open each one with `docker compose exec mirte_sim bash -lc '<command>'` (or `bash -l` and run interactively).

#### Phase 1 — Map the room with SLAM

**Terminal A: launch the sim with the test world.**

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_gazebo gazebo_mirte_master_empty.launch.xml \
     world:=/etc/mirte/worlds/test_room.world'
```

Gazebo opens with the MIRTE robot inside the test room. The `world:=…` argument is what swaps in the test world; without it you'd get the empty world.

**Terminal B: launch slam_toolbox** (the v0.2.1 config-file override is required; without it slam_toolbox warns "Failed to compute odom pose" forever).

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch slam_toolbox online_async_launch.py use_sim_time:=true \
     slam_params_file:=/etc/mirte/slam.yaml'
```

**Terminal C: open RViz to watch the map grow.**

```bash
docker compose exec mirte_sim bash -lc \
  'rviz2 -d /opt/ros/humble/share/slam_toolbox/config/slam_toolbox_default.rviz'
```

In RViz:
1. **Global Options → Fixed Frame** = `map`.
2. **Add → By topic → /map → Map** (if not already there).
3. **Add → RobotModel** (`Description Topic = /robot_description`).
4. **Views panel → Type: TopDownOrtho, Target Frame: base_link, Scale: 50** — locks the camera onto the robot from above.

**Terminal D: teleop and drive the robot a full lap around the room.**

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 run teleop_twist_keyboard teleop_twist_keyboard \
     --ros-args --remap cmd_vel:=/mirte_base_controller/cmd_vel_unstamped'
```

The remap is critical: MIRTE's launch file runs a `twist_mux` that fans `/zero_cmd_vel` (a 100 Hz zero-velocity stream) and `/mirte_base_controller/cmd_vel_unstamped` (your teleop) into `/cmd_vel`, with the `cmd_vel_unstamped` input given higher priority. Publishing teleop directly to `/cmd_vel` makes it fight twist_mux's 100 Hz zero stream — you get short bursts of motion that stop immediately. Publishing to `cmd_vel_unstamped` lets twist_mux forward your commands cleanly.

Use `i`/`,`/`j`/`l` keys for forward/back/left/right, `q`/`z` to scale velocity. Drive a lap around the perimeter, weaving past each obstacle. Keep going until the four walls are cleanly visible in the OccupancyGrid (the gray pixels in RViz). A full lap typically takes 1–3 minutes.

**Terminal E: save the map.**

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 run nav2_map_server map_saver_cli -f /ros2_ws/test_room_map'
```

This writes `test_room_map.pgm` (the raster) and `test_room_map.yaml` (the metadata) to your host workspace at `ros2_ws/test_room_map.{pgm,yaml}`. View the PGM directly with any image viewer to confirm the map looks right.

Once saved, **stop slam_toolbox** in Terminal B (Ctrl-C). Leave the sim (Terminal A) and RViz (Terminal C) running.

#### Phase 2 — Localize on the saved map with AMCL

**Terminal B (reused): launch nav2's localization stack with the saved map.**

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch nav2_bringup localization_launch.py use_sim_time:=true \
     map:=/ros2_ws/test_room_map.yaml \
     params_file:=/etc/mirte/nav2.yaml'
```

This starts `map_server` (publishes the saved map on `/map` again) and `amcl` (the Adaptive Monte Carlo Localization filter that tracks the robot's pose given the map + lidar). After a few seconds you should see:

```
[lifecycle_manager-3]: Managed nodes are active
```

In RViz:
1. **Add → By topic → /particle_cloud → PoseArray** — visualises AMCL's particle cloud (each red arrow is one hypothesis of where the robot might be).
2. **Add → By topic → /amcl_pose → PoseWithCovariance** — the filter's mean estimate.
3. Click the **"2D Pose Estimate"** tool in the RViz toolbar, then click+drag on the map at the robot's actual position (you can see it from the Gazebo window) and drag in the direction the robot is facing. AMCL initialises its particle cloud around that pose.

Now teleop the robot again (Terminal D, same command as before). As it moves:

- The particle cloud should **converge** — start out as a large fan of arrows, shrink as AMCL gets confident.
- The Gazebo robot's actual pose (which you can read from `/odom`) and AMCL's estimated pose (`/amcl_pose`) should track each other within a few centimetres.
- The map underneath stays fixed (this is the crucial difference vs. SLAM mode — we're no longer building, just localizing).

Verify numerically that AMCL is publishing its estimate:

```bash
docker compose exec mirte_sim bash -lc 'timeout 3 ros2 topic echo --once /amcl_pose'
```

You want a `pose.pose.position` close to where the robot actually is in Gazebo, and a `covariance` matrix with small diagonal entries (filter has converged).

#### Phase 2b — Optional: send a navigation goal

If you also want to test the planning + control side, swap `localization_launch.py` for the full `bringup_launch.py`:

```bash
docker compose exec mirte_sim bash -lc \
  'ros2 launch nav2_bringup bringup_launch.py use_sim_time:=true \
     map:=/ros2_ws/test_room_map.yaml \
     params_file:=/etc/mirte/nav2.yaml'
```

Then in RViz, click the **"Nav2 Goal"** tool and click+drag somewhere clear inside the map. Nav2 plans a path (visible as a green line) and the planner sends `/cmd_vel` commands to the robot. Note: Nav2's defaults are tuned for differential-drive robots; with our omnidirectional sim and the v0.2.x p3d-only motion path, the controller may oscillate near the goal. The fix is in v0.3.x once the wheel-controller chain is sorted.

#### Cleanup

When you're done, Ctrl-C each terminal in reverse order (Terminal E onwards). Or just nuke everything in the container at once:

```bash
docker compose exec --user root mirte_sim bash -lc \
  'pkill -9 -f gzserver; pkill -9 -f gzclient; pkill -9 -f slam_toolbox; pkill -9 -f amcl; pkill -9 -f rviz2; pkill -9 -f "ros2 launch"'
```

---

### Test that the sim survived `--clean`

Useful when you've changed `Dockerfile`, `install.sh`, or `sources.repos` and want a from-scratch verification:

```bash
./install.sh --clean
./install.sh
docker compose exec mirte_sim bash -lc \
  'ros2 launch mirte_gazebo gazebo_mirte_master_empty.launch.xml gui:=False' &
sleep 30
docker compose exec mirte_sim bash -lc 'ros2 control list_controllers'
# Want: 4 controllers active.
```

---

## Pinning MIRTE source

`mirte-docker` ships with `mirte-ros-packages` pinned via the `MIRTE_REF` env-var. The default in `.env.example` is a SHA verified to build cleanly at the time of release. To track upstream's `develop` branch instead (faster moving, may break):

```bash
echo "MIRTE_REF=develop" >> .env   # or any other branch / tag / SHA
./install.sh --clean              # rebuild from clean state
```

To roll back to a known-good SHA after `develop` breaks something, set `MIRTE_REF` back to the value in `.env.example` (or check the v0.1.0 release notes for known-good SHAs).

---

## Troubleshooting

### `Error: Can't open display: :0`

Your X server isn't accepting the container's connection.

- Verify `echo $DISPLAY` on the host returns `:0` (or your actual display).
- Re-run `./install.sh` to refresh the xauth cookie.
- If `xauth` isn't installed: `sudo apt install xauth` (Debian/Ubuntu) or `sudo pacman -S xorg-xauth` (Arch). Then re-run `./install.sh`.
- Last resort: `xhost +local:docker` on the host (looser security; documented fallback).

### `nvidia-smi: command not found` (or NVIDIA runtime missing)

Install the [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html), then:

```bash
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker
docker info | grep -i nvidia    # should list nvidia under Runtimes
./install.sh --gpu nvidia
```

If you don't have an NVIDIA GPU at all, force a different mode: `./install.sh --gpu integrated` or `./install.sh --gpu software`.

### `Permission denied` on `/dev/dri/renderD128` (integrated GPU mode)

Your container user isn't in the host's render group. `install.sh` reads `getent group render` to find the GID. If your distro names the group differently (some use `video` only):

```bash
getent group render || getent group video
# Note the numeric GID, then in .env:
echo "RENDER_GID=<gid>" >> .env
docker compose up -d --force-recreate
```

### `PackageNotFoundError: 'robocup_home_simulation'` (or similar)

You're running `gazebo_mirte_master_navigation.launch.py`. **Known limitation:** that launch file references kas-lab research packages that are NOT in MIRTE's upstream `sources.repos`. It's broken on vanilla MIRTE installs (not just here). Use `gazebo_mirte_master_empty.launch.xml` or `gazebo_mirte_pioneer_robocupjunior.launch.xml` instead.

### Container exits immediately

Check logs: `docker compose logs mirte_sim`. The most common cause is a missing required env-var (`HOST_UID`, `DISPLAY`, `XAUTHORITY`, `MIRTE_REF`); `compose.yml` deliberately fails loudly when any are missing. Re-run `./install.sh` to regenerate `.env`.

### `colcon build` fails on rosdep keys

Either:
- Network issue during `rosdep install` — retry.
- Upstream MIRTE regression on `develop` — set `MIRTE_REF` back to the verified SHA in `.env.example`, then `./install.sh --clean`.
- Missing apt package in the image — file an issue.

### Wheels don't turn when you teleop

The MIRTE Master uses `ros2_control` + Gazebo's `p3d` plugin to fake mecanum motion (no native mecanum plugin exists for ROS 2 Classic). The launch file spawns the controllers automatically — if wheels are stuck, verify:

```bash
docker compose exec mirte_sim bash -lc 'ros2 control list_controllers'
```

You should see `mirte_base_controller` `active`. If not, the launch file may have failed to start the controllers — restart Gazebo.

### Gazebo renders at single-digit FPS / `glxinfo` shows `llvmpipe` (NVIDIA mode)

`compose.gpu.nvidia.yml` sets `__GLX_VENDOR_LIBRARY_NAME=nvidia` so libglvnd routes OpenGL through the NVIDIA GLX vendor library instead of falling back to Mesa's iris driver (which can't find an Intel render node when the NVIDIA Container Toolkit only forwards `/dev/dri/renderD12N`). If you nevertheless see `OpenGL renderer string: llvmpipe (...)`:

```bash
docker compose exec mirte_sim bash -lc 'glxinfo -B | grep -iE "vendor|renderer"'
```

- Confirm `nvidia-smi` works inside the container (`docker compose exec mirte_sim nvidia-smi`). If it doesn't list your GPU, the NVIDIA Container Toolkit isn't wired correctly — re-install it and re-run `./install.sh --gpu nvidia`.
- Confirm the env-var is set inside the container: `docker compose exec mirte_sim bash -lc 'env | grep GLX'`.
- Force a recreate to pick up the env-var if you upgraded `mirte-docker` from a pre-v0.1.2 release without rebuilding: `docker compose up -d --force-recreate`.

### Sim hangs at launch / `spawn_entity` times out at 30 s

Symptom: `[ERROR] [spawn_urdf]: Service /spawn_entity unavailable. Was Gazebo started with GazeboRosFactory?` after 30 seconds, and gzserver appears to do nothing for tens of seconds during init.

This was a v0.1.0 regression caused by Gazebo Classic blocking on its Fuel model database fetch (`models.gazebosim.org`) during startup whenever that server was slow. v0.1.1+ disables the fetch entirely by baking `GAZEBO_MODEL_DATABASE_URI=""` into the image. With the fetch disabled, gzserver uses only the locally-shipped `sun` and `ground_plane` models, which is what every MIRTE world needs.

If you need to load custom online Fuel models for your own world, override the env-var per-launch:

```bash
docker compose exec mirte_sim bash -lc \
  'GAZEBO_MODEL_DATABASE_URI=http://models.gazebosim.org/ ros2 launch ...'
```

This re-introduces the latency / availability risk on Fuel.

---

## For submodule consumers

The Compose **service name `mirte_sim`** is treated as part of the public API. If you build tooling on top of `mirte-docker` (your own scripts referencing `docker compose exec mirte_sim ...`), it will keep working across `mirte-docker` minor versions. Renaming the service is a major-version bump. The same applies to:

- The env-var names in `.env.example`.
- The `install.sh` CLI flags (`--gpu`, `--workspace-dir`, `--clean`).
- The default workspace location (`$parent/ros2_ws/` in submodule mode).

Pin to an exact tag for reproducibility:

```bash
cd docker && git checkout v0.1.0 && cd ..
git add docker && git commit -m "pin mirte-docker to v0.1.0"
```

---

## License + Acknowledgments

`mirte-docker` is licensed under the **Apache License, Version 2.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

Built on the work of:

- The **[MIRTE](https://github.com/mirte-robot)** team at TU Delft, who created and maintain the robot platform and the simulation.
- **TU Delft**'s educational robotics group, whose copyright disclaimer in MIRTE's NOTICE is propagated here.
- **[RCPRG-ros-pkg/gazebo-grasp-plugin](https://github.com/RCPRG-ros-pkg/gazebo-grasp-plugin)** for the grasp-fix branch that makes MIRTE's gripper actually grip.
- The **Open Robotics** team for the `osrf/ros` Docker images that this image builds on.

This project exists because MIRTE is excellent and its install path is painful. Thanks to the upstream maintainers for the former; this repo only addresses the latter.
