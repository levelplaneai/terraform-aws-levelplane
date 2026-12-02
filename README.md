# Levelplane on AWS

Terraform for a Levelplane data plane in your own AWS account (BYOC): your people's content,
files, keys and model calls stay in your account, and the data plane links to Levelplane's
control plane, outbound only, for sign-in and Exchange.

It makes what the `levelplane` Helm chart needs from AWS, and gives the chart's values as an
output:

| | What | Yours instead |
|---|---|---|
| Network | A VPC across two or three zones: private subnets for nodes, pods and the database, public ones for the load balancer, NAT, an S3 endpoint | `network.create = false` |
| Kubernetes | EKS, with a node group for the apps and one for agent sandboxes under gVisor; the VPC CNI enforces NetworkPolicies | `cluster.create = false`; `sandbox_nodes.create = false` |
| Postgres | RDS for PostgreSQL 18, private, TLS only; its master password kept by RDS, read only by the Job that creates the apps' users, never stored in the cluster | `database.create = false` |
| Files | An S3 bucket, each object encrypted with its workspace's key | `files.create = false` |
| Keys | Rights to make a key per workspace in AWS KMS (the data plane makes them), Exchange signing keys, and the link key Levelplane's control plane signs your tokens with | |
| Secrets | Secrets Manager, copied into the cluster by External Secrets | |
| Identity | An IAM role per Kubernetes service account, through EKS Pod Identity: no keys | |
| Models | Claude on Amazon Bedrock | `bedrock = null` |
| Entry | An ACM certificate, and the AWS Load Balancer Controller's role | `ingress = null` |
| Email | Amazon SES over SMTP | `email = null` |

Nothing here runs in the cluster: the outputs give the manifests and Helm values to apply,
with Helm, Argo CD or whatever you use.

Install the version of this module that matches the chart's: `1.4.0` with `1.4.0`.

## Before you start

- **From Levelplane:** the data plane's one-time enrollment code, the control plane's and
  relay's URLs, and the AWS role ARN its control plane signs your tokens as.
- **Claude on Bedrock:** Anthropic's models are sold through AWS Marketplace, and the
  account subscribes on the first call of someone allowed `aws-marketplace:Subscribe`. In the
  Bedrock console, in this region, open each model the chart uses (Claude Haiku and Sonnet) in
  the playground once, and fill in Anthropic's use case form if asked. The data plane's roles
  can call models, never subscribe.
- **Email:** a domain you can add DNS records to. SES starts in its sandbox, where it
  sends only to verified addresses: ask AWS for production access.
- A DNS name for the web app (`levelplane.example.com`), and an S3 backend for this
  configuration's state.

## 1. Apply

```hcl
module "levelplane" {
  source  = "levelplaneai/levelplane/aws"
  version = "1.4.0" # = the chart's version

  name = "levelplane"

  cluster = {
    endpoint_public_access_cidrs = ["203.0.113.0/24"] # where you run kubectl; [] for private only
    admin_principal_arns         = ["arn:aws:iam::111122223333:role/platform-admins"]
  }

  levelplane = {
    control_plane_url      = "https://..." # from Levelplane
    relay_url              = "https://..." # from Levelplane
    control_plane_role_arn = "arn:aws:iam::...:role/..." # from Levelplane
  }

  ingress = { web_hostname = "levelplane.example.com", route53_zone_id = "Z0123456789" }
  email   = { domain = "example.com", from_address = "levelplane@example.com" }

  # printf %s "$SANDBOX_TOKEN" | sha256sum (step 2)
  sandbox_token_sha256 = "..."
}

output "helm_values" { value = module.levelplane.helm_values }
output "cluster_manifests" { value = module.levelplane.cluster_manifests }
output "external_secrets_values" { value = module.levelplane.external_secrets_values }
output "aws_load_balancer_controller_values" { value = module.levelplane.aws_load_balancer_controller_values }
output "dns_records" { value = module.levelplane.dns_records }
output "link_key_arn" { value = module.levelplane.link_key_arn }
```

Every variable, with its defaults: `variables.tf`. Give Levelplane the `link_key_arn` output.
Create the `dns_records` at your DNS provider, unless their zones are in Route 53 and given
above.

## 2. Fill the secrets

Terraform makes the secrets empty and writes only what it makes itself (the database
passwords, SES's). Add the rest, each a JSON object whose keys become the Kubernetes
Secret's:

```sh
SANDBOX_TOKEN=$(openssl rand -base64 32 | tr '+/' '-_')   # its sha256 is sandbox_token_sha256
aws secretsmanager put-secret-value --secret-id levelplane/dp-app --secret-string "$(jq -n \
  --arg code "$ENROLLMENT_CODE" --arg sandbox "$SANDBOX_TOKEN" \
  --arg temporal "k1=$(openssl rand -base64 32)" \
  '{"enrollment-code": $code, "sandbox-token": $sandbox,
    "temporal-encryption-keys": $temporal, "temporal-encryption-key-id": "k1"}')"
aws secretsmanager put-secret-value --secret-id levelplane/dp-web --secret-string "$(jq -n \
  --arg key "$(openssl rand -base64 32 | tr '+/' '-_')" '{"web-session-key": $key}')"
```

With your own database (`database.create = false`), also `levelplane/dp-db`
(`database-url`: `postgresql+asyncpg://<user>:<password>@<host>:5432/<db>?ssl=require`) and
`levelplane/temporal-db` (`password`: a user named `temporal` that may create databases).

## 3. Install

```sh
aws eks update-kubeconfig --name levelplane --region <region>

helm install external-secrets external-secrets --repo https://charts.external-secrets.io \
  -n external-secrets --create-namespace -f <(terraform output -raw external_secrets_values)
helm install aws-load-balancer-controller aws-load-balancer-controller --repo https://aws.github.io/eks-charts \
  -n kube-system -f <(terraform output -raw aws_load_balancer_controller_values)

# The namespace, the gvisor RuntimeClass, the secrets, and the Job that creates the
# database's users.
kubectl apply -f <(terraform output -raw cluster_manifests)
kubectl -n levelplane wait --for=condition=complete job/levelplane-database-setup --timeout=10m

helm install levelplane oci://ghcr.io/levelplaneai/charts/levelplane --version 1.4.0 -n levelplane \
  -f <(terraform output -raw helm_values) -f values.yaml
```

`values.yaml` holds what is yours to choose beyond AWS: virus scanning (`clamav.enabled`),
telemetry, the smoke test. The chart's README describes them.

Then point the web hostname at the load balancer the Ingress got:
`kubectl -n levelplane get ingress`.

## Rotating

- **Database passwords:** raise `database.password_version`, apply, then run the setup Job
  again (`kubectl -n levelplane delete job levelplane-database-setup` and apply the
  manifests); the apps pick the new URL up as External Secrets refreshes it.
- **SES's SMTP password:** `terraform apply -replace='module.levelplane.aws_iam_access_key.smtp[0]'`.
  It is the one secret in Terraform's state: SES derives it from an access key's secret.
- **The link key:** an asymmetric key can't rotate. Make a new one (`-replace` on
  `aws_kms_key.link[0]`), give Levelplane its ARN, and the old one stays until Levelplane
  has switched.

## Bringing your own

- **Network:** `vpc_id`, and private subnets in at least two zones with outbound internet
  access (Bedrock, the images, Levelplane's control plane). For the load balancer, tag the
  public subnets `kubernetes.io/role/elb = 1`.
- **Cluster:** EKS with the EKS Pod Identity Agent add-on, and NetworkPolicies enforced
  (the VPC CNI's `enableNetworkPolicy`, or another CNI): the chart's policies keep agent
  sandboxes off the network. Nodes must reach the database (their cluster security group is
  let in).
- **Database:** PostgreSQL 18; its `host` here for Temporal; the secrets of step 2.
- **Bucket:** in this region, private. Versioning keeps deleted files restorable.
