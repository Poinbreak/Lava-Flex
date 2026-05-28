# Walkthrough: Hosting MySpace on Amazon EKS

This walkthrough describes the resources created to dockerize and deploy the MySpace application (Vite-based static site) to Amazon EKS.

## Changes Made

We have introduced the following files in the project workspace to support containerization and EKS deployment:

### 1. Containerization & Routing

- **[Dockerfile](file:///c:/Saiyanht/projects/websites/myspace/Dockerfile)**: Uses a multi-stage build. The first stage builds the static SPA assets (`dist/`) using Node.js, and the second stage copies them into a lightweight Alpine-based Nginx image.
- **[.dockerignore](file:///c:/Saiyanht/projects/websites/myspace/.dockerignore)**: Excludes local node modules, build folders, and guides to keep the Docker image minimal.
- **[nginx.conf](file:///c:/Saiyanht/projects/websites/myspace/nginx.conf)**: Configures Nginx with fallback routing to `index.html` (supporting single-page applications) and enables gzip compression for performance.

### 2. Kubernetes Manifests (under `k8s/` folder)

- **[deployment.yaml](file:///c:/Saiyanht/projects/websites/myspace/k8s/deployment.yaml)**: Deploys 2 replicas of the application pod. It contains readiness and liveness probes and resource requests/limits.
- **[service.yaml](file:///c:/Saiyanht/projects/websites/myspace/k8s/service.yaml)**: Configures a `ClusterIP` service to expose the MySpace application pods internally to the cluster.
- **[ingress.yaml](file:///c:/Saiyanht/projects/websites/myspace/k8s/ingress.yaml)**: Defines the ingress resource integrated with AWS Application Load Balancer (ALB) via the AWS Load Balancer Controller.

### 3. Step-by-Step EKS Deployment Guide

- **[EKS_GUIDE.md](file:///c:/Saiyanht/projects/websites/myspace/EKS_GUIDE.md)**: A comprehensive, developer-focused guide covering AWS CLI setup, ECR authentication/image push, EKS cluster creation using `eksctl`, IAM/OIDC controller setup, Helm integration for AWS Load Balancer Controller, deployment instructions, and cleanup steps to control AWS costs.

---

## Deployment Process Overview

To host the application:
1. Build the Docker image and push it to your AWS ECR repository.
2. Spin up the EKS cluster using `eksctl`.
3. Set up the OIDC provider and the AWS Load Balancer Controller to manage ingress routing.
4. Replace the ECR image path in `k8s/deployment.yaml` and run `kubectl apply -f k8s/`.
5. Access the application using the generated ALB URL.

---

## Live Verification

The application is deployed and verified as running at:
- **Live URL**: [http://k8s-default-myspacei-94de7d819b-1719386375.ap-south-1.elb.amazonaws.com](http://k8s-default-myspacei-94de7d819b-1719386375.ap-south-1.elb.amazonaws.com)
- **Status**: `200 OK` (served via Nginx inside Amazon EKS pods)

