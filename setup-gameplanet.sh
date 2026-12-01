cat > /config/setup-gameplanet.sh <<'SETUPSCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail

# =====================================================
# GamePlanet — All-in-One VPS/VM Setup Script (No Tailscale)
# KVM/TCG auto + VM autostart + SSHd + s6
# =====================================================

# ========== USER CONFIG ==========
# VM hardware config
VM_NAME="CloudGen"
VM_RAM="8G"
VM_CPUS="3"
DISK_SIZE="133G"

# VM & Host credentials / hostname
VM_HOSTNAME="CloudGen"
VM_USERNAME="root"
VM_USER_PASSWORD="root"
ROOT_PASSWORD="root"

# Paths & session config
VM_DIR="/config/GamePlanet"
SCRIPTS_DIR="/config/gameplanet-scripts"
VM_SH="/usr/local/bin/vm.sh"
VM_AUTOSTART_SH="/usr/local/bin/vm-autostart.sh"
SESSION="gameplanet-vm"
S6="/etc/s6-overlay/s6-rc.d"

# ========== HELPERS ==========
say() { printf '\n[GamePlanet] %s\n' "$*"; }
die() { say "ERROR: $*"; exit 1; }

# ========== 1. Detect KVM / TCG ==========
detect_accel() {
    if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
        echo "kvm"
    else
        echo "tcg"
    fi
}
ACCEL="$(detect_accel)"
say "Acceleration mode: $ACCEL"

# ========== 2. Install dependencies ==========
install_deps() {
    local -a missing=()
    command -v qemu-system-x86_64 >/dev/null 2>&1 || missing+=(qemu-system-x86)
    command -v qemu-img          >/dev/null 2>&1 || missing+=(qemu-utils)
    command -v cloud-localds     >/dev/null 2>&1 || missing+=(cloud-image-utils)
    command -v tmux              >/dev/null 2>&1 || missing+=(tmux)
    command -v curl              >/dev/null 2>&1 || missing+=(curl)
    command -v python3           >/dev/null 2>&1 || missing+=(python3)
    command -v pgrep             >/dev/null 2>&1 || missing+=(procps)
    command -v socat             >/dev/null 2>&1 || missing+=(socat)
    command -v ssh               >/dev/null 2>&1 || missing+=(openssh-client)
    command -v /usr/sbin/sshd    >/dev/null 2>&1 || missing+=(openssh-server)
    if ((${#missing[@]})); then
        say "Installing: ${missing[*]}"
        apt-get update -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" || true
    fi
    mkdir -p /run/sshd /var/log
}
install_deps

# ========== 3. Save all scripts ==========
mkdir -p "$SCRIPTS_DIR" "$VM_DIR"

# ---- vm.sh ----
cat > "$SCRIPTS_DIR/vm.sh" <<VMSCRIPT
#!/usr/bin/env bash
set -Eeuo pipefail

VM_NAME="\${VM_NAME:-$VM_NAME}"
VM_DIR="\${VM_DIR:-$VM_DIR}"
VM_RAM="\${VM_RAM:-$VM_RAM}"
VM_CPUS="\${VM_CPUS:-$VM_CPUS}"
DISK_SIZE="\${DISK_SIZE:-$DISK_SIZE}"
SESSION="\${SESSION:-$SESSION}"

if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
    ACCEL="\${ACCEL:-kvm}"
else
    ACCEL="\${ACCEL:-tcg}"
fi

BASE_IMAGE="\$VM_DIR/jammy-server-cloudimg-amd64.img"
DISK="\$VM_DIR/ubuntu.qcow2"
USER_DATA="\$VM_DIR/user-data"
META_DATA="\$VM_DIR/meta-data"
SEED="\$VM_DIR/seed.iso"
LOG="\$VM_DIR/qemu-debug.log"

say() { printf '\n[GamePlanet] %s\n' "\$*"; }
die() { say "ERROR: \$*"; exit 1; }

qemu_pids() {
    local escaped="\${DISK//./\\.}"
    pgrep -f "qemu-system-x86_64.*\${escaped}" 2>/dev/null || true
}
vm_running() { [[ -n "\$(qemu_pids)" ]]; }

check_deps() {
    local -a missing=()
    command -v qemu-system-x86_64 >/dev/null 2>&1 || missing+=(qemu-system-x86)
    command -v qemu-img          >/dev/null 2>&1 || missing+=(qemu-utils)
    command -v cloud-localds     >/dev/null 2>&1 || missing+=(cloud-image-utils)
    command -v tmux              >/dev/null 2>&1 || missing+=(tmux)
    command -v curl              >/dev/null 2>&1 || missing+=(curl)
    command -v python3           >/dev/null 2>&1 || missing+=(python3)
    command -v pgrep             >/dev/null 2>&1 || missing+=(procps)
    command -v socat             >/dev/null 2>&1 || missing+=(socat)
    command -v ssh               >/dev/null 2>&1 || missing+=(openssh-client)
    if ((\${#missing[@]})); then
        say "Installing: \${missing[*]}"
        apt-get update -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y "\${missing[@]}"
    fi
}

check_accel() {
    say "Accel: \$ACCEL | RAM: \$VM_RAM | CPUs: \$VM_CPUS | Disk: \$DISK_SIZE"
    case "\$ACCEL" in
        kvm) [[ -c /dev/kvm ]] || die "/dev/kvm missing. Use ACCEL=tcg." ;;
        tcg) say "TCG mode (slow, no /dev/kvm needed)." ;;
        *) die "Unknown ACCEL='\$ACCEL'." ;;
    esac
}

stop_vm() {
    local pids pid i
    pids="\$(qemu_pids)"
    if [[ -z "\$pids" ]]; then
        tmux kill-session -t "\$SESSION" 2>/dev/null || true
        say "No running VM."
        return 0
    fi
    say "Stopping VM (SIGTERM)..."
    while IFS= read -r pid; do [[ -n "\$pid" ]] && kill -TERM "\$pid" 2>/dev/null || true; done <<< "\$pids"
    for i in \$(seq 1 10); do sleep 1; vm_running || break; done
    if vm_running; then
        say "Forcing SIGKILL..."
        while IFS= read -r pid; do [[ -n "\$pid" ]] && kill -KILL "\$pid" 2>/dev/null || true; done <<< "\$pids"
        sleep 2
    fi
    vm_running && die "QEMU still running."
    tmux kill-session -t "\$SESSION" 2>/dev/null || true
    say "VM stopped."
}

prepare_vm() {
    local info base_format current_bytes target_bytes
    mkdir -p "\$VM_DIR"
    vm_running && die "QEMU running. Stop first."
    if [[ ! -s "\$BASE_IMAGE" ]]; then
        say "Downloading Ubuntu 22.04 cloud image..."
        curl --fail --location --retry 3 --retry-delay 2 \
            "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img" \
            -o "\$BASE_IMAGE.part"
        mv "\$BASE_IMAGE.part" "\$BASE_IMAGE"
    fi
    if [[ ! -s "\$USER_DATA" ]]; then
        cat > "\$USER_DATA" <<'CLOUDINIT'
#cloud-config
hostname: ${VM_HOSTNAME}
manage_etc_hosts: true
ssh_pwauth: true
disable_root: false
users:
- default
chpasswd:
  list: |
    ${VM_USERNAME}:${VM_USER_PASSWORD}
    root:${ROOT_PASSWORD}
  expire: false
growpart:
  mode: auto
  devices: ['/']
  ignore_growroot_disabled: false
resize_rootfs: true
package_update: true
packages:
- openssh-server
runcmd:
- [systemctl, enable, --now, ssh]
- [systemctl, enable, --now, serial-getty@ttyS0.service]
- [bash, -lc, "sed -i 's|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\\\"console=tty0 console=ttyS0,115200n8\\\"|' /etc/default/grub && update-grub"]
CLOUDINIT
    fi
    if [[ ! -s "\$META_DATA" ]]; then
        cat > "\$META_DATA" <<'METADATA'
instance-id: iid-gameplanet-001
local-hostname: ${VM_HOSTNAME}
METADATA
    fi
    if [[ ! -s "\$SEED" ]]; then
        say "Creating cloud-init seed ISO..."
        cloud-localds "\$SEED" "\$USER_DATA" "\$META_DATA"
    fi
    if [[ ! -e "\$DISK" ]]; then
        say "Creating \${DISK_SIZE} virtual disk..."
        info="\$(qemu-img info --output=json "\$BASE_IMAGE")"
        base_format="\$(python3 -c 'import json,sys; print(json.load(sys.stdin)["format"])' <<< "\$info")"
        qemu-img create -f qcow2 -F "\$base_format" -b "\$BASE_IMAGE" "\$DISK" "\$DISK_SIZE"
    else
        say "Existing disk detected; preserving."
        info="\$(qemu-img info --output=json "\$DISK" 2>/dev/null)" || die "Cannot inspect disk."
        current_bytes="\$(python3 -c 'import json,sys; print(json.load(sys.stdin)["virtual-size"])' <<< "\$info")"
        case "\$DISK_SIZE" in
            1T) target_bytes=\$((1024*1024*1024*1024)) ;;
            80G) target_bytes=\$((80*1024*1024*1024)) ;;
            *) target_bytes=0 ;;
        esac
        if (( target_bytes > 0 && current_bytes < target_bytes )); then
            say "Expanding disk to \${DISK_SIZE}..."
            qemu-img resize "\$DISK" "\$DISK_SIZE"
        fi
    fi
    chmod 600 "\$USER_DATA" "\$META_DATA" 2>/dev/null || true
    say "VM files ready."
}

_run_qemu_direct() {
    local cpu_opt machine_opt
    if [[ "\$ACCEL" == "kvm" ]]; then
        cpu_opt="host"
        machine_opt="accel=kvm"
    else
        cpu_opt="max"
        machine_opt="accel=tcg"
    fi
    cd "\$VM_DIR" && exec qemu-system-x86_64 \
        -name "\$VM_NAME" \
        -machine "\$machine_opt" \
        -cpu "\$cpu_opt" \
        -smp "\$VM_CPUS" \
        -m "\$VM_RAM" \
        -drive file="\$DISK",if=virtio,format=qcow2 \
        -drive file="\$SEED",if=ide,media=cdrom,readonly=on \
        -netdev user,id=net0 \
        -device virtio-net-pci,netdev=net0 \
        -display none \
        -serial mon:stdio
}

_start_qemu_bg() {
    local cpu_opt machine_opt qemu_command
    if [[ "\$ACCEL" == "kvm" ]]; then
        cpu_opt="host"
        machine_opt="accel=kvm"
    else
        cpu_opt="max"
        machine_opt="accel=tcg"
    fi
    printf -v qemu_command \
        'cd %q && exec qemu-system-x86_64 -name %q -machine %q -cpu %q -smp %q -m %q -drive file=%q,if=virtio,format=qcow2 -drive file=%q,if=ide,media=cdrom,readonly=on -netdev user,id=net0 -device virtio-net-pci,netdev=net0 -display none -serial mon:stdio' \
        "\$VM_DIR" "\$VM_NAME" "\$machine_opt" "\$cpu_opt" "\$VM_CPUS" "\$VM_RAM" \
        "\$DISK" "\$SEED"
    tmux new-session -d -s "\$SESSION" "\$qemu_command"
}

start_vm() {
    check_deps
    check_accel
    if vm_running; then
        say "VM already running."
        return 0
    fi
    prepare_vm
    say "Starting \$VM_NAME..."
    _run_qemu_direct
}

autostart_vm() {
    check_deps
    vm_running && { say "Already running."; exit 0; }
    prepare_vm
    say "Autostarting \$VM_NAME silently..."
    _start_qemu_bg
    sleep 6
    vm_running || die "Autostart failed."
    say "VM autostarted."
}

console_vm() {
    if ! vm_running; then
        say "VM is not running."
        return 1
    fi
    tmux has-session -t "\$SESSION" 2>/dev/null || die "QEMU running without tmux session."
    exec tmux attach-session -t "\$SESSION"
}

case "\${1:-help}" in
    start)     start_vm ;;
    stop)      check_deps; stop_vm ;;
    restart)   check_deps; stop_vm; start_vm ;;
    console)   console_vm ;;
    status)
        say "Accel: \$ACCEL | RAM: \$VM_RAM | CPUs: \$VM_CPUS | Disk: \$DISK_SIZE"
        if vm_running; then say "QEMU: RUNNING (\$(qemu_pids | tr '\n' ' '))"; else say "QEMU: STOPPED"; fi
        ;;
    autostart) autostart_vm ;;
    *) cat <<HELP
$VM_NAME VM:
  vm.sh start | stop | restart | console | status | autostart
Env: ACCEL=auto|kvm|tcg  VM_RAM=$VM_RAM  VM_CPUS=$VM_CPUS  DISK_SIZE=$DISK_SIZE
HELP
        ;;
esac
VMSCRIPT
chmod +x "$SCRIPTS_DIR/vm.sh"
cp "$SCRIPTS_DIR/vm.sh" "$VM_SH"
chmod +x "$VM_SH"

# ---- vm-autostart.sh ----
cat > "$SCRIPTS_DIR/vm-autostart.sh" <<EOF
#!/usr/bin/env bash
set -u
VM_DIR="$VM_DIR"
DISK="\$VM_DIR/ubuntu.qcow2"
SESSION="$SESSION"
LOG="/var/log/vm-autostart.log"
mkdir -p /var/log
{
    echo "===== \$(date -Is) VM autostart ====="
    if pgrep -f "qemu-system-x86_64.*\${DISK//./\\.}" >/dev/null 2>&1; then
        echo "QEMU already running; skipping."
        exit 0
    fi
    tmux kill-session -t "\$SESSION" 2>/dev/null || true
    $VM_SH autostart
    sleep 2
    if pgrep -f "qemu-system-x86_64.*ubuntu" >/dev/null 2>&1; then
        echo "VM started (PID: \$(pgrep -f 'qemu-system-x86_64.*ubuntu' | tr '\n' ' '))"
    else
        echo "WARNING: QEMU not detected after autostart"
    fi
} >> "\$LOG" 2>&1
EOF
chmod +x "$SCRIPTS_DIR/vm-autostart.sh"
cp "$SCRIPTS_DIR/vm-autostart.sh" "$VM_AUTOSTART_SH"
chmod +x "$VM_AUTOSTART_SH"

# ---- Global commands ----
for cmd in vmstart vmstop vmconsole vmstatus; do
    case $cmd in
        vmstart)   action=start ;;
        vmstop)    action=stop ;;
        vmconsole) action=console ;;
        vmstatus)  action=status ;;
    esac
    cat > "$SCRIPTS_DIR/$cmd" <<EOF
#!/usr/bin/env bash
exec bash $VM_SH $action "\$@"
EOF
    chmod +x "$SCRIPTS_DIR/$cmd"
    cp "$SCRIPTS_DIR/$cmd" "/usr/local/bin/$cmd"
    chmod +x "/usr/local/bin/$cmd"
done

# ========== 4. s6 services (sshd + vm-autostart only) ==========
if [[ -d "$S6" ]]; then
    mkdir -p "$S6"/{sshd,vm-autostart}/{dependencies.d,} "$S6/user/contents.d"

    echo "longrun" > "$S6/sshd/type"
    cat > "$S6/sshd/run" <<'EOF'
#!/command/with-contenv bash
[[ -f /etc/ssh/ssh_host_ed25519_key ]] || ssh-keygen -A
mkdir -p /etc/ssh/sshd_config.d /run/sshd
cat > /etc/ssh/sshd_config.d/00-enable-password.conf <<'CONF'
PermitRootLogin yes
PasswordAuthentication yes
CONF
exec /usr/sbin/sshd -D -e
EOF
    chmod +x "$S6/sshd/run"
    touch "$S6/sshd/dependencies.d/base"
    touch "$S6/user/contents.d/sshd"

    echo "oneshot" > "$S6/vm-autostart/type"
    cat > "$S6/vm-autostart/up" <<EOF
#!/command/with-contenv bash
$VM_AUTOSTART_SH
EOF
    chmod +x "$S6/vm-autostart/up"
    touch "$S6/vm-autostart/dependencies.d/base"
    touch "$S6/user/contents.d/vm-autostart"

    echo "bundle" > "$S6/user/type"
fi

# ========== 5. sshd config + root password ==========
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-enable-password.conf <<'CONF'
PermitRootLogin yes
PasswordAuthentication yes
CONF
echo "root:${ROOT_PASSWORD}" | chpasswd

# ========== 6. Cleanup old autostart hooks ==========
sed -i '/gameplanet-autostart/d' /root/.bashrc 2>/dev/null || true
sed -i '/sshd-autostart/d' /root/.bashrc 2>/dev/null || true
sed -i '/vm.sh autostart/d' /root/.bashrc 2>/dev/null || true
rm -f /etc/profile.d/sshd-autostart.sh

# ========== 7. Start sshd now (best-effort) ==========
say "Starting sshd now..."
mkdir -p /run/sshd
/usr/sbin/sshd 2>/dev/null || true

# ========== 8. Summary ==========
say "Setup complete ✅"
echo "──────────────────────────────────────────"
echo "Scripts saved to:  $SCRIPTS_DIR"
echo "Acceleration:      $ACCEL"
echo "VM config:         RAM=$VM_RAM CPUs=$VM_CPUS Disk=$DISK_SIZE"
echo "SSH root pass:     $ROOT_PASSWORD"
echo "──────────────────────────────────────────"
echo "Commands:  vmstart | vmstop | vmconsole | vmstatus"
echo "Restart the container to activate all s6 services."
echo "──────────────────────────────────────────"
SETUPSCRIPT

chmod 600 /config/setup-gameplanet.sh
echo "Saved to /config/setup-gameplanet.sh (chmod 600)"
