# ksys-life-insurance-keycloak

Sign-in for KSYS Life Insurance: the **Keycloak** server and its configuration (realms, portal
clients, roles), deployed by Argo CD into namespace `keycloak` on EKS. Merging to `main` is the
deployment; nobody runs `kubectl apply` by hand.

| Who signs in | Realm | Login page | Portal (client) |
| --- | --- | --- | --- |
| Policyholders (self-registration) | `ksys-customers` | `https://auth.<domain>/realms/ksys-customers/account` | `https://<domain>` (`customer-portal`) |
| KSYS staff (created by an administrator, 2-step verification) | `ksys-staff` | `https://auth.<domain>/realms/ksys-staff/account` | `https://staff.<domain>` (`staff-portal`) |

Both portals use the authorization code flow with PKCE (public clients, no secret in the
browser). Every token carries the audience `ksys-api` and a `roles` claim; Kong checks the token on
every `/api/*` call (platform-addon repository, `konnect/`).

## How it fits together

```text
Browser ─► CloudFront (auth.<domain>) ─► ALB ─► Kong ──/realms/ksys-customers/*──┐
                                                      ├─/realms/ksys-staff/*──────┼─► Service keycloak:8080 ─► Keycloak pods
                                                      ├─/resources/*──────────────┘        (namespace keycloak, Istio ambient mTLS)
                                                      └─anything else (admin, master realm): 404              │
                                                                                                              ▼
                                                                                   RDS PostgreSQL: database + login "keycloak"
```

| Repository | Owns for Keycloak |
| --- | --- |
| **ksys-life-insurance-keycloak** (this) | Keycloak Deployment, database setup Job, ExternalSecrets, realms and the Job that applies them |
| `ksys-life-insurance-infrastructure` | DNS, certificate and CloudFront name `auth.<domain>`; empty secrets `ksys-<env>/keycloak/db-password` and `ksys-<env>/keycloak/admin`; Pod Identity for `keycloak/keycloak-db-init` |
| `ksys-life-insurance-platform-addon` | Namespace `keycloak` in the mesh, Argo CD Application `keycloak` (wave 5), Kong routes for `auth.<domain>`, the token check on `/api/*` |
| `ksys-Life-insurance-app-code` | The portals' sign-in (`frontend/auth.js`) |

## Layout

```text
base/
  keycloak.yaml          Deployment + Service (official image quay.io/keycloak/keycloak)
  db-init-job.yaml       creates database and login "keycloak" on RDS (Argo CD Sync hook)
  files/db-init.sh       the script it runs (same as the app's)
  externalsecrets.yaml   passwords from Secrets Manager -> Secrets keycloak-db, keycloak-admin
  config-job.yaml        keycloak-config-cli applies realms/*.yaml (Argo CD PostSync hook)
  realms/                ksys-customers.yaml, ksys-staff.yaml (Keycloak realm format)
  serviceaccounts.yaml   keycloak, keycloak-db-init
environments/
  dev/                   domain, RDS address, secret names for dev
  prod/                  the same for prod, plus 2 replicas and a PodDisruptionBudget
```

## Passwords (once per environment)

Terraform (infrastructure repository) creates both secrets empty, so no value ever lands in
Terraform state or Git. Set them once with the AWS CLI:

```bash
ENV=dev
# Keycloak's database password: letters and digits only (the database script checks it)
aws secretsmanager put-secret-value --secret-id ksys-$ENV/keycloak/db-password \
  --secret-string "$(openssl rand -hex 24)"
# First administrator + the service account the realm Job uses
aws secretsmanager put-secret-value --secret-id ksys-$ENV/keycloak/admin --secret-string "$(printf \
  '{"username":"ksys-admin","password":"%s","client-id":"ksys-config","client-secret":"%s"}' \
  "$(openssl rand -base64 24)" "$(openssl rand -hex 32)")"
```

Keycloak uses `ksys-<env>/keycloak/admin` only at its **first** start (bootstrap administrator).

Partner client secrets (realm `ksys-partners`, one key per partner client in
`base/realms/ksys-partners.yaml`). Set before the first sync that includes the realm:

```bash
aws secretsmanager put-secret-value --secret-id ksys-$ENV/keycloak/partner-clients \
  --secret-string "$(printf '{"PARTNER_ACME_INSURANCE_SECRET":"%s"}' "$(openssl rand -hex 32)")"
```

Adding a partner later: put the whole JSON again with the new key added (put-secret-value
replaces the value), then add the client to the realm file.

## Changing the configuration

| Change | Where |
| --- | --- |
| Realm settings, clients, roles, groups, password policy | `base/realms/*.yaml`, pull request; the `keycloak-config` Job applies it after the sync |
| Keycloak version | `image:` in `base/keycloak.yaml` (and keycloak-config-cli in `base/config-job.yaml` to the build for that version) |
| Replicas, CPU and memory | `environments/<env>/kustomization.yaml` (patch) or `base/keycloak.yaml` |
| Partners (API clients) | `base/realms/ksys-partners.yaml` + a key in `ksys-<env>/keycloak/partner-clients`; the same name in platform-addon `partners = {...}` |
| Users | Not in Git. Customers register themselves; staff accounts are created in the admin console |

Check a change locally before the pull request: `kubectl kustomize environments/dev`.

## Admin console

Never public. From a machine with kubectl access:

```bash
kubectl -n keycloak port-forward svc/keycloak 8080:8080
# then open http://localhost:8080/admin  (user and password: ksys-<env>/keycloak/admin)
```

## Email

`KSYS_EMAIL_ENABLED=false` until an SMTP server is set in the realms: no email verification and no
self-service password reset for customers. To turn it on, add `smtpServer` to
`realms/ksys-customers.yaml` and set `KSYS_EMAIL_ENABLED=true` in the environment.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `keycloak-db-init` fails | `kubectl -n keycloak logs job/keycloak-db-init --all-containers` (RDS address, master secret ARN, empty password secret) |
| Pod not ready, restarts | `kubectl -n keycloak logs deploy/keycloak` (database login, first start takes 1–3 min) |
| `keycloak-config` fails | `kubectl -n keycloak logs job/keycloak-config` (a realm file error is named in the log) |
| `ExternalSecret` not `SecretSynced` | `kubectl -n keycloak describe externalsecret <name>` (secret value not set yet) |
| Login page 404 | Kong routes for `auth.<domain>` (platform-addon `konnect/`) |
