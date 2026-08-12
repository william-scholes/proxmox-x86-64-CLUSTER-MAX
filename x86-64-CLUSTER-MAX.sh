#!/usr/bin/env bash
set -euo pipefail

# Default values
TARGET_MODEL="x86-64-CLUSTER-MAX"
CUSTOM_CPU_DIR="/etc/pve/virtual-guest"
CUSTOM_CPU_FILE="${CUSTOM_CPU_DIR}/cpu-models.conf"
BLOCKLIST=("acpi" "tm" "tm2" "pbe" "dtes64" "monitor" "ds-cpl" "smx" "est" "xtpr" "vnmi" "pdcm" "ht" "dts" "ds" "vme" "intel-pt")

# Help function
usage() {
    echo "Proxmox Max Cluster CPU Generator"
    echo ""
    echo "Usage: $0 [options]"
    echo ""
    echo "Options:"
    echo "  -n, --nodes <list>   Comma-separated list of specific nodes to query (e.g. node1,node2)"
    echo "  -m, --model <name>   Custom name for the generated CPU profile (e.g. x86-64-CUSTOM)"
    echo "                       (Mandatory if -n/--nodes is specified)"
    echo "  -h, --help           Show this help message"
    echo ""
    echo "If no options are specified, the script launches an interactive text menu to select nodes"
    echo "and CPU model name. Use -n/--nodes and -m/--model for non-interactive operation."
    exit 0
}

# Helper function to trim whitespace safely without xargs
trim() {
    local var="$*"
    var="${var#"${var%%[![:space:]]*}"}"
    var="${var%"${var##*[![:space:]]}"}"
    printf '%s' "$var"
}

# 1. Early Dependency Check
DEPENDENCIES=("jq" "pvesh" "awk" "ssh" "qemu-system-x86_64")
for cmd in "${DEPENDENCIES[@]}"; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "❌ CRITICAL: Required command '$cmd' is not installed."
        exit 1
    fi
done

# Option parsing
NODES_INPUT=""
MODEL_INPUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            ;;
        -n|--nodes)
            if [ -z "${2+x}" ] || [[ "$2" =~ ^- ]] || [ -z "$2" ]; then
                echo "❌ ERROR: --nodes requires a non-empty argument."
                exit 1
            fi
            NODES_INPUT="$2"
            shift 2
            ;;
        -m|--model)
            if [ -z "${2+x}" ] || [[ "$2" =~ ^- ]] || [ -z "$2" ]; then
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

# Fetch cluster nodes once into a Bash array
mapfile -t ALL_CLUSTER_NODES < <(pvesh get /nodes --output-format json | jq -r '.[].node')

if [ ${#ALL_CLUSTER_NODES[@]} -eq 0 ]; then
    echo "❌ CRITICAL: Could not fetch cluster nodes or no nodes found."
    exit 1
fi

# Interactive GUI mode when no switches are provided
if [ -z "$NODES_INPUT" ] && [ -z "$MODEL_INPUT" ]; then
    echo "=== Interactive Mode ==="
    echo ""
    echo "Cluster nodes found:"
    for i in "${!ALL_CLUSTER_NODES[@]}"; do
        echo "  $((i+1))) ${ALL_CLUSTER_NODES[i]}"
    done
    echo ""

    read -rp "Enter nodes to use [comma-separated names or numbers, blank for ALL]: " nodes_input_interactive
    nodes_input_interactive=$(trim "$nodes_input_interactive")

    if [ -z "$nodes_input_interactive" ]; then
        NODES_INPUT=""
        DEFAULT_MODEL="x86-64-CLUSTER-MAX"
    else
        resolved_nodes=()
        IFS=',' read -ra parts <<< "$nodes_input_interactive"
        for part in "${parts[@]}"; do
            part=$(trim "$part")
            [ -z "$part" ] && continue
            if [[ "$part" =~ ^[0-9]+$ ]]; then
                idx=$((part-1))
                if [ "$idx" -ge 0 ] && [ "$idx" -lt "${#ALL_CLUSTER_NODES[@]}" ]; then
                    resolved_nodes+=("${ALL_CLUSTER_NODES[idx]}")
                else
                    echo "❌ ERROR: Node index '$part' is out of range (1-${#ALL_CLUSTER_NODES[@]})."
                    exit 1
                fi
            else
                resolved_nodes+=("$part")
            fi
        done
        NODES_INPUT=$(IFS=,; echo "${resolved_nodes[*]}")
        DEFAULT_MODEL=""
    fi

    if [ -n "$NODES_INPUT" ]; then
        read -rp "Enter custom CPU model name for selected nodes [required]: " model_input_interactive
        model_input_interactive=$(trim "$model_input_interactive")
        if [ -z "$model_input_interactive" ]; then
            echo "❌ ERROR: Model name is mandatory when specific nodes are selected."
            exit 1
        fi
        MODEL_INPUT="$model_input_interactive"
    else
        read -rp "Enter CPU model name [default: x86-64-CLUSTER-MAX]: " model_input_interactive
        model_input_interactive=$(trim "$model_input_interactive")
        if [ -z "$model_input_interactive" ]; then
            MODEL_INPUT="$DEFAULT_MODEL"
        else
            MODEL_INPUT="$model_input_interactive"
        fi
    fi
    echo ""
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

echo "=== Fetching QEMU Recognized Flags ==="
declare -A QEMU_ALLOWED_FLAGS

QEMU_RAW=$(qemu-system-x86_64 -cpu help | sed -n '/Recognized CPUID flags:/,/^$/p' | tail -n +2 | tr -s '[:space:]' '\n' | sed '/^$/d')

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
declare -A VALID_NODES
for node in "${ALL_CLUSTER_NODES[@]}"; do
    VALID_NODES["$node"]=1
done

NODES_TO_CHECK=""
IS_EXPLICIT_SELECTION=false

if [ -n "$NODES_INPUT" ]; then
    IS_EXPLICIT_SELECTION=true
    IFS=',' read -ra ADDR <<< "$NODES_INPUT"
    for node in "${ADDR[@]}"; do
        node=$(trim "$node")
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
    NODES_TO_CHECK="${ALL_CLUSTER_NODES[*]}"
fi

NODES_TO_CHECK=$(trim "$NODES_TO_CHECK")

if [ -z "$NODES_TO_CHECK" ]; then
    echo "❌ CRITICAL: No nodes specified or resolved."
    exit 1
fi

CURRENT_HOSTNAME=$(hostname -s)
INITIAL_NODE=true
declare -A COMMON_FLAGS

for NODE in $NODES_TO_CHECK; do
    echo -n "Checking node: $NODE... "
    
    # Check if querying self or remote host
    if [ "$NODE" == "$CURRENT_HOSTNAME" ] || [ "$NODE" == "localhost" ]; then
        RAW_FLAGS=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || true)
    else
        RAW_FLAGS=$(ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=no "$NODE" "grep -m1 '^flags' /proc/cpuinfo" 2>/dev/null || true)
    fi

    NODE_FLAGS=$(echo "$RAW_FLAGS" | \
                 sed 's/.*: //' | \
                 sed 's/sse4_1/sse4.1/g; s/sse4_2/sse4.2/g; s/tsc_deadline_timer/tsc-deadline/g' | \
                 tr '_' '-' )
                 
    if [ -z "$NODE_FLAGS" ]; then
        if [ "$IS_EXPLICIT_SELECTION" = true ]; then
            echo "❌ FAILED!"
            echo "❌ CRITICAL: Could not fetch CPU flags from explicitly requested node '$NODE'."
            exit 1
        else
            echo "WARNING: Could not fetch CPU flags. Skipping node."
            continue
        fi
    fi

    FLAG_COUNT=$(echo "$NODE_FLAGS" | wc -w)
    echo "Found $FLAG_COUNT raw flags."

    if [ "$INITIAL_NODE" = true ]; then
        for FLAG in $NODE_FLAGS; do
            COMMON_FLAGS["$FLAG"]=1
        done
        INITIAL_NODE=false
    else
        unset CURRENT_NODE_FLAGS
        declare -A CURRENT_NODE_FLAGS
        for FLAG in $NODE_FLAGS; do
            CURRENT_NODE_FLAGS["$FLAG"]=1
        done
        
        for FLAG in "${!COMMON_FLAGS[@]}"; do
            if [ -z "${CURRENT_NODE_FLAGS[$FLAG]+x}" ]; then
                unset COMMON_FLAGS["$FLAG"]
            fi
        done
    fi
done

echo ""
echo "=== Building Absolute Maximum QEMU Profile ==="
CONFIG_FLAGS=""
ADDED_COUNT=0

mapfile -t MAPFILE_SORTED < <(for key in "${!COMMON_FLAGS[@]}"; do echo "$key"; done | sort)

for FLAG in "${MAPFILE_SORTED[@]}"; do
    # 1. Check if QEMU supports it
    if [ -n "${QEMU_ALLOWED_FLAGS[$FLAG]+x}" ]; then
        
        # 2. Check if it is on the KVM blocklist
        IS_BLOCKED=false
        for BLOCKED in "${BLOCKLIST[@]}"; do
            if [ "$FLAG" == "$BLOCKED" ]; then
                IS_BLOCKED=true
                break
            fi
        done
        
        # 3. Add to config if it passes both checks
        if [ "$IS_BLOCKED" = false ]; then
            CONFIG_FLAGS="${CONFIG_FLAGS}+${FLAG};"
            ADDED_COUNT=$((ADDED_COUNT + 1))
        fi
    fi
done

if [ -z "$CONFIG_FLAGS" ]; then
    echo "❌ CRITICAL: No matching QEMU-compatible flags found. Aborting."
    exit 1
fi

CONFIG_FLAGS=${CONFIG_FLAGS%;}

echo "✓ Intersected down to ${#COMMON_FLAGS[@]} shared raw flags."
echo "✓ Filtered against QEMU capabilities and KVM hardware blocklist."
echo "✓ Added $ADDED_COUNT safe CPU flags to the new profile."
echo ""

echo "=== Writing Custom Cluster Profile ==="
mkdir -p "$CUSTOM_CPU_DIR"
touch "$CUSTOM_CPU_FILE"

# Create a safe backup before writing any changes
cp "$CUSTOM_CPU_FILE" "${CUSTOM_CPU_FILE}.bak"
echo "✓ Pre-modification backup created at: ${CUSTOM_CPU_FILE}.bak"

if grep -q "^cpu-model:[[:space:]]*${TARGET_MODEL}[[:space:]]*$" "$CUSTOM_CPU_FILE"; then
    echo "Profile ${TARGET_MODEL} already exists in config. Updating entry..."
    
    TMP_FILE=$(mktemp)
    awk -v target="cpu-model: ${TARGET_MODEL}" '
        $0 == target { skip=1; next }
        skip {
            if (/^[ \t]/ || /^$/) next
            skip=0
        }
        { print }
    ' "$CUSTOM_CPU_FILE" > "$TMP_FILE"
    
    awk 'NF > 0 {blank=0} NF == 0 {blank++} blank < 2' "$TMP_FILE" > "$CUSTOM_CPU_FILE"
    rm "$TMP_FILE"
fi

echo "✓ Appending configuration to: ${CUSTOM_CPU_FILE}"
printf "\ncpu-model: %s\n\thv-vendor-id QEMU\n\treported-model qemu64\n\tflags %s\n" "$TARGET_MODEL" "$CONFIG_FLAGS" >> "$CUSTOM_CPU_FILE"

echo "✓ Successfully created custom profile: ${TARGET_MODEL}"
echo "This model will sync cluster-wide immediately via pmxcfs."
