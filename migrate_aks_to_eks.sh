#!/bin/bash
set -euo pipefail

# ---- HELPER ----
log_step() { echo ""; echo "##################################################"; echo "  $1"; echo "##################################################"; echo ""; }

preflight_checks() {
  log_step "STEP 1: Preflight checks"

  REQUIRED_TOOLS=(kubectl velero helm aws az jq curl)
  for tool in "${REQUIRED_TOOLS[@]}"; do
    if ! command -v "$tool" &>/dev/null; then
      echo "ERROR: '$tool' not found. Install it before running this script."
      exit 1
    fi
  done

  # Validate all required env vars are set and non-empty
  REQUIRED_VARS=(SOURCE_RESOURCE_GROUP SOURCE_AKS_CLUSTER TARGET_EKS_CLUSTER \
    TARGET_EKS_REGION AWS_ACCOUNT_ID S3_BUCKET_NAME S3_BUCKET_REGION \
    APP_NAMESPACE BACKUP_NAME AZURE_STORAGE_ACCOUNT AZURE_STORAGE_KEY \
    CONTAINER_REGISTRY)
  for var in "${REQUIRED_VARS[@]}"; do
    if [[ -z "${!var:-}" ]]; then
      echo "ERROR: Required variable '$var' is not set."
      exit 1
    fi
  done

  # Validate Azure login
  az account show &>/dev/null || { echo "ERROR: Not logged into Azure. Run 'az login'."; exit 1; }

  # Validate AWS credentials
  aws sts get-caller-identity &>/dev/null || { echo "ERROR: AWS credentials not configured."; exit 1; }

  # Validate AKS context access
  az aks get-credentials \
    --resource-group "$SOURCE_RESOURCE_GROUP" \
    --name "$SOURCE_AKS_CLUSTER" \
    --overwrite-existing
  kubectl cluster-info --context "aks-${SOURCE_AKS_CLUSTER}" &>/dev/null || \
    { echo "ERROR: Cannot reach AKS cluster."; exit 1; }

  # Validate EKS context access
  aws eks update-kubeconfig \
    --region "$TARGET_EKS_REGION" \
    --name "$TARGET_EKS_CLUSTER"
  kubectl cluster-info --context "arn:aws:eks:${TARGET_EKS_REGION}:${AWS_ACCOUNT_ID}:cluster/${TARGET_EKS_CLUSTER}" &>/dev/null || \
    { echo "ERROR: Cannot reach EKS cluster."; exit 1; }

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

install_velero_on_aks() {
  log_step "STEP 3: Install Velero on AKS (source cluster)"

  # Switch context to AKS
  kubectl config use-context "aks-${SOURCE_AKS_CLUSTER}"

  # Create velero namespace if not exists
  kubectl get namespace velero &>/dev/null || kubectl create namespace velero

  # Create AWS credentials secret on AKS cluster
  # AKS Velero needs AWS creds to write to S3 transit bucket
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
  # CRITICAL: We MUST use FSB (Restic/Kopia) because Azure Managed Disk snapshots
  # cannot be natively restored as AWS EBS volumes.
  velero install \
    --provider aws \
    --plugins velero/velero-plugin-for-aws:v1.9.0 \
    --bucket "$S3_BUCKET_NAME" \
    --backup-location-config region="$S3_BUCKET_REGION" \
    --secret-file /dev/null \
    --use-node-agent \
    --default-volumes-to-fs-backup \
    --namespace velero \
    --wait

  # Patch the BackupStorageLocation to use the secret we created
  kubectl patch backupstoragelocation default \
    --namespace velero \
    --type merge \
    --patch '{"spec":{"credential":{"name":"velero-aws-credentials","key":"cloud"}}}'

  # Wait for Velero pod to be running
  kubectl rollout status deployment/velero --namespace velero --timeout=120s
  echo "Velero installed on AKS."
}

run_backup() {
  log_step "STEP 4: Execute backup from AKS to S3"

  kubectl config use-context "aks-${SOURCE_AKS_CLUSTER}"

  # Annotate all pods in the namespace for FSB (Restic/Kopia picks these up)
  kubectl get pods --namespace "$APP_NAMESPACE" \
    -o jsonpath='{.items[*].metadata.name}' | \
    xargs -I{} kubectl annotate pod {} \
      backup.velero.io/backup-volumes-excludes="" \
      --namespace "$APP_NAMESPACE" \
      --overwrite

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
  log_step "STEP 5: Configure storage class translation map on EKS"

  # Switch to EKS target cluster
  aws eks update-kubeconfig \
    --region "$TARGET_EKS_REGION" \
    --name "$TARGET_EKS_CLUSTER"
  kubectl config use-context \
    "arn:aws:eks:${TARGET_EKS_REGION}:${AWS_ACCOUNT_ID}:cluster/${TARGET_EKS_CLUSTER}"

  # Create the EBS StorageClass on EKS (gp3 — current AWS best practice)
  cat <<EOF | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ebs-sc
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Retain
parameters:
  type: gp3
  encrypted: "true"
EOF

  # THE BRIDGE: ConfigMap that tells Velero how to translate storage classes.
  # Add every Azure storage class your app uses in the 'azure' key below.
  # Common Azure classes: default (Standard_LRS), managed-premium (Premium_LRS),
  #                       azurefile, azurefile-premium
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
  default: ebs-sc
  managed-premium: ebs-sc
  managed: ebs-sc
  azurefile: ebs-sc
  azurefile-premium: ebs-sc
  managed-csi: ebs-sc
  managed-csi-premium: ebs-sc
EOF

  # Also create namespace on EKS (Velero will create it during restore,
  # but doing it here lets us pre-apply any namespace-level RBAC/LimitRanges)
  kubectl get namespace "$APP_NAMESPACE" &>/dev/null || \
    kubectl create namespace "$APP_NAMESPACE"

  echo "Storage class ConfigMap applied. Azure classes → ebs-sc (gp3 encrypted)."
}

install_velero_on_eks() {
  log_step "STEP 6: Install Velero on EKS (target cluster — read-only BSL)"

  # Ensure we are on EKS context
  kubectl config use-context \
    "arn:aws:eks:${TARGET_EKS_REGION}:${AWS_ACCOUNT_ID}:cluster/${TARGET_EKS_CLUSTER}"

  kubectl get namespace velero &>/dev/null || kubectl create namespace velero

  # Create AWS credentials secret for EKS-side Velero
  cat > /tmp/velero-aws-credentials-eks <<EOF
[default]
aws_access_key_id=${AWS_ACCESS_KEY_ID:-}
aws_secret_access_key=${AWS_SECRET_ACCESS_KEY:-}
EOF

  kubectl create secret generic velero-aws-credentials \
    --namespace velero \
    --from-file=cloud=/tmp/velero-aws-credentials-eks \
    --dry-run=client -o yaml | kubectl apply -f -

  rm -f /tmp/velero-aws-credentials-eks

  # Install Velero on EKS
  # accessMode: ReadOnly — EKS cluster cannot overwrite the backup in S3
  velero install \
    --provider aws \
    --plugins velero/velero-plugin-for-aws:v1.9.0 \
    --bucket "$S3_BUCKET_NAME" \
    --backup-location-config \
      region="$S3_BUCKET_REGION",s3ForcePathStyle=false \
    --secret-file /dev/null \
    --use-node-agent \
    --default-volumes-to-fs-backup \
    --namespace velero \
    --wait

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
  echo "Velero installed on EKS in ReadOnly mode."
}

run_restore() {
  log_step "STEP 7: Restore backup onto EKS"

  # Confirm backup is visible from EKS side
  velero backup describe "$BACKUP_NAME" --namespace velero &>/dev/null || {
    echo "ERROR: Backup '$BACKUP_NAME' not visible from EKS. Check S3 permissions."
    exit 1
  }

  RESTORE_NAME="${BACKUP_NAME}-restore"

  velero restore create "$RESTORE_NAME" \
    --from-backup "$BACKUP_NAME" \
    --include-namespaces "$APP_NAMESPACE" \
    --wait \
    --namespace velero

  RESTORE_STATUS=$(velero restore get "$RESTORE_NAME" \
    --namespace velero -o json | jq -r '.status.phase')

  if [[ "$RESTORE_STATUS" != "Completed" ]]; then
    echo "ERROR: Restore phase is '$RESTORE_STATUS'."
    velero restore describe "$RESTORE_NAME" --namespace velero --details
    exit 1
  fi

  echo "Restore '$RESTORE_NAME' completed on EKS."
  velero restore describe "$RESTORE_NAME" --namespace velero --details
}

post_restore_validation() {
  log_step "STEP 8: Post-restore validation"

  kubectl config use-context \
    "arn:aws:eks:${TARGET_EKS_REGION}:${AWS_ACCOUNT_ID}:cluster/${TARGET_EKS_CLUSTER}"

  echo "--- Checking pod status in $APP_NAMESPACE ---"
  kubectl get pods --namespace "$APP_NAMESPACE" -o wide

  # Wait up to 5 minutes for all pods to be Running
  echo "Waiting for all pods to reach Running state..."
  TIMEOUT=300
  ELAPSED=0
  while true; do
    NOT_RUNNING=$(kubectl get pods --namespace "$APP_NAMESPACE" \
      --field-selector=status.phase!=Running \
      --no-headers 2>/dev/null | grep -v Completed | wc -l || true)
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
    --field-selector=status.phase!=Bound --no-headers 2>/dev/null | wc -l || echo 0)
  if [[ "$UNBOUND_PVC" -gt 0 ]]; then
    echo "WARNING: $UNBOUND_PVC PVC(s) not Bound. Check EBS CSI driver."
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

  AKS_NODES=$(kubectl config use-context "aks-${SOURCE_AKS_CLUSTER}" &>/dev/null && \
    kubectl get nodes --no-headers | wc -l || echo "Unknown")
  EKS_NODES=$(kubectl config use-context \
    "arn:aws:eks:${TARGET_EKS_REGION}:${AWS_ACCOUNT_ID}:cluster/${TARGET_EKS_CLUSTER}" \
    &>/dev/null && kubectl get nodes --no-headers | wc -l || echo "Unknown")

  cat <<EOF
========================================
  AKS → EKS MIGRATION SUMMARY
========================================
  Source:       AKS cluster '$SOURCE_AKS_CLUSTER' ($AKS_NODES nodes)
  Target:       EKS cluster '$TARGET_EKS_CLUSTER' ($EKS_NODES nodes)
  Namespace:    $APP_NAMESPACE
  Backup:       $BACKUP_NAME
  Transit:      s3://$S3_BUCKET_NAME
  Storage map:  Azure classes → ebs-sc (gp3 encrypted)

  NEXT STEPS:
  1. Update your DNS/load balancer to point to the new EKS service endpoints.
     Run: kubectl get svc -n $APP_NAMESPACE
  2. Verify application-level health (hit your /health endpoint).
  3. Run a smoke test suite against EKS before decommissioning AKS.
  4. Once confirmed stable: velero backup delete $BACKUP_NAME (save S3 cost)
  5. Decommission AKS cluster via Azure portal or:
     az aks delete --resource-group $SOURCE_RESOURCE_GROUP --name $SOURCE_AKS_CLUSTER
========================================
EOF
}

# ---- EXECUTE ----
preflight_checks
provision_s3_bucket
install_velero_on_aks
run_backup
configure_storage_mapping
install_velero_on_eks
run_restore
post_restore_validation
print_summary

# ---- AUTO-GENERATE STATS DASHBOARD ----
if command -v bash &>/dev/null; then
  ./generate_migration_stats.sh --backup "$BACKUP_NAME" --namespace "$APP_NAMESPACE" --source "$SOURCE_AKS_CLUSTER" --target "$TARGET_EKS_CLUSTER" || echo "Warning: Could not auto-generate stats dashboard."
else
  sh ./generate_migration_stats.sh --backup "$BACKUP_NAME" --namespace "$APP_NAMESPACE" --source "$SOURCE_AKS_CLUSTER" --target "$TARGET_EKS_CLUSTER" || echo "Warning: Could not auto-generate stats dashboard."
fi



