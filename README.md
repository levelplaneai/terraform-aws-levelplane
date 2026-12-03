# Install Levelplane on AWS

This module installs Levelplane in your AWS account. It creates the network, the EKS
cluster, the database, the bucket, and the secrets, or it uses the ones you already have.
Its `install` submodule can also install Levelplane in the cluster.

Use the module version that matches the chart version. Module `0.3.0` installs chart
`0.3.0`.

## Choose what Terraform manages

| Terraform manages | Your configuration has | You install and upgrade Levelplane with |
|---|---|---|
| The AWS infrastructure and Levelplane | `module "levelplane"`, `provider "helm"`, and `module "levelplane_install"` | `terraform apply`. An upgrade is a new module `version`. |
| The AWS infrastructure only | `module "levelplane"` | Argo CD, Flux, or Helm, from the module's outputs. See [deploy Levelplane with your own tools](#deploy-levelplane-with-your-own-tools). |

Either way, follow [install](#install). For the AWS infrastructure only, leave out
`provider "helm"` and `module "levelplane_install"` in step 1.

To change your choice later:

- **From both to the infrastructure only:** Don't just delete `module "levelplane_install"`,
  because Terraform would uninstall Levelplane. Replace it with this block, and apply.
  Terraform forgets the Helm releases and the DNS records, and leaves them in place. Keep
  `provider "helm"` until that apply is done.

	```hcl
	removed {
		from = module.levelplane_install
		lifecycle {
			destroy = false
		}
	}
	```
- **From the infrastructure only to both:** Add the submodule, and an `import` block for
  each of the three charts you installed. Their IDs are
  `kube-system/aws-load-balancer-controller`, `external-secrets/external-secrets`, and
  `levelplane/levelplane`. The submodule installs `cluster_manifests` as a Helm release
  too, so let Helm adopt what you applied with `kubectl`, and then apply:

	```sh
	terraform output -json levelplane | jq -r '.cluster_manifests' > manifests.yaml
	kubectl label -f manifests.yaml app.kubernetes.io/managed-by=Helm
	kubectl annotate -f manifests.yaml meta.helm.sh/release-name=levelplane-aws \
		meta.helm.sh/release-namespace=kube-system
	```

## Pick an install type

Set `mode` to one of these install types.

| `mode` | What runs in your AWS account | What runs at Levelplane | Who signs people in |
|---|---|---|---|
| `byoc` | The web app and the data plane, with all of your data, files, and keys | Sign-in (the control plane) and the Exchange relay | Your SSO provider (SAML or OIDC), through Levelplane's sign-in |
| `self-hosted` | Everything, including sign-in (the control plane) | Nothing | Your OIDC provider |
| `air-gapped` | Everything, in a network with no internet access | Nothing | Your OIDC provider |

The Exchange relay carries documents between the workspaces of different companies, such
as an RFQ from a customer to its supplier.

In a `byoc` install, this data crosses between your account and Levelplane's. Your
account opens every connection.

- At sign-in, and when your directory changes: each person's name, email address, and
  workspace memberships.
- Every minute: the data plane sends its health, the names of the models it uses, and the
  costing catalog release it runs. It gets its feature flags back.
- Levelplane's costing catalog: the processes, tools, and default rates that costing runs
  on. The data plane downloads each new release. It's Levelplane's own content, and none of
  your data goes the other way: your parts, drawings, and costings stay in your account.
- Through the Exchange relay: documents sent to and from other companies. They are
  encrypted, and the relay can't read them.

A `self-hosted` or `air-gapped` install sends nothing to Levelplane. Exchange with other
companies and costing aren't available in these installs yet: costing needs Levelplane's
costing catalog.

Every install also has these:

- **Virus scanning:** ClamAV checks each upload before it's stored. It updates its
  signatures from its own servers.
- **Monitoring:** Grafana Alloy collects the pods' logs, the cluster's metrics, and the
  apps' traces, metrics, and logs. By default the install keeps them in its own Grafana
  stack (Loki, Tempo, and Mimir, on S3 buckets in your account). People who may edit the
  workspace open it at `https://<web_hostname>/grafana`, signed in as they sign in to
  Levelplane. You can send everything to your own monitoring instead, or turn monitoring
  off. See [monitoring](#monitoring).

## Before you start

You need Terraform 1.11 or later and the AWS CLI. Terraform uses the AWS CLI to sign in to
the cluster. Get these ready for your install type:

- **byoc:** Ask Levelplane for the enrollment code, the control plane URL, and the
  Exchange relay URL.
- **self-hosted and air-gapped:** Create an OIDC client for Levelplane in your identity
  provider, with the redirect URI `https://<control_plane_hostname>/v1/auth/callback`. Note
  its issuer URL, client ID, and client secret.
- **air-gapped:** Copy every image to your registry, and keep each image's repository
  path. The chart's release notes list the chart's images. The `images` output lists the
  others. Copy the `levelplane`, `external-secrets`, and `aws-load-balancer-controller`
  charts to an OCI registry, such as ECR. Copy `gvisor.tar.bz2` from the gVisor release to
  an S3 bucket in the same region. ClamAV can't reach its servers: set `clamav_mirror` to a
  signature mirror of your own. Without one, ClamAV uses the signatures in its image, which
  get older until you upgrade.

### Optional: choose the agent's models

By default the agent uses Claude on Amazon Bedrock, in your account. If you keep Bedrock,
open Claude Haiku and Claude Sonnet once in the Bedrock console playground, in your
region. AWS Marketplace subscribes your account to each model on that first use.

To use Anthropic's API instead, set `bedrock = null`, and give your API key in
`secrets.anthropic_api_key`. An `air-gapped` install has no models.

### Optional: keep the link key in your account (byoc)

Levelplane's control plane signs the tokens that your data plane accepts when someone
signs in. It signs them with your data plane's link key.

- If you don't set `levelplane.control_plane_role_arn`, the link key stays in Levelplane's
  key service. Sign-in works the same.
- If you set it, the module creates the link key in AWS KMS in your account. Levelplane's
  control plane signs through an IAM role in Levelplane's AWS account, and Levelplane gives
  you that role's ARN. Every signature shows in your CloudTrail. To stop Levelplane from
  signing, disable the key. Nobody can sign in until you enable it again.

You don't create anything in IAM. The module adds these two statements to the key's
policy. They let the role read the key and sign SHA-256 digests with ECDSA, and nothing
else. In a key policy, `"Resource": "*"` means this key only.

```json
[
	{
		"Sid": "LevelplaneControlPlaneRead",
		"Effect": "Allow",
		"Principal": { "AWS": "<control_plane_role_arn>" },
		"Action": ["kms:DescribeKey", "kms:GetPublicKey"],
		"Resource": "*"
	},
	{
		"Sid": "LevelplaneControlPlaneSign",
		"Effect": "Allow",
		"Principal": { "AWS": "<control_plane_role_arn>" },
		"Action": "kms:Sign",
		"Resource": "*",
		"Condition": {
			"StringEquals": { "kms:SigningAlgorithm": "ECDSA_SHA_256", "kms:MessageType": "DIGEST" }
		}
	}
]
```

After `terraform apply`, give Levelplane the `link_key_arn` output.

## Install

1. Add the module to your Terraform configuration. This example is a `byoc` install, with
   Terraform managing the AWS infrastructure and Levelplane:

	```hcl
	module "levelplane" {
		source  = "levelplaneai/levelplane/aws"
		version = "0.3.0"

		mode = "byoc"
		levelplane = {
			control_plane_url = "https://..." # from Levelplane
			relay_url         = "https://..." # from Levelplane
		}
		secrets = { enrollment_code = var.enrollment_code }

		ingress = {
			web_hostname    = "levelplane.example.com"
			route53_zone_id = "Z0123456789"
		}
		cluster = {
			endpoint_public_access_cidrs = ["203.0.113.0/24"] # where you run Terraform
		}
	}

	provider "helm" {
		kubernetes = module.levelplane.kubernetes
	}

	module "levelplane_install" {
		source  = "levelplaneai/levelplane/aws//modules/install"
		version = "0.3.0"

		levelplane = module.levelplane
	}

	variable "enrollment_code" {
		type      = string
		ephemeral = true
		default   = null
	}
	```

	For a `self-hosted` install, replace `mode`, `levelplane`, `secrets`, and `ingress`
	with these lines. Declare `oidc_client_secret` as you declared `enrollment_code`.

	```hcl
	mode = "self-hosted"
	sign_in = {
		issuer    = "https://sso.example.com/realms/levelplane"
		client_id = "levelplane"
	}
	first_workspace = {
		name    = "Acme"
		slug    = "acme"
		domains = ["acme.com"]     # people from these domains sign in to it
		admins  = ["ana@acme.com"] # each gets an invitation
	}
	secrets = { oidc_client_secret = var.oidc_client_secret }
	ingress = {
		web_hostname           = "levelplane.example.com"
		control_plane_hostname = "sign-in.levelplane.example.com"
		route53_zone_id        = "Z0123456789"
	}
	```

	For an `air-gapped` install, start from the `self-hosted` lines. Set `mode` to
	`"air-gapped"`, remove `cluster`, and add these lines to `module "levelplane"`:

	```hcl
	image_registry = "111122223333.dkr.ecr.us-east-1.amazonaws.com/levelplane"
	sandbox_nodes  = { gvisor_url = "s3://your-bucket/gvisor.tar.bz2" }
	```

	Then add `chart_registry` to `module "levelplane_install"`, and let Helm sign in to
	the registry:

	```hcl
	chart_registry = "oci://111122223333.dkr.ecr.us-east-1.amazonaws.com/charts"
	```

	```hcl
	data "aws_ecr_authorization_token" "charts" {}

	provider "helm" {
		kubernetes = module.levelplane.kubernetes
		registries = [{
			url      = "oci://111122223333.dkr.ecr.us-east-1.amazonaws.com"
			username = data.aws_ecr_authorization_token.charts.user_name
			password = data.aws_ecr_authorization_token.charts.password
		}]
	}
	```

	An `air-gapped` cluster has no public endpoint, so run Terraform from inside the VPC.

	If Terraform manages the AWS infrastructure only, leave out `provider "helm"` and
	`module "levelplane_install"`. After step 2, go to
	[deploy Levelplane with your own tools](#deploy-levelplane-with-your-own-tools).

	To use your own network, cluster, database, or bucket, see
	[use your own infrastructure](#use-your-own-infrastructure). To add chart values, set
	`values = [file("values.yaml")]` on the submodule. The Inputs tab of each module in the
	Terraform Registry lists every variable and its default.

2. Apply. It takes about 30 minutes.

	```sh
	terraform apply -var enrollment_code=lpe_...
	```

	For a `self-hosted` or `air-gapped` install, pass `-var oidc_client_secret=...`
	instead.

	If the apply fails while it installs a chart, the release stays in the cluster for you
	to look at, with `helm list -A` and `kubectl -n levelplane get pods`. Fix the cause,
	and apply again.

3. For a `byoc` install with `control_plane_role_arn`, give Levelplane the `link_key_arn`
   output.

### If your DNS isn't in Route 53

The load balancer can only use the certificate after you create its validation records.
So you apply twice:

1. Leave out `module "levelplane_install"` and `provider "helm"`, and apply.
2. Create the records that `module.levelplane.dns_records` lists. Wait until the ACM
   console shows the certificate as issued.
3. Add the submodule back, and apply again. Then create the records that
   `module.levelplane_install.dns_records` lists. They point each hostname at the load
   balancer.

If you give your own certificate in `ingress.certificate_arn`, one apply is enough.

## Upgrade

Raise `version` on both modules to the new release, and apply. The submodule upgrades the
chart, and migrations run before the new version starts. If you deploy Levelplane with
your own tools, see [deploy Levelplane with your own tools](#deploy-levelplane-with-your-own-tools).

## Deploy Levelplane with your own tools

When Terraform manages the AWS infrastructure only, deploy these outputs of
`module "levelplane"` with Argo CD, Flux, or Helm, in this order:

1. The External Secrets chart, in the `external-secrets` namespace, with
   `external_secrets_values`.
2. `cluster_manifests`: the namespace, the `gvisor` RuntimeClass, the secret store with its
   ExternalSecrets, and a Job that creates the database users. Wait for the Job.
3. The AWS Load Balancer Controller chart, in `kube-system`, with
   `aws_load_balancer_controller_values`.
4. The `levelplane` chart, in the `levelplane` namespace, with `helm_values` and your own
   values.

For example, with Helm and `kubectl`, after an `output "levelplane"` that holds
`module.levelplane`:

```sh
aws eks update-kubeconfig --name levelplane --region us-east-1
terraform output -json levelplane | jq -r '.external_secrets_values' > external-secrets.yaml
terraform output -json levelplane | jq -r '.aws_load_balancer_controller_values' > load-balancer.yaml
terraform output -json levelplane | jq -r '.helm_values' > aws.yaml
helm install external-secrets external-secrets --repo https://charts.external-secrets.io \
	-n external-secrets --create-namespace -f external-secrets.yaml --wait
terraform output -json levelplane | jq -r '.cluster_manifests' | kubectl apply -f -
kubectl -n levelplane wait --for=condition=complete job/levelplane-database-setup --timeout=10m
helm install aws-load-balancer-controller aws-load-balancer-controller \
	--repo https://aws.github.io/eks-charts -n kube-system -f load-balancer.yaml --wait
helm install levelplane oci://ghcr.io/levelplaneai/charts/levelplane --version 0.3.0 \
	-n levelplane -f aws.yaml
```

Then point each hostname at the load balancer that this command prints:

```sh
kubectl -n levelplane get ingress levelplane -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
```

To upgrade, apply the new module version first, for the AWS changes that the release needs.
Then upgrade the chart with the new `helm_values`.

## Use your own infrastructure

Set `create = false` on a piece, and give the module what it needs instead:

- **Network:** Set `network.vpc_id` and `network.private_subnet_ids`, with subnets in at
  least two zones. A `byoc` or `self-hosted` install needs outbound internet access. An
  `air-gapped` VPC needs endpoints for EC2, ECR, EKS, EKS Auth, STS, Elastic Load
  Balancing, KMS, Secrets Manager, CloudWatch Logs, and S3. Tag the subnets for load
  balancers with `kubernetes.io/role/elb = 1` (public) or
  `kubernetes.io/role/internal-elb = 1` (private).
- **Cluster:** Set `cluster.name`. The cluster must run the EKS Pod Identity Agent add-on
  and enforce NetworkPolicies. The chart's NetworkPolicies keep agent sandboxes off the
  network.
- **Database:** Set `database.host`, which must run PostgreSQL 18. Put each app's URL in
  `levelplane/dp-db` (and `levelplane/cp-db`) as `database-url`. Use the form
  `postgresql+asyncpg://<user>:<password>@<host>:5432/<database>?ssl=require`. Put the
  password of a `temporal` user that can create databases in `levelplane/temporal-db` as
  `password`. As a user that can create roles, create the role that the data plane's
  searches run as:

	```sql
	CREATE ROLE levelplane_search NOLOGIN;
	GRANT levelplane_search TO <data plane user> WITH INHERIT FALSE, SET TRUE;
	```
- **Bucket:** Set `files.bucket` to a private bucket in the same region.

## Secrets

Terraform keeps the secrets in AWS Secrets Manager, under `levelplane/` (your `name`).

- **Random keys:** Terraform generates them on the first apply and never writes them
  again. They never appear in Terraform's state or plans, except the sandbox token. The
  chart needs the token's SHA-256 on every apply, so the token is in the state. It only
  lets the worker run code in an agent sandbox.
- **Values you give:** Terraform writes `secrets` on the first apply and doesn't keep
  them. To change one, raise `secrets_version`, and give all of them again.
- **SES's SMTP password** is also in the state, because SES derives it from an access
  key.

To fill every secret yourself, set `generate_secrets = false` and give
`sandbox_token_sha256`. An install from module `0.2.0` sets `generate_secrets = false`
before it upgrades. Otherwise Terraform replaces the secrets you filled. Secrets Manager
keeps each replaced value as the `AWSPREVIOUS` version.

## Monitoring

By default, the install keeps 30 days of logs, metrics, and traces. Set
`telemetry.retention_days` to change that. The stack needs about 4 GB of memory, which the
default node group has.

To send it all to your own monitoring over OTLP instead, give your endpoint and how it
signs in. The install then stores nothing:

```hcl
telemetry = {
	otlp_endpoint = "https://otlp-gateway-prod-us-east-0.grafana.net/otlp"
	otlp_auth     = "basic" # or "bearer", or "none"
}
secrets = {
	otlp_username = var.otlp_username # with "bearer": otlp_token
	otlp_password = var.otlp_password
}
```

With a cluster of your own, the bundled stack needs the EBS CSI driver add-on for its
volumes.

To install no monitoring at all, set `telemetry = { enabled = false }`. The apps then export
nothing, and only `kubectl logs` shows what they do.

## Change passwords and keys

- **Database passwords:** Raise `database.password_version`, and apply. The submodule runs
  the Job that sets the new passwords. If you deploy with your own tools, delete the
  `levelplane-database-setup` Job and apply `cluster_manifests` again. External Secrets
  gives the apps the new passwords within a minute.
- **Random keys:** Write the new value to its secret in Secrets Manager. A new
  `session-key` signs everyone out. For Temporal, add a key next to the old one, and remove
  the old one only after every workflow that used it has finished.
- **SES password:** Replace the access key with
  `terraform apply -replace='module.levelplane.aws_iam_access_key.smtp[0]'`.
- **Link key (byoc):** A signing key in AWS KMS can't rotate. Replace it with
  `terraform apply -replace='module.levelplane.aws_kms_key.link[0]'` and give Levelplane the
  new `link_key_arn`.
