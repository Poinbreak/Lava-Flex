# Beginner's Guide: AKS to EKS Migration

Welcome to the world of cloud migrations! This guide will take you step-by-step through running the `migrate_aks_to_eks.sh` script and verifying your application successfully moved from Azure to AWS.

> [!NOTE]
> This script is designed to do the heavy lifting automatically, but you'll need to set up some foundational pieces first.

## Phase 1: Preparation (The Prerequisites)

Before running the script, you need to ensure your local computer has the right tools and is "logged in" to both Azure and AWS.

### 1. Install Required Tools
You will need a few command-line tools installed on your computer. If you are on Windows, using Windows Subsystem for Linux (WSL) or Git Bash is highly recommended.
- **`kubectl`**: The Kubernetes command-line tool.
- **`velero`**: The backup and restore tool we are using.
- **`helm`**: The package manager for Kubernetes.
- **`aws` (AWS CLI)**: The tool to talk to AWS.
- **`az` (Azure CLI)**: The tool to talk to Azure.
- **`jq` and `curl`**: Helpful utility tools.

### 2. Authenticate to the Clouds
You must prove to Azure and AWS that you are authorized to make changes.

**For Azure:**
Open your terminal and run:
```bash
az login
```
This will open a browser window for you to log in to your Azure account.

**For AWS:**
You need to configure your AWS credentials. If you haven't done this, you need to generate an Access Key from the AWS IAM Console.
```bash
aws configure
```
It will ask you for your Access Key ID, Secret Access Key, and default region (e.g., `us-east-1`).

## Phase 2: Configuration (Setting Variables)

The script needs to know the specifics of your environment. You tell it these specifics using "Environment Variables." 

You need to copy the block below, fill in your specific details instead of the placeholders, and paste it into your terminal before running the script.

```bash
# ----- Azure Details -----
export SOURCE_RESOURCE_GROUP="my-azure-resource-group"
export SOURCE_AKS_CLUSTER="my-aks-cluster-name"
export AZURE_STORAGE_ACCOUNT="myazurestorage"
export AZURE_STORAGE_KEY="my-storage-key..."

# ----- AWS Details -----
export TARGET_EKS_CLUSTER="my-eks-cluster-name"
export TARGET_EKS_REGION="us-east-1"
export AWS_ACCOUNT_ID="123456789012" # Your 12-digit AWS ID
export AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE" # Must be set for Velero to use
export AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

# ----- Migration Details -----
export S3_BUCKET_NAME="my-globally-unique-transit-bucket-name"
export S3_BUCKET_REGION="us-east-1"
export APP_NAMESPACE="my-app-namespace" # The Kubernetes namespace where your app lives
export BACKUP_NAME="aks-migration-backup-1"
export CONTAINER_REGISTRY="myregistry.azurecr.io" # Where your Docker images are stored
```

> [!IMPORTANT]
> Make sure `S3_BUCKET_NAME` is completely unique across all of AWS, otherwise bucket creation will fail.

## Phase 3: Execution

Now that your tools are ready and variables are set, you can run the script.

1. **Make the script executable** (so your computer knows it's allowed to run it):
   ```bash
   chmod +x migrate_aks_to_eks.sh
   ```

2. **Run the script**:
   ```bash
   ./migrate_aks_to_eks.sh
   ```

### What to watch for while it runs:
The script will print out `STEP 1`, `STEP 2`, etc. 
- It will verify your tools.
- It will create a secure S3 bucket in AWS.
- It will install Velero on Azure and take a snapshot of your application.
- It will install Velero on AWS and restore that snapshot.
- If it encounters an error, the script will stop immediately. Read the error message carefully—it usually tells you exactly what is missing (like a wrong password or missing permission).

## Phase 4: Verification (Checking Results)

Once the script finishes, it will print a "MIGRATION COMPLETE" summary. Now it's time to verify everything works on the AWS side!

### 1. Check if the Pods are Running
Pods are the actual containers running your code. Let's make sure they are healthy in EKS.
```bash
# Switch your terminal to look at EKS
aws eks update-kubeconfig --region $TARGET_EKS_REGION --name $TARGET_EKS_CLUSTER

# Look at your pods
kubectl get pods -n $APP_NAMESPACE
```
**What to look for:** Under the `STATUS` column, everything should say `Running` or `Completed`. If you see `CrashLoopBackOff` or `Pending`, something went wrong.

### 2. Check the Storage (Persistent Volumes)
If your app uses databases or file storage, check if the data drives successfully attached.
```bash
kubectl get pvc -n $APP_NAMESPACE
```
**What to look for:** The `STATUS` column should say `Bound`.

### 3. Check Networking (Services)
Your app needs to be reachable.
```bash
kubectl get svc -n $APP_NAMESPACE
```
**What to look for:** Look for a service of type `LoadBalancer`. Under the `EXTERNAL-IP` column, you should see a long AWS URL (e.g., `a1b2c3d4...elb.us-east-1.amazonaws.com`). 

### 4. The Final Test: Open your App!
Copy the `EXTERNAL-IP` from the previous step and paste it into your web browser. If your app loads successfully with all its data intact, your migration was a success!

> [!TIP]
> Once everything is verified, don't forget to update your domain name (like `www.myapp.com`) to point to the new AWS Load Balancer URL instead of the old Azure IP!
