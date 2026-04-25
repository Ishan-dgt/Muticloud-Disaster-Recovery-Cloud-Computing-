# 🌐 Multi-Cloud Disaster Recovery System

[![CI/CD Pipeline](https://github.com/your-username/multi-cloud-disaster-recovery/actions/workflows/ci-cd.yml/badge.svg)](https://github.com/your-username/multi-cloud-disaster-recovery/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Terraform](https://img.shields.io/badge/Terraform-1.6+-purple.svg)](https://www.terraform.io/)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-1.28+-blue.svg)](https://kubernetes.io/)

> **Enterprise-grade Multi-Cloud Disaster Recovery System** with automated failover between AWS (primary) and Azure (secondary), real-time data replication, and zero-downtime switchover.

---

## 📋 Table of Contents

1. [Project Overview](#-project-overview)
2. [Architecture](#-architecture)
3. [Tech Stack](#-tech-stack)
4. [Repository Structure](#-repository-structure)
5. [Prerequisites](#-prerequisites)
6. [Setup & Deployment](#-setup--deployment)
7. [Terraform Deployment](#-terraform-deployment)
8. [Kubernetes Deployment](#-kubernetes-deployment)
9. [Failover Simulation](#-failover-simulation)
10. [Monitoring & Alerts](#-monitoring--alerts)
11. [CI/CD Pipeline](#-cicd-pipeline)
12. [Cost Optimization](#-cost-optimization)
13. [Screenshots](#-screenshots)

---

## 🎯 Project Overview

This system ensures **99.99% availability** by maintaining a hot standby environment on Azure that can take over within **< 60 seconds** if the primary AWS environment becomes unavailable.

### Key Capabilities
- **Automatic Failover**: DNS-based traffic routing via Route 53 health checks
- **Real-Time Data Replication**: Continuous sync between AWS RDS and Azure SQL
- **Multi-Region Kubernetes**: EKS (primary) + AKS (secondary) with identical workloads
- **Cost-Optimized Standby**: Azure resources scale to minimal capacity during normal operation
- **Centralized Monitoring**: CloudWatch + Azure Monitor with unified alerting

---

## 🏗 Architecture

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                          GLOBAL DNS (Route 53)                              │
│                    Health Check → Primary/Failover Routing                  │
└────────────────────────┬────────────────────────────┬───────────────────────┘
                         │                            │
                   [HEALTHY]                    [FAILOVER TRIGGERED]
                         │                            │
          ┌──────────────▼──────────┐    ┌────────────▼──────────────┐
          │    AWS (PRIMARY)        │    │    AZURE (SECONDARY)       │
          │                         │    │                            │
          │  ┌──────────────────┐   │    │  ┌──────────────────────┐  │
          │  │ ALB (Load Bal.)  │   │    │  │ Azure Load Balancer  │  │
          │  └────────┬─────────┘   │    │  └──────────┬───────────┘  │
          │           │             │    │             │               │
          │  ┌────────▼─────────┐   │    │  ┌──────────▼───────────┐  │
          │  │  EKS Cluster     │   │    │  │   AKS Cluster        │  │
          │  │  ┌─────────────┐ │   │    │  │  ┌────────────────┐  │  │
          │  │  │ API Service │ │   │    │  │  │  API Service   │  │  │
          │  │  │ Health Svc  │ │   │    │  │  │  Health Svc    │  │  │
          │  │  │ Replication │ │   │    │  │  │  Replication   │  │  │
          │  │  └─────────────┘ │   │    │  │  └────────────────┘  │  │
          │  └──────────────────┘   │    │  └──────────────────────┘  │
          │                         │    │                            │
          │  ┌──────────────────┐   │    │  ┌──────────────────────┐  │
          │  │  AWS RDS         │◄──┼────┼──│  Azure SQL           │  │
          │  │  (PostgreSQL)    │   │    │  │  (Replica)           │  │
          │  └──────────────────┘   │    │  └──────────────────────┘  │
          │                         │    │                            │
          │  ┌──────────────────┐   │    │  ┌──────────────────────┐  │
          │  │  S3 Bucket       │──►│    │  │  Azure Blob Storage  │  │
          │  │  (Primary Data)  │   │    │  │  (Replicated)        │  │
          │  └──────────────────┘   │    │  └──────────────────────┘  │
          └─────────────────────────┘    └────────────────────────────┘
                         │                            │
                         └────────────┬───────────────┘
                                      │
                         ┌────────────▼───────────────┐
                         │   MONITORING & ALERTING     │
                         │  CloudWatch + Azure Monitor │
                         │   PagerDuty / SNS Alerts    │
                         └────────────────────────────┘

FAILOVER FLOW:
  User → Route 53 → [Health Check Fails] → Failover DNS → Azure ALB → AKS → Azure SQL
  
REPLICATION FLOW:
  AWS RDS ──(continuous sync)──► Azure SQL
  AWS S3  ──(event-driven sync)──► Azure Blob
```

---

## 🔧 Tech Stack

| Layer | AWS (Primary) | Azure (Secondary) |
|-------|--------------|-------------------|
| Compute | EC2 / EKS | VM / AKS |
| Database | RDS PostgreSQL | Azure SQL |
| Storage | S3 | Azure Blob Storage |
| Networking | VPC, ALB, Route 53 | VNet, Azure LB |
| Monitoring | CloudWatch | Azure Monitor |
| Container Registry | ECR | Azure ACR |
| IaC | Terraform | Terraform |
| Orchestration | Kubernetes (EKS) | Kubernetes (AKS) |
| CI/CD | GitHub Actions | GitHub Actions |
| Language | Python 3.11 | Python 3.11 |
| Container | Docker | Docker |

---

## 📁 Repository Structure

```
multi-cloud-disaster-recovery/
├── README.md                          # This file
├── architecture-diagram.txt           # ASCII architecture diagram
├── docker-compose.yml                 # Local development environment
├── .github/
│   └── workflows/
│       └── ci-cd.yml                  # GitHub Actions CI/CD pipeline
├── terraform/
│   ├── main.tf                        # Root Terraform configuration
│   ├── variables.tf                   # Input variables
│   ├── outputs.tf                     # Output values
│   ├── aws/
│   │   ├── main.tf                    # AWS provider + backend
│   │   ├── vpc.tf                     # VPC, subnets, security groups
│   │   ├── ec2.tf                     # EC2 instances (bastion)
│   │   ├── eks.tf                     # EKS cluster configuration
│   │   ├── rds.tf                     # RDS PostgreSQL
│   │   ├── alb.tf                     # Application Load Balancer
│   │   ├── route53.tf                 # DNS + health checks
│   │   └── cloudwatch.tf              # Monitoring + alarms
│   └── azure/
│       ├── main.tf                    # Azure provider + backend
│       ├── networking.tf              # VNet, subnets, NSG
│       ├── aks.tf                     # AKS cluster configuration
│       ├── database.tf                # Azure SQL
│       ├── storage.tf                 # Blob storage
│       └── monitor.tf                 # Azure Monitor + alerts
├── app/
│   ├── api-service/
│   │   ├── app.py                     # Main API microservice
│   │   ├── requirements.txt
│   │   └── Dockerfile
│   ├── health-service/
│   │   ├── app.py                     # Health check service
│   │   ├── requirements.txt
│   │   └── Dockerfile
│   └── replication-service/
│       ├── app.py                     # Data replication service
│       ├── requirements.txt
│       └── Dockerfile
├── kubernetes/
│   ├── namespace.yml                  # Namespaces
│   ├── deployments/
│   │   ├── api-deployment.yml
│   │   ├── health-deployment.yml
│   │   └── replication-deployment.yml
│   ├── services/
│   │   ├── api-service.yml
│   │   └── health-service.yml
│   ├── ingress/
│   │   └── ingress.yml
│   └── hpa/
│       └── hpa.yml                    # Horizontal Pod Autoscaler
├── scripts/
│   ├── failover.sh                    # Automatic failover script
│   ├── replication.py                 # DB replication utility
│   └── monitoring.sh                  # Health monitoring daemon
└── monitoring/
    ├── cloudwatch-config.json         # CloudWatch agent config
    ├── azure-monitor-config.json      # Azure Monitor config
    └── alerts.yml                     # Alerting rules
```

---

## 📋 Prerequisites

### Tools Required
```bash
# Core tools
aws --version       # AWS CLI v2+
az --version        # Azure CLI 2.50+
terraform --version # Terraform 1.6+
kubectl version     # kubectl 1.28+
helm version        # Helm 3.12+
docker --version    # Docker 24+

# Python
python3 --version   # Python 3.11+
pip3 --version
```

### Accounts & Permissions
- AWS account with Admin access (IAM, EC2, RDS, EKS, Route 53, CloudWatch)
- Azure subscription with Contributor role (AKS, SQL, Blob, Monitor)
- GitHub account with Actions enabled
- Domain name registered in Route 53 (e.g., `yourdomain.com`)

### Install Tools
```bash
# AWS CLI
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
unzip awscliv2.zip && sudo ./aws/install

# Azure CLI
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash

# Terraform
wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor | sudo tee /usr/share/keyrings/hashicorp-archive-keyring.gpg
sudo apt-add-repository "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main"
sudo apt-get install terraform

# kubectl
curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
sudo install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl
```

---

## 🚀 Setup & Deployment

### Step 1: Clone & Configure

```bash
git clone https://github.com/your-username/multi-cloud-disaster-recovery.git
cd multi-cloud-disaster-recovery

# Copy and configure environment variables
cp .env.example .env
nano .env  # Fill in your values
```

### Step 2: Authenticate Cloud Providers

```bash
# AWS Authentication
aws configure
# Enter: Access Key ID, Secret Access Key, Region (us-east-1), Output format (json)

# Azure Authentication
az login
az account set --subscription "your-subscription-id"

# Verify
aws sts get-caller-identity
az account show
```

### Step 3: Configure GitHub Secrets

Add these secrets to your GitHub repository (Settings → Secrets → Actions):

| Secret Name | Description |
|-------------|-------------|
| `AWS_ACCESS_KEY_ID` | AWS access key |
| `AWS_SECRET_ACCESS_KEY` | AWS secret key |
| `AWS_REGION` | e.g., `us-east-1` |
| `AZURE_CREDENTIALS` | Output of `az ad sp create-for-rbac` |
| `AZURE_SUBSCRIPTION_ID` | Azure subscription ID |
| `DB_PASSWORD` | Database master password |
| `DOCKER_USERNAME` | Docker Hub username |
| `DOCKER_PASSWORD` | Docker Hub password |

```bash
# Generate Azure credentials
az ad sp create-for-rbac --name "multi-cloud-dr" --role contributor \
  --scopes /subscriptions/YOUR_SUBSCRIPTION_ID \
  --sdk-auth
# Copy the JSON output as AZURE_CREDENTIALS secret
```

### Step 4: Local Development

```bash
# Start local environment
docker-compose up -d

# Verify services
curl http://localhost:8000/health
curl http://localhost:8001/health
curl http://localhost:8002/health
```

---

## 🏗 Terraform Deployment

### AWS Infrastructure

```bash
cd terraform/aws

# Initialize Terraform
terraform init

# Review planned changes
terraform plan -var-file="terraform.tfvars"

# Apply (creates VPC, EKS, RDS, ALB, Route 53, CloudWatch)
terraform apply -var-file="terraform.tfvars" -auto-approve

# Get outputs
terraform output
# Note: eks_cluster_endpoint, rds_endpoint, alb_dns_name
```

### Azure Infrastructure

```bash
cd terraform/azure

# Initialize
terraform init

# Plan
terraform plan -var-file="terraform.tfvars"

# Apply (creates VNet, AKS, Azure SQL, Blob, Monitor)
terraform apply -var-file="terraform.tfvars" -auto-approve

# Get outputs
terraform output
```

### Configure kubectl

```bash
# AWS EKS
aws eks update-kubeconfig --region us-east-1 --name mcdr-eks-cluster

# Azure AKS
az aks get-credentials --resource-group mcdr-rg --name mcdr-aks-cluster

# Verify both clusters
kubectl config get-contexts
```

---

## ☸️ Kubernetes Deployment

### Deploy to AWS EKS (Primary)

```bash
# Switch to EKS context
kubectl config use-context arn:aws:eks:us-east-1:ACCOUNT:cluster/mcdr-eks-cluster

# Create namespace
kubectl apply -f kubernetes/namespace.yml

# Deploy all services
kubectl apply -f kubernetes/deployments/
kubectl apply -f kubernetes/services/
kubectl apply -f kubernetes/ingress/
kubectl apply -f kubernetes/hpa/

# Verify deployment
kubectl get pods -n mcdr
kubectl get services -n mcdr
kubectl get ingress -n mcdr

# Check logs
kubectl logs -f deployment/api-service -n mcdr
```

### Deploy to Azure AKS (Secondary)

```bash
# Switch to AKS context
kubectl config use-context mcdr-aks-cluster

# Deploy (same YAMLs — cloud-agnostic)
kubectl apply -f kubernetes/namespace.yml
kubectl apply -f kubernetes/deployments/
kubectl apply -f kubernetes/services/
kubectl apply -f kubernetes/hpa/

# Verify
kubectl get pods -n mcdr
```

### Verify Health Checks

```bash
# Primary (AWS)
curl https://api.yourdomain.com/health

# Secondary (Azure) — direct endpoint
curl http://AZURE_LB_IP/health

# Expected response:
# {"status": "healthy", "cloud": "aws", "timestamp": "...", "db": "connected"}
```

---

## 🔥 Failover Simulation

### Automated Failover Test

```bash
# Run the failover simulation
chmod +x scripts/failover.sh
./scripts/failover.sh --simulate

# This will:
# 1. Detect AWS health check failure
# 2. Update Route 53 to point to Azure
# 3. Verify Azure services are responding
# 4. Send alert notifications
```

### Manual Failover Steps

```bash
# Step 1: Verify AWS is down (or simulate)
curl -f https://api.yourdomain.com/health || echo "AWS is DOWN"

# Step 2: Trigger failover
./scripts/failover.sh --execute

# Step 3: Verify traffic on Azure
curl https://api.yourdomain.com/health
# Expected: {"status": "healthy", "cloud": "azure", ...}

# Step 4: Check DNS propagation
dig api.yourdomain.com
# Should resolve to Azure Load Balancer IP

# Step 5: Verify data integrity
python3 scripts/replication.py --verify

# Step 6: Failback to AWS (when AWS recovers)
./scripts/failover.sh --failback
```

### Chaos Engineering Test

```bash
# Simulate EC2 failure
aws ec2 stop-instances --instance-ids i-XXXXXXXXXX

# Watch failover happen (should complete < 60 seconds)
watch -n 5 "curl -s https://api.yourdomain.com/health | python3 -m json.tool"

# Monitor failover events
aws cloudwatch get-metric-statistics \
  --namespace AWS/Route53 \
  --metric-name HealthCheckStatus \
  --dimensions Name=HealthCheckId,Value=YOUR_HEALTH_CHECK_ID \
  --start-time $(date -u -d '10 minutes ago' +%Y-%m-%dT%H:%M:%SZ) \
  --end-time $(date -u +%Y-%m-%dT%H:%M:%SZ) \
  --period 60 \
  --statistics Minimum
```

---

## 📊 Monitoring & Alerts

### CloudWatch Dashboard

```bash
# Open CloudWatch console
aws cloudwatch get-dashboard --dashboard-name MCDR-Dashboard

# List active alarms
aws cloudwatch describe-alarms --state-value ALARM

# Check health check status
aws route53 get-health-check-status --health-check-id YOUR_ID
```

### Azure Monitor

```bash
# List Azure Monitor alerts
az monitor alert list --resource-group mcdr-rg

# View metrics
az monitor metrics list \
  --resource /subscriptions/SUB_ID/resourceGroups/mcdr-rg/providers/Microsoft.Sql/servers/mcdr-sql \
  --metric cpu_percent
```

### Monitoring Script

```bash
# Start continuous monitoring daemon
chmod +x scripts/monitoring.sh
./scripts/monitoring.sh &

# Logs will be written to /var/log/mcdr-monitor.log
tail -f /var/log/mcdr-monitor.log
```

---

## 🔄 CI/CD Pipeline

The GitHub Actions pipeline runs on every push to `main`:

1. **Build** → Runs unit tests for all microservices
2. **Docker Build** → Builds and pushes container images
3. **Terraform Plan** → Shows infrastructure changes
4. **Deploy AWS** → Updates EKS deployment
5. **Deploy Azure** → Updates AKS deployment
6. **Integration Tests** → Runs end-to-end health checks
7. **Notify** → Sends Slack/email notification

---

## 💰 Cost Optimization

| Strategy | Description | Savings |
|----------|-------------|---------|
| Spot Instances | EKS worker nodes use Spot | ~70% |
| Azure Reserved | AKS nodes on reserved pricing | ~40% |
| Auto-scaling | Scale Azure to 1 replica when idle | ~60% |
| S3 Lifecycle | Move old replicated data to Glacier | ~80% |
| RDS Multi-AZ | Only in production environment | — |

---

## 📸 Screenshots

> _Deploy the project and replace these placeholders with actual screenshots._

| Component | Screenshot |
|-----------|------------|
| AWS Console - EKS Cluster | `docs/screenshots/eks-cluster.png` |
| Azure Portal - AKS Cluster | `docs/screenshots/aks-cluster.png` |
| Route 53 Health Check | `docs/screenshots/route53-health.png` |
| CloudWatch Dashboard | `docs/screenshots/cloudwatch-dashboard.png` |
| Azure Monitor Dashboard | `docs/screenshots/azure-monitor.png` |
| Failover Event Log | `docs/screenshots/failover-log.png` |

---

## 🤝 Contributing

1. Fork the repository
2. Create a feature branch: `git checkout -b feature/your-feature`
3. Commit changes: `git commit -m 'Add your feature'`
4. Push: `git push origin feature/your-feature`
5. Open a Pull Request

---

## 📜 License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.

---

## 👨‍💻 Author

**Ishan Dasgupta**  
*Data Analyst | Cloud Architect | DevOps Engineer*  
BCA Graduate | Techno India University, Kolkata

---

> ⭐ If this project helped you, please star the repository!
