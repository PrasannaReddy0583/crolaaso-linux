#!/bin/bash
# musl-phase5-rootfs.sh — Assemble the final rootfs from all static binaries.
#
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/musl-common.sh"

log_phase "Phase 5: Rootfs Assembly"

ROOTFS="${MUSL_ROOTFS}"
STAGING="${MUSL_STAGING}"
PROJECT="${PROJECT_ROOT}"

# ═══════════════════════════════════════════════════════════
# Step 1: Clean slate
# ═══════════════════════════════════════════════════════════
log_info "Creating clean rootfs..."
rm -rf "${ROOTFS}"

# ═══════════════════════════════════════════════════════════
# Step 2: FHS directory tree
# ═══════════════════════════════════════════════════════════
log_info "Creating FHS directory tree..."
mkdir -p "${ROOTFS}"/{bin,sbin,boot,dev,etc,home,lib,lib64,mnt,opt,proc,root,run,srv,sys,tmp}
mkdir -p "${ROOTFS}/usr"/{bin,lib,sbin,share,libexec,include}
mkdir -p "${ROOTFS}/var"/{cache,lib,lock,log,run,spool,tmp}
mkdir -p "${ROOTFS}/etc"/{crolaaso/services,ssl/certs,ssh,udev/rules.d,sysctl.d}
mkdir -p "${ROOTFS}/run"/{dbus,dhcpcd,user/1000}
mkdir -p "${ROOTFS}/var/lib"/{chrony,dhcpcd,iwd}
mkdir -p "${ROOTFS}/usr/share/terminfo"/{l,x,v}
chmod 1777 "${ROOTFS}/tmp" "${ROOTFS}/var/tmp"
chmod 0700 "${ROOTFS}/root"
log_ok "FHS tree created"

# ═══════════════════════════════════════════════════════════
# Step 3: Install static binaries from staging
# ═══════════════════════════════════════════════════════════
log_info "Installing static binaries..."

BIN_COUNT=0
# Binaries to SKIP: host-contaminated or unwanted library utilities
SKIP_BINS="pcre2grep pcre2test xmlwf lzmadec lzmainfo"
for dir in usr/bin usr/sbin usr/libexec bin sbin; do
    SRC="${STAGING}/${dir}"
    # Map staging bin/sbin → rootfs usr/bin/usr/sbin (FHS merged layout)
    case "$dir" in
        bin)  DST="${ROOTFS}/usr/bin" ;;
        sbin) DST="${ROOTFS}/usr/sbin" ;;
        *)    DST="${ROOTFS}/${dir}" ;;
    esac
    [ -d "$SRC" ] || continue
    mkdir -p "$DST"
    for f in "$SRC"/*; do
        [ -e "$f" ] || continue
        base=$(basename "$f")
        # Skip .la files, .a archives
        case "$base" in *.la|*.a|*.h|*.pc) continue ;; esac
        # Skip junk binaries
        case " $SKIP_BINS " in *" $base "*) log_info "Skipping junk: $base"; continue ;; esac
        # Skip host-contaminated binaries (linked against glibc, not musl)
        if file "$f" | grep -q "interpreter /lib64/ld-linux"; then
            log_warn "Skipping HOST binary: $base (glibc, not musl!)"
            continue
        fi
        # Don't overwrite if already exists (usr/bin takes priority)
        [ -f "$DST/$base" ] && continue
        cp -a "$f" "$DST/"
        BIN_COUNT=$((BIN_COUNT + 1))
    done
done
log_ok "Installed ${BIN_COUNT} files"

# Install musl dynamic linker for dynamic binaries (kmod, mount, etc.)
# These link only against libc.so — the musl loader + libc are one file.
MUSL_LD=""
for p in /usr/lib/ld-musl-x86_64.so.1 /lib/ld-musl-x86_64.so.1 /usr/lib/musl/lib/ld-musl-x86_64.so.1; do
    [ -f "$p" ] && MUSL_LD="$p" && break
done
if [ -n "$MUSL_LD" ]; then
    install -Dm755 "$MUSL_LD" "${ROOTFS}/lib/ld-musl-x86_64.so.1"
    # libc.so is the same file — musl's loader IS libc
    ln -sf ld-musl-x86_64.so.1 "${ROOTFS}/lib/libc.so"
    log_ok "musl dynamic linker installed from $MUSL_LD"
else
    log_warn "musl dynamic linker not found! Dynamic binaries will crash."
fi

# ── Install udev rules + helpers (CRITICAL for hardware) ──
# Without these, udevd does nothing: no module loading, no WiFi, no hotplug
if [ -d "${STAGING}/usr/lib/udev" ]; then
    mkdir -p "${ROOTFS}/usr/lib/udev/rules.d"
    cp -a "${STAGING}/usr/lib/udev/"* "${ROOTFS}/usr/lib/udev/"
    UDEV_RULES=$(ls "${ROOTFS}/usr/lib/udev/rules.d/" 2>/dev/null | wc -l)
    UDEV_HELPERS=$(find "${ROOTFS}/usr/lib/udev" -maxdepth 1 -type f -executable 2>/dev/null | wc -l)
    log_ok "udev: ${UDEV_RULES} rules + ${UDEV_HELPERS} helpers installed"
fi

# ── Install data directories from staging ──
# nano syntax highlighting
if [ -d "${STAGING}/usr/share/nano" ]; then
    mkdir -p "${ROOTFS}/usr/share/nano"
    cp -a "${STAGING}/usr/share/nano/"* "${ROOTFS}/usr/share/nano/"
    log_ok "nano syntax highlighting installed"
fi

# bash completions
if [ -d "${STAGING}/usr/share/bash-completion" ]; then
    mkdir -p "${ROOTFS}/usr/share/bash-completion"
    cp -a "${STAGING}/usr/share/bash-completion/"* "${ROOTFS}/usr/share/bash-completion/"
    log_ok "bash completions installed"
fi

# dhcpcd hooks
if [ -d "${STAGING}/usr/share/dhcpcd" ]; then
    mkdir -p "${ROOTFS}/usr/share/dhcpcd"
    cp -a "${STAGING}/usr/share/dhcpcd/"* "${ROOTFS}/usr/share/dhcpcd/"
fi

# ═══════════════════════════════════════════════════════════
# Step 4: Essential symlinks
# ═══════════════════════════════════════════════════════════
log_info "Creating symlinks..."

# /bin and /sbin → /usr/bin and /usr/sbin
ln -sf /usr/bin/bash "${ROOTFS}/bin/bash"
ln -sf /usr/bin/bash "${ROOTFS}/bin/sh"
ln -sf /usr/bin/env "${ROOTFS}/bin/env" 2>/dev/null || true

# init
ln -sf /usr/bin/crolaaso-init "${ROOTFS}/sbin/init"

# gawk → awk
ln -sf gawk "${ROOTFS}/usr/bin/awk" 2>/dev/null || true

# Coreutils multicall symlinks (if using single-binary)
if [ -f "${ROOTFS}/usr/bin/coreutils" ]; then
    for cmd in cat cp mv rm mkdir rmdir chmod chown chroot cut date dd df dir \
        dirname du echo env expand expr factor false fmt fold groups head \
        id install join kill link ln logname ls md5sum mkfifo mknod mktemp \
        nice nl nohup nproc od paste pathchk pr printenv printf pwd readlink \
        realpath rm rmdir seq sha1sum sha256sum sha512sum shred shuf sleep \
        sort split stat stty sum sync tac tail tee test timeout touch tr \
        true truncate tty uname unexpand uniq unlink uptime users wc who \
        whoami yes; do
        [ ! -f "${ROOTFS}/usr/bin/${cmd}" ] && \
            ln -sf coreutils "${ROOTFS}/usr/bin/${cmd}" 2>/dev/null || true
    done
fi

# ── Shutdown / Reboot / Poweroff / Halt ──
# crolaaso-init (PID 1) handles:
#   SIGTERM/SIGINT → poweroff
#   SIGUSR1        → reboot
cat > "${ROOTFS}/usr/sbin/shutdown" << 'SCRIPT'
#!/bin/sh
case "${1:--h}" in
    -r|--reboot|reboot)  kill -USR1 1 ;;
    *)                   kill -TERM 1 ;;
esac
SCRIPT
chmod +x "${ROOTFS}/usr/sbin/shutdown"

cat > "${ROOTFS}/usr/sbin/reboot" << 'SCRIPT'
#!/bin/sh
echo "Rebooting..."
sync
kill -USR1 1
SCRIPT
chmod +x "${ROOTFS}/usr/sbin/reboot"

cat > "${ROOTFS}/usr/sbin/poweroff" << 'SCRIPT'
#!/bin/sh
echo "Powering off..."
sync
kill -TERM 1
SCRIPT
chmod +x "${ROOTFS}/usr/sbin/poweroff"

ln -sf poweroff "${ROOTFS}/usr/sbin/halt"
log_ok "shutdown/reboot/poweroff/halt created"

# ── hostname ──
cat > "${ROOTFS}/usr/bin/hostname" << 'SCRIPT'
#!/bin/sh
if [ -n "$1" ]; then
    echo "$1" > /proc/sys/kernel/hostname
else
    cat /proc/sys/kernel/hostname
fi
SCRIPT
chmod +x "${ROOTFS}/usr/bin/hostname"

# ── Convenience symlinks ──
# vi → nano (users expect vi to exist)
ln -sf nano "${ROOTFS}/usr/bin/vi"
# ping6 → ping (iputils handles both)
ln -sf ping "${ROOTFS}/usr/bin/ping6"
# doas → sudo (already done but ensure)
ln -sf doas "${ROOTFS}/usr/bin/sudo" 2>/dev/null || true
log_ok "hostname, vi, ping6, sudo symlinks created"

# ── sysinfo: lightweight neofetch-style system info ──
cat > "${ROOTFS}/usr/bin/sysinfo" << 'SCRIPT'
#!/bin/sh
R='\033[1;31m' G='\033[1;32m' B='\033[1;34m' Y='\033[1;33m'
C='\033[1;36m' W='\033[1;37m' D='\033[0;37m' N='\033[0m'

# Gather info
KERN=$(uname -r)
ARCH=$(uname -m)
HOST=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)
UP=$(awk '{d=int($1/86400);h=int($1%86400/3600);m=int($1%3600/60)
  if(d>0)printf "%dd %dh %dm",d,h,m; else if(h>0)printf "%dh %dm",h,m
  else printf "%dm",m}' /proc/uptime)
CPU=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^ //')
CORES=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
MEM=$(awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{
  printf "%dM / %dM", (t-a)/1024, t/1024}' /proc/meminfo)
DISK=$(df -h / 2>/dev/null | awk 'NR==2{printf "%s / %s (%s)", $3, $2, $5}')
PKGS=$(ls /usr/bin /usr/sbin 2>/dev/null | wc -l)
SHELL_V=$(bash --version 2>/dev/null | head -1 | sed 's/.*version \([^ ]*\).*/\1/')

printf "\n"
printf "  ${R}   ██████╗${N}   ${W}${HOST}${N}\n"
printf "  ${R}  ██╔════╝${N}   ${D}─────────────────────────${N}\n"
printf "  ${R}  ██║     ${N}   ${B}OS${N}       Crolaaso Linux 0.1\n"
printf "  ${R}  ██║     ${N}   ${B}Kernel${N}   ${KERN}\n"
printf "  ${R}  ╚██████╗${N}   ${B}Arch${N}     ${ARCH}\n"
printf "  ${R}   ╚═════╝${N}   ${B}Uptime${N}   ${UP}\n"
printf "               ${B}Shell${N}    bash ${SHELL_V}\n"
printf "               ${B}CPU${N}      ${CPU} (${CORES})\n"
printf "               ${B}Memory${N}   ${MEM}\n"
printf "               ${B}Disk${N}     ${DISK}\n"
printf "               ${B}Packages${N} ${PKGS} commands\n"
printf "\n"
SCRIPT
chmod +x "${ROOTFS}/usr/bin/sysinfo"
log_ok "sysinfo command created"

log_ok "Symlinks created"

# ═══════════════════════════════════════════════════════════
# Step 5: Install Rust components (already static musl)
# ═══════════════════════════════════════════════════════════
log_info "Installing Crolaaso Rust components..."

INIT_BIN="${PROJECT}/init/target/x86_64-unknown-linux-musl/release/crolaaso-init"
if [ -f "$INIT_BIN" ]; then
    install -Dm755 "$INIT_BIN" "${ROOTFS}/usr/bin/crolaaso-init"
    ln -sf /usr/bin/crolaaso-init "${ROOTFS}/sbin/init"
    log_ok "crolaaso-init installed ($(du -h "$INIT_BIN" | cut -f1))"
else
    log_warn "crolaaso-init not found — build with: cd init && cargo build --release --target x86_64-unknown-linux-musl"
fi

PROCMGR_BIN="${PROJECT}/procmgr/target/x86_64-unknown-linux-musl/release/crolaaso-procmgr"
if [ -f "$PROCMGR_BIN" ]; then
    install -Dm755 "$PROCMGR_BIN" "${ROOTFS}/usr/bin/crolaaso-procmgr"
    log_ok "crolaaso-procmgr installed ($(du -h "$PROCMGR_BIN" | cut -f1))"
fi

# ═══════════════════════════════════════════════════════════
# Step 6: Firmware (Intel WiFi + GPU)
# ═══════════════════════════════════════════════════════════
log_info "Installing firmware..."

FW_SRC="${PROJECT}/services/_first-boot-rootfs/lib/firmware"
if [ -d "$FW_SRC" ]; then
    cp -a "$FW_SRC" "${ROOTFS}/lib/"
    log_ok "Firmware installed ($(du -sh "${ROOTFS}/lib/firmware" | cut -f1))"
else
    mkdir -p "${ROOTFS}/lib/firmware"
    log_warn "No firmware source found"
fi

# ═══════════════════════════════════════════════════════════
# Step 7: Kernel
# ═══════════════════════════════════════════════════════════
log_info "Installing kernel..."

KERNEL="${PROJECT}/kernel/linux-6.15.4/arch/x86/boot/bzImage"
if [ -f "$KERNEL" ]; then
    install -Dm644 "$KERNEL" "${ROOTFS}/boot/vmlinuz-crolaaso"
    log_ok "Kernel installed ($(du -h "$KERNEL" | cut -f1))"
fi

# Install kernel modules
KERNEL_DIR="${PROJECT}/kernel/linux-6.15.4"
if [ -f "${KERNEL_DIR}/Makefile" ]; then
    make -C "${KERNEL_DIR}" INSTALL_MOD_PATH="${ROOTFS}" modules_install 2>/dev/null || true
fi

# ═══════════════════════════════════════════════════════════
# Step 8: System configuration
# ═══════════════════════════════════════════════════════════
log_info "Creating system configuration..."

# /etc/passwd
cat > "${ROOTFS}/etc/passwd" << 'EOF'
root:x:0:0:root:/root:/bin/bash
messagebus:x:81:81:D-Bus Message Daemon:/:/bin/false
chrony:x:82:82:Chrony NTP:/var/lib/chrony:/bin/false
sshd:x:99:99:SSH Daemon:/var/empty:/bin/false
nobody:x:65534:65534:Nobody:/:/bin/false
user:x:1000:1000:Crolaaso User:/home/user:/bin/bash
EOF

# /etc/group
cat > "${ROOTFS}/etc/group" << 'EOF'
root:x:0:root
wheel:x:10:user
tty:x:5:
disk:x:6:
video:x:44:user
audio:x:63:user
messagebus:x:81:
chrony:x:82:
netdev:x:83:user
render:x:84:user
input:x:97:user
seat:x:98:user
sshd:x:99:
users:x:100:
user:x:1000:
nobody:x:65534:
EOF

# /etc/shadow (no passwords — root and user can login without password)
cat > "${ROOTFS}/etc/shadow" << 'EOF'
root::19900:0:99999:7:::
messagebus:!:19900::::::
chrony:!:19900::::::
sshd:!:19900::::::
nobody:!:19900::::::
user::19900:0:99999:7:::
EOF
chmod 600 "${ROOTFS}/etc/shadow"

# /etc/hostname
echo "crolaaso" > "${ROOTFS}/etc/hostname"

# /etc/hosts
cat > "${ROOTFS}/etc/hosts" << 'EOF'
127.0.0.1   localhost crolaaso
::1         localhost
EOF

# /etc/resolv.conf
cat > "${ROOTFS}/etc/resolv.conf" << 'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

# /etc/fstab
cat > "${ROOTFS}/etc/fstab" << 'EOF'
# <device>  <mount>  <type>  <options>  <dump>  <pass>
# Root filesystem — set by kernel cmdline (root=/dev/sdX2)
# /dev/sda1  /boot/efi  vfat  defaults  0  2
EOF

# /etc/shells
cat > "${ROOTFS}/etc/shells" << 'EOF'
/bin/bash
/usr/bin/bash
/bin/sh
EOF

# /etc/nsswitch.conf
cat > "${ROOTFS}/etc/nsswitch.conf" << 'EOF'
passwd: files
group:  files
shadow: files
hosts:  files dns
EOF

# /etc/profile — login shell initialization
cat > "${ROOTFS}/etc/profile" << 'PROF'
# ── Path ──
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# ── Locale & Terminal ──
export LANG=en_US.UTF-8
export TERM="${TERM:-linux}"
export EDITOR=nano
export PAGER=less
export LESS="-R -F -X"

# ── Home ──
export HOME="${HOME:-/root}"
cd "$HOME" 2>/dev/null

# ── History ──
export HISTSIZE=5000
export HISTFILESIZE=10000
export HISTCONTROL=ignoredups:erasedups
export HISTTIMEFORMAT="%F %T  "
shopt -s histappend 2>/dev/null

# ── Prompt ──
if [ "$(id -u)" -eq 0 ]; then
    PS1='\[\033[1;31m\]\u\[\033[0;37m\]@\[\033[1;33m\]\h\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]# '
else
    PS1='\[\033[1;32m\]\u\[\033[0;37m\]@\[\033[1;33m\]\h\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]$ '
fi
export PS1

# ── Aliases ──
alias ls='ls --color=auto'
alias ll='ls -lAh'
alias la='ls -A'
alias l='ls -CF'
alias grep='grep --color=auto'
alias fgrep='fgrep --color=auto'
alias egrep='egrep --color=auto'
alias diff='diff --color=auto'
alias ip='ip --color=auto'
alias ..='cd ..'
alias ...='cd ../..'
alias df='df -h'
alias du='du -h'
alias free='free -h'
alias mkdir='mkdir -pv'
alias cls='clear'

# ── Colors for ls ──
if [ -x /usr/bin/dircolors ]; then
    eval "$(dircolors -b)" 2>/dev/null
fi

# ── Bash completion ──
if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
fi

# ── Tab completion settings ──
bind 'set show-all-if-ambiguous on' 2>/dev/null
bind 'set completion-ignore-case on' 2>/dev/null

# ── Source bashrc for interactive shells ──
[ -f /etc/bashrc ] && . /etc/bashrc
PROF

# /etc/bashrc — interactive non-login shell config
cat > "${ROOTFS}/etc/bashrc" << 'BASHRC'
# Window title: user@host:dir
case "$TERM" in
    xterm*|rxvt*|linux)
        PROMPT_COMMAND='printf "\033]0;%s@%s:%s\007" "${USER}" "${HOSTNAME%%.*}" "${PWD/#$HOME/\~}"'
        ;;
esac

# Enable color support
export CLICOLOR=1
export GCC_COLORS='error=01;31:warning=01;35:note=01;36:caret=01;32:locus=01:quote=01'

# Nicer defaults
shopt -s checkwinsize 2>/dev/null
shopt -s globstar 2>/dev/null
shopt -s nocaseglob 2>/dev/null
BASHRC

# /etc/os-release — standard FreeDesktop system identity
cat > "${ROOTFS}/etc/os-release" << 'EOF'
NAME="Crolaaso Linux"
VERSION="0.1"
ID=crolaaso
ID_LIKE=linux
VERSION_ID=0.1
PRETTY_NAME="Crolaaso Linux 0.1"
HOME_URL="https://github.com/PrasannaReddy0583/crolaaso-linux"
BUG_REPORT_URL="https://github.com/PrasannaReddy0583/crolaaso-linux/issues"
EOF

# /etc/issue — pre-login banner (shown by agetty)
cat > "${ROOTFS}/etc/issue" << 'EOF'

    ██████╗██████╗  ██████╗ ██╗      █████╗  █████╗ ███████╗ ██████╗
   ██╔════╝██╔══██╗██╔═══██╗██║     ██╔══██╗██╔══██╗██╔════╝██╔═══██╗
   ██║     ██████╔╝██║   ██║██║     ███████║███████║███████╗██║   ██║
   ██║     ██╔══██╗██║   ██║██║     ██╔══██║██╔══██║╚════██║██║   ██║
   ╚██████╗██║  ██║╚██████╔╝███████╗██║  ██║██║  ██║███████║╚██████╔╝
    ╚═════╝╚═╝  ╚═╝ ╚═════╝ ╚══════╝╚═╝  ╚═╝╚═╝  ╚═╝╚══════╝ ╚═════╝

   Crolaaso Linux 0.1 — \n (\l)

EOF

# /etc/motd — shown after login
cat > "${ROOTFS}/etc/motd" << 'EOF'

  Welcome to Crolaaso Linux.
  Built from scratch. Nothing wasted.

  Quick reference:
    iwctl               WiFi setup
    ip a                Network info
    htop                System monitor
    nano                Text editor
    reboot / poweroff   System control

EOF

# /etc/securetty
cat > "${ROOTFS}/etc/securetty" << 'EOF'
console
tty1
tty2
tty3
tty4
ttyS0
EOF

# /etc/chrony.conf
cat > "${ROOTFS}/etc/chrony.conf" << 'EOF'
server 0.pool.ntp.org iburst
server 1.pool.ntp.org iburst
server 2.pool.ntp.org iburst
driftfile /var/lib/chrony/drift
makestep 1 3
rtcsync
EOF
mkdir -p "${ROOTFS}/var/lib/chrony"
chown 82:82 "${ROOTFS}/var/lib/chrony"

# /etc/dhcpcd.conf
cat > "${ROOTFS}/etc/dhcpcd.conf" << 'EOF'
hostname
option domain_name_servers, domain_name, domain_search
option classless_static_routes
option interface_mtu
require dhcp_server_identifier
slaac private
EOF

# /etc/sudoers
cat > "${ROOTFS}/etc/sudoers" << 'EOF'
root ALL=(ALL:ALL) ALL
%wheel ALL=(ALL:ALL) ALL
EOF
chmod 440 "${ROOTFS}/etc/sudoers"

# Terminfo (copy essential entries from host)
for entry in linux xterm xterm-256color vt100; do
    dir="${entry:0:1}"
    if [ -f "/usr/share/terminfo/${dir}/${entry}" ]; then
        mkdir -p "${ROOTFS}/usr/share/terminfo/${dir}"
        cp "/usr/share/terminfo/${dir}/${entry}" "${ROOTFS}/usr/share/terminfo/${dir}/"
    fi
done

# SSL certificates (copy from host)
if [ -f /etc/ssl/certs/ca-certificates.crt ]; then
    install -Dm644 /etc/ssl/certs/ca-certificates.crt \
        "${ROOTFS}/etc/ssl/certs/ca-certificates.crt"
    log_ok "SSL certificates installed"
elif [ -f /etc/ssl/cert.pem ]; then
    install -Dm644 /etc/ssl/cert.pem \
        "${ROOTFS}/etc/ssl/certs/ca-certificates.crt"
fi

# D-Bus config — MUST create target dirs first
mkdir -p "${ROOTFS}/etc/dbus-1/system.d"
mkdir -p "${ROOTFS}/usr/share/dbus-1/system.d"
mkdir -p "${ROOTFS}/usr/share/dbus-1/system-services"
if [ -d "${STAGING}/usr/share/dbus-1" ]; then
    cp -a "${STAGING}/usr/share/dbus-1/"* "${ROOTFS}/usr/share/dbus-1/"
    log_ok "dbus: /usr/share/dbus-1/system.conf installed"
fi
if [ -d "${STAGING}/etc/dbus-1" ]; then
    cp -a "${STAGING}/etc/dbus-1/"* "${ROOTFS}/etc/dbus-1/" 2>/dev/null || true
fi
# dbus system.conf expects 'messagebus' user — add it
if ! grep -q '^messagebus:' "${ROOTFS}/etc/passwd" 2>/dev/null; then
    echo 'messagebus:x:81:81:D-Bus Message Daemon:/:/bin/false' >> "${ROOTFS}/etc/passwd"
    echo 'messagebus:!:1::::::' >> "${ROOTFS}/etc/shadow"
    echo 'messagebus:x:81:' >> "${ROOTFS}/etc/group"
    log_ok "dbus: messagebus user created"
fi

log_ok "System configuration created"

# ═══════════════════════════════════════════════════════════
# Step 9: Service definitions
# ═══════════════════════════════════════════════════════════
log_info "Creating service definitions..."

# Copy system.toml from old rootfs
cp "${PROJECT}/services/_first-boot-rootfs/etc/crolaaso/system.toml" \
    "${ROOTFS}/etc/crolaaso/system.toml" 2>/dev/null || \
cat > "${ROOTFS}/etc/crolaaso/system.toml" << 'EOF'
[system]
hostname = "crolaaso"
timezone = "UTC"
locale   = "en_US.UTF-8"
keymap   = "us"

[network]
dns             = ["1.1.1.1", "8.8.8.8"]
hostname_method = "static"
EOF

# D-Bus service (needed by iwd)
DBUS_BIN=$(find "${ROOTFS}/usr/bin" -name "dbus-daemon" 2>/dev/null | head -1)
DBUS_PATH="${DBUS_BIN:+${DBUS_BIN#$ROOTFS}}"
[ -z "$DBUS_PATH" ] && DBUS_PATH="/usr/bin/dbus-daemon"
cat > "${ROOTFS}/etc/crolaaso/services/dbus.toml" << EOF
[service]
name = "dbus"
exec = "${DBUS_PATH}"
args = ["--system", "--nofork", "--nopidfile"]
restart = true
cgroup = "critical"
user = "root"
group = "root"
env = ["DBUS_VERBOSE=0"]
ready_path = "/run/dbus/system_bus_socket"

[dependencies]
needs = []
EOF

# udevd service
UDEVD_BIN=$(find "${ROOTFS}/usr/sbin" "${ROOTFS}/usr/bin" -name "udevd" 2>/dev/null | head -1)
UDEVD_PATH="${UDEVD_BIN:+${UDEVD_BIN#$ROOTFS}}"
[ -z "$UDEVD_PATH" ] && UDEVD_PATH="/usr/sbin/udevd"
cat > "${ROOTFS}/etc/crolaaso/services/udevd.toml" << EOF
[service]
name = "udevd"
exec = "${UDEVD_PATH}"
args = []
restart = true
cgroup = "interactive"
user = "root"
group = "root"
env = []

[dependencies]
needs = []
EOF

# udev-trigger: coldplug hardware after udevd is running
# This is what Ubuntu/systemd does with systemd-udev-trigger.service
cat > "${ROOTFS}/usr/sbin/udev-coldplug" << 'SCRIPT'
#!/bin/sh
# Trigger device events so udevd loads appropriate kernel modules
/usr/bin/udevadm trigger --type=subsystems --action=add
/usr/bin/udevadm trigger --type=devices --action=add
/usr/bin/udevadm settle --timeout=30
# After settle, WiFi/bluetooth/GPU modules should be loaded
exec sleep infinity
SCRIPT
chmod +x "${ROOTFS}/usr/sbin/udev-coldplug"

cat > "${ROOTFS}/etc/crolaaso/services/udev-trigger.toml" << 'EOF'
[service]
name = "udev-trigger"
exec = "/usr/sbin/udev-coldplug"
args = []
restart = false
cgroup = "interactive"
user = "root"
group = "root"
env = []

[dependencies]
needs = ["udevd"]
EOF

# Also create modules-load.d for essential modules
mkdir -p "${ROOTFS}/etc/modules-load.d"
cat > "${ROOTFS}/etc/modules-load.d/network.conf" << 'EOF'
# WiFi (Intel)
iwlwifi
iwlmvm
# WiFi stack
cfg80211
mac80211
EOF

cat > "${ROOTFS}/etc/modules-load.d/base.conf" << 'EOF'
# Loop device (for disk images)
loop
# Virtual console
vt
EOF

log_ok "udev-trigger service + modules-load.d created"

# dhcpcd service
DHCPCD_BIN=$(find "${ROOTFS}/usr/sbin" "${ROOTFS}/usr/bin" -name "dhcpcd" 2>/dev/null | head -1)
DHCPCD_PATH="${DHCPCD_BIN:+${DHCPCD_BIN#$ROOTFS}}"
[ -z "$DHCPCD_PATH" ] && DHCPCD_PATH="/usr/sbin/dhcpcd"
cat > "${ROOTFS}/etc/crolaaso/services/dhcpcd.toml" << EOF
[service]
name = "dhcpcd"
exec = "${DHCPCD_PATH}"
args = ["--nobackground", "--noipv4ll"]
restart = true
cgroup = "interactive"
user = "root"
group = "root"
env = []

[dependencies]
needs = ["udevd"]
EOF

# iwd service (WiFi)
IWD_BIN=$(find "${ROOTFS}/usr/libexec" "${ROOTFS}/usr/bin" -name "iwd" 2>/dev/null | head -1)
IWD_PATH="${IWD_BIN:+${IWD_BIN#$ROOTFS}}"
[ -z "$IWD_PATH" ] && IWD_PATH="/usr/libexec/iwd"
cat > "${ROOTFS}/etc/crolaaso/services/iwd.toml" << EOF
[service]
name = "iwd"
exec = "${IWD_PATH}"
args = []
restart = true
cgroup = "interactive"
user = "root"
group = "root"
env = []
condition_path = "/sys/class/ieee80211"

[dependencies]
needs = ["dbus", "udev-trigger"]
EOF

# chronyd service
CHRONY_BIN=$(find "${ROOTFS}/usr/sbin" "${ROOTFS}/usr/bin" -name "chronyd" 2>/dev/null | head -1)
CHRONY_PATH="${CHRONY_BIN:+${CHRONY_BIN#$ROOTFS}}"
[ -z "$CHRONY_PATH" ] && CHRONY_PATH="/usr/sbin/chronyd"
cat > "${ROOTFS}/etc/crolaaso/services/chronyd.toml" << EOF
[service]
name = "chronyd"
exec = "${CHRONY_PATH}"
args = ["-d"]
restart = true
cgroup = "background"
user = "root"
group = "root"
env = []

[dependencies]
needs = ["dhcpcd"]
EOF

# procmgr service
cat > "${ROOTFS}/etc/crolaaso/services/procmgr.toml" << 'EOF'
[service]
name = "procmgr"
exec = "/usr/bin/crolaaso-procmgr"
args = []
restart = true
cgroup = "critical"
user = "root"
group = "root"
env = ["CROLAASO_SOCKET=/run/crolaaso/procmgr.sock"]

[dependencies]
needs = []
EOF

log_ok "Service definitions created"

# ═══════════════════════════════════════════════════════════
# Step 10: Final verification
# ═══════════════════════════════════════════════════════════
echo ""
log_phase "VERIFICATION"

# Count and verify binaries
TOTAL=0
STATIC=0
DYNAMIC=0
for dir in "${ROOTFS}/usr/bin" "${ROOTFS}/usr/sbin" "${ROOTFS}/usr/libexec"; do
    [ -d "$dir" ] || continue
    for bin in "$dir"/*; do
        [ -f "$bin" ] || continue
        [ -L "$bin" ] && continue
        TOTAL=$((TOTAL + 1))
        if file "$bin" | grep -qE "statically linked|static-pie"; then
            STATIC=$((STATIC + 1))
        elif file "$bin" | grep -q "ELF"; then
            DYNAMIC=$((DYNAMIC + 1))
            echo "  ⚠️  DYNAMIC: $(basename "$bin")"
        fi
    done
done

echo ""
echo "  ── Binaries ──"
echo "  Total:   ${TOTAL}"
echo "  Static:  ${STATIC} ✅"
echo "  Dynamic: ${DYNAMIC}"

echo ""
echo "  ── Key Commands ──"
for cmd in bash ls cat cp mv rm mkdir grep sed awk find diff mount \
           umount lsblk fdisk sfdisk mkswap blkid mkfs.ext4 rfkill \
           ip ping ping6 curl ssh nano vi htop sudo tar gzip \
           ps top free kill dmesg passwd useradd groupadd \
           shutdown reboot poweroff hostname; do
    bin=$(find "${ROOTFS}/usr/bin" "${ROOTFS}/usr/sbin" "${ROOTFS}/bin" \
               "${ROOTFS}/sbin" -name "$cmd" 2>/dev/null | head -1)
    if [ -n "$bin" ]; then
        printf "    ✅ %s\n" "$cmd"
    else
        printf "    ❌ %s\n" "$cmd"
    fi
done

echo ""
echo "  ── Services ──"
for svc in "${ROOTFS}/etc/crolaaso/services/"*.toml; do
    [ -f "$svc" ] || continue
    name=$(basename "$svc" .toml)
    exec_path=$(grep "^exec" "$svc" | sed 's/.*= *"//' | sed 's/".*//')
    if [ -f "${ROOTFS}${exec_path}" ]; then
        printf "    ✅ %-12s → %s\n" "$name" "$exec_path"
    else
        printf "    ❌ %-12s → %s (MISSING)\n" "$name" "$exec_path"
    fi
done

SIZE=$(du -sh "${ROOTFS}" | cut -f1)
echo ""
echo "  ── Size ──"
echo "  Total rootfs: ${SIZE}"
echo "  Binaries:     $(du -sh "${ROOTFS}/usr/bin" 2>/dev/null | cut -f1)"
echo "  Firmware:     $(du -sh "${ROOTFS}/lib/firmware" 2>/dev/null | cut -f1)"
echo "  Kernel:       $(du -sh "${ROOTFS}/boot" 2>/dev/null | cut -f1)"
echo "  Config:       $(du -sh "${ROOTFS}/etc" 2>/dev/null | cut -f1)"
echo "  Modules:      $(du -sh "${ROOTFS}/lib/modules" 2>/dev/null | cut -f1)"

echo ""
echo "  ── Runtime ──"
if [ -f "${ROOTFS}/lib/ld-musl-x86_64.so.1" ]; then
    echo "    ✅ musl dynamic linker installed"
else
    echo "    ❌ musl dynamic linker MISSING — dynamic binaries will crash!"
fi
if [ -f "${ROOTFS}/lib/libc.so" ]; then
    echo "    ✅ libc.so symlink"
else
    echo "    ❌ libc.so MISSING"
fi

echo ""
# Warn about any glibc-linked binaries that slipped through
HOST_BINS=0
for dir in "${ROOTFS}/usr/bin" "${ROOTFS}/usr/sbin"; do
    [ -d "$dir" ] || continue
    for bin in "$dir"/*; do
        [ -f "$bin" ] || continue
        [ -L "$bin" ] && continue
        if file "$bin" | grep -q "interpreter /lib64/ld-linux"; then
            echo "  🔴 HOST GLIBC: $(basename "$bin") — will crash!"
            HOST_BINS=$((HOST_BINS + 1))
        fi
    done
done
[ $HOST_BINS -eq 0 ] && echo "  ✅ No host glibc binaries — clean rootfs"
echo ""
log_phase "Rootfs Assembly Complete!"
echo ""
echo "  Next steps:"
echo "    1. su -c './boot/disk-image.sh --rootfs build/musl/rootfs'"
echo "    2. su -c 'dd if=boot/_crolaaso-disk.img of=/dev/sda bs=4M status=progress && sync'"
echo ""
