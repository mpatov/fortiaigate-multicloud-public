# FortiAIGate on AWS, Azure or GCP

Terraform stacks and GitHub Actions workflows that deploy **FortiAIGate** on EKS, AKS or GKE. They deploy the gateway and its management GUI over HTTPS, nothing else. You connect your AI providers (Bedrock, OpenAI, Anthropic, Azure OpenAI, Vertex AI and others) in the GUI after the deploy.

> This code is for **FortiAIGate 8.0.2 GA** (build `V8.0.2-build0055`).
>
> Product documentation: [FortiAIGate 8.0 on docs.fortinet.com](https://docs.fortinet.com/product/FortiAIGate/8.0) (release notes, administration guide, supported GPUs).

[![Deploy on AWS](https://img.shields.io/badge/Run_workflow-Deploy_on_AWS_(EKS)-FF9900?logo=amazonwebservices&logoColor=white)](../../actions/workflows/deploy-aws.yml)
[![Deploy on Azure](https://img.shields.io/badge/Run_workflow-Deploy_on_Azure_(AKS)-0078D4?logo=microsoftazure&logoColor=white)](../../actions/workflows/deploy-azure.yml)
[![Deploy on GCP](https://img.shields.io/badge/Run_workflow-Deploy_on_GCP_(GKE)-4285F4?logo=googlecloud&logoColor=white)](../../actions/workflows/deploy-gcp.yml)
[![Destroy](https://img.shields.io/badge/Run_workflow-Destroy-B60205?logo=githubactions&logoColor=white)](../../actions/workflows/destroy.yml)
[![TTL Reaper](https://img.shields.io/badge/Workflow-TTL_Reaper-555555?logo=githubactions&logoColor=white)](../../actions/workflows/ttl-reaper.yml)

Each button opens the workflow; click **Run workflow** there. Set up once with the [step-by-step guide](#step-by-step-guide).

**Your own copy:** click **Use this template → Create a new repository** and make it **Private**, because workflow logs show your cloud account details. Then follow the guide in your copy.

## At a glance

<details open>
<summary><b>AWS</b>: EKS</summary>

![FortiAIGate on AWS](docs/diagrams/aws.png)

</details>

<details open>
<summary><b>Azure</b>: AKS</summary>

![FortiAIGate on Azure](docs/diagrams/azure.png)

</details>

<details open>
<summary><b>GCP</b>: GKE</summary>

![FortiAIGate on GCP](docs/diagrams/gcp.png)

</details>

Every deployment has one GPU node and two CPU nodes. GitHub Actions logs in to the cloud with **OIDC only**; no keys are stored. The diagrams are drawn from [docs/diagrams/architecture.py](docs/diagrams/architecture.py).

| | |
|---|---|
| Version | FortiAIGate 8.0.2 GA, build `V8.0.2-build0055` |
| GPUs (release notes) | NVIDIA Ada, Hopper, Blackwell |
| Licences | One per GPU card, uploaded in the GUI after the deploy |
| First login | The first visit creates the admin account |

## Step-by-step guide

On a Mac: `brew install awscli gh jq skopeo`, then sign in with `aws login` (AWS CLI 2.32 or later) and `gh auth login`. In the commands, replace every `<…>`, brackets included. For Azure, also `brew install azure-cli` and `az login`; for GCP, `brew install --cask gcloud-cli` and `gcloud auth login`.

### Step 1. Download FortiAIGate from FortiCloud

FortiAIGate is not in any public registry. The images and the Helm chart come from the Fortinet Support portal.

1. Sign in to [support.fortinet.com](https://support.fortinet.com) with the account that holds your FortiAIGate entitlement.
2. Go to **Support → Firmware Download**, product **FortiAIGate**, tab **Download** (on some accounts: **Support → VM Images**), and open the folder **v8.00 / 8.0 / 8.0.2**.
3. Download all the image archives and the Helm chart, and save them directly in the folder `~/faig/8.0.2`. Include the `FAIG_faig-models-…` archive: it holds the AI models both GPU engines load.
4. Extract the chart:

   ```bash
   mkdir -p ~/faig/8.0.2/chart && tar -xf ~/faig/8.0.2/FAIG_helm_chart-*.tar* -C ~/faig/8.0.2/chart
   find ~/faig/8.0.2/chart -name Chart.yaml -not -path '*/charts/*'
   ```

   The folder that holds the `Chart.yaml` printed by `find` is the chart folder.

### Step 2. Push the images to your cloud's registry

Once per FortiAIGate build. Every deployment of that cloud pulls from this registry. [scripts/push-images.sh](scripts/push-images.sh) needs `skopeo`, `jq` and the cloud's CLI, logged in with your own account.

The upload is about 40 GiB and takes hours. Use a CLI sign-in that renews itself (`aws login` or `aws sso login`, `az login`, `gcloud auth login`), not temporary keys pasted as environment variables, which expire after an hour. If the run stops, sign in again and run the same command: images already uploaded are skipped. The script stops before uploading anything if an image is missing from the folder.

<details>
<summary><b>AWS</b>: Amazon ECR</summary>

```bash
REGISTRY=$(aws sts get-caller-identity --query Account --output text).dkr.ecr.eu-west-2.amazonaws.com
scripts/push-images.sh aws ~/faig/8.0.2 V8.0.2-build0055 $REGISTRY eu-west-2
```

</details>

<details>
<summary><b>Azure</b>: Azure Container Registry</summary>

```bash
for p in Microsoft.Compute Microsoft.ContainerService Microsoft.ContainerRegistry Microsoft.Storage Microsoft.Network; do az provider register --namespace $p; done
az group create --name rg-fortiaigate-shared --location westeurope
az acr create --name <acrname> --resource-group rg-fortiaigate-shared --sku Standard
scripts/push-images.sh azure ~/faig/8.0.2 V8.0.2-build0055 <acrname>.azurecr.io
az acr show --name <acrname> --query id -o tsv
```

The first line turns on the services the deployment uses, once per subscription. It is free. The last command prints the registry's resource ID, the value for `IMAGE_REGISTRY_ID`.

</details>

<details>
<summary><b>GCP</b>: Artifact Registry</summary>

```bash
gcloud services enable compute.googleapis.com artifactregistry.googleapis.com storage.googleapis.com container.googleapis.com
gcloud artifacts repositories create fortiaigate-images --repository-format=docker --location=europe-west4
scripts/push-images.sh gcp ~/faig/8.0.2 V8.0.2-build0055 europe-west4-docker.pkg.dev/<project>/fortiaigate-images
```

The first line turns on the services the deployment uses, once per project. It is free.

</details>

### Step 3. Upload the chart and create the state store

One bucket or storage account holds the chart and the Terraform state. `{build_tag}` in `CHART_SOURCE` is replaced by the FortiAIGate build, `V8.0.2-build0055`. Each deployment keeps its state, settings and TTL record under `fortiaigate/<cloud>/<name>/`.

<details>
<summary><b>AWS</b>: S3</summary>

```bash
BUCKET=faig-poc-$(aws sts get-caller-identity --query Account --output text); REGION=eu-west-2
aws s3api create-bucket --bucket $BUCKET --region $REGION --create-bucket-configuration LocationConstraint=$REGION
aws s3api put-bucket-versioning --bucket $BUCKET --versioning-configuration Status=Enabled
aws s3api put-public-access-block --bucket $BUCKET --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3 sync ~/faig/8.0.2/chart/fortiaigate/ s3://$BUCKET/fortiaigate/chart/V8.0.2-build0055/
echo $BUCKET
```

In us-east-1, leave out `--create-bucket-configuration`: AWS rejects it there.

Write down two values for step 5, where the GitHub environment is created. Use the bucket name that echo $BUCKET printed:
`TF_STATE_BUCKET=<bucket>`

`CHART_SOURCE=s3://<bucket>/fortiaigate/chart/{build_tag}/`

</details>

<details>
<summary><b>Azure</b>: Storage account</summary>

```bash
SA=<unique-name>; RG=rg-fortiaigate-shared
az storage account create --name $SA --resource-group $RG --location westeurope --sku Standard_LRS \
  --allow-blob-public-access false --min-tls-version TLS1_2
az storage container create --name tfstate --account-name $SA --auth-mode login
az storage container create --name charts  --account-name $SA --auth-mode login
az storage blob upload-batch --auth-mode login --account-name $SA --destination charts \
  --destination-path fortiaigate/V8.0.2-build0055 --source <chart folder>
```

`TF_STATE_RESOURCE_GROUP=rg-fortiaigate-shared`, `TF_STATE_STORAGE_ACCOUNT=<sa>`, `CHART_SOURCE=https://<sa>.blob.core.windows.net/charts/fortiaigate/{build_tag}`

</details>

<details>
<summary><b>GCP</b>: Cloud Storage</summary>

```bash
BUCKET=<unique-name>
gcloud storage buckets create gs://$BUCKET --location=europe-west4 --uniform-bucket-level-access
gcloud storage buckets update gs://$BUCKET --versioning
gcloud storage rsync --recursive <chart folder> gs://$BUCKET/fortiaigate/chart/V8.0.2-build0055
```

`TF_STATE_BUCKET=<bucket>`, `CHART_SOURCE=gs://<bucket>/fortiaigate/chart/{build_tag}/`

</details>

### Step 4. Trust GitHub Actions in the cloud (OIDC)

Each run gets a short-lived GitHub token, and the cloud exchanges it for temporary credentials. The trust covers only this repository and its GitHub environment (`aws`, `azure` or `gcp`). Use an account, subscription or project dedicated to the PoC: the identity builds networks, clusters, roles and load balancers.

[scripts/trust-github.sh](scripts/trust-github.sh) sets it up. It needs `gh`, `jq` and the cloud's CLI, all signed in. It:

- reads the repository and its numeric IDs from GitHub, so nothing is typed by hand;
- lists what it will create or correct, and asks before changing anything;
- reads the result back and checks it against the subject GitHub sends;
- prints the values for step 5, and with `--set-github` writes them into the GitHub environment.

Run it again at any time: it repairs a wrong trust. With `--check` it only compares and changes nothing.

<details>
<summary><b>AWS</b>: IAM role</summary>

```bash
scripts/trust-github.sh aws --region eu-west-2 --state-bucket <bucket> --set-github
```

Creates the GitHub OIDC provider (once per account) and the role `FortiAIGate-GitHub`, with a 2-hour maximum session and *AdministratorAccess*. *AdministratorAccess* is for a PoC account only; a role that already has other policies keeps them.

</details>

<details>
<summary><b>Azure</b>: App registration with federated credentials</summary>

```bash
scripts/trust-github.sh azure --storage-account <sa> --acr <acrname> --set-github
```

Creates the app registration `fortiaigate-github` and its federated credentials, and registers the resource providers a new subscription lacks. It gives the app *Contributor* and *User Access Administrator* on the subscription, and *Storage Blob Data Contributor* on the storage account. *User Access Administrator* is needed to give each cluster AcrPull. *Role Based Access Control Administrator*, limited to AcrPull, is enough.

</details>

<details>
<summary><b>GCP</b>: Workload Identity Federation</summary>

```bash
scripts/trust-github.sh gcp --project <project> --state-bucket <bucket> --set-github
```

Enables the APIs, creates the workload identity pool and provider `github`, and the service account `fortiaigate-github` with the roles the deployment needs.

</details>

### Step 5. Create the GitHub environment

With `--set-github`, step 4 has done this: check it under **Settings → Environments**. By hand: **Settings → Environments → New environment**, named exactly `aws`, `azure` or `gcp`, with the values below. Under **Deployment branches and tags**, allow only `main`. At repository level, set the variable `FAIG_CLOUDS` to the clouds you use, e.g. `aws,gcp`: the TTL Reaper checks only those.

<details>
<summary><b>AWS</b>: environment <code>aws</code></summary>

| Kind | Name | Value |
|---|---|---|
| Secret | `AWS_ROLE_ARN` | `arn:aws:iam::<account>:role/FortiAIGate-GitHub` |
| Variable | `AWS_ROLE_DURATION` | optional, seconds; default `7200`, the role's maximum above |
| Variable | `TF_STATE_BUCKET` | the state bucket |
| Variable | `IMAGE_REGISTRY` | `<account>.dkr.ecr.<region>.amazonaws.com` |
| Variable | `CHART_SOURCE` | `s3://<bucket>/fortiaigate/chart/{build_tag}/` |

</details>

<details>
<summary><b>Azure</b>: environment <code>azure</code></summary>

| Kind | Name | Value |
|---|---|---|
| Secret | `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` | the app registration |
| Variable | `TF_STATE_RESOURCE_GROUP`, `TF_STATE_STORAGE_ACCOUNT` | the state store |
| Variable | `IMAGE_REGISTRY`, `IMAGE_REGISTRY_ID` | `<acrname>.azurecr.io` and its resource ID |
| Variable | `CHART_SOURCE` | `https://<sa>.blob.core.windows.net/charts/fortiaigate/{build_tag}` |

</details>

<details>
<summary><b>GCP</b>: environment <code>gcp</code></summary>

| Kind | Name | Value |
|---|---|---|
| Variable | `GCP_PROJECT_ID` | the project |
| Variable | `GCP_WORKLOAD_IDENTITY_PROVIDER` | `projects/<number>/locations/global/workloadIdentityPools/github/providers/github` |
| Variable | `GCP_SERVICE_ACCOUNT` | `fortiaigate-github@<project>.iam.gserviceaccount.com` |
| Variable | `TF_STATE_BUCKET` | the state bucket |
| Variable | `IMAGE_REGISTRY` | `europe-west4-docker.pkg.dev/<project>/fortiaigate-images` |
| Variable | `CHART_SOURCE` | `gs://<bucket>/fortiaigate/chart/{build_tag}/` |

</details>

Optional in every environment: `TERRAFORM_VERSION` (default `1.x`), `TF_STATE_REGION` (AWS, the state bucket's region; found automatically) and `TF_STATE_CONTAINER` (Azure, default `tfstate`).

**GPU quota:** request it for the region before the first run, as soon as the services are on: approval can take days. Azure and new GCP projects start at 0, and new AWS accounts often do (EC2 quota *Running On-Demand G and VT instances*, or *P instances*). The AWS and Azure plans check the quotas before anything is created. See [GPU instance types](#gpu-instance-types).
- **Azure:** in **Quotas → Compute**, request the GPU family (40 vCPUs `NCadsH100v5`) and **Total Regional vCPUs** (56 with the default size: 2 × 8 for the CPU nodes, 40 for the GPU node). Not every subscription can use the H100 in every region: `az vm list-skus --location <region> --size Standard_NC40ads_H100_v5 -o table` lists nothing if yours can't.
- **GCP:** in **IAM & Admin → Quotas**, filter on `gpu_family:NVIDIA_RTX_PRO_6000`. If only a *(default)* row shows 0 and it isn't adjustable, or an automatic request is denied, open a support case under **Compute Engine → Quotas** for 1 GPU in your region.

**Azure Policy:** the shared volume is an Azure Files NFS share, which needs a storage account with *secure transfer required* off (NFS traffic stays inside the cluster's virtual network). If your organisation enforces that setting by policy, exempt the cluster's node resource group, or the FortiAIGate pods wait for their volume.

**Security:**
- Under each environment's **Deployment branches and tags**, allow only `main`: no other branch can then use the cloud login. Don't add required reviewers, or the TTL Reaper's destroys wait for approval.
- The state store holds sensitive data: the HTTPS private key, and on Azure the cluster admin credentials. Keep it private and readable only by the GitHub identity and administrators.
- The workflows use actions only from GitHub, AWS, Microsoft, Google and HashiCorp, pinned to commit SHAs. Dependabot proposes updates as pull requests; review them before merging.

### Step 6. Run the workflow

**Actions → Deploy FortiAIGate: AWS / Azure / GCP → Run workflow.** It takes about 25 to 45 minutes.

| Field | Meaning |
|---|---|
| **name** | Deployment name, `a-z 0-9 -`. The same name again updates that deployment and restarts its TTL |
| **region / location / zone** | Where to deploy, typed in, e.g. `eu-west-2`, `westeurope`, `europe-west4-a`. The plan stops if it doesn't offer the instance type. If the type is sold out at apply, try another region or zone |
| **size** | The GPU instance type, typed in. See [GPU instance types](#gpu-instance-types); the default is the smallest supported |
| **ttl** | Destroy after 1–8 hours, or `indefinite` |
| **ingress_allowed_cidrs** | Who may reach the GUI and API; restrict it to your range |
| **plan_only** | Only show the plan |
| **destroy_on_failure** | If a new deployment fails, remove what was created |

**Tip:** run once with **plan_only** ticked before the first real deploy, and again after changing the region or size. It checks against the real cloud, without creating anything, that the region offers the instance type, that the type has one GPU and enough memory, and on Azure that your quota covers it.

### Step 7. Log in

The run's **summary** has the GUI link, the expiry time and the certificate. The link is also under **View deployment** on the run.

| Cloud | GUI address |
|---|---|
| AWS | `https://<alb-name>.<region>.elb.amazonaws.com/ui` |
| Azure | `https://<name>-<suffix>.<location>.cloudapp.azure.com/ui` |
| GCP | `https://<static-ip>/ui` |

Port 80 redirects to HTTPS. The certificate is **self-signed**, created for each deployment and valid for one year. The connection is encrypted, but browsers show a warning, and clients must trust the certificate:

Save it from the run summary as `faig.pem`, or with `terraform -chdir=<cloud> output -raw tls_certificate > faig.pem`. Then:

```bash
curl --cacert faig.pem https://<address>/ui
export SSL_CERT_FILE=$PWD/faig.pem
export NODE_EXTRA_CA_CERTS=$PWD/faig.pem
```

`SSL_CERT_FILE` is for Python (OpenAI SDK; `requests` uses `REQUESTS_CA_BUNDLE`), `NODE_EXTRA_CA_CERTS` for Node.js.

First steps in the GUI:

1. The first visit creates the admin account; then log in with its e-mail address.
2. Upload the licence on the **License** page. Until it is *Active*, nothing is scanned.
3. Add providers, guardrails, policies and virtual keys. Clients call `https://<address>/ai/openai/v1/chat/completions` with a virtual key.

Triton and vLLM need up to 30 minutes on a fresh GPU node before every detector works.

### Step 8. Destroy

- The [TTL Reaper](#ttl-reaper) destroys a deployment when its TTL runs out.
- By hand: **Destroy FortiAIGate**, with the cloud and name, confirmed with `DESTROY`.
- The destroy removes FortiAIGate's volumes and disks before the cluster. The registry, the chart and the state store stay.
- A licence stays *In Use* for about 2 hours after its cluster is gone.

## GPU instance types

`size` is the GPU instance type itself. Any type of a supported family works, as long as it has **exactly one GPU** and at least **48 GiB of memory**. Before anything is created, the plan asks the cloud for the type's GPU count and memory, and checks that the region or zone offers it (on Azure: to your subscription). The defaults are in bold.

| Cloud | Family | Single-GPU types | GPU | Note |
|---|---|---|---|---|
| AWS | `g7e.*` | **`g7e.2xlarge`**, `g7e.4xlarge`, `g7e.8xlarge` | RTX PRO 6000 Blackwell | About $7/h in total for `g7e.2xlarge` in eu-west-2 |
| AWS | `p5.*` | `p5.4xlarge` | H100 80 GB | |
| AWS | `g6.*` | `g6.4xlarge`, `g6.8xlarge`, `g6.16xlarge` | L4 | Not supported by Fortinet; demo only |
| Azure | `Standard_NC*ads_H100_v5` | **`Standard_NC40ads_H100_v5`** | H100 NVL | Quota: 40 vCPUs `NCadsH100v5` |
| Azure | `Standard_NC144(l)ds_xl_RTXPRO6000BSE_v6` | `Standard_NC144lds_xl_RTXPRO6000BSE_v6`, `Standard_NC144ds_xl_RTXPRO6000BSE_v6` | RTX PRO 6000 Blackwell | Whole card only. Often cheaper than the H100; not yet deployed on AKS. Quota: 144 vCPUs of its family |
| GCP | `g4-standard-*` | **`g4-standard-48`** | RTX PRO 6000 Blackwell | Quota: `NVIDIA_RTX_PRO_6000` |
| GCP | `a3-highgpu-*g` | `a3-highgpu-1g` | H100 80 GB | Rarely available on demand |
| GCP | `g2-standard-*` | `g2-standard-12`, `-16`, `-32` | L4 | Not supported by Fortinet; demo only |

Not every region or zone sells every family; the plan tells you. Other families are rejected: FortiAIGate doesn't support A10G (`g5`) or A100, and L40S (`g6e`) has no tested settings here.

CPU nodes (2): m6i.2xlarge, Standard_D8s_v5, n2-standard-16.

`./faig-tf.sh <cloud> sizes` lists the families ([modules/sizing](modules/sizing/main.tf)).

## Deploy from your machine

Needs Terraform ≥ 1.9, `jq`, `kubectl`, and the cloud's CLI logged in with your own account (`aws login`, `az login`, `gcloud auth login`).

```bash
cp aws/terraform.tfvars.example aws/terraform.tfvars && $EDITOR aws/terraform.tfvars
./faig-tf.sh aws init && ./faig-tf.sh aws apply
./faig-tf.sh aws destroy
```

The apply prints the HTTPS GUI link. The state stays local, and the TTL Reaper doesn't see these deployments.

## Possible extensions

Guidance only, not tested. Try on a short deployment first.

- **A trusted certificate:** use your own domain and a publicly trusted certificate instead of the self-signed one: ACM on AWS, or cert-manager with Let's Encrypt on HAProxy for Azure and GCP. Azure's `cloudapp.azure.com` name can get a Let's Encrypt certificate as it is.
- **Provider credentials:** added in the GUI after the deploy. Bedrock needs an IAM access key, because FortiAIGate cannot use a cloud role. Use a dedicated IAM user with only Bedrock access, and a new key per PoC, deleted afterwards. Use separate API keys with spending limits for OpenAI, Anthropic and others. On AWS, a Bedrock VPC endpoint keeps that traffic off the NAT gateway.
- **Open WebUI** ([docs](https://docs.openwebui.com/)): a self-hosted chat interface in front of FortiAIGate. It connects to the OpenAI-compatible gateway `/ai/openai/v1` with a virtual key and lists the models from it. It requires FortiAIGate to have a valid, publicly trusted HTTPS certificate (see *A trusted certificate*). Allow the cluster's outbound IP in `ingress_allowed_cidrs`. Give it its own namespace and ingress, and turn off open sign-up.
- **kubectl for you on EKS:** only the GitHub role can run `kubectl` on the cluster, as it created it. An optional input could add your own IAM user or role as a cluster admin, to look at stuck pods.
- **Anything added outside Terraform** is not removed by the destroy. On AWS, an extra ingress keeps its ALB and blocks the VPC delete: remove it first, or add it to the stack.

## Reference

| Workflow | What it does |
|---|---|
| [Deploy: AWS](.github/workflows/deploy-aws.yml), [Azure](.github/workflows/deploy-azure.yml), [GCP](.github/workflows/deploy-gcp.yml) | The forms; all three run [_deploy.yml](.github/workflows/_deploy.yml) |
| [Destroy FortiAIGate](.github/workflows/destroy.yml) | Destroys a deployment by cloud and name |
| [TTL Reaper](.github/workflows/ttl-reaper.yml) | Every 30 minutes, destroys deployments past their TTL |

The FortiAIGate build is set in one place, [modules/release](modules/release/main.tf). For a newer build, update it there, the GPU families ([modules/sizing](modules/sizing/main.tf)) if the supported GPUs change, and this README.

Offline tests, with no cloud account: `terraform test` in each of `aws`, `azure`, `gcp` and `modules/*` (mock providers).

### TTL Reaper

Every 30 minutes it reads each deployment's record in the state store and starts **Destroy** for those past their expiry. It retries a failed destroy after 90 minutes. `indefinite` deployments are listed, never destroyed. Run it by hand with **dry_run** to see the list. A deployment can outlive its TTL by up to about 45 minutes. On a private repository, each cloud uses about 1,400 Actions minutes a month.

## Production readiness

These stacks are sized for evaluation and proofs of concept, and several parts run as a single instance:

- **One GPU node.** The guardrail engines run only on that node. If it fails, or is replaced for maintenance or an upgrade, guardrail scanning is unavailable until a new node starts and the engines load. This often takes 10 to 20 minutes, and longer if the zone is out of GPU capacity.
- **One replica of each FortiAIGate component.** Losing a CPU node interrupts the components that ran on it until Kubernetes reschedules them.
- **Single PostgreSQL and Redis instances** on disks in one zone.
- **One zone.** The GPU node lives in a single zone, and the GKE cluster is zonal, so a zone outage stops the deployment.

Before you put FortiAIGate in front of users and agents who depend on it, plan for:

1. **At least two GPU nodes**, ideally in different zones, with more than one guardrail engine replica. This roughly doubles the GPU cost, the largest item in the bill.
2. **At least two replicas of each FortiAIGate component**, with pod anti-affinity so the copies run on different nodes, and PodDisruptionBudgets so maintenance never removes all of them at once.
3. **A highly available database**: a managed PostgreSQL service, or PostgreSQL with a standby replica.
4. **Multiple zones**: a regional GKE cluster, and node groups spread across zones on all three clouds.
5. **Monitoring and alerts** on node, pod and FortiAIGate health, so you learn about an outage before your users do.

Check the FortiAIGate documentation for the supported high-availability layout and the licensing of multi-node deployments, and test how FortiAIGate handles requests while the guardrail engines are unavailable.

## Disclaimer

This repository is provided as a reference to help you evaluate and deploy FortiAIGate. It is shared as is, without warranty of any kind, and is not an official, supported Fortinet product. Before you use it, review, test and validate the code and its settings against your own security, compliance and cost requirements. You are responsible for how you use it and for the resources it creates in your cloud accounts.

After each deployment, check that every component and service is running and configured as you expect. After each decommissioning, whether you run Destroy yourself or the TTL Reaper runs it on schedule, confirm in your cloud console that all resources were deleted, so nothing is left running or billing.
