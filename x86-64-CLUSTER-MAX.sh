#!/usr/bin/env bash
set -euo pipefail

# Default values
TARGET_MODEL="x86-64-CLUSTER-MAX"
CUSTOM_CPU_DIR="/etc/pve/virtual-guest"
CUSTOM_CPU_FILE="${CUSTOM_CPU_DIR}/cpu-models.conf"
DRY_RUN=false
INCLUDE_HYPERVISOR=false

# KVM hardware blocklist (flags that cause virtualization issues or break live migration)
# - invtsc: QEMU explicitly disables VM live migration when invtsc is enabled
# - intel-pt: Hardware tracing feature unsupported across diverse KVM hosts
# - hypervisor: Blocked by default unless explicitly allowed via --hypervisor
declare -A BLOCKLIST=(
    ["acpi"]=1
    ["tm"]=1
    ["tm2"]=1
    ["pbe"]=1
    ["dtes64"]=1
    ["monitor"]=1
    ["ds-cpl"]=1
    ["smx"]=1
    ["est"]=1
    ["xtpr"]=1
    ["vnmi"]=1
    ["pdcm"]=1
    ["ht"]=1
    ["dts"]=1
    ["ds"]=1
    ["vme"]=1
    ["intel-pt"]=1
    ["invtsc"]=1
    ["hypervisor"]=1
)

# Help function
usage() {
    echo "Proxmox Max Cluster CPU Generator"
    echo ""
    echo "Usage: $0 [options]"
    echo ""
    echo "Options:"
    echo "  -n, --nodes <list>   Comma-separated list of specific nodes to query (e.g. node1,node2)"
    echo "                       (DNS resolution of node names is necessary)"
    echo "  -m, --model <name>   Custom name for the generated CPU profile (e.g. x86-64-CUSTOM)"
    echo "                       (Mandatory if -n/--nodes is specified)"
    echo "  -d, --dry-run        Dry-run mode: calculate and preview flags without modifying config"
    echo "  -H, --hypervisor     Allow the hypervisor CPU flag if present (blocked by default)"
    echo "  -h, --help           Show this help message"
    echo ""
    echo "If no options are specified, the script automatically queries all active cluster nodes"
    echo "and defaults the model name to 'x86-64-CLUSTER-MAX'."
    exit 0
}

# Option parsing
NODES_INPUT=""
MODEL_INPUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            ;;
        -d|--dry-run)
            DRY_RUN=true
            shift
            ;;
        -H|--hypervisor)
            INCLUDE_HYPERVISOR=true
            shift
            ;;
        -n|--nodes)
            if [ -z "${2+x}" ] || [[ "$2" =~ ^- ]]; then
                echo "❌ ERROR: --nodes requires a non-empty argument."
                exit 1
            fi
            NODES_INPUT="$2"
            shift 2
            ;;
        -m|--model)
            if [ -z "${2+x}" ] || [[ "$2" =~ ^- ]]; then
                echo "❌ ERROR: --model requires a non-empty argument."
                exit 1
            fi
            MODEL_INPUT="$2"
            shift 2
            ;;
        *)
            echo "❌ ERROR: Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
done

# If --hypervisor is requested, unblock it
if [ "$INCLUDE_HYPERVISOR" = true ]; then
    unset 'BLOCKLIST["hypervisor"]'
fi

# Validation: if -n is specified, then -m is mandatory
if [ -n "$NODES_INPUT" ] && [ -z "$MODEL_INPUT" ]; then
    echo "❌ ERROR: Custom CPU model name (-m/--model) is mandatory when specific nodes (-n/--nodes) are specified."
    exit 1
fi

# Set the target model name
if [ -n "$MODEL_INPUT" ]; then
    TARGET_MODEL="$MODEL_INPUT"
fi

# Validate the custom CPU model name against Proxmox's strict syntax rules
if [[ ! "$TARGET_MODEL" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo "❌ ERROR: Model name '$TARGET_MODEL' contains invalid characters."
    echo "   Proxmox strictly requires letters, numbers, dashes (-), and underscores (_)."
    echo "   Please remove spaces, plus signs (+), or special characters and try again."
    exit 1
fi

echo "=== Checking Dependencies ==="
DEPENDENCIES=("jq" "pvesh" "awk" "ssh" "qemu-system-x86_64" "comm" "sort")
for cmd in "${DEPENDENCIES[@]}"; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "❌ CRITICAL: Required command '$cmd' is not installed."
        exit 1
    fi
done
echo "✓ All dependencies met."
echo ""

echo "=== Fetching QEMU Recognized Flags ==="
declare -A QEMU_ALLOWED_FLAGS

QEMU_RAW=$(qemu-system-x86_64 -cpu help 2>&1 | sed -n '/Recognized CPUID flags:/,/^$/p' | tail -n +2 | tr -s '[:space:]' '\n' | sed '/^$/d')

if [ -z "$QEMU_RAW" ]; then
    echo "❌ CRITICAL: Could not parse QEMU recognized flags. Aborting."
    exit 1
fi

for flag in $QEMU_RAW; do
    QEMU_ALLOWED_FLAGS["$flag"]=1
done
echo "✓ Loaded ${#QEMU_ALLOWED_FLAGS[@]} QEMU-supported flags."
echo ""

echo "=== Querying Proxmox Cluster Nodes ==="
ALL_CLUSTER_NODES=$(pvesh get /nodes --output-format json | jq -r '.[].node')

if [ -z "$ALL_CLUSTER_NODES" ]; then
    echo "❌ CRITICAL: No cluster nodes found or pvesh failed."
    exit 1
fi

declare -A VALID_NODES
for node in $ALL_CLUSTER_NODES; do
    VALID_NODES["$node"]=1
done

NODES_TO_CHECK=""
IS_EXPLICIT_SELECTION=false

if [ -n "$NODES_INPUT" ]; then
    IS_EXPLICIT_SELECTION=true
    IFS=',' read -ra ADDR <<< "$NODES_INPUT"
    for node in "${ADDR[@]}"; do
        node=$(echo "$node" | tr -d '[:space:]')
        if [ -z "$node" ]; then
            continue
        fi
        if [ -z "${VALID_NODES[$node]+x}" ]; then
            echo "❌ CRITICAL: Node '$node' is not a member of this Proxmox cluster."
            exit 1
        fi
        NODES_TO_CHECK="$NODES_TO_CHECK $node"
    done
else
    NODES_TO_CHECK="$ALL_CLUSTER_NODES"
fi

NODES_TO_CHECK=$(echo "$NODES_TO_CHECK" | sed 's/^[ \t]*//;s/[ \t]*$//')

if [ -z "$NODES_TO_CHECK" ]; then
    echo "❌ CRITICAL: No nodes specified or resolved."
    exit 1
fi

LOCAL_HOSTNAME="$(hostname 2>/dev/null || echo "")"
LOCAL_SHORT_HOSTNAME="$(hostname -s 2>/dev/null || echo "")"

COMMON_FLAGS_STREAM=""
INITIAL_NODE=true
SUCCESSFUL_NODES_COUNT=0
SKIPPED_NODES=()

for NODE in $NODES_TO_CHECK; do
    echo -n "Checking node: $NODE... "
    
    RAW_FLAGS=""
    SSH_ERR=""

    # Check if querying the local node directly to bypass SSH loopback overhead
    if [[ -n "$LOCAL_HOSTNAME" && "$NODE" == "$LOCAL_HOSTNAME" ]] || \
       [[ -n "$LOCAL_SHORT_HOSTNAME" && "$NODE" == "$LOCAL_SHORT_HOSTNAME" ]] || \
       [[ "$NODE" == "localhost" ]]; then
        RAW_FLAGS=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || true)
    else
        # Remote node via SSH with BatchMode to avoid password prompt stalls
        SSH_OUT=$(mktemp)
        if ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no "$NODE" "grep -m1 '^flags' /proc/cpuinfo" > "$SSH_OUT" 2>&1; then
            RAW_FLAGS=$(cat "$SSH_OUT")
        else
            SSH_ERR=$(head -n 1 "$SSH_OUT")
        fi
        rm -f "$SSH_OUT"
    fi

    # 1. Grab flags after colon
    # 2. Specifically map kernel names to QEMU flag names
    # 3. Catch all other underscores and convert to QEMU dashes
    NODE_FLAGS=$(echo "$RAW_FLAGS" | \
                 sed 's/.*: //' | \
                 sed -e 's/sse4_1/sse4.1/g' \
                     -e 's/sse4_2/sse4.2/g' \
                     -e 's/tsc_deadline_timer/tsc-deadline/g' \
                     -e 's/cr8_legacy/cr8legacy/g' \
                     -e 's/avx512_vnni/avx512vnni/g' \
                     -e 's/avx512_vbmi2/avx512vbmi2/g' \
                     -e 's/avx512_bitalg/avx512bitalg/g' | \
                 tr '_' '-' )

    if [ -z "$NODE_FLAGS" ]; then
        if [ "$IS_EXPLICIT_SELECTION" = true ]; then
            echo "❌ FAILED!"
            if [ -n "$SSH_ERR" ]; then
                echo "   SSH Error: $SSH_ERR"
            fi
            echo "❌ CRITICAL: Could not fetch CPU flags from explicitly requested node '$NODE'."
            exit 1
        else
            echo "WARNING: Could not fetch CPU flags. Skipping node."
            if [ -n "$SSH_ERR" ]; then
                echo "   (Reason: $SSH_ERR)"
            fi
            SKIPPED_NODES+=("$NODE")
            continue
        fi
    fi

    FLAG_COUNT=$(echo "$NODE_FLAGS" | wc -w)
    echo "Found $FLAG_COUNT raw flags."

    # Convert node flags into sorted unique stream for deterministic intersection
    CURRENT_SORTED=$(echo "$NODE_FLAGS" | tr -s '[:space:]' '\n' | sed '/^$/d' | sort -u)

    if [ "$INITIAL_NODE" = true ]; then
        COMMON_FLAGS_STREAM="$CURRENT_SORTED"
        INITIAL_NODE=false
    else
        # Mathematical set intersection using POSIX comm -12
        COMMON_FLAGS_STREAM=$(comm -12 <(echo "$COMMON_FLAGS_STREAM") <(echo "$CURRENT_SORTED"))
    fi

    SUCCESSFUL_NODES_COUNT=$((SUCCESSFUL_NODES_COUNT + 1))
done

if [ ${#SKIPPED_NODES[@]} -gt 0 ]; then
    echo ""
    echo "⚠️  WARNING: The following node(s) were offline/unreachable and skipped:"
    for sn in "${SKIPPED_NODES[@]}"; do
        echo "   - $sn"
    done
    echo "   The generated profile may NOT be compatible with these nodes if they have older CPUs."
fi

echo ""
echo "=== Building Absolute Maximum QEMU Profile ==="

if [ "$SUCCESSFUL_NODES_COUNT" -eq 0 ] || [ -z "$COMMON_FLAGS_STREAM" ]; then
    echo "❌ CRITICAL: No common CPU flags found across nodes. Aborting."
    exit 1
fi

CONFIG_FLAGS=""
ADDED_COUNT=0
SHARED_RAW_COUNT=0

while IFS= read -r FLAG; do
    [ -z "$FLAG" ] && continue
    SHARED_RAW_COUNT=$((SHARED_RAW_COUNT + 1))

    # 1. Check if QEMU supports it (O(1) lookup)
    if [ -n "${QEMU_ALLOWED_FLAGS[$FLAG]+x}" ]; then
        # 2. Check if on KVM hardware blocklist (O(1) lookup)
        if [ -z "${BLOCKLIST[$FLAG]+x}" ]; then
            CONFIG_FLAGS="${CONFIG_FLAGS}+${FLAG};"
            ADDED_COUNT=$((ADDED_COUNT + 1))
        fi
    fi
done <<< "$COMMON_FLAGS_STREAM"

if [ -z "$CONFIG_FLAGS" ]; then
    echo "❌ CRITICAL: No matching QEMU-compatible flags found. Aborting."
    exit 1
fi

CONFIG_FLAGS=${CONFIG_FLAGS%;}

echo "✓ Intersected down to $SHARED_RAW_COUNT shared raw flags across $SUCCESSFUL_NODES_COUNT node(s)."
echo "✓ Filtered against QEMU capabilities and KVM hardware blocklist."
echo "✓ Added $ADDED_COUNT safe CPU flags to the new profile."
echo ""

# Handle Dry-Run Mode
if [ "$DRY_RUN" = true ]; then
    echo "=== Dry-Run Output Preview ==="
    echo "Target Model: ${TARGET_MODEL}"
    echo "Added Flags ($ADDED_COUNT):"
    echo "${CONFIG_FLAGS}"
    echo ""
    echo "Configuration to be written to ${CUSTOM_CPU_FILE}:"
    echo "----------------------------------------"
    echo "cpu-model: ${TARGET_MODEL}"
    echo -e "\thv-vendor-id QEMU"
    echo -e "\treported-model qemu64"
    echo -e "\tflags ${CONFIG_FLAGS}"
    echo "----------------------------------------"
    echo "✓ [Dry-Run] Completed. No configuration files were modified."
    exit 0
fi

echo "=== Writing Custom Cluster Profile ==="
mkdir -p "$CUSTOM_CPU_DIR"
touch "$CUSTOM_CPU_FILE"

# Create a safe backup before writing any changes
BACKUP_FILE="${CUSTOM_CPU_FILE}.bak"
cp "$CUSTOM_CPU_FILE" "$BACKUP_FILE" 2>/dev/null || true
echo "✓ Pre-modification backup created at: ${BACKUP_FILE}"

if grep -Eq "^[[:space:]]*cpu-model:[[:space:]]*${TARGET_MODEL}[[:space:]]*$" "$CUSTOM_CPU_FILE"; then
    echo "Profile ${TARGET_MODEL} already exists in config. Updating entry..."
    
    TMP_FILE=$(mktemp)
    awk -v target="^[[:space:]]*cpu-model:[[:space:]]*${TARGET_MODEL}[[:space:]]*$" '
        $0 ~ target { skip=1; next }
        skip && /^[ \t]/ { next }
        skip && /^[^ \t]/ { skip=0 }
        !skip { print }
    ' "$CUSTOM_CPU_FILE" > "$TMP_FILE"
    
    # Clean up excess empty lines to keep the file neat
    awk 'NF > 0 {blank=0} NF == 0 {blank++} blank < 2' "$TMP_FILE" > "$CUSTOM_CPU_FILE"
    rm -f "$TMP_FILE"
fi

echo "✓ Appending configuration to: ${CUSTOM_CPU_FILE}"
# Append the new profile with strict Proxmox GUI formatting
# \n ensures the mandatory blank line separation
# \t ensures exact tab indentation instead of spaces
{
    echo -e "\ncpu-model: ${TARGET_MODEL}"
    echo -e "\thv-vendor-id QEMU"
    echo -e "\treported-model qemu64"
    echo -e "\tflags ${CONFIG_FLAGS}"
} >> "$CUSTOM_CPU_FILE"

echo "✓ Successfully created custom profile: ${TARGET_MODEL}"
echo "This model will sync cluster-wide immediately via pmxcfs."
