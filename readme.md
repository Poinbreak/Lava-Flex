# Beginner's Guide: EKS to Local Bare-Metal Migration

Welcome to the world of hybrid cloud portability! This guide will take you step-by-step through running the `migrate_eks_to_local.sh` script and verifying your application successfully moved from AWS (EKS) to a local bare-metal Kubernetes cluster (using Kind or Minikube).

> [!NOTE]
> This script is designed to do the heavy lifting automatically, but you'll need to set up some foundational pieces first.

## Phase 1: Preparation (The Prerequisites)

Before running the script, you need to ensure your local computer has the right tools, is "logged in" to AWS, and has a local Kubernetes cluster active.

### 1. Install Required Tools
You will need a few command-line tools installed on your computer. If you are on Windows, using Windows Subsystem for Linux (WSL) or Git Bash is highly recommended.
- **`kubectl`**: The Kubernetes command-line tool.
- **`velero`**: The backup and restore tool we are using.
- **`helm`**: The package manager for Kubernetes.
- **`aws` (AWS CLI)**: The tool to talk to AWS.
- **`jq` and `curl`**: Helpful utility tools.

### 2. Prepare Target Local Cluster
You must have a local Kubernetes cluster running. 
- For **Minikube**, start it with:
  ```bash
  minikube start
  ```
- For **Kind**, create a cluster:
  ```bash
  kind create cluster --name local-target
  ```
Identify your cluster context name:
```bash
kubectl config get-contexts
```
(Usually `minikube` or `kind-kind` / `kind-local-target`).

### 3. Authenticate to AWS
You configure your AWS credentials so EKS and Velero can access the S3 transit bucket:
```bash
aws configure
```
It will ask you for your Access Key ID, Secret Access Key, and default region (e.g., `us-east-1`).

## Phase 2: Configuration (Setting Variables)

The script needs to know the specifics of your environment. You tell it these specifics using "Environment Variables." 

You need to copy the block below, fill in your specific details instead of the placeholders, and paste it into your terminal before running the script.

```bash
# ----- AWS EKS Source Details -----
export SOURCE_EKS_CLUSTER="my-eks-cluster-name"
export SOURCE_EKS_REGION="us-east-1"
export AWS_ACCOUNT_ID="123456789012" # Your 12-digit AWS ID
export AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE" # Must be set for Velero to use
export AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

# ----- Target Local Cluster Details -----
export TARGET_LOCAL_CONTEXT="kind-kind" # Your local context name (e.g., "minikube" or "kind-kind")

# ----- Migration Details -----
export S3_BUCKET_NAME="my-globally-unique-transit-bucket-name"
export S3_BUCKET_REGION="us-east-1"
export APP_NAMESPACE="my-app-namespace" # The Kubernetes namespace where your app lives
export BACKUP_NAME="eks-migration-backup-1"
```

> [!IMPORTANT]
> Make sure `S3_BUCKET_NAME` is completely unique across all of AWS, otherwise bucket creation will fail.

## Phase 3: Execution

Now that your tools are ready and variables are set, you can run the script.

1. **Make the script executable** (so your computer knows it's allowed to run it):
   ```bash
   chmod +x migrate_eks_to_local.sh
   ```

2. **Run the script**:
   ```bash
   ./migrate_eks_to_local.sh
   ```

### What to watch for while it runs:
The script will print out `STEP 1`, `STEP 2`, etc. 
- It will verify your tools and local cluster availability.
- It will create a secure S3 bucket in AWS (used as transit storage).
- It will install Velero on EKS and take a snapshot of your application.
- It will configure a StorageClass mapping on the local cluster (remapping EKS classes to local `standard` storage class).
- It will install Velero on the local cluster and restore that snapshot.
- If it encounters an error, the script will stop immediately. Read the error message carefully—it usually tells you exactly what is missing (like a wrong password or missing permission).

## Phase 4: Verification (Checking Results)

Once the script finishes, it will print a "MIGRATION COMPLETE" summary. Now it's time to verify everything works on your local machine!

### 1. Check if the Pods are Running
Pods are the actual containers running your code. Let's make sure they are healthy in your local cluster.
```bash
# Switch your terminal to look at the local cluster
kubectl config use-context $TARGET_LOCAL_CONTEXT

# Look at your pods
kubectl get pods -n $APP_NAMESPACE
```
**What to look for:** Under the `STATUS` column, everything should say `Running` or `Completed`.

### 2. Check the Storage (Persistent Volumes)
If your app uses databases or file storage, check if the data drives successfully attached.
```bash
kubectl get pvc -n $APP_NAMESPACE
```
**What to look for:** The `STATUS` column should say `Bound`. (They will be automatically remapped to the local `standard` storage class).

### 3. Access your local application
Local clusters (Kind/Minikube) do not have external cloud load balancers by default.
To access your app:
```bash
# Port-forward the service to your local port 8080
kubectl port-forward svc/<service-name> 8080:80 -n $APP_NAMESPACE
```
Now open [http://localhost:8080](http://localhost:8080) in your browser!
