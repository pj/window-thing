#!/bin/bash
set -euo pipefail

# Configuration
# One VM, shared across projects. Override to point at another.
VM_NAME="${VM_NAME:-macos-dev}"
SSH_USER="admin"
SSH_PASS="admin"
SSH_TIMEOUT=90
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Named after this project, so a shared VM can hold several side by side.
REMOTE_DIR="~/Projects/$(basename "$PROJECT_DIR")"

# Sets and exports TART_HOME, and knows how to say the disk is missing.
# shellcheck source=scripts/vm-store.sh
source "$PROJECT_DIR/vm/scripts/vm-store.sh"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# --------------------------------------------------------------------------- #
# Prerequisites                                                                 #
# --------------------------------------------------------------------------- #

check_tart() {
    if ! command -v tart &> /dev/null; then
        log_error "Tart is not installed.  Install with: brew install cirruslabs/cli/tart"
        exit 1
    fi
}

check_vm() {
    # Before asking tart anything: with the disk detached it answers "no such
    # VM", which reads as a missing VM rather than a missing disk.
    require_vm_store || exit 1

    if ! tart list | grep -q "^local.*${VM_NAME}"; then
        log_error "VM '${VM_NAME}' not found in $TART_HOME/vms."
        if [ -d "$TART_HOME/vms/$VM_GOLDEN" ]; then
            log_info "The pristine copy is there, so restore from it:"
            log_info "  /bin/cp -c -R '$TART_HOME/vms/$VM_GOLDEN' '$TART_HOME/vms/${VM_NAME}'"
            log_info "An APFS clone: a second, and no extra space."
        else
            log_info "Build it first with: cd vm/packer && packer build macos-dev.pkr.hcl"
        fi
        exit 1
    fi
}

check_sshpass() {
    if ! command -v sshpass &> /dev/null; then
        log_error "sshpass is not installed.  Install with: brew install hudochenkov/sshpass/sshpass"
        exit 1
    fi
}

# --------------------------------------------------------------------------- #
# VM control                                                                    #
# --------------------------------------------------------------------------- #

is_vm_running() {
    tart list | grep "^local.*${VM_NAME}" | grep -q "running"
}

get_vm_ip() {
    tart ip "$VM_NAME" 2>/dev/null || echo ""
}

wait_for_ssh() {
    local ip=$1
    local timeout=$SSH_TIMEOUT
    local elapsed=0

    log_info "Waiting for SSH on $ip..."
    while ! nc -z "$ip" 22 2>/dev/null; do
        sleep 2
        elapsed=$((elapsed + 2))
        if [ $elapsed -ge $timeout ]; then
            log_error "SSH timeout after ${timeout}s"
            return 1
        fi
    done
    log_info "SSH available"
    sleep 2  # Let sshd fully initialise
    ensure_ssh_auth "$ip"
}

cleanup() {
    log_info "Stopping VM..."
    tart stop "$VM_NAME" 2>/dev/null || true
}

# --------------------------------------------------------------------------- #
# SSH helpers                                                                   #
# --------------------------------------------------------------------------- #

SSH_BASE="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"

# Password auth until a key is installed; see ensure_ssh_auth.
SSH_OPTS="$SSH_BASE -o IdentitiesOnly=yes -o PubkeyAuthentication=no"
SSH_MODE="password"

# Switch to key authentication, installing the key first if need be.
#
# macOS's sshd rejects correct passwords intermittently under the rapid
# connection rate this harness works at — measured at 3 failures in 25 on a
# macOS 26 guest, which across the ~20 connections of a run makes a spurious
# failure more likely than not. It surfaces as "Permission denied, please try
# again" followed by "Too many authentication failures", which reads as a wrong
# password rather than as flakiness. Key auth does not go through that path.
#
# The password is still how the key gets in, so that one connection retries.
ensure_ssh_auth() {
    local ip=$1

    key_auth_works() {
        [ -f "$SSH_KEY" ] && ssh $SSH_BASE -i "$SSH_KEY" -o IdentitiesOnly=yes \
            -o PasswordAuthentication=no -o BatchMode=yes \
            "${SSH_USER}@${ip}" true 2>/dev/null
    }

    if key_auth_works; then
        SSH_OPTS="$SSH_BASE -i $SSH_KEY -o IdentitiesOnly=yes -o PasswordAuthentication=no"
        SSH_MODE="key"
        return 0
    fi

    if [ ! -f "${SSH_KEY}.pub" ]; then
        log_warn "no key at ${SSH_KEY}.pub — staying on password auth, which flakes"
        return 0
    fi

    log_info "Installing SSH key in the VM (one time)"
    local pub attempt
    pub="$(cat "${SSH_KEY}.pub")"
    for attempt in 1 2 3 4 5; do
        if sshpass -p "$SSH_PASS" ssh $SSH_OPTS "${SSH_USER}@${ip}" \
             "mkdir -p ~/.ssh && chmod 700 ~/.ssh && \
              grep -qxF '$pub' ~/.ssh/authorized_keys 2>/dev/null || echo '$pub' >> ~/.ssh/authorized_keys; \
              chmod 600 ~/.ssh/authorized_keys" 2>/dev/null; then
            break
        fi
        sleep 2
    done

    if key_auth_works; then
        SSH_OPTS="$SSH_BASE -i $SSH_KEY -o IdentitiesOnly=yes -o PasswordAuthentication=no"
        SSH_MODE="key"
        log_info "SSH key authentication active"
    else
        log_warn "could not install an SSH key — staying on password auth"
    fi
}

# Retries only transport failures, never the remote command's own exit status:
# ssh reports its own errors as 255, and sshpass reports a rejected password as
# 5. Retrying anything else would silently re-run a failing build.
ssh_run() {
    local ip=$1
    shift
    local attempt rc
    for attempt in 1 2 3 4 5; do
        if [ "$SSH_MODE" = "key" ]; then
            ssh $SSH_OPTS "${SSH_USER}@${ip}" "$@"
            rc=$?
            [ "$rc" -ne 255 ] && return "$rc"
        else
            sshpass -p "$SSH_PASS" ssh $SSH_OPTS "${SSH_USER}@${ip}" "$@"
            rc=$?
            [ "$rc" -ne 255 ] && [ "$rc" -ne 5 ] && return "$rc"
        fi
        sleep 2
    done
    return "$rc"
}

# vm/ is excluded from the project sync, so the interface tests are sent
# separately. Same auth mode and retry as rsync_to_vm.
rsync_scripts_to_vm() {
    local ip=$1
    local attempt
    for attempt in 1 2 3; do
        if [ "$SSH_MODE" = "key" ]; then
            rsync -az -e "ssh $SSH_OPTS" \
                "$PROJECT_DIR/vm/scripts/" "${SSH_USER}@${ip}:$REMOTE_DIR/vm/scripts/" && return 0
        else
            sshpass -p "$SSH_PASS" rsync -az -e "ssh $SSH_OPTS" \
                "$PROJECT_DIR/vm/scripts/" "${SSH_USER}@${ip}:$REMOTE_DIR/vm/scripts/" && return 0
        fi
        sleep 2
    done
    return 1
}

ssh_run_bg() {
    local ip=$1
    shift
    if [ "$SSH_MODE" = "key" ]; then
        ssh $SSH_OPTS "${SSH_USER}@${ip}" "nohup $* </dev/null >/tmp/bg.log 2>&1 & echo \$!"
    else
        sshpass -p "$SSH_PASS" ssh $SSH_OPTS \
            "${SSH_USER}@${ip}" "nohup $* </dev/null >/tmp/bg.log 2>&1 & echo \$!"
    fi
}

# The built app and the interface driver, which the guest cannot build itself.
#
# The VM image carries no Swift toolchain — no Xcode, no Command Line Tools — so
# everything is compiled here and copied in. That is also why the main project
# sync excludes `build`: these are the only two things in it the guest needs,
# and the notarised zip alongside them is a pointless 2MB per run.
rsync_artifacts_to_vm() {
    local ip=$1
    local attempt
    for attempt in 1 2 3; do
        if [ "$SSH_MODE" = "key" ]; then
            rsync -az --delete \
                --include 'WindowThing.app/***' --include 'ax-driver' --exclude '*' \
                -e "ssh $SSH_OPTS" \
                "$PROJECT_DIR/build/" "${SSH_USER}@${ip}:${REMOTE_DIR}/build/" && return 0
        else
            sshpass -p "$SSH_PASS" rsync -az --delete \
                --include 'WindowThing.app/***' --include 'ax-driver' --exclude '*' \
                -e "ssh $SSH_OPTS" \
                "$PROJECT_DIR/build/" "${SSH_USER}@${ip}:${REMOTE_DIR}/build/" && return 0
        fi
        sleep 2
    done
    return 1
}

rsync_to_vm() {
    local ip=$1
    local src=$2
    local dst=$3
    local attempt
    for attempt in 1 2 3; do
        if [ "$SSH_MODE" = "key" ]; then
            rsync -az --delete \
                --exclude '.build' --exclude '.git' --exclude 'vm' --exclude 'build' \
                -e "ssh $SSH_OPTS" "$src" "${SSH_USER}@${ip}:${dst}" && return 0
        else
            sshpass -p "$SSH_PASS" rsync -az --delete \
                --exclude '.build' --exclude '.git' --exclude 'vm' --exclude 'build' \
                -e "ssh $SSH_OPTS" "$src" "${SSH_USER}@${ip}:${dst}" && return 0
        fi
        sleep 2
    done
    return 1
}

# --------------------------------------------------------------------------- #
# TCC / Accessibility                                                           #
# --------------------------------------------------------------------------- #

# Grant Accessibility TCC permissions inside the VM.
# Cirruslabs base images ship with SIP disabled so we can write to TCC.db.
# Two-pass: build first so the test bundle path is known, then grant access
# to both /usr/bin/swift and the compiled test binary.
grant_tcc_access() {
    local ip=$1
    local proj="$REMOTE_DIR"

    log_info "Granting Accessibility TCC permissions..."

    # Upload and run the grant script
    rsync_to_vm "$ip" "$PROJECT_DIR/vm/scripts/grant-tcc-access.sh" "/tmp/grant-tcc-access.sh"
    ssh_run "$ip" "bash /tmp/grant-tcc-access.sh $proj" || \
        log_warn "TCC grant had warnings — integration tests may be skipped"
}

# --------------------------------------------------------------------------- #
# Virtual second display (optional)                                             #
# --------------------------------------------------------------------------- #

start_virtual_display() {
    local ip=$1
    log_info "Starting virtual second display (1920x1080)..."

    # Upload the helper script
    rsync_to_vm "$ip" "$PROJECT_DIR/vm/scripts/create-virtual-display.swift" \
        "/tmp/create-virtual-display.swift"

    # Launch in background; the display persists until the script exits
    ssh_run "$ip" \
        "nohup swift /tmp/create-virtual-display.swift 1920 1080 60 \
         </dev/null >/tmp/virtual-display.log 2>&1 &" || true

    sleep 3  # Give the display time to register with the WindowServer

    # Confirm it appeared
    local disp_count
    disp_count=$(ssh_run "$ip" \
        "swift -e 'import CoreGraphics; var c = UInt32(0); CGGetActiveDisplayList(32, nil, &c); print(c)'" \
        2>/dev/null || echo "?")
    log_info "Active displays in VM: $disp_count"
}

# --------------------------------------------------------------------------- #
# Main test execution                                                           #
# --------------------------------------------------------------------------- #

# Build what the guest will run, here on the host.
#
# The app bundle and the driver are both Swift, and the guest has no compiler.
# Both are plain arm64 macOS binaries and the VM is the same architecture, so
# what is built here runs there unchanged.
#
# Signed, not ad-hoc. The VM has SIP on, so its Accessibility grants cannot be
# written from a script and have to be given once by hand — and TCC keys those
# grants to the code signature. An ad-hoc signature is a fresh identity on every
# build, so the grant would lapse on the next run and the whole suite would go
# red until somebody clicked the checkbox again. A Developer ID signature is the
# same identity every time, so approving once is enough.
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-Developer ID Application}"

build_artifacts() {
    local sign_args=(--no-notarize)
    if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "$CODESIGN_IDENTITY"; then
        log_warn "No '$CODESIGN_IDENTITY' identity in the keychain — building unsigned."
        log_warn "The VM's Accessibility grants are keyed to the signature, so they"
        log_warn "will not survive this build and the interface tests will fail."
        sign_args=(--no-sign)
    fi

    log_info "Building the app bundle (host)"
    if ! "$PROJECT_DIR/scripts/package.sh" "${sign_args[@]}" >/tmp/wt-package.log 2>&1; then
        log_error "Could not build the app bundle:"
        tail -20 /tmp/wt-package.log
        return 1
    fi

    local driver="$PROJECT_DIR/build/ax-driver"
    local driver_src="$PROJECT_DIR/vm/scripts/ax-driver.swift"
    if [ ! -x "$driver" ] || [ "$driver_src" -nt "$driver" ]; then
        log_info "Building the interface driver (host)"
        if ! swiftc -O "$driver_src" -o "$driver" 2>/tmp/wt-driver.log; then
            log_error "Could not build the interface driver:"
            tail -20 /tmp/wt-driver.log
            return 1
        fi
    fi

    # Signed every run, even when the binary was reused: the driver needs its own
    # Accessibility grant, and a stable identifier is what that grant is pinned
    # to. Cheap, and it keeps the driver and the app on the same footing.
    if [ "${sign_args[0]}" != "--no-sign" ]; then
        codesign --force --options runtime --timestamp=none \
            --identifier com.windowthing.ax-driver \
            --sign "$CODESIGN_IDENTITY" "$driver" >/tmp/wt-driver-sign.log 2>&1 || {
                log_error "Could not sign the interface driver:"
                tail -10 /tmp/wt-driver-sign.log
                return 1
            }
    fi
    return 0
}

usage() {
    echo "Usage: $0 [options]"
    echo ""
    echo "The app and the interface driver are built here on the host and copied"
    echo "into the VM, which carries no Swift toolchain. The unit suites run on"
    echo "the host too; only the interface tests run in the VM, because only they"
    echo "need to take over a screen."
    echo ""
    echo "Options:"
    echo "  --keep              Keep VM running after tests (for debugging)"
    echo "  --filter NAME       Run only tests matching NAME"
    echo "  --integration-only  Unavailable: needs a Swift toolchain in the VM"
    echo "  --dual-display      Spin up a virtual second display before testing"
    echo "  --ui                Also drive the interface (add/rename/delete a layout)"
    echo "  --ui-only           Run only the interface tests"
    echo "  --no-tcc            Skip TCC permission setup"
  echo "  --force-tcc         Re-run TCC grants even if already granted (use after VM rebuild)"
    echo ""
}

run_tests() {
    local keep_vm=false
    local test_filter=""
    local dual_display=false
    local skip_tcc=false
    local run_ui=false
    local ui_only=false
    local integration_only=false

    while [[ $# -gt 0 ]]; do
        case $1 in
            --keep)             keep_vm=true;                       shift ;;
            --filter)           test_filter="$2";                   shift 2 ;;
            --integration-only) integration_only=true;              shift ;;
            --dual-display)     dual_display=true;                  shift ;;
            --ui)               run_ui=true;                        shift ;;
            --ui-only)          run_ui=true; ui_only=true;          shift ;;
            --no-tcc)           skip_tcc=true;                      shift ;;
            --force-tcc)        export FORCE_TCC=true;              shift ;;
            --help|-h)          usage; exit 0 ;;
            *)
                log_error "Unknown option: $1"
                usage
                exit 1
                ;;
        esac
    done

    if [ "$integration_only" = true ]; then
        log_error "The window-moving suites need a Swift toolchain inside the VM, and this image has none."
        log_info  "They are the one thing that cannot move to the host: they move real windows."
        log_info  "Install the Command Line Tools in the VM to bring them back:"
        log_info  "  xcode-select --install   (in the VM), then re-run with --filter PrimaryDisplayLayoutTests"
        exit 1
    fi

    check_tart
    check_vm
    check_sshpass

    # Before the VM is touched: a compile error should not cost a boot.
    if ! build_artifacts; then
        exit 1
    fi

    if [ "$keep_vm" = false ]; then
        trap cleanup EXIT
    fi

    # ------------------------------------------------------------------ #
    # Boot VM                                                               #
    # ------------------------------------------------------------------ #
    if is_vm_running; then
        log_info "VM already running"
    else
        log_info "Starting VM headlessly..."
        tart run "$VM_NAME" --no-graphics &
        sleep 5
    fi

    local ip=""
    for i in {1..30}; do
        ip=$(get_vm_ip)
        [ -n "$ip" ] && break
        sleep 2
    done

    if [ -z "$ip" ]; then
        log_error "Could not get VM IP address"
        exit 1
    fi

    log_info "VM IP: $ip"
    wait_for_ssh "$ip"

    # ------------------------------------------------------------------ #
    # Sync source                                                           #
    # ------------------------------------------------------------------ #
    log_info "Syncing project to VM..."
    ssh_run "$ip" "mkdir -p $REMOTE_DIR"
    rsync_to_vm "$ip" "$PROJECT_DIR/" "$REMOTE_DIR/"

    # ------------------------------------------------------------------ #
    # Ship the build                                                        #
    # ------------------------------------------------------------------ #
    # Built on the host and copied in, because the VM image has no Swift
    # toolchain. This is also faster than the old arrangement: the guest build
    # was the slowest part of a run, and the host is a much quicker machine.
    log_info "Copying the app and driver into the VM..."
    if ! rsync_artifacts_to_vm "$ip"; then
        log_error "Could not copy the build artifacts to the VM"
        exit 1
    fi

    # ------------------------------------------------------------------ #
    # TCC permissions                                                       #
    # Only run TCC grants if the sentinel file is absent. Grants persist   #
    # in the VM's TCC.db between runs; re-running them while the test      #
    # binary starts causes a database lock race that crashes tests.        #
    # Use --force-tcc to re-grant explicitly (e.g. after VM rebuild).     #
    # ------------------------------------------------------------------ #
    if [ "$skip_tcc" = false ]; then
        TCC_SENTINEL_CHECK=$(ssh_run "$ip" "test -f ~/.tcc_granted && echo yes || echo no" 2>/dev/null)
        if [ "$TCC_SENTINEL_CHECK" != "yes" ] || [ "${FORCE_TCC:-false}" = "true" ]; then
            grant_tcc_access "$ip"
            ssh_run "$ip" "touch ~/.tcc_granted" 2>/dev/null || true
        else
            log_info "TCC already granted (use FORCE_TCC=true to re-run)"
        fi
    fi

    # ------------------------------------------------------------------ #
    # Virtual second display (optional)                                    #
    # ------------------------------------------------------------------ #
    if [ "$dual_display" = true ]; then
        start_virtual_display "$ip"
    fi

    # ------------------------------------------------------------------ #
    # Open test windows                                                     #
    # Integration tests need at least one real app window to move.         #
    # Open three TextEdit documents in the user's Quartz session.          #
    # ------------------------------------------------------------------ #
    # Open test windows in the user's Quartz/GUI session.
    # SSH connections don't inherit the Aqua session, so we use
    # `launchctl asuser 501` to inject commands into the logged-in user's
    # session (UID 501 is the default for the first admin user on macOS).
    log_info "Opening test windows in GUI session..."
    ssh_run "$ip" "
        # Open TextEdit with three new windows
        sudo launchctl asuser 501 /usr/bin/open -na TextEdit --args --new-document
        sleep 2
        sudo launchctl asuser 501 /usr/bin/open -na TextEdit --args --new-document
        sleep 2
        sudo launchctl asuser 501 /usr/bin/open -na TextEdit --args --new-document
        sleep 3
    " || log_warn "Could not open test windows — integration tests may skip"

    # ------------------------------------------------------------------ #
    # Run tests                                                             #
    # ------------------------------------------------------------------ #
    # The unit suites run on the host, not in here.
    #
    # `swift test` needs a toolchain and the VM has none. The suites that must
    # not run on a developer's own machine are the ones that move real windows;
    # everything else is pure logic and is just as valid run locally, so it is
    # run here with those two skipped. The window-moving suites need both a
    # toolchain and this VM, so they cannot run at all until the image has one —
    # `--integration-only` says so rather than pretending to.
    local exit_code=0
    if [ "$ui_only" = true ]; then
        log_info "Skipping the unit suites (--ui-only)"
    else
        log_info "Running the unit suites on the host..."
        local host_test_cmd=(swift test --no-parallel
                             --skip IntegrationTests --skip PrimaryDisplayLayoutTests)
        if [ -n "$test_filter" ]; then
            host_test_cmd+=(--filter "$test_filter")
        fi
        if (cd "$PROJECT_DIR" && "${host_test_cmd[@]}" 2>&1); then
            log_info "All tests passed."
        else
            log_error "Some tests failed."
            exit_code=1
        fi
    fi

    # ------------------------------------------------------------------ #
    # Interface tests                                                       #
    # These click things and take focus, which is exactly why they run in  #
    # here rather than on whoever's machine is driving the VM.             #
    # ------------------------------------------------------------------ #
    if [ "$run_ui" = true ]; then
        # Checked before running, not discovered through the failures.
        #
        # Without Accessibility the app cannot place a window and the driver
        # cannot read one, so every assertion fails on a timeout and the report
        # looks like nine broken features rather than one missing checkbox.
        rsync_to_vm "$ip" "$PROJECT_DIR/vm/scripts/check-accessibility.sh" "/tmp/check-accessibility.sh" || true
        local ax_report
        ax_report=$(ssh_run "$ip" "bash /tmp/check-accessibility.sh $REMOTE_DIR 2>/dev/null" | tr -d '\r')

        if echo "$ax_report" | grep -qv ' ok$'; then
            local full_path="${REMOTE_DIR/#\~//Users/$SSH_USER}"
            log_error "Accessibility is not usable in the VM, so the interface tests cannot run."
            echo "$ax_report" | while read -r line; do log_info "  $line"; done
            log_info  ""
            # Whether this is fixable from here depends on the image, so measure
            # it rather than assert it: cirruslabs ships some base images with
            # SIP off, and on those the grants above are written straight into
            # TCC.db and no hand-approval is needed. Saying "SIP is on" when it
            # is off sends you to System Settings to fix what is really a gap in
            # grant-tcc-access.sh.
            if [ "$(ssh_run "$ip" "csrutil status 2>/dev/null" | tr -d '\r')" = "System Integrity Protection status: disabled." ]; then
                log_info  "SIP is off in this image, so this should have been granted from a script:"
                log_info  "the gap is in vm/scripts/grant-tcc-access.sh, not on the VM's screen."
                log_info  "Check that it writes a row for each client listed above."
                log_info  ""
                return 1
            fi
            log_info  "SIP is on in this image, so this cannot be granted from a script."
            log_info  "On the VM's screen: System Settings > Privacy & Security > Accessibility"
            log_info  ""
            log_info  "  missing  — add it with '+' (Shift-Cmd-G takes a typed path)"
            log_info  "  denied   — listed but switched off; switch it on"
            log_info  "  stale    — approved, but pinned to a build that no longer exists."
            log_info  "             Remove the entry with '-' and add it again; toggling"
            log_info  "             the checkbox does not rewrite what it is pinned to."
            log_info  ""
            log_info  "  $full_path/build/WindowThing.app"
            log_info  "  $full_path/build/ax-driver"
            log_info  "  /usr/libexec/sshd-keygen-wrapper"
            log_info  ""
            log_info  "That last one is not a mistake. TCC records consent against the process"
            log_info  "it holds responsible, and a driver run over ssh is charged to sshd rather"
            log_info  "than to itself — so the driver's own entry can read approved while every"
            log_info  "query it makes comes back empty. The app avoids this only because 'open'"
            log_info  "hands it to launchd, which makes it its own responsible process."
            log_info  ""
            log_info  "Once only — the app and driver are Developer ID signed, so entries survive rebuilds."
            return 1
        fi

        # The project sync excludes vm/ — the guest has no use for the harness,
        # and vm/screenshots would be pointless traffic. The interface test does
        # live in there, though, so send that directory across on its own.
        log_info "Syncing interface test scripts..."
        ssh_run "$ip" "mkdir -p $REMOTE_DIR/vm/scripts"
        rsync_scripts_to_vm "$ip"

        log_info "Running interface tests..."
        # Two layers here, and both are needed.
        #
        # `launchctl asuser` puts the command in the logged-in user's Aqua
        # session: an SSH session has none of its own, and nothing that draws a
        # window or reads the Accessibility tree works without one.
        #
        # `sudo -u` then drops back to that user. asuser runs its command as
        # *root*, which built the project as root and left 500-odd root-owned
        # files in .build that no later build could overwrite — and ran the app
        # under test as root, which is not how anyone runs it.
        if ssh_run "$ip" "sudo launchctl asuser 501 sudo -u ${SSH_USER} /bin/bash -lc \
            'PROJECT_DIR=$REMOTE_DIR $REMOTE_DIR/vm/scripts/ui-test.sh' 2>&1"; then
            log_info "Interface tests passed."
        else
            log_error "Interface tests failed."
            exit_code=1
        fi
    fi

    # Close TextEdit
    ssh_run "$ip" "sudo launchctl asuser 501 /usr/bin/osascript -e 'tell application \"TextEdit\" to quit saving no'" 2>/dev/null || true

    # ------------------------------------------------------------------ #
    # Post-run                                                              #
    # ------------------------------------------------------------------ #
    if [ "$keep_vm" = true ]; then
        log_info "VM kept running (--keep).  Connect with:"
        log_info "  sshpass -p '$SSH_PASS' ssh ${SSH_USER}@${ip}"
        log_info "  tart stop $VM_NAME  # to shut down"
        trap - EXIT
    fi

    return $exit_code
}

run_tests "$@"
