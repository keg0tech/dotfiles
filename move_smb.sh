#!/bin/bash

set -e

# Ensure script is not run as root
if [[ $EUID -eq 0 ]]; then
    echo "❌ This script should not be run as root." >&2
    exit 1
fi

# Detect package manager
if command -v apt &> /dev/null; then
    PKGMGR="apt"
elif command -v dnf &> /dev/null; then
    PKGMGR="dnf"
elif command -v pacman &> /dev/null; then
    PKGMGR="pacman"
elif command -v zypper &> /dev/null; then
    PKGMGR="zypper"
else
    echo "❌ Unsupported distribution: no known package manager found." >&2
    exit 1
fi

echo "📦 Detected package manager: $PKGMGR"

# Update package lists (non-interactively)
case "$PKGMGR" in
    apt)
        sudo apt update -y
        ;;
    dnf)
        sudo dnf check-update -y 2>/dev/null || true
        ;;
    pacman)
        sudo pacman -Sy --noconfirm
        ;;
    zypper)
        sudo zypper refresh -y
        ;;
esac

# Install required packages + xrandr/cvt tools
echo "🚀 Installing required packages..."
case "$PKGMGR" in
    apt)
        sudo apt install -y obsidian syncthing ghostwriter cifs-utils smbclient nmap x11-xserver-utils
        ;;
    dnf)
        sudo dnf install -y obsidian syncthing ghostwriter cifs-utils samba-client nmap xorg-x11-server-utils
        ;;
    pacman)
        sudo pacman -S --noconfirm obsidian syncthing ghostwriter cifs-utils smbclient nmap xorg-xrandr
        ;;
    zypper)
        sudo zypper install -y obsidian syncthing ghostwriter cifs-utils samba-client nmap xrandr
        ;;
esac

# Create Maxwell directory
echo "📁 Creating ~/Maxwell directory..."
mkdir -p "$HOME/Maxwell"

# Configure Syncthing user service
echo "⚙️  Configuring Syncthing user service..."
systemctl --user daemon-reload
systemctl --user enable --now syncthing.service

# Enable lingering for auto-start at boot
if sudo loginctl enable-linger "$(whoami)" 2>/dev/null; then
    echo "✅ User lingering enabled – Syncthing will start at boot."
else
    echo "⚠️  Could not enable lingering (sudo required). Syncthing starts only after login."
fi

# Wait briefly for Syncthing to initialize
echo "⏳ Waiting for Syncthing to start..."
sleep 3

# Set Ghostwriter as default for .md files
echo "✏️  Setting Ghostwriter as the default application for .md files..."
GHOSTWRITER_DESKTOP=""
for f in /usr/share/applications/ghostwriter.desktop \
         /usr/local/share/applications/ghostwriter.desktop \
         ~/.local/share/applications/ghostwriter.desktop; do
    if [[ -f "$f" ]]; then
        GHOSTWRITER_DESKTOP="$f"
        break
    fi
done

if [[ -n "$GHOSTWRITER_DESKTOP" ]]; then
    DESKTOP_NAME=$(basename "$GHOSTWRITER_DESKTOP")
    xdg-mime default "$DESKTOP_NAME" text/markdown
    xdg-mime default "$DESKTOP_NAME" text/x-markdown
    echo "✅ Ghostwriter set as default for Markdown (.md) files."
else
    echo "⚠️  Could not locate ghostwriter.desktop. File association skipped."
fi

# --- SET DISPLAY RESOLUTION TO 1920x1080 (X11/Xfce) ---
if [[ -n "${DISPLAY:-}" ]] && command -v xrandr &> /dev/null && command -v cvt &> /dev/null; then
    TARGET_W=1920
    TARGET_H=1080
    TARGET_RES="${TARGET_W}x${TARGET_H}"
    echo "🖥️  Attempting to set resolution to $TARGET_RES..."

    OUTPUT=$(xrandr --query | awk '/ connected/ && !/disconnected/ {print $1; exit}')
    if [[ -z "$OUTPUT" ]]; then
        echo "⚠️  No active display output found. Skipping resolution change."
    else
        if xrandr | grep -q "^$TARGET_RES "; then
            echo "ℹ️  Mode $TARGET_RES already available. Applying it..."
            xrandr --output "$OUTPUT" --mode "$TARGET_RES" && \
                echo "✅ Resolution set to $TARGET_RES on $OUTPUT."
        else
            MODEL_LINE=$(cvt "$TARGET_W" "$TARGET_H" 60 2>/dev/null | grep "^Modeline")
            if [[ -z "$MODEL_LINE" ]]; then
                echo "⚠️  Failed to generate modeline for $TARGET_RES. Skipping."
            else
                eval "set -- $MODEL_LINE"
                shift
                MODE_NAME="$1"
                MODE_NAME="${MODE_NAME%\"}"
                MODE_NAME="${MODE_NAME#\"}"
                MODE_ARGS=("$@")

                if xrandr --newmode "$MODE_NAME" "${MODE_ARGS[@]}" 2>/dev/null; then
                    if xrandr --addmode "$OUTPUT" "$MODE_NAME" 2>/dev/null; then
                        xrandr --output "$OUTPUT" --mode "$MODE_NAME"
                        echo "✅ Successfully set resolution to $TARGET_RES on $OUTPUT."
                    else
                        echo "⚠️  Failed to add mode to output $OUTPUT."
                        xrandr --delmode "$OUTPUT" "$MODE_NAME" 2>/dev/null || true
                    fi
                else
                    echo "⚠️  Failed to create new mode. Your display may not support $TARGET_RES."
                fi
            fi
        fi
    fi
else
    echo "ℹ️  No X11 session or missing tools (xrandr/cvt). Skipping resolution setup."
fi

# ==============================
# SMB SHARE SETUP — MOVED TO END
# ==============================
echo
echo "🔗 Optional: Configure an SMB/CIFS network share"

read -p "Do you want to set up an SMB share? (y/N): " -r SMB_SETUP
if [[ ! "$SMB_SETUP" =~ ^[Yy]$ ]]; then
    echo "⏭️  Skipping SMB setup."
else
    NETWORK_BASE="$HOME/network"
    mkdir -p "$NETWORK_BASE"
    echo "📁 Created base network mount directory: $NETWORK_BASE"

    echo
    echo "🔍 Discovering SMB servers on your network using nmap..."

    LOCAL_IP=$(ip route get 8.8.8.8 2>/dev/null | awk '{print $7; exit}')
    if [[ -z "$LOCAL_IP" ]]; then
        echo "⚠️  Could not determine local IP. Falling back to manual entry."
        DISCOVERY_FAILED=1
    else
        SUBNET=$(echo "$LOCAL_IP" | cut -d. -f1-3)
        echo "📡 Scanning subnet: $SUBNET.0/24 for SMB (port 445)..."
    fi

    declare -a SHARES
    if [[ -z "$DISCOVERY_FAILED" ]]; then
        echo "⏳ Scanning for SMB hosts (this takes ~10 seconds)..."
        SMB_HOSTS=$(timeout 15 nmap -T4 -p445 --open -n -oG - "$SUBNET.0/24" 2>/dev/null | awk '/445\/open/ {print $2}')

        if [[ -n "$SMB_HOSTS" ]]; then
            echo "✅ Found SMB hosts. Querying shares..."
            while IFS= read -r host; do
                [[ -z "$host" ]] && continue

                OUTPUT=$(
                    timeout 8 sh -c "
                        smbclient -L \"\$1\" -N 2>/dev/null |
                        awk '
                        BEGIN { in_shares = 0 }
                        /^Sharename/ { in_shares = 1; next }
                        in_shares && /^[[:space:]]*[^[:space:]-]/ {
                            share = \$1
                            type = \$2
                            if (type == \"Disk\" && share !~ /^[A-Z]\\$/ && share != \"IPC\$\" && share != \"ADMIN\$\" && share != \"print\$\" && share != \"Printer\$\" && share != \"NETLOGON\" && share != \"SYSVOL\")
                                print \"$host|\" share
                        }
                        /^[[:space:]]*---/ { in_shares = 0 }
                        ' -
                    " _ "$host" 2>/dev/null
                )

                while IFS= read -r line; do
                    [[ -n "$line" ]] && SHARES+=("$line")
                done <<< "$OUTPUT"
            done <<< "$SMB_HOSTS"
        fi
    fi

    if [[ ${#SHARES[@]} -gt 0 ]]; then
        echo
        echo "✅ Available SMB shares:"
        echo "----------------------------------"
        for idx in "${!SHARES[@]}"; do
            IFS='|' read -r host share <<< "${SHARES[$idx]}"
            echo "  $((idx+1))) //$host/$share"
        done
        echo "  0) Enter server/share manually"
        echo "----------------------------------"

        while true; do
            read -p "Select a share (0–${#SHARES[@]}): " -r CHOICE
            if [[ "$CHOICE" =~ ^[0-9]+$ ]] && (( CHOICE >= 0 && CHOICE <= ${#SHARES[@]} )); then
                break
            fi
            echo "⚠️  Invalid input. Please enter a number."
        done

        if (( CHOICE == 0 )); then
            DISCOVERY_FAILED=1
        else
            IFS='|' read -r SMB_SERVER SMB_SHARE_NAME <<< "${SHARES[$((CHOICE-1))]}"
        fi
    else
        echo "ℹ️  No browsable SMB shares found."
        DISCOVERY_FAILED=1
    fi

    if [[ -n "$DISCOVERY_FAILED" ]]; then
        read -p "SMB server address (IP or hostname): " -r SMB_SERVER
        read -p "Share name (e.g., 'Documents'): " -r SMB_SHARE_NAME
    fi

    read -p "Username for SMB share: " -r SMB_USER
    read -s -p "Password for SMB share: " SMB_PASS
    echo

    MOUNT_POINT="$NETWORK_BASE/$SMB_SHARE_NAME"
    mkdir -p "$MOUNT_POINT"

    CRED_FILE="$HOME/.smb-credentials"
    cat > "$CRED_FILE" <<EOF
username=$SMB_USER
password=$SMB_PASS
EOF
    chmod 600 "$CRED_FILE"
    echo "🔒 Created secure credentials file at $CRED_FILE"

    echo "📂 Mounting SMB share //${SMB_SERVER}/${SMB_SHARE_NAME} to $MOUNT_POINT..."
    sudo mount -t cifs "//${SMB_SERVER}/${SMB_SHARE_NAME}" "$MOUNT_POINT" \
        -o "credentials=${CRED_FILE},uid=$(id -u),gid=$(id -g),file_mode=0644,dir_mode=0755,iocharset=utf8"

    echo "✅ SMB share mounted successfully."

    read -p "Add to /etc/fstab for automatic mounting at boot? (y/N): " -r ADD_FSTAB
    if [[ "$ADD_FSTAB" =~ ^[Yy]$ ]]; then
        FSTAB_ENTRY="//${SMB_SERVER}/${SMB_SHARE_NAME} ${MOUNT_POINT} cifs credentials=${CRED_FILE},uid=$(id -u),gid=$(id -g),file_mode=0644,dir_mode=0755,iocharset=utf8 0 0"
        echo "$FSTAB_ENTRY" | sudo tee -a /etc/fstab > /dev/null
        echo "💾 Added entry to /etc/fstab"
        echo "ℹ️  Note: Ensure $CRED_FILE remains accessible after reboot."
    fi
fi

# ==============================
# FINAL SYNCTHING PROMPT
# ==============================
SYNCTHING_URL="http://localhost:8384"
echo
echo "🌐 Syncthing is running and configured."
read -p "Would you like to open the Syncthing web UI now? (y/N): " -r OPEN_SYNCTHING
if [[ "$OPEN_SYNCTHING" =~ ^[Yy]$ ]]; then
    if command -v xdg-open &> /dev/null; then
        xdg-open "$SYNCTHING_URL"
        echo "✅ Opening Syncthing configuration page in your browser."
    else
        echo "ℹ️  Please open this URL in your browser: $SYNCTHING_URL"
    fi
else
    echo "⏭️  Skipping Syncthing web UI launch."
fi

# Final summary
echo
echo "✅ All done!"
echo "   - Folder created: $HOME/Maxwell"
echo "   - Obsidian: launch from your application menu"
echo "   - Syncthing: running (configured as user service)"
echo "   - Ghostwriter: set as default for .md files"
echo "   - Display resolution: 1920x1080 (if supported and in X11 session)"
if [[ "$SMB_SETUP" =~ ^[Yy]$ ]]; then
    echo "   - SMB share: mounted at $MOUNT_POINT"
    echo "   - Network base directory: $HOME/network"
fi
echo
echo "Have a great day! 🚀"