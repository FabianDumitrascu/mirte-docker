# syntax=docker/dockerfile:1.6
# SPDX-License-Identifier: Apache-2.0

FROM osrf/ros:humble-desktop-full-jammy@sha256:754442cc791309a99e2007b476c44ef318db9081a213e53e9cc8ef84cef243e3

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Gazebo Classic (NOT included in osrf/ros:humble-desktop-full), ros2_control
# glue, Cyclone DDS, build tooling, X11/GL libs for the GUI, editor extras.
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ros-humble-gazebo-ros-pkgs \
        ros-humble-gazebo-ros2-control \
        ros-humble-moveit \
        ros-humble-nav2-bringup \
        ros-humble-rmw-cyclonedds-cpp \
        ros-humble-ros2controlcli \
        ros-humble-ros2-controllers \
        ros-humble-slam-toolbox \
        python3-vcstool \
        python3-rosdep \
        python3-colcon-common-extensions \
        libx11-6 libxext6 libxrender1 libxcb1 libx11-xcb1 \
        libxcb-glx0 libxkbcommon-x11-0 \
        libgl1-mesa-glx libgl1-mesa-dri mesa-utils libqt5gui5 \
        sudo bash-completion git nano less procps \
    && rm -rf /var/lib/apt/lists/*

# rosdep init + update + throwaway-clone-for-rosdep-keys, all in one layer so
# the apt index is fresh when `rosdep install` shells out to apt and the layer
# is cleanly self-contained for cleanup.
ARG MIRTE_SEED_REF=develop
# hadolint ignore=DL3003
RUN apt-get update \
    && { rosdep init || true; } \
    && rosdep update --rosdistro humble \
    && git clone https://github.com/mirte-robot/mirte-gazebo.git /tmp/_seed \
    && cd /tmp/_seed \
    && sed -i "s|version: develop|version: ${MIRTE_SEED_REF}|" sources.repos \
    && vcs import < sources.repos \
    && rosdep install --from-paths . --ignore-src --rosdistro humble -y -r \
    && rm -rf /tmp/_seed \
    && rm -rf /var/lib/apt/lists/*

# slam_toolbox config tuned for MIRTE's TF tree (base_link, no base_footprint).
# Use via `slam_params_file:=/etc/mirte/slam.yaml` on the launch command line.
COPY config/mirte_slam.yaml /etc/mirte/slam.yaml

# nav2 params with AMCL's base_frame_id set to base_link (same TF-tree fix as
# above, applied to nav2's localization stack). Use via
# `params_file:=/etc/mirte/nav2.yaml` on the launch command line.
COPY config/mirte_nav2.yaml /etc/mirte/nav2.yaml

# Test world for verifying the SLAM + nav2 stack — a simple 6x6m enclosed
# room with four interior obstacles. Use via
# `world:=/etc/mirte/worlds/test_room.world` on the launch command line.
COPY worlds/test_room.world /etc/mirte/worlds/test_room.world

# UID/GID-matched non-root user. Created AFTER the apt-install + rosdep layers
# so changing HOST_UID across hosts doesn't invalidate the multi-GB cache.
ARG HOST_UID=1000
ARG HOST_GID=1000
RUN if ! getent group ${HOST_GID} >/dev/null 2>&1; then \
        groupadd -g ${HOST_GID} mirte; \
    fi \
    && useradd -l -m -u ${HOST_UID} -g ${HOST_GID} -s /bin/bash mirte \
    && echo 'mirte ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/mirte \
    && chmod 0440 /etc/sudoers.d/mirte

ENV RMW_IMPLEMENTATION=rmw_cyclonedds_cpp \
    QT_X11_NO_MITSHM=1 \
    NVIDIA_DRIVER_CAPABILITIES=all \
    NVIDIA_VISIBLE_DEVICES=all \
    GAZEBO_MODEL_DATABASE_URI=""

# Auto-source ROS underlay + workspace overlay for every login shell. This is
# what makes `docker compose exec mirte_sim bash -lc 'colcon build'` work — the
# entrypoint only runs for PID 1, but /etc/profile.d/*.sh runs for every
# `bash -l` invocation (including `-lc 'cmd'`).
RUN printf '%s\n' \
        'source /opt/ros/humble/setup.bash' \
        '[ -f /ros2_ws/install/setup.bash ] && source /ros2_ws/install/setup.bash || true' \
        > /etc/profile.d/mirte_ros.sh \
    && chmod 644 /etc/profile.d/mirte_ros.sh

# Entrypoint sources ROS for PID 1 (for `docker run mirte-docker bash` paths).
RUN printf '%s\n' \
        '#!/usr/bin/env bash' \
        'set -e' \
        'source /opt/ros/humble/setup.bash' \
        'if [ -f /ros2_ws/install/setup.bash ]; then' \
        '  source /ros2_ws/install/setup.bash' \
        'fi' \
        'exec "$@"' \
        > /usr/local/bin/mirte_entrypoint.sh \
    && chmod +x /usr/local/bin/mirte_entrypoint.sh

USER mirte
WORKDIR /ros2_ws

ENTRYPOINT ["/usr/local/bin/mirte_entrypoint.sh"]
CMD ["bash"]
