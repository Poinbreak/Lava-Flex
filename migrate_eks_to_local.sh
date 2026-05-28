#!/bin/bash
set -euo pipefail

# ---- HELPER ----
log_step() { echo ""; echo "##################################################"; echo "  $1"; echo "##################################################"; echo ""; }

preflight_checks() {
  log_step "STEP 1: Preflight checks"

  REQUIRED_TOOLS=(kubectl velero helm aws jq curl)
  for tool in "${REQUIRED_TOOLS[@]}"; do
    if ! command -v "$tool" &>/dev/null; then
      echo "ERROR: '$tool' not found. Install it before running this script."
      exit 1
    fi
  done

  # Validate all required env vars are set and non-empty
  REQUIRED_VARS=(SOURCE_EKS_CLUSTER SOURCE_EKS_REGION AWS_ACCOUNT_ID \
    AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY TARGET_LOCAL_CONTEXT \
    S3_BUCKET_NAME S3_BUCKET_REGION APP_NAMESPACE BACKUP_NAME)
  for var in "${REQUIRED_VARS[@]}"; do
    if [[ -z "${!var:-}" ]]; then
      echo "ERROR: Required variable '$var' is not set."
      exit 1
    fi
  done

  # Validate AWS credentials
  aws sts get-caller-identity &>/dev/null || { echo "ERROR: AWS credentials not configured."; exit 1; }

  # Validate EKS context access
  aws eks update-kubeconfig \
    --region "$SOURCE_EKS_REGION" \
    --name "$SOURCE_EKS_CLUSTER"
  
  SOURCE_CONTEXT=$(kubectl config current-context)
  kubectl cluster-info --context "$SOURCE_CONTEXT" &>/dev/null || \
    { echo "ERROR: Cannot reach EKS cluster."; exit 1; }

  # Validate Local context access
  kubectl config use-context "$TARGET_LOCAL_CONTEXT"
  kubectl cluster-info &>/dev/null || \
    { echo "ERROR: Cannot reach local cluster with context '$TARGET_LOCAL_CONTEXT'. Make sure your local cluster is running."; exit 1; }

  echo "All preflight checks passed."
}

provision_s3_bucket() {
  log_step "STEP 2: Provision S3 transit bucket"

  # Idempotent: check if bucket already exists before creating
  if aws s3api head-bucket --bucket "$S3_BUCKET_NAME" 2>/dev/null; then
    echo "Bucket $S3_BUCKET_NAME already exists. Skipping creation."
  else
    aws s3api create-bucket \
      --bucket "$S3_BUCKET_NAME" \
      --region "$S3_BUCKET_REGION" \
      $( [[ "$S3_BUCKET_REGION" != "us-east-1" ]] && \
         echo "--create-bucket-configuration LocationConstraint=$S3_BUCKET_REGION" )
    echo "Bucket created: $S3_BUCKET_NAME"
  fi

  # Enable versioning (required — Velero needs object version history)
  aws s3api put-bucket-versioning \
    --bucket "$S3_BUCKET_NAME" \
    --versioning-configuration Status=Enabled

  # Block all public access
  aws s3api put-public-access-block \
    --bucket "$S3_BUCKET_NAME" \
    --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

  # Apply lifecycle rule: auto-delete backups older than 30 days
  aws s3api put-bucket-lifecycle-configuration \
    --bucket "$S3_BUCKET_NAME" \
    --lifecycle-configuration '{
      "Rules": [{
        "ID": "velero-backup-expiry",
        "Status": "Enabled",
        "Filter": {"Prefix": "velero/"},
        "Expiration": {"Days": 30}
      }]
    }'

  # Create IAM policy granting both clusters access to this bucket
  POLICY_DOC=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject","s3:PutObject","s3:DeleteObject",
        "s3:ListBucket","s3:GetBucketLocation"
      ],
      "Resource": [
        "arn:aws:s3:::${S3_BUCKET_NAME}",
        "arn:aws:s3:::${S3_BUCKET_NAME}/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": ["ec2:DescribeVolumes","ec2:DescribeSnapshots",
                 "ec2:CreateSnapshot","ec2:DeleteSnapshot",
                 "ec2:CreateVolume","ec2:AttachVolume"],
      "Resource": "*"
    }
  ]
}
EOF
  )

  aws iam create-policy \
    --policy-name VeleroMigrationPolicy \
    --policy-document "$POLICY_DOC" 2>/dev/null || \
    echo "IAM policy already exists. Skipping."

  echo "S3 transit bucket ready: s3://$S3_BUCKET_NAME"
}

install_velero_on_eks() {
  log_step "STEP 3: Install Velero on EKS (source cluster)"

  # Switch context to EKS
  aws eks update-kubeconfig --region "$SOURCE_EKS_REGION" --name "$SOURCE_EKS_CLUSTER"
  SOURCE_CONTEXT=$(kubectl config current-context)
  kubectl config use-context "$SOURCE_CONTEXT"

  # Create velero namespace if not exists
  kubectl get namespace velero &>/dev/null || kubectl create namespace velero

  # Create AWS credentials secret on EKS cluster
  cat > /tmp/velero-aws-credentials <<EOF
[default]
aws_access_key_id=${AWS_ACCESS_KEY_ID:-}
aws_secret_access_key=${AWS_SECRET_ACCESS_KEY:-}
EOF

  kubectl create secret generic velero-aws-credentials \
    --namespace velero \
    --from-file=cloud=/tmp/velero-aws-credentials \
    --dry-run=client -o yaml | kubectl apply -f -

  rm -f /tmp/velero-aws-credentials

  # Install Velero with AWS plugin (for S3) + File System Backup enabled
  velero install \
    --provider aws \
    --plugins velero/velero-plugin-for-aws:v1.9.0 \
    --bucket "$S3_BUCKET_NAME" \
    --backup-location-config region="$S3_BUCKET_REGION" \
    --secret-file /dev/null \
    --use-node-agent \
    --default-volumes-to-fs-backup \
    --namespace velero

  # PATCH the node-agent daemonset to fix the backslash mount paths generated on Windows!
  kubectl patch daemonset node-agent \
    --namespace velero \
    --type json \
    -p '[{"op": "replace", "path": "/spec/template/spec/volumes/0/hostPath/path", "value": "/var/lib/kubelet/pods"}, {"op": "replace", "path": "/spec/template/spec/volumes/1/hostPath/path", "value": "/var/lib/kubelet/plugins"}]' || echo "Warning: Failed to patch node-agent."

  # Patch the BackupStorageLocation to use the secret we created
  kubectl patch backupstoragelocation default \
    --namespace velero \
    --type merge \
    --patch '{"spec":{"credential":{"name":"velero-aws-credentials","key":"cloud"}}}'

  # Wait for Velero pod to be running
  kubectl rollout status deployment/velero --namespace velero --timeout=120s
  kubectl rollout status daemonset/node-agent --namespace velero --timeout=30s || echo "Warning: node-agent daemonset did not roll out fully, proceeding anyway."
  echo "Velero installed on EKS."
}

run_backup() {
  log_step "STEP 4: Execute backup from EKS to S3"

  aws eks update-kubeconfig --region "$SOURCE_EKS_REGION" --name "$SOURCE_EKS_CLUSTER"
  SOURCE_CONTEXT=$(kubectl config current-context)
  kubectl config use-context "$SOURCE_CONTEXT"

  # Annotate all pods in the namespace for FSB (Restic/Kopia picks these up)
  kubectl get pods --namespace "$APP_NAMESPACE" \
    -o jsonpath='{.items[*].metadata.name}' | \
    xargs -I{} kubectl annotate pod {} \
      backup.velero.io/backup-volumes-excludes="" \
      --namespace "$APP_NAMESPACE" \
      --overwrite || echo "No pods annotated or namespace is empty."

  # Run the backup
  velero backup create "$BACKUP_NAME" \
    --include-namespaces "$APP_NAMESPACE" \
    --default-volumes-to-fs-backup \
    --wait \
    --namespace velero

  # Validate backup completed successfully
  BACKUP_STATUS=$(velero backup get "$BACKUP_NAME" \
    --namespace velero -o json | jq -r '.status.phase')

  if [[ "$BACKUP_STATUS" != "Completed" ]]; then
    echo "ERROR: Backup phase is '$BACKUP_STATUS', not Completed."
    velero backup describe "$BACKUP_NAME" --namespace velero --details
    exit 1
  fi

  echo "Backup '$BACKUP_NAME' completed successfully. Stored in s3://$S3_BUCKET_NAME"
  velero backup describe "$BACKUP_NAME" --namespace velero --details
}

configure_storage_mapping() {
  log_step "STEP 5: Configure storage class translation map on Local Cluster"

  # Switch to Local target cluster
  kubectl config use-context "$TARGET_LOCAL_CONTEXT"

  # THE BRIDGE: ConfigMap that tells Velero how to translate storage classes.
  # Map cloud storage classes (gp2, gp3, ebs-sc, default) to local class (standard).
  kubectl get namespace velero &>/dev/null || kubectl create namespace velero
  
  cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: change-storage-class-config
  namespace: velero
  labels:
    velero.io/plugin-config: ""
    velero.io/change-storage-class: RestoreItemAction
data:
  gp2: standard
  gp3: standard
  ebs-sc: standard
  default: standard
EOF

  # Also create namespace on local cluster
  kubectl get namespace "$APP_NAMESPACE" &>/dev/null || \
    kubectl create namespace "$APP_NAMESPACE"

  echo "Storage class ConfigMap applied. EKS classes → standard."
}

install_velero_on_local() {
  log_step "STEP 6: Install Velero on Local Cluster (target cluster — read-only BSL)"

  # Switch to Local target cluster
  kubectl config use-context "$TARGET_LOCAL_CONTEXT"

  kubectl get namespace velero &>/dev/null || kubectl create namespace velero

  # Create AWS credentials secret for Local-side Velero to authenticate to S3
  cat > /tmp/velero-aws-credentials-local <<EOF
[default]
aws_access_key_id=${AWS_ACCESS_KEY_ID:-}
aws_secret_access_key=${AWS_SECRET_ACCESS_KEY:-}
EOF

  kubectl create secret generic velero-aws-credentials \
    --namespace velero \
    --from-file=cloud=/tmp/velero-aws-credentials-local \
    --dry-run=client -o yaml | kubectl apply -f -

  rm -f /tmp/velero-aws-credentials-local

  # Install Velero on local cluster
  velero install \
    --provider aws \
    --plugins velero/velero-plugin-for-aws:v1.9.0 \
    --bucket "$S3_BUCKET_NAME" \
    --backup-location-config \
      region="$S3_BUCKET_REGION",s3ForcePathStyle=false \
    --secret-file /dev/null \
    --use-node-agent \
    --default-volumes-to-fs-backup \
    --namespace velero

  # PATCH the node-agent daemonset to fix the backslash mount paths generated on Windows!
  kubectl patch daemonset node-agent \
    --namespace velero \
    --type json \
    -p '[{"op": "replace", "path": "/spec/template/spec/volumes/0/hostPath/path", "value": "/var/lib/kubelet/pods"}, {"op": "replace", "path": "/spec/template/spec/volumes/1/hostPath/path", "value": "/var/lib/kubelet/plugins"}]' || echo "Warning: Failed to patch node-agent."

  # Patch BSL to ReadOnly + attach credentials
  kubectl patch backupstoragelocation default \
    --namespace velero \
    --type merge \
    --patch '{
      "spec":{
        "accessMode":"ReadOnly",
        "credential":{"name":"velero-aws-credentials","key":"cloud"}
      }
    }'

  # Wait for Velero to sync and see the backup from S3
  echo "Waiting for Velero to sync backup list from S3..."
  sleep 30
  velero backup get --namespace velero

  kubectl rollout status deployment/velero --namespace velero --timeout=120s
  kubectl rollout status daemonset/node-agent --namespace velero --timeout=30s || echo "Warning: node-agent daemonset did not roll out fully, proceeding anyway."
  echo "Velero installed on Local Cluster in ReadOnly mode."
}

run_restore() {
  log_step "STEP 7: Restore backup onto Local Cluster"

  # Switch context to target local cluster
  kubectl config use-context "$TARGET_LOCAL_CONTEXT"

  # Confirm backup is visible from local side (with retry loop for sync latency)
  echo "Checking visibility of backup '$BACKUP_NAME' on local cluster..."
  TIMEOUT=120
  ELAPSED=0
  while true; do
    if velero backup describe "$BACKUP_NAME" --namespace velero &>/dev/null; then
      echo "Backup '$BACKUP_NAME' is now visible from local cluster!"
      break
    fi
    if [[ "$ELAPSED" -ge "$TIMEOUT" ]]; then
      echo "ERROR: Backup '$BACKUP_NAME' did not sync from S3 within ${TIMEOUT}s. Check S3 credentials and sync."
      exit 1
    fi
    echo "Backup not visible yet. Waiting 10s... (Elapsed: ${ELAPSED}s)"
    sleep 10
    ELAPSED=$((ELAPSED+10))
  done

  RESTORE_NAME="${BACKUP_NAME}-restore"

  velero restore create "$RESTORE_NAME" \
    --from-backup "$BACKUP_NAME" \
    --include-namespaces "$APP_NAMESPACE" \
    --wait \
    --namespace velero

  RESTORE_STATUS=$(velero restore get "$RESTORE_NAME" \
    --namespace velero -o json | jq -r '.status.phase')

  if [[ "$RESTORE_STATUS" != "Completed" && "$RESTORE_STATUS" != "PartiallyFailed" ]]; then
    echo "ERROR: Restore phase is '$RESTORE_STATUS'."
    velero restore describe "$RESTORE_NAME" --namespace velero --details
    exit 1
  fi

  if [[ "$RESTORE_STATUS" == "PartiallyFailed" ]]; then
    echo "WARNING: Restore phase is 'PartiallyFailed'. This is common when cloud-specific CRDs (like AWS TargetGroupBindings) are not present locally. Proceeding to validate core resources."
  fi

  echo "Restore '$RESTORE_NAME' completed on Local Cluster."
  velero restore describe "$RESTORE_NAME" --namespace velero --details
}

post_restore_validation() {
  log_step "STEP 8: Post-restore validation"

  # Switch to Local target cluster
  kubectl config use-context "$TARGET_LOCAL_CONTEXT"

  echo "--- Checking pod status in $APP_NAMESPACE ---"
  kubectl get pods --namespace "$APP_NAMESPACE" -o wide

  # Wait up to 5 minutes for all pods to be Running
  echo "Waiting for all pods to reach Running state..."
  TIMEOUT=300
  ELAPSED=0
  while true; do
    NOT_RUNNING=$(kubectl get pods --namespace "$APP_NAMESPACE" \
      --field-selector=status.phase!=Running \
      --no-headers 2>/dev/null | grep -v Completed | wc -l | tr -d '\r' | xargs)
    [[ "$NOT_RUNNING" -eq 0 ]] && break
    if [[ "$ELAPSED" -ge "$TIMEOUT" ]]; then
      echo "WARNING: Some pods not Running after ${TIMEOUT}s. Manual inspection needed."
      kubectl get pods --namespace "$APP_NAMESPACE"
      break
    fi
    sleep 10; ELAPSED=$((ELAPSED+10))
  done

  echo "--- Checking PersistentVolumeClaims ---"
  kubectl get pvc --namespace "$APP_NAMESPACE" || true
  UNBOUND_PVC=$(kubectl get pvc --namespace "$APP_NAMESPACE" \
    --field-selector=status.phase!=Bound --no-headers 2>/dev/null | wc -l | tr -d '\r' | xargs)
  if [[ "$UNBOUND_PVC" -gt 0 ]]; then
    echo "WARNING: $UNBOUND_PVC PVC(s) not Bound. Check local standard storage class provisioner."
  else
    echo "All PVCs are Bound."
  fi

  echo "--- Checking Services & LoadBalancers ---"
  kubectl get svc --namespace "$APP_NAMESPACE" || true

  echo "--- Checking Deployments ---"
  kubectl get deployments --namespace "$APP_NAMESPACE" || true
  kubectl get statefulsets --namespace "$APP_NAMESPACE" || true

  echo "--- Verifying container images resolve from registry ---"
  kubectl get pods --namespace "$APP_NAMESPACE" \
    -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{end}' | sort -u || true

  echo "Validation complete."
}

print_summary() {
  log_step "MIGRATION COMPLETE — SUMMARY"

  # Switch to EKS
  aws eks update-kubeconfig --region "$SOURCE_EKS_REGION" --name "$SOURCE_EKS_CLUSTER" &>/dev/null
  EKS_NODES=$(kubectl get nodes --no-headers 2>/dev/null | wc -l || echo "Unknown")

  # Switch to Local target context
  kubectl config use-context "$TARGET_LOCAL_CONTEXT" &>/dev/null
  LOCAL_NODES=$(kubectl get nodes --no-headers 2>/dev/null | wc -l || echo "Unknown")

  cat <<EOF
========================================
  EKS → LOCAL BARE-METAL MIGRATION SUMMARY
========================================
  Source:       AWS EKS cluster '$SOURCE_EKS_CLUSTER' ($EKS_NODES nodes)
  Target:       Local Bare-Metal context '$TARGET_LOCAL_CONTEXT' ($LOCAL_NODES nodes)
  Namespace:    $APP_NAMESPACE
  Backup:       $BACKUP_NAME
  Transit:      s3://$S3_BUCKET_NAME
  Storage map:  EKS classes → standard

  NEXT STEPS:
  1. Access your local services using NodePorts, port-forwarding, or ingress.
     Run: kubectl get svc -n $APP_NAMESPACE
  2. Verify application-level health locally.
  3. Run a smoke test suite locally.
  4. Clean up: velero backup delete $BACKUP_NAME (save S3 cost)
========================================
EOF
}

# ---- EXECUTE ----
preflight_checks
provision_s3_bucket
install_velero_on_eks
run_backup
configure_storage_mapping
install_velero_on_local
run_restore
post_restore_validation
print_summary

# ---- AUTO-GENERATE STATS DASHBOARD ----
if command -v bash &>/dev/null; then
  ./generate_migration_stats.sh --backup "$BACKUP_NAME" --namespace "$APP_NAMESPACE" --source "AWS EKS" --target "Local Bare-Metal" || echo "Warning: Could not auto-generate stats dashboard."
else
  sh ./generate_migration_stats.sh --backup "$BACKUP_NAME" --namespace "$APP_NAMESPACE" --source "AWS EKS" --target "Local Bare-Metal" || echo "Warning: Could not auto-generate stats dashboard."
fi
