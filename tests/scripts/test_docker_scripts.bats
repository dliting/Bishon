#!/usr/bin/env bats
# Bats tests for Bishon V2 docker deployment scripts.
#
# Coverage:
#   - Syntax (bash -n) for all .sh files under docker/ and scripts/docker/
#   - Defensive style enforcement (set -euo pipefail)
#   - validate-manifest.sh standalone tool
#   - bishon_parse_manifest / bishon_validate_host_dir_fs in lib/common.sh
#
# Run from anywhere in the repo:
#   bats tests/scripts/test_docker_scripts.bats
#
# bats is available via: sudo apt install bats

# Repo root is two levels up from this test file.
REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"

# ---------------------------------------------------------------------------
# 1. Syntax + style for every shell script
# ---------------------------------------------------------------------------

# Helper: list every .sh file the docker deployment ships, plus the entrypoint.
docker_sh_files() {
    find "$REPO_ROOT/docker" "$REPO_ROOT/scripts/docker" -name '*.sh' -type f | sort
}

@test "every docker/*.sh and scripts/docker/*.sh exists" {
    files="$(docker_sh_files)"
    [ -n "$files" ]
}

@test "every .sh passes bash -n syntax check" {
    while IFS= read -r f; do
        run bash -n "$f"
        [ "$status" -eq 0 ]
    done < <(docker_sh_files)
}

@test "every .sh sets -euo pipefail near the top" {
    # Without -e, errors silently continue; without -u, typos in var names
    # silently expand to empty; without -o pipefail, mid-pipeline failures
    # are swallowed. All three are required for any script that runs in
    # production deploy flow.
    while IFS= read -r f; do
        # Skip common.sh — it's a sourced library, not a script.
        [[ "$f" == */lib/common.sh ]] && continue
        # First 20 non-blank non-comment lines must contain the directive.
        grep -m1 -nE '^[[:space:]]*set[[:space:]]+-[a-zA-Z]*e[a-zA-Z]*u[a-zA-Z]*o[[:space:]]+pipefail' "$f" >/dev/null \
            || grep -m1 -nE '^[[:space:]]*set[[:space:]]+-euo[[:space:]]+pipefail' "$f" >/dev/null \
            || { echo "MISSING 'set -euo pipefail' in $f"; false; }
    done < <(docker_sh_files)
}

@test "lib/common.sh is sourceable with no side effects" {
    # Sourcing should produce no output, exit 0.
    run bash -c 'source "$0" && true' "$REPO_ROOT/scripts/common/utils.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# 2. bishon_parse_manifest — pure function, easy to test
# ---------------------------------------------------------------------------

@test "bishon_parse_manifest emits one path per non-comment, non-blank line" {
    tmp="$(mktemp)"
    cat >"$tmp" <<EOF
# comment line
bishon_kernel

   # indented comment
front_end
start.sh
EOF
    result="$(bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_parse_manifest '$tmp'")"
    expected="$(printf 'bishon_kernel\nfront_end\nstart.sh')"
    [ "$result" = "$expected" ]
    rm -f "$tmp"
}

@test "bishon_parse_manifest returns non-zero when manifest missing" {
    run bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_parse_manifest '/nonexistent/MANIFEST'"
    [ "$status" -ne 0 ]
}

@test "bishon_parse_manifest handles trailing-whitespace lines" {
    tmp="$(mktemp)"
    printf '  bishon_kernel  \n\tstart.sh\n' >"$tmp"
    result="$(bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_parse_manifest '$tmp'")"
    [ "$result" = "$(printf 'bishon_kernel\nstart.sh')" ]
    rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# 3. bishon_validate_host_dir_fs — case + df -T checks
# ---------------------------------------------------------------------------

@test "bishon_validate_host_dir_fs rejects /mnt/* (WSL drvfs proxy)" {
    run bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_validate_host_dir_fs /mnt/c/Users/foo"
    [ "$status" -ne 0 ]
    # Error message should mention WSL or drvfs so the operator knows why.
    [[ "$output" == *"9p"* || "$output" == *"drvfs"* || "$output" == *"WSL"* ]]
}

@test "bishon_validate_host_dir_fs rejects /media/* (Linux auto-mount)" {
    run bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_validate_host_dir_fs /media/sdcard/foo"
    [ "$status" -ne 0 ]
}

@test "bishon_validate_host_dir_fs rejects /run/media/* (systemd auto-mount)" {
    run bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_validate_host_dir_fs /run/media/user/disk"
    [ "$status" -ne 0 ]
}

@test "bishon_validate_host_dir_fs rejects empty path" {
    run bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_validate_host_dir_fs ''"
    [ "$status" -ne 0 ]
}

@test "bishon_validate_host_dir_fs accepts a real ext4 path" {
    # Create a temporary dir under $HOME (almost always ext4 on WSL/Linux
    # dev boxes). The function expects the dir to already exist — production
    # code calls mkdir -p first.
    tmp="$HOME/.bishon-bats-$$"
    mkdir -p "$tmp"
    fs_type="$(df -T "$tmp" 2>/dev/null | awk 'NR==2 {print $2}')"
    case "$fs_type" in
        ext4|btrfs|xfs|zfs) ;;
        *)
            rm -rf "$tmp"
            skip "\$HOME is on $fs_type, not a normal Linux fs" ;;
    esac
    run bash -c "source '$REPO_ROOT/scripts/common/utils.sh' && bishon_validate_host_dir_fs '$tmp'"
    rm -rf "$tmp"
    [ "$status" -eq 0 ]
    # On success the function prints the fs_type so the caller can capture it
    # without re-running df -T.
    [ "$output" = "$fs_type" ]
}

@test "bishon_validate_host_dir_fs preserves caller BISHON_LOG_TAG in error" {
    # I3: error messages must inherit the caller's log tag (e.g. [install])
    # so operators grepping deploy logs can attribute failures correctly.
    run bash -c "export BISHON_LOG_TAG=install; source '$REPO_ROOT/scripts/common/utils.sh'; bishon_validate_host_dir_fs /mnt/c/foo"
    [ "$status" -ne 0 ]
    [[ "$output" == *"[install] FATAL"* ]]
}

# ---------------------------------------------------------------------------
# 4. validate-manifest.sh standalone tool
# ---------------------------------------------------------------------------

@test "validate-manifest.sh exits 0 on the real MANIFEST" {
    run bash "$REPO_ROOT/scripts/common/validate-manifest.sh" --repo-root "$REPO_ROOT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 missing"* ]]
}

@test "validate-manifest.sh exits 1 on a manifest with a missing path" {
    tmp_repo="$(mktemp -d)"
    mkdir -p "$tmp_repo/release"
    cat >"$tmp_repo/release/MANIFEST" <<EOF
bishon_kernel
this_path_does_not_exist
EOF
    # Also create the listed-good path so only the bad one fails.
    mkdir -p "$tmp_repo/bishon_kernel"
    run bash "$REPO_ROOT/scripts/common/validate-manifest.sh" --repo-root "$tmp_repo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"this_path_does_not_exist"* ]]
    rm -rf "$tmp_repo"
}

@test "validate-manifest.sh exits 1 when MANIFEST missing" {
    tmp_repo="$(mktemp -d)"
    run bash "$REPO_ROOT/scripts/common/validate-manifest.sh" --repo-root "$tmp_repo"
    [ "$status" -eq 1 ]
    [[ "$output" == *"release/MANIFEST"* ]]
    rm -rf "$tmp_repo"
}

# ---------------------------------------------------------------------------
# 自包含镜像（C21）：代码 + Python 环境 + 前端都在镜像里，宿主只放数据
# ---------------------------------------------------------------------------

@test "Dockerfile.app bakes code, env and frontend into the image" {
    [ -f "$REPO_ROOT/docker/Dockerfile.app" ]
    grep -q 'COPY --from=pydeps /opt/miniconda3 /opt/miniconda3' "$REPO_ROOT/docker/Dockerfile.app"
    grep -q 'COPY bishon_kernel ./bishon_kernel'                 "$REPO_ROOT/docker/Dockerfile.app"
    grep -q 'COPY --from=frontend /build/dist/bishon'            "$REPO_ROOT/docker/Dockerfile.app"
    grep -q 'ENTRYPOINT \["/entrypoint.sh"\]'                   "$REPO_ROOT/docker/Dockerfile.app"
}

@test "Dockerfile.app health probe targets /healthz" {
    grep -q 'HEALTHCHECK' "$REPO_ROOT/docker/Dockerfile.app"
    grep -q 'localhost:8777/healthz' "$REPO_ROOT/docker/Dockerfile.app"
}

@test "legacy image group is gone (bind-mount launcher/entrypoint)" {
    [ ! -f "$REPO_ROOT/docker/Dockerfile.cuda" ]
    [ ! -f "$REPO_ROOT/docker/launcher.sh" ]
    [ ! -f "$REPO_ROOT/docker/entrypoint.sh" ]
    [ ! -d "$REPO_ROOT/docker/entrypoint_lib" ]
}

@test "entrypoint.app.sh enforces the path contract" {
    [ -f "$REPO_ROOT/docker/entrypoint.app.sh" ]
    grep -q 'import bishon_kernel.configs.paths' "$REPO_ROOT/docker/entrypoint.app.sh"
    grep -q 'exec "$PY" -m uvicorn'              "$REPO_ROOT/docker/entrypoint.app.sh"
}

@test "build-image.sh builds from repo root with Dockerfile.app" {
    grep -q 'DOCKERFILE="$REPO_ROOT/docker/Dockerfile.app"' "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q 'IMAGE="bishon-app${SUFFIX}:$VERSION"'          "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -qE '^    "\$REPO_ROOT"$'                          "$REPO_ROOT/scripts/docker/build-image.sh"
}

@test "build-image.sh can build a CPU variant for GPU-less nodes" {
    grep -q -- '--cpu)'                          "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q 'BISHON_VARIANT'                     "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q 'ARG BISHON_VARIANT=gpu'             "$REPO_ROOT/docker/Dockerfile.app"
    grep -q -- '--${BISHON_VARIANT} --install-only' "$REPO_ROOT/docker/Dockerfile.app"
}

@test "build-image.sh pins dependency layer so prune cannot force a 4GB re-download" {
    grep -q 'DEPS_IMAGE="bishon-pydeps${SUFFIX}:$VERSION"'   "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q -- '--deps-only'                        "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q -- '--target pydeps'                    "$REPO_ROOT/scripts/docker/build-image.sh"
}

@test "build-image.sh tags a temp image instead of deleting the live tag first" {
    grep -q 'TMP_TAG="bishon-app:pending-'          "$REPO_ROOT/scripts/docker/build-image.sh"
    # 构建前不能删正式 tag：中途失败会让手上可用镜像消失
    ! grep -qE '^docker rmi "\$IMAGE"'             "$REPO_ROOT/scripts/docker/build-image.sh"
}

@test "Dockerfile.app uses a China pip mirror with retries" {
    grep -q 'PIP_INDEX_URL=https://mirrors.cloud.tencent.com/pypi/simple' "$REPO_ROOT/docker/Dockerfile.app"
    grep -q 'PIP_RETRIES=5'                                               "$REPO_ROOT/docker/Dockerfile.app"
}

@test "Dockerfile.app has a dev stage that mounts code instead of copying it" {
    grep -q '^FROM pydeps AS dev$' "$REPO_ROOT/docker/Dockerfile.app"
    # dev 阶段不能 COPY 业务代码，否则又退化成"改代码要重建"
    ! grep -qE '^COPY bishon_kernel .*' <(sed -n '/^FROM pydeps AS dev$/,$p' "$REPO_ROOT/docker/Dockerfile.app")
}

@test "build-image.sh full build pins --target runtime" {
    # dev 阶段在 Dockerfile 末尾；漏了 --target 就会把 dev 镜像打成 bishon-app
    grep -q -- '--target runtime' "$REPO_ROOT/scripts/docker/build-image.sh"
}

@test "build-image.sh --dev builds the dev target" {
    grep -q -- '--dev)'         "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q -- '--target dev'   "$REPO_ROOT/scripts/docker/build-image.sh"
    grep -q 'DEV_IMAGE="bishon-dev${SUFFIX}:$VERSION"' "$REPO_ROOT/scripts/docker/build-image.sh"
}

@test "make-release.sh ships image + models + deploy bundle only" {
    grep -q 'bishon-app-image-' "$REPO_ROOT/scripts/docker/make-release.sh"
    grep -q 'bishon-models-'    "$REPO_ROOT/scripts/docker/make-release.sh"
    grep -q 'bishon-deploy-'    "$REPO_ROOT/scripts/docker/make-release.sh"
    ! grep -q 'bishon-pyenv'    "$REPO_ROOT/scripts/docker/make-release.sh"
    ! grep -q 'bishon-node'     "$REPO_ROOT/scripts/docker/make-release.sh"
}

@test "install.sh no longer takes release/pyenv tarballs" {
    ! grep -q -- '--pyenv)'     "$REPO_ROOT/scripts/docker/install.sh"
    ! grep -q -- '--release)'   "$REPO_ROOT/scripts/docker/install.sh"
    grep -q -- '--image-source' "$REPO_ROOT/scripts/docker/install.sh"
    grep -q 'image $IMAGE_TAG self-check failed' "$REPO_ROOT/scripts/docker/install.sh"
}

@test "install.sh records network mode for start.sh" {
    grep -q 'echo "$NETWORK" > "$HOST_DIR/.network"' "$REPO_ROOT/scripts/docker/install.sh"
}

@test "upgrade.sh is image-swap only" {
    grep -q -- '--image-ref)' "$REPO_ROOT/scripts/docker/upgrade.sh"
    grep -q -- '--pull)'      "$REPO_ROOT/scripts/docker/upgrade.sh"
    ! grep -q -- '--pyenv)'   "$REPO_ROOT/scripts/docker/upgrade.sh"
    ! grep -q -- '--node)'    "$REPO_ROOT/scripts/docker/upgrade.sh"
}

@test "start.sh mounts host-dir at /data and probes /healthz" {
    grep -qE -- '-v "\$HOST_DIR:/data"' "$REPO_ROOT/scripts/docker/start.sh"
    grep -q 'BISHON_HOME=/data'          "$REPO_ROOT/scripts/docker/start.sh"
    grep -q 'localhost:8777/healthz'     "$REPO_ROOT/scripts/docker/start.sh"
}

@test "deploy.sh passes image/models/network, not release/pyenv" {
    ! grep -q 'INSTALL_ARGS=.*--release' "$REPO_ROOT/deploy.sh"
    ! grep -q 'INSTALL_ARGS+.*--pyenv'   "$REPO_ROOT/deploy.sh"
    grep -q 'INSTALL_ARGS+=(--network "$NETWORK")' "$REPO_ROOT/deploy.sh"
}

# ---------------------------------------------------------------------------
# 8. WSL2 GPU passthrough — start.sh must mount /usr/lib/wsl on WSL
#    (avoids libcuda.so.1 proxy Error 500; see docs/wsl-docker-gpu-pitfall.md)
# ---------------------------------------------------------------------------

@test "start.sh has WSL2 driver bind-mount guard" {
    [ -f "$REPO_ROOT/scripts/docker/start.sh" ]
    # WSL detection
    grep -q "grep -qi microsoft /proc/version" "$REPO_ROOT/scripts/docker/start.sh"
    # The actual mount flag (or its variable holder)
    grep -qE "WSL_DRIVER_FLAG=\(-v /usr/lib/wsl:/usr/lib/wsl:ro\)|/usr/lib/wsl:/usr/lib/wsl:ro" \
        "$REPO_ROOT/scripts/docker/start.sh"
    # And it must be passed to docker run
    grep -q '"${WSL_DRIVER_FLAG\[@\]}"' "$REPO_ROOT/scripts/docker/start.sh"
}

@test "wsl-docker-gpu-pitfall.md doc exists" {
    [ -f "$REPO_ROOT/docs/wsl-docker-gpu-pitfall.md" ]
    grep -q "libnvdxgdmal" "$REPO_ROOT/docs/wsl-docker-gpu-pitfall.md"
    grep -q "Error 500" "$REPO_ROOT/docs/wsl-docker-gpu-pitfall.md"
}

# ---------------------------------------------------------------------------
# 9. start.sh --network flag (bridge / host)
# ---------------------------------------------------------------------------

@test "start.sh accepts --network flag" {
    grep -q -- "--network)" "$REPO_ROOT/scripts/docker/start.sh"
}

@test "start.sh defaults to bridge network" {
    grep -qE 'NETWORK=.*bridge|echo bridge' "$REPO_ROOT/scripts/docker/start.sh"
}

@test "start.sh uses -p in bridge mode" {
    grep -qE 'bridge.*NET_FLAGS=.*-p 8777:8777' "$REPO_ROOT/scripts/docker/start.sh"
}

@test "start.sh uses --network host in host mode" {
    grep -qE 'host.*NET_FLAGS=.*--network host' "$REPO_ROOT/scripts/docker/start.sh"
}

