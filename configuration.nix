# Edit this configuration file to define what should be installed on
# your system. Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).

{ config, lib, pkgs, ... }:

{
    imports =
        [ # Include the results of the hardware scan.
            ./hardware-configuration.nix
            ./nvim.nix
        ];

    # Use the systemd-boot EFI boot loader.
    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = true;

    networking.hostName = "n8n-server"; # Define your hostname.
    # Pick only one of the below networking options.
    # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.
    networking.networkmanager.enable = true;  # Easiest to use and most distros use this by default.
    systemd.services.NetworkManager-wait-online.enable = false; #YOLO

    # Set your time zone.
    time.timeZone = "America/New_York";

    # Define a user account. Don't forget to set a password with 'passwd'.
    users.users.server = {
        isNormalUser = true;
        extraGroups = [ "wheel" "sudo" "docker" "libvirtd" ]; # Enable 'sudo' for the user.
        packages = with pkgs; [
            fastfetch
            git
        ];
    };

    users.users.autossh-runner = {
        isSystemUser = true;
        group = "nogroup";
        home = "/var/empty"; # This user doesn't need a home directory.
    };

    # Add github and Server keys every time
    programs.ssh.startAgent = true;

users.users.server.openssh.authorizedKeys.keyFiles = [
        "/home/server/.ssh/github.pub"
        "/home/server/.ssh/vultr.pub"
        "/home/server/.ssh/mac.pub"
    ];

    # Enable the OpenSSH daemon.
    services.openssh = {
        enable = true;
        settings = {
            PasswordAuthentication = true;
            PrintMotd = true;
            MaxAuthTries = 10;
        };
    };

    services.fail2ban = {
        enable = true;
        maxretry = 3;
        bantime-increment.enable = true;
        ignoreIP = [
            "127.0.0.1/8"
            "10.0.0.174"
            "100.67.201.23"
            "100.87.201.23"
        ];
    };

    # SSH tunnel service
    systemd.services.autossh-reverse-tunnel = {
        description = "Persistent autossh reverse tunnel to base.org.es";

        # This service should start after the network is available.
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];

        # Service configuration
        serviceConfig = {
            # The user the service will run as. Do not run as root.
            User = "autossh-runner";

            # The full command to execute.
            # Note we point to the credential file with the `-i` flag.
            ExecStart = ''
                ${pkgs.autossh}/bin/autossh -M 0 -N \
                  -o "ServerAliveInterval=30" \
                  -o "ServerAliveCountMax=3" \
                  -o "StrictHostKeyChecking=no" \
                  -o "ExitOnForwardFailure=yes" \
                  -R 7575:localhost:80 \
                  linuxuser@base.org.es
            '';

            # Automatically restart the service if it fails.
            Restart = "always";
            RestartSec = "10s"; # Wait 10 seconds before restarting.
        };
    };

    # List packages installed in system profile. To search, run:
    environment.systemPackages = with pkgs; [
        neovim
        wget
        htop
        tmux
        autossh
        rsync
        socat
    ];

    # Docker
    virtualisation.docker.enable = true;
    virtualisation.docker.rootless = {
        enable = true;
        setSocketVariable = true;
    };

    # Libvirt + QEMU/KVM
    virtualisation.libvirtd = {
        enable = true;
        qemu = {
            package = pkgs.qemu_kvm;
            runAsRoot = true;
        };
    };

    # Spice USB Redirection (separate top-level option under virtualisation)
    virtualisation.spiceUSBRedirection.enable = true;

    # Enable the Spice agent for the host
    services.spice-vdagentd.enable = true;

    # Enable Tailscale
    services.tailscale.enable = true;

    # Networking
    # Enable SSH access in from Tailscale network 22
    # Enable http/s traffic to go through 80 and 443
    networking.firewall = {
        enable = true;
        trustedInterfaces = ["tailscale0" "virbr0"];
        allowedUDPPorts = [
            config.services.tailscale.port
            67  # DHCP server
            68  # DHCP client
            53  # DNS
        ];
        allowedTCPPorts = [ 22 443 80 5900 ];
        checkReversePath = false;
    };

    # VM Bridge Configuration - Managed by libvirt for reliable static DHCP
    
    # Create virbr0 bridge declaratively (fixes cgroups v2 restriction on bridge creation)
    networking.interfaces.virbr0 = {
        virtual = true;
        ipv4.addresses = [{ address = "192.168.122.1"; prefixLength = 24; }];
    };
    
    # Tell NetworkManager to ignore virbr0 (libvirt will manage it)
    networking.networkmanager.unmanaged = [ "virbr0" ];
    
    # Libvirt default network with static DHCP reservations
    # This provides reliable static IPs for VMs that survive reboots
    systemd.services.libvirt-network-setup = {
        description = "Setup libvirt default network with static IPs";
        after = [ "libvirtd.service" "network.target" ];
        requires = [ "libvirtd.service" ];
        wantedBy = [ "multi-user.target" ];
        
        serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "root";
        };
        
        path = with pkgs; [ libvirt ];
        
        script = ''
            cat > /tmp/default-net.xml << 'EOF'
<network>
  <name>default</name>
  <bridge name='virbr0' stp='on' delay='0'/>
  <forward mode='nat'/>
  <mac address='52:54:00:3a:78:4b'/>
  <ip address='192.168.122.1' netmask='255.255.255.0'>
    <dhcp>
      <range start='192.168.122.50' end='192.168.122.250'/>
      <!-- Static reservations: 192.168.122.2-49 reserved for VMs -->
      <host mac='52:54:00:fb:b8:22' name='openclaw-vm' ip='192.168.122.10'/>
    </dhcp>
  </ip>
</network>
EOF

            # Check if the network is already active and has our config
            CURRENT_XML=$(virsh net-dumpxml default 2>/dev/null) || CURRENT_XML=""
            WANT_HOST=$(grep 'host mac' /tmp/default-net.xml || true)
            HAVE_HOST=$(echo "$CURRENT_XML" | grep 'host mac' || true)

            if echo "$CURRENT_XML" | grep -q '192.168.122.10'; then
                # Network already has our static host entry
                if virsh net-info default 2>/dev/null | grep -q 'Active:.*yes'; then
                    echo "Network default already active with correct config"
                    exit 0
                else
                    # Just needs to be started
                    virsh net-start default
                    exit 0
                fi
            fi

            # Need to redefine: destroy, undefine, redefine
            # Reconnect any running VMs after network recreation
            RUNNING_VMS=$(virsh list --name 2>/dev/null || true)

            virsh net-destroy default 2>/dev/null || true
            virsh net-undefine default 2>/dev/null || true

            virsh net-define /tmp/default-net.xml
            virsh net-start default
            virsh net-autostart default

            # Reconnect running VMs to the fresh network
            if [ -n "$RUNNING_VMS" ]; then
                for vm in $RUNNING_VMS; do
                    for mac in $(virsh domiflist "$vm" 2>/dev/null | awk '/bridge/{print $NF}'); do
                        echo "Reconnecting $vm interface ($mac)"
                        virsh detach-interface "$vm" bridge --mac "$mac" --live 2>/dev/null || true
                        sleep 1
                        virsh attach-interface "$vm" bridge virbr0 --mac "$mac" --live 2>/dev/null || true
                    done
                done
            fi
        '';
    };

    # NAT for VM internet access
    networking.nat = {
        enable = true;
        externalInterface = "enp1s0";  # Physical interface
        internalInterfaces = [ "virbr0" ];
    };

    # Enable IP forwarding for NAT
    boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
    };

    # NAS mount
    fileSystems."/storage/nfs" = {
        device = "florencia-storage.taild6c47b.ts.net:/mnt/all/server-storage";
        fsType = "nfs";
        options = [
            "x-systemd.automount"
            "noauto"
            "x-systemd.idle-timeout=600"
            "nofail"
            "rw"
            "hard"
            "intr"
            "noatime"
            "rsize=1048576"
            "wsize=1048576"
        ];
    };

    systemd.services.backup-services = {
        description = "Backup n8n and letic-ia via rsync";
        path = [ pkgs.rsync ];
        script = ''
            # Use -rlptD instead of -a to avoid owner/group preservation issues with NFS
            # -r: recursive, -l: symlinks, -p: permissions, -t: times, -D: devices/specials
            rsync -rlptD --delete /home/server/n8n/data/ /storage/nfs/victoria-backups/n8n/
            rsync -rlptD --delete /home/server/letic-ia/ /storage/nfs/victoria-backups/letic-ia/
        '';
        serviceConfig = {
            Type = "oneshot";
            User = "server";
        };
    };

    systemd.timers.backup-services = {
        description = "Run service backups nightly";
        timerConfig = {
            OnCalendar = "03:00"; # Runs daily at 3:00 AM
            Persistent = true;   # Runs on next boot if the system was off at 3 AM
        };
        wantedBy = [ "timers.target" ];
    };

    # Paquita-Alba backup: point-in-time copy of the running VM to NFS.
    # The VM runs in the `server` user's libvirt session, so the job runs as
    # `server`. The disk directory keeps the VM's original name, openclaw-vm.
    systemd.services.vm-snapshot-automation = {
        description = "Back up the running Paquita-Alba VM to NFS";
        path = [ pkgs.libvirt pkgs.qemu_kvm pkgs.coreutils pkgs.findutils ];
        serviceConfig = {
            Type = "oneshot";
            User = "server";
            Nice = 10;
            TimeoutStartSec = "3h";
            ExecStart = pkgs.writeShellScript "paquita-backup" ''
                set -euo pipefail

                DOMAIN="Paquita-Alba"
                BACKUP_DIR="/storage/nfs/victoria-backups/openclaw-vm"
                WORK="/var/tmp/paquita-backup"
                KEEP=7
                export LIBVIRT_DEFAULT_URI="qemu:///session"
                export XDG_RUNTIME_DIR="/run/user/$(id -u)"

                OUT="$BACKUP_DIR/disk-$(date +%F).qcow2"
                JOB_STARTED=0
                FROZEN=0

                cleanup() {
                    if [ "$FROZEN" = 1 ]; then virsh domfsthaw "$DOMAIN" || true; fi
                    if [ "$JOB_STARTED" = 1 ]; then virsh domjobabort "$DOMAIN" || true; fi
                    rm -rf "$WORK"
                }
                trap cleanup EXIT

                mkdir -p "$WORK" "$BACKUP_DIR"
                virsh dumpxml "$DOMAIN" --inactive > "$WORK/domain.xml"

                # Old blocks go to a local scratch file while the copy runs, so a slow or
                # unreachable NAS delays the backup and never blocks the VM's own disk.
                cat > "$WORK/backup.xml" <<XML
                <domainbackup mode="pull">
                  <server transport="unix" socket="$WORK/nbd.sock"/>
                  <disks>
                    <disk name="vda" backup="yes" type="file"><scratch file="$WORK/scratch.qcow2"/></disk>
                    <disk name="sda" backup="no"/>
                  </disks>
                </domainbackup>
                XML

                FROZEN=1
                virsh domfsfreeze "$DOMAIN"
                virsh backup-begin "$DOMAIN" "$WORK/backup.xml" && JOB_STARTED=1
                virsh domfsthaw "$DOMAIN"
                FROZEN=0
                [ "$JOB_STARTED" = 1 ]

                # Copy under a temporary name so a partial file never looks like a backup.
                rm -f "$OUT.partial"
                qemu-img convert -f raw -O qcow2 -c -o compression_type=zstd \
                    "nbd+unix:///vda?socket=$WORK/nbd.sock" "$OUT.partial"
                qemu-img check "$OUT.partial"
                mv "$OUT.partial" "$OUT"
                cp "$WORK/domain.xml" "$BACKUP_DIR/domain-$(date +%F).xml"

                # Prune by count, only after a good copy, so failures never erase history.
                for pattern in 'disk-*.qcow2' 'domain-*.xml'; do
                    find "$BACKUP_DIR" -maxdepth 1 -name "$pattern" | sort -r | tail -n +$((KEEP + 1)) | xargs -r rm -v --
                done
                ls -lh "$OUT"
            '';
        };
    };

    systemd.services.libvirtd.serviceConfig = {
        User = "root";
        Group = "root";
        AmbientCapabilities = "CAP_NET_ADMIN CAP_NET_RAW";
    };

    systemd.timers.vm-snapshot-automation = {
        description = "Back up Paquita-Alba daily";
        wantedBy = [ "timers.target" ];
        timerConfig = {
            OnCalendar = "daily";
            Persistent = true;
        };
    };

    # VM Auto-start Services
    # Paquita-Alba (libvirt VM) - also has autostart enabled via virsh
    systemd.services.vm-paquita-alba = {
        description = "Start Paquita-Alba VM (libvirt)";
        after = [ "libvirtd.service" "libvirt-network-setup.service" ];
        requires = [ "libvirtd.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "root";
        };
        path = [ pkgs.libvirt ];
        script = ''
            sleep 5
            STATE=$(${pkgs.libvirt}/bin/virsh domstate Paquita-Alba 2>/dev/null || echo "unknown")
            if [ "$STATE" = "shut off" ]; then
                echo "Starting Paquita-Alba..."
                ${pkgs.libvirt}/bin/virsh start Paquita-Alba
                ${pkgs.libvirt}/bin/virsh autostart Paquita-Alba
            else
                echo "Paquita-Alba state: $STATE (not starting)"
            fi
        '';
    };

    # Copy the NixOS configuration file and link it from the resulting system
    # (/run/current-system/configuration.nix). This is useful in case you
    # accidentally delete configuration.nix.
    # system.copySystemConfiguration = true; # Not supported with flakes

    programs.bash.shellAliases = {
        githubssh = "eval '$(ssh-agent -s)'; ssh-add ~/.ssh/github";
        serveItQueen = "autossh -M 0 -N -o 'ServerAliveInterval 30' -o 'ServerAliveCountMax 3' -R 7575:localhost:80 linuxuser@base.org.es";
        opencode = "nix run github:anomalyco/opencode";
    };

    # Enable nix-command and flakes experimental features
    nix.settings.experimental-features = [ "nix-command" "flakes" ];

    system.stateVersion = "24.11";
}
