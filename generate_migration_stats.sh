#!/bin/bash
# generate_migration_stats.sh
# Extracts Velero migration metrics and target cluster resources, writing to stats.json.

set -euo pipefail

# Default Configuration (reads environment variables if set, else uses defaults)
BACKUP_NAME="${BACKUP_NAME:-aks-migration-backup-1}"
APP_NAMESPACE="${APP_NAMESPACE:-my-app-namespace}"
SOURCE_AKS_CLUSTER="${SOURCE_AKS_CLUSTER:-my-aks-cluster-name}"
TARGET_EKS_CLUSTER="${TARGET_EKS_CLUSTER:-my-eks-cluster-name}"
OUTPUT_DIR="migration-dashboard"
OUTPUT_FILE="${OUTPUT_DIR}/stats.json"
MOCK_MODE=false

# Print usage information
usage() {
  echo "Usage: $0 [options]"
  echo "Options:"
  echo "  -b, --backup <name>      Name of the Velero backup (default: $BACKUP_NAME)"
  echo "  -n, --namespace <ns>     Kubernetes namespace on target cluster (default: $APP_NAMESPACE)"
  echo "  -s, --source <name>      Source AKS cluster name (default: $SOURCE_AKS_CLUSTER)"
  echo "  -t, --target <name>      Target EKS cluster name (default: $TARGET_EKS_CLUSTER)"
  echo "  -m, --mock               Generate realistic mock statistics without querying clusters"
  echo "  -h, --help               Show this help message"
  exit 0
}

# Parse command line options
while [[ $# -gt 0 ]]; do
  case "$1" in
    -b|--backup)
      BACKUP_NAME="$2"
      shift 2
      ;;
    -n|--namespace)
      APP_NAMESPACE="$2"
      shift 2
      ;;
    -s|--source)
      SOURCE_AKS_CLUSTER="$2"
      shift 2
      ;;
    -t|--target)
      TARGET_EKS_CLUSTER="$2"
      shift 2
      ;;
    -m|--mock)
      MOCK_MODE=true
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "Unknown option: $1"
      usage
      ;;
  esac
done

# Ensure the output directory exists
mkdir -p "$OUTPUT_DIR"

# Generate mock data if requested
if [ "$MOCK_MODE" = true ]; then
  echo "Generating mock migration statistics..."
  
  # Current local time in ISO 8601 format
  CURRENT_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "2026-05-27T16:00:00Z")
  
  cat > "$OUTPUT_FILE" <<EOF
{
  "backup": {
    "name": "${BACKUP_NAME}",
    "status": "Completed",
    "startTimestamp": "2026-05-27T15:00:00Z",
    "completionTimestamp": "2026-05-27T15:04:30Z",
    "durationSeconds": 270,
    "totalItems": 154,
    "errors": 0,
    "warnings": 0
  },
  "restore": {
    "name": "${BACKUP_NAME}-restore",
    "status": "Completed",
    "startTimestamp": "2026-05-27T15:10:00Z",
    "completionTimestamp": "2026-05-27T15:13:45Z",
    "durationSeconds": 225,
    "totalItems": 150,
    "errors": 0,
    "warnings": 2
  },
  "overall": {
    "status": "Success",
    "totalDurationSeconds": 825,
    "namespace": "${APP_NAMESPACE}",
    "sourceCluster": "${SOURCE_AKS_CLUSTER}",
    "targetCluster": "${TARGET_EKS_CLUSTER}",
    "timestamp": "${CURRENT_TIME}"
  },
  "resources": {
    "pods": {
      "total": 6,
      "running": 6,
      "pending": 0,
      "failed": 0
    },
    "deployments": {
      "total": 3,
      "ready": 3
    },
    "pvcs": {
      "total": 2,
      "bound": 2,
      "totalStorageGi": 40
    },
    "services": {
      "total": 3,
      "loadBalancers": 1
    },
    "ingresses": {
      "total": 1
    }
  }
}
EOF

  echo "Mock statistics written to: ${OUTPUT_FILE}"
  exit 0
fi

# Pre-checks for tool availability
echo "Checking command-line tool dependencies..."
for tool in kubectl velero jq; do
  if ! command -v "$tool" &>/dev/null; then
    echo "ERROR: '$tool' is required but not installed."
    echo "To test the dashboard without these dependencies, run: $0 --mock"
    exit 1
  fi
done

echo "Connecting to target cluster and querying statistics..."

# Fetch Velero Backup JSON
echo "Retrieving Velero Backup details..."
if ! BACKUP_JSON=$(velero backup get "$BACKUP_NAME" -n velero -o json 2>/dev/null); then
  echo "ERROR: Could not retrieve Velero backup '$BACKUP_NAME'. Make sure you are in the correct cluster context."
  echo "You can simulate a run with: $0 --mock"
  exit 1
fi

# Fetch Velero Restore JSON
RESTORE_NAME="${BACKUP_NAME}-restore"
echo "Retrieving Velero Restore details..."
if ! RESTORE_JSON=$(velero restore get "$RESTORE_NAME" -n velero -o json 2>/dev/null); then
  echo "WARNING: Could not find Velero restore '$RESTORE_NAME'. Querying general restores for backup '$BACKUP_NAME'..."
  # Try to find a restore that matches the backup name
  RESTORE_JSON=$(velero restore get -n velero -o json | jq -c --arg backup "$BACKUP_NAME" '.items[] | select(.spec.backupName == \$backup)' | head -n 1 || echo "")
  if [ -z "$RESTORE_JSON" ]; then
    echo "ERROR: No restore found for backup '$BACKUP_NAME'."
    exit 1
  fi
fi

# Extract Backup details
b_status=$(echo "$BACKUP_JSON" | jq -r '.status.phase // "Unknown"')
b_start=$(echo "$BACKUP_JSON" | jq -r '.status.startTimestamp // empty')
b_end=$(echo "$BACKUP_JSON" | jq -r '.status.completionTimestamp // empty')
b_items=$(echo "$BACKUP_JSON" | jq -r '.status.progress.totalItems // 0')
b_errors=$(echo "$BACKUP_JSON" | jq -r '.status.errors // 0')
b_warnings=$(echo "$BACKUP_JSON" | jq -r '.status.warnings // 0')

# Extract Restore details
r_status=$(echo "$RESTORE_JSON" | jq -r '.status.phase // "Unknown"')
r_start=$(echo "$RESTORE_JSON" | jq -r '.status.startTimestamp // empty')
r_end=$(echo "$RESTORE_JSON" | jq -r '.status.completionTimestamp // empty')
r_items=$(echo "$RESTORE_JSON" | jq -r '.status.progress.totalItems // 0')
r_errors=$(echo "$RESTORE_JSON" | jq -r '.status.errors // 0')
r_warnings=$(echo "$RESTORE_JSON" | jq -r '.status.warnings // 0')

# Calculate durations using jq date parsing
b_duration=0
if [ -n "$b_start" ] && [ -n "$b_end" ]; then
  b_duration=$(jq -n --arg start "$b_start" --arg end "$b_end" '($end | fromdateiso8601) - ($start | fromdateiso8601)' 2>/dev/null || echo 0)
fi

r_duration=0
if [ -n "$r_start" ] && [ -n "$r_end" ]; then
  r_duration=$(jq -n --arg start "$r_start" --arg end "$r_end" '($end | fromdateiso8601) - ($start | fromdateiso8601)' 2>/dev/null || echo 0)
fi

overall_duration=0
if [ -n "$b_start" ] && [ -n "$r_end" ]; then
  overall_duration=$(jq -n --arg start "$b_start" --arg end "$r_end" '($end | fromdateiso8601) - ($start | fromdateiso8601)' 2>/dev/null || echo 0)
fi

overall_status="Success"
if [ "$b_status" != "Completed" ] || [ "$r_status" != "Completed" ]; then
  overall_status="Partial Failure"
  if [ "$b_status" = "Failed" ] || [ "$r_status" = "Failed" ]; then
    overall_status="Failed"
  fi
fi

# Fetch resource states on target cluster via kubectl
echo "Querying Kubernetes resources in namespace '$APP_NAMESPACE'..."

PODS_JSON=$(kubectl get pods -n "$APP_NAMESPACE" -o json 2>/dev/null || echo '{"items":[]}')
DEPS_JSON=$(kubectl get deployments -n "$APP_NAMESPACE" -o json 2>/dev/null || echo '{"items":[]}')
PVCS_JSON=$(kubectl get pvc -n "$APP_NAMESPACE" -o json 2>/dev/null || echo '{"items":[]}')
SVCS_JSON=$(kubectl get svc -n "$APP_NAMESPACE" -o json 2>/dev/null || echo '{"items":[]}')
INGS_JSON=$(kubectl get ingress -n "$APP_NAMESPACE" -o json 2>/dev/null || echo '{"items":[]}')

# Parse Pod counts
pods_total=$(echo "$PODS_JSON" | jq '.items | length')
pods_running=$(echo "$PODS_JSON" | jq '[.items[] | select(.status.phase == "Running")] | length')
pods_pending=$(echo "$PODS_JSON" | jq '[.items[] | select(.status.phase == "Pending")] | length')
pods_failed=$(echo "$PODS_JSON" | jq '[.items[] | select(.status.phase == "Failed" or .status.phase == "Unknown")] | length')

# Parse Deployment counts
deps_total=$(echo "$DEPS_JSON" | jq '.items | length')
deps_ready=$(echo "$DEPS_JSON" | jq '[.items[] | select(.status.readyReplicas == .status.replicas and .status.replicas > 0)] | length')

# Parse PVC counts
pvcs_total=$(echo "$PVCS_JSON" | jq '.items | length')
pvcs_bound=$(echo "$PVCS_JSON" | jq '[.items[] | select(.status.phase == "Bound")] | length')

# Calculate storage in Gi
storage_total=$(echo "$PVCS_JSON" | jq '[.items[].spec.resources.requests.storage | tostring | capture("(?<val>\\d+)(?<unit>[a-zA-Z]+)") | if .unit == "Gi" then .val | tonumber elif .unit == "Mi" then (.val | tonumber) / 1024 else 0 end] | add // 0')

# Parse Services
svcs_total=$(echo "$SVCS_JSON" | jq '.items | length')
svcs_lb=$(echo "$SVCS_JSON" | jq '[.items[] | select(.spec.type == "LoadBalancer")] | length')

# Parse Ingress
ings_total=$(echo "$INGS_JSON" | jq '.items | length')

CURRENT_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "2026-05-27T16:00:00Z")

# Write stats to JSON
cat > "$OUTPUT_FILE" <<EOF
{
  "backup": {
    "name": "${BACKUP_NAME}",
    "status": "${b_status}",
    "startTimestamp": "${b_start}",
    "completionTimestamp": "${b_end}",
    "durationSeconds": ${b_duration},
    "totalItems": ${b_items},
    "errors": ${b_errors},
    "warnings": ${b_warnings}
  },
  "restore": {
    "name": "${RESTORE_NAME}",
    "status": "${r_status}",
    "startTimestamp": "${r_start}",
    "completionTimestamp": "${r_end}",
    "durationSeconds": ${r_duration},
    "totalItems": ${r_items},
    "errors": ${r_errors},
    "warnings": ${r_warnings}
  },
  "overall": {
    "status": "${overall_status}",
    "totalDurationSeconds": ${overall_duration},
    "namespace": "${APP_NAMESPACE}",
    "sourceCluster": "${SOURCE_AKS_CLUSTER}",
    "targetCluster": "${TARGET_EKS_CLUSTER}",
    "timestamp": "${CURRENT_TIME}"
  },
  "resources": {
    "pods": {
      "total": ${pods_total},
      "running": ${pods_running},
      "pending": ${pods_pending},
      "failed": ${pods_failed}
    },
    "deployments": {
      "total": ${deps_total},
      "ready": ${deps_ready}
    },
    "pvcs": {
      "total": ${pvcs_total},
      "bound": ${pvcs_bound},
      "totalStorageGi": ${storage_total}
    },
    "services": {
      "total": ${svcs_total},
      "loadBalancers": ${svcs_lb}
    },
    "ingresses": {
      "total": ${ings_total}
    }
  }
}
EOF

echo "Statistics successfully written to: ${OUTPUT_FILE}"
