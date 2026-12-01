#!/usr/bin/env bash
# =============================================================================
# Rospin workshop bootstrap: one-time Azure + GitHub setup.
#
# Creates (or reuses, when run again):
#   0. Your Apps repository, created from the workshop template if it does not exist
#   1. Terraform remote state: resource group, storage account, "tfstate" container
#   2. A user-assigned managed identity for GitHub Actions (in the state resource group)
#   3. GitHub OIDC federated credentials for the Apps and Infra repositories (main branch)
#   4. Azure role assignments for that identity and for you
#   5. GitHub repository variables in both repositories
#   6. terraform/environments/dev/backend.hcl and terraform.tfvars, then `terraform init`
#
# Usage (from the root of your Infra repository, in Git Bash, WSL, macOS or Linux):
#   az login
#   gh auth login --scopes workflow
#   ./bootstrap/bootstrap.sh --check   # read-only preflight: changes nothing, tells you what will work
#   ./bootstrap/bootstrap.sh           # runs the same checks, then creates everything
#
# Answers are saved to bootstrap/bootstrap.env (git-ignored) and reused on the next run.
# To change something (e.g. after renaming a repository), edit that file or pass an
# environment variable, then re-run:  APPS_REPO=new-name ./bootstrap/bootstrap.sh
#
# Everything is an Azure resource or role assignment: Owner on your subscription is enough.
# No Microsoft Entra permissions are needed (university tenants usually block app registrations).
# =============================================================================
set -euo pipefail
# Git Bash on Windows rewrites arguments such as /subscriptions/<id> into C:/Program Files/Git/...; Azure then fails with MissingSubscription.
export MSYS_NO_PATHCONV=1

# The Windows Azure CLI and Terraform end every output line with \r\n. Strip the \r so a value
# captured with $(...) never carries a hidden carriage return. Does nothing on Linux, macOS and WSL.
az() { command az "$@" | tr -d '\r'; }
terraform() { command terraform "$@" | tr -d '\r'; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly TF_DIR="$REPO_ROOT/terraform/environments/dev"
readonly SETTINGS_FILE="$REPO_ROOT/bootstrap/bootstrap.env"
readonly SAVED_SETTINGS=(AZURE_SUBSCRIPTION_ID GITHUB_OWNER APPS_REPO INFRA_REPO TEAM_ID AZURE_LOCATION ACR_SKU)

readonly GITHUB_OIDC_ISSUER="https://token.actions.githubusercontent.com"
readonly OIDC_AUDIENCE="api://AzureADTokenExchange"
readonly STATE_CONTAINER="tfstate"
readonly APPS_TEMPLATE="agi1clj/ROSPIN_Workshop_Apps"
# Built-in roles that Terraform (running as the GitHub identity) may assign to managed identities.
# Extension point: when a later project part needs a new role (e.g. "Storage Blob Data Reader"
# 2a2b9908-6ea1-4ae2-8e65-a410df84e7d1 for P2), add its ID here and re-run this script.
readonly ASSIGNABLE_ROLE_IDS=(
  7f951dda-4ed3-4680-a7ca-43fe172d538d # AcrPull
)
# Extension point: add the namespace of every new Azure service (e.g. Microsoft.DataFactory).
readonly RESOURCE_PROVIDERS=(Microsoft.Storage Microsoft.ContainerRegistry Microsoft.App Microsoft.ManagedIdentity)

# Steps that failed because of missing permissions; printed at the end.
MANUAL_STEPS=()

# ----------------------------------------------------------------------------- helpers

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok() { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
  exit 1
}

# ask VAR "Question" "default": uses $VAR if already set, otherwise prompts.
ask() {
  local var_name="$1" question="$2" default="${3:-}" answer
  if [[ -n "${!var_name:-}" ]]; then
    return
  fi
  # `|| true`: with no terminal (CI, piped input) read hits end-of-input; use the default.
  read -r -p "$question${default:+ [$default]}: " answer || true
  printf -v "$var_name" '%s' "${answer:-$default}"
}

# Loads KEY=value lines from bootstrap.env. Environment variables that are already set win.
load_settings() {
  [[ -f "$SETTINGS_FILE" ]] || return 0
  local key value
  while IFS='=' read -r key value; do
    [[ "$key" =~ ^[A-Z_]+$ ]] || continue
    if [[ -z "${!key:-}" ]]; then
      printf -v "$key" '%s' "$value"
    fi
  done <"$SETTINGS_FILE"
  info "Loaded saved answers from bootstrap/bootstrap.env"
}

save_settings() {
  {
    echo "# Saved by bootstrap.sh. Edit a value and re-run bootstrap.sh to apply it (e.g. a renamed repository)."
    local key
    for key in "${SAVED_SETTINGS[@]}"; do
      echo "$key=${!key}"
    done
  } >"$SETTINGS_FILE"
}

# Prints "owner repo" of the Infra repository from its git remote (empty if unknown).
infra_repo_from_git() {
  local url
  url="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)"
  [[ "$url" =~ github\.com[:/]([^/]+)/([^/]+)$ ]] || return 0
  echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]%.git}"
}

# Retries a command; used where Azure RBAC changes need a minute to propagate.
retry() {
  local attempts="$1" delay="$2"
  shift 2
  local i
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then
      return 0
    fi
    if ((i < attempts)); then
      warn "Attempt $i/$attempts failed, retrying in ${delay}s (role assignments can take a few minutes to propagate)..."
      sleep "$delay"
    fi
  done
  return 1
}

# Deterministic short hash used to make global names unique (same input -> same name).
short_hash() {
  local length="$1" input="$2"
  if command -v sha1sum >/dev/null 2>&1; then
    printf '%s' "$input" | sha1sum | cut -c1-"$length"
  else
    printf '%s' "$input" | shasum -a 1 | cut -c1-"$length"
  fi
}

# ----------------------------------------------------------------------------- checks

check_dependencies() {
  info "Checking required tools"
  local tool
  for tool in az gh terraform git; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is not installed. See docs/walkthrough.md > Before you start."
  done
  ok "az, gh, terraform and git are installed"
}

check_logins() {
  info "Checking Azure and GitHub authentication"
  az account show --output none 2>/dev/null || die "Not logged in to Azure. Run: az login"
  # `gh auth status` fails if ANY stored account is invalid, so test the active github.com login directly.
  gh api user --jq .login >/dev/null 2>&1 || die "Not logged in to GitHub. Run: gh auth login --scopes workflow"
  ok "Azure CLI and GitHub CLI are authenticated"
}

# ----------------------------------------------------------------------------- inputs

select_subscription() {
  info "Selecting the Azure subscription"
  az account list --query "[?state=='Enabled'].{Name:name, SubscriptionId:id}" --output table
  local current
  current="$(az account show --query id --output tsv)"
  ask AZURE_SUBSCRIPTION_ID "Subscription ID to use" "$current"
  az account set --subscription "$AZURE_SUBSCRIPTION_ID" || die "Cannot select subscription $AZURE_SUBSCRIPTION_ID"
  AZURE_TENANT_ID="$(az account show --query tenantId --output tsv)"
  ok "Subscription $(az account show --query name --output tsv) ($AZURE_SUBSCRIPTION_ID)"
}

collect_inputs() {
  info "Project settings"
  # Defaults come from this repository's git remote: <owner>/<team>-rospin-infra -> <team>-rospin-apps.
  local git_owner="" git_repo=""
  read -r git_owner git_repo <<<"$(infra_repo_from_git)" || true
  ask GITHUB_OWNER "GitHub user or organization that owns both repositories" "${git_owner:-$(gh api user --jq .login)}"
  ask INFRA_REPO "Infra repository name" "${git_repo:-myteam-rospin-infra}"
  ask APPS_REPO "Apps repository name" "${INFRA_REPO%-infra}-apps"
  ask TEAM_ID "Team code (2-5 lowercase letters/digits, starts with a letter, used in all resource names)" ""

  # Azure for Students subscriptions only allow a few regions (policy "Allowed resource
  # deployment regions"). Offer an allowed region as the default and reject others early.
  local allowed_regions default_region="germanywestcentral"
  allowed_regions="$(allowed_locations)"
  if [[ -n "$allowed_regions" ]]; then
    info "This subscription only allows these regions: $(tr '\n' ' ' <<<"$allowed_regions")"
    grep -qx "$default_region" <<<"$allowed_regions" || default_region="$(head -n1 <<<"$allowed_regions")"
  fi
  ask AZURE_LOCATION "Azure region" "$default_region"
  if [[ -n "$allowed_regions" ]] && ! grep -qx "$AZURE_LOCATION" <<<"$allowed_regions"; then
    die "Region '$AZURE_LOCATION' is blocked by a policy on this subscription. Allowed: $(tr '\n' ' ' <<<"$allowed_regions")"
  fi

  PROJECT_NAME="${PROJECT_NAME:-rospin}"
  ACR_SKU="${ACR_SKU:-Basic}"

  [[ "$TEAM_ID" =~ ^[a-z][a-z0-9]{1,4}$ ]] || die "Team code must be 2-5 lowercase letters/digits, starting with a letter (got '$TEAM_ID')."
  az account list-locations --query "[?name=='$AZURE_LOCATION'] | [0].name" --output tsv | grep -qx "$AZURE_LOCATION" ||
    die "Unknown Azure region '$AZURE_LOCATION'. List regions with: az account list-locations -o table"

  # Names of the bootstrap resources (separate from the application resource group).
  STATE_RESOURCE_GROUP="rg-$PROJECT_NAME-$TEAM_ID-tfstate"
  STATE_STORAGE_ACCOUNT="sttf$PROJECT_NAME$TEAM_ID$(short_hash 6 "$AZURE_SUBSCRIPTION_ID-$TEAM_ID")"
  STATE_STORAGE_ACCOUNT="${STATE_STORAGE_ACCOUNT:0:24}"
  GITHUB_IDENTITY_NAME="github-actions-$PROJECT_NAME-$TEAM_ID"

  ok "State storage: $STATE_RESOURCE_GROUP / $STATE_STORAGE_ACCOUNT / $STATE_CONTAINER"
}

# Prints the regions allowed by an "allowed locations" policy assignment, one per line (empty if none).
allowed_locations() {
  az policy assignment list --disable-scope-strict-match \
    --query "[].parameters.listOfAllowedLocations.value[]" --output tsv 2>/dev/null | sort -u
}

# ----------------------------------------------------------------------------- preflight (read-only)
#
# Each check prints ✓ (fine) or ! (problem + what to do). Results are kept in PREFLIGHT_*
# variables so the summary can recommend a path. Nothing is created or changed here.

readonly RBAC_ADMIN_ROLE_ID="f58310d9-a9f6-439a-9e8d-f62e7b41a168" # Role Based Access Control Administrator
PREFLIGHT_PROBLEMS=0

problem() {
  warn "$*"
  PREFLIGHT_PROBLEMS=$((PREFLIGHT_PROBLEMS + 1))
}

# Classic OAuth tokens list their scopes; without "workflow" GitHub rejects pushes that
# touch .github/workflows. (Fine-grained tokens report no scopes and are not checked.)
check_github_scopes() {
  local scopes
  scopes="$(gh api user --include 2>/dev/null | tr -d '\r' | sed -n 's/^[Xx]-[Oo][Aa]uth-[Ss]copes: //p')"
  if [[ -z "$scopes" ]]; then
    return
  fi
  if grep -qw workflow <<<"$scopes"; then
    ok "GitHub login can push workflow files (scope: workflow)"
  else
    problem "Your GitHub login lacks the 'workflow' scope, so pushing workflow changes fails. Run: gh auth refresh --scopes workflow"
  fi
}

check_github_repositories() {
  local canonical
  # The Infra repository exists already: you created it from the template and cloned it.
  # GitHub redirects renamed repositories, but OIDC tokens carry the *current* name,
  # so always use the canonical owner/name reported by GitHub.
  if canonical="$(gh repo view "$GITHUB_OWNER/$INFRA_REPO" --json nameWithOwner --jq .nameWithOwner 2>/dev/null)"; then
    GITHUB_OWNER="${canonical%%/*}"
    INFRA_REPO="${canonical#*/}"
    ok "GitHub repository $canonical exists"
  else
    problem "GitHub repository $GITHUB_OWNER/$INFRA_REPO not found. Create it from the template first (see docs/walkthrough.md, Step 2)."
  fi
  if canonical="$(gh repo view "$GITHUB_OWNER/$APPS_REPO" --json nameWithOwner --jq .nameWithOwner 2>/dev/null)"; then
    APPS_REPO="${canonical#*/}"
    ok "GitHub repository $canonical exists"
  else
    ok "GitHub repository $GITHUB_OWNER/$APPS_REPO will be created from $APPS_TEMPLATE"
  fi
}

check_region() {
  check_container_apps_region
}

check_container_apps_region() {
  local aca_regions
  aca_regions="$(az provider show --namespace Microsoft.App --query "resourceTypes[?resourceType=='managedEnvironments'].locations[]" --output tsv 2>/dev/null |
    tr '[:upper:]' '[:lower:]' | tr -d ' ')"
  if [[ -z "$aca_regions" ]]; then
    warn "Could not read the Container Apps regions (fine; the apply will tell)."
  elif grep -qx "$AZURE_LOCATION" <<<"$aca_regions"; then
    ok "Region $AZURE_LOCATION supports Azure Container Apps"
  else
    problem "Region $AZURE_LOCATION does not offer Azure Container Apps. Choose another region (AZURE_LOCATION=...)."
  fi
}

# Object ID of the signed-in user, read from the "oid" claim of the Azure Resource Manager
# token. Avoids Microsoft Graph, which university tenants often block for students.
signed_in_user_object_id() {
  local payload
  payload="$(az account get-access-token --query accessToken --output tsv | cut -d. -f2 | tr '_-' '/+')"
  while ((${#payload} % 4)); do payload+="="; done
  { base64 -d <<<"$payload" 2>/dev/null || base64 -D <<<"$payload"; } | sed -n 's/.*"oid":"\([^"]*\)".*/\1/p'
}

check_role_assignment_rights() {
  [[ "$(az account show --query user.type --output tsv)" == "user" ]] ||
    die "Run this script as a user (az login), not as a service principal."
  SIGNED_IN_USER_ID="$(signed_in_user_object_id)"
  [[ -n "$SIGNED_IN_USER_ID" ]] || die "Could not read your object ID from the Azure CLI token. Run: az login"

  local assignments
  assignments="$(az role assignment list --assignee-object-id "$SIGNED_IN_USER_ID" --include-inherited --include-groups --fill-principal-name false \
    --scope "/subscriptions/$AZURE_SUBSCRIPTION_ID" \
    --query "[?roleDefinitionName=='Owner' || roleDefinitionName=='User Access Administrator' || roleDefinitionName=='Role Based Access Control Administrator'].{role:roleDefinitionName, condition:condition}" \
    --output tsv 2>/dev/null || true)"

  if [[ -z "$assignments" ]]; then
    problem "You are not Owner / User Access Administrator on this subscription: role assignments will fail. Ask your instructor to give you Owner on your subscription (docs/walkthrough.md > Common problems)."
    PREFLIGHT_CI_CAN_ASSIGN_ROLES=false
    return
  fi

  ok "You can create role assignments ($(cut -f1 <<<"$assignments" | sort -u | tr '\n' ' '))"
  # An unconstrained assignment wins; otherwise check whether the condition blocks delegating
  # the RBAC Administrator role (Microsoft's recommended "privileged roles" condition).
  if grep -qvE $'\t.+' <<<"$assignments" || ! grep -q "$RBAC_ADMIN_ROLE_ID" <<<"$assignments"; then
    PREFLIGHT_CI_CAN_ASSIGN_ROLES=true
    ok "GitHub Actions can be allowed to assign AcrPull (Terraform runs fully in CI)"
  else
    PREFLIGHT_CI_CAN_ASSIGN_ROLES=false
    warn "Your Owner role is constrained: it cannot delegate role management to GitHub Actions."
    warn "Not an error: the one Terraform apply that creates the apps will run on your laptop (docs/walkthrough.md, step 6c)."
  fi
}

check_resource_providers() {
  local provider state missing=()
  for provider in "${RESOURCE_PROVIDERS[@]}"; do
    state="$(az provider show --namespace "$provider" --query registrationState --output tsv 2>/dev/null || echo Unknown)"
    [[ "$state" == "Registered" ]] || missing+=("$provider")
  done
  if ((${#missing[@]} == 0)); then
    ok "Resource providers are registered"
  else
    ok "Resource providers to register (bootstrap does this): ${missing[*]}"
  fi
}

run_preflight() {
  info "Preflight checks (read-only)"
  check_github_scopes
  check_github_repositories
  check_region
  check_role_assignment_rights
  check_resource_providers
}

print_preflight_summary() {
  echo
  if ((PREFLIGHT_PROBLEMS > 0)); then
    printf '\033[1;31m%s problem(s) found.\033[0m Fix them (see the ! lines above) and run the check again.\n' "$PREFLIGHT_PROBLEMS"
    return 1
  fi
  printf '\033[1;32mPreflight passed.\033[0m Run ./bootstrap/bootstrap.sh (same answers) to set everything up.\n'
  if [[ "$PREFLIGHT_CI_CAN_ASSIGN_ROLES" == "false" ]]; then
    echo "Path: Terraform stage 3 (creating the apps) runs locally; everything else runs in GitHub Actions."
  else
    echo "Path: everything runs in GitHub Actions."
  fi
}

# ----------------------------------------------------------------------------- Azure resources

register_resource_providers() {
  info "Registering Azure resource providers (needed once per subscription)"
  local provider state
  for provider in "${RESOURCE_PROVIDERS[@]}"; do
    state="$(az provider show --namespace "$provider" --query registrationState --output tsv 2>/dev/null || echo Unknown)"
    if [[ "$state" != "Registered" ]]; then
      az provider register --namespace "$provider" --wait --output none ||
        MANUAL_STEPS+=("az provider register --namespace $provider --subscription $AZURE_SUBSCRIPTION_ID")
    fi
    ok "$provider"
  done
}

create_state_storage() {
  info "Creating Terraform state storage"
  if [[ "$(az group exists --name "$STATE_RESOURCE_GROUP")" == "true" ]]; then
    ok "Resource group $STATE_RESOURCE_GROUP already exists"
  else
    az group create --name "$STATE_RESOURCE_GROUP" --location "$AZURE_LOCATION" \
      --tags project="$PROJECT_NAME" owner="$TEAM_ID" purpose=terraform-state --output none
    ok "Resource group $STATE_RESOURCE_GROUP created"
  fi
  local state_location
  state_location="$(az group show --name "$STATE_RESOURCE_GROUP" --query location --output tsv)"

  if az storage account show --name "$STATE_STORAGE_ACCOUNT" --resource-group "$STATE_RESOURCE_GROUP" --output none 2>/dev/null; then
    ok "Storage account $STATE_STORAGE_ACCOUNT already exists"
  else
    # Shared-key access is disabled: state is accessed only with Entra ID + RBAC.
    az storage account create \
      --name "$STATE_STORAGE_ACCOUNT" \
      --resource-group "$STATE_RESOURCE_GROUP" \
      --location "$state_location" \
      --sku Standard_LRS \
      --kind StorageV2 \
      --min-tls-version TLS1_2 \
      --https-only true \
      --allow-blob-public-access false \
      --allow-shared-key-access false \
      --tags project="$PROJECT_NAME" owner="$TEAM_ID" purpose=terraform-state \
      --output none
    ok "Storage account $STATE_STORAGE_ACCOUNT created"
  fi
  STATE_STORAGE_ID="$(az storage account show --name "$STATE_STORAGE_ACCOUNT" --resource-group "$STATE_RESOURCE_GROUP" --query id --output tsv)"

  # Versioning + soft delete let you recover an overwritten or deleted state file.
  az storage account blob-service-properties update \
    --account-name "$STATE_STORAGE_ACCOUNT" --resource-group "$STATE_RESOURCE_GROUP" \
    --enable-versioning true --enable-delete-retention true --delete-retention-days 7 --output none
  ok "Blob versioning and 7-day soft delete enabled"

  # You need data-plane access to create the container and to run Terraform locally.
  assign_role "$SIGNED_IN_USER_ID" User "Storage Blob Data Contributor" "$STATE_STORAGE_ID"

  if retry 20 30 az storage container create --name "$STATE_CONTAINER" \
    --account-name "$STATE_STORAGE_ACCOUNT" --auth-mode login --output none 2>/dev/null; then
    ok "Blob container $STATE_CONTAINER"
  else
    die "Could not create container '$STATE_CONTAINER'. Check that you have 'Storage Blob Data Contributor' on $STATE_STORAGE_ACCOUNT."
  fi
}

# assign_role <principal-object-id> <User|ServicePrincipal> <role> <scope> [condition]
# Idempotent: does nothing when the same assignment (and condition) already exists;
# replaces it when only the condition changed (e.g. a role was added to ASSIGNABLE_ROLE_IDS).
assign_role() {
  local principal_id="$1" principal_type="$2" role="$3" scope="$4" condition="${5:-}"
  local existing_id existing_condition
  existing_id="$(az role assignment list --assignee-object-id "$principal_id" --fill-principal-name false --role "$role" --scope "$scope" --query "[0].id" --output tsv 2>/dev/null || true)"
  if [[ -n "$existing_id" ]]; then
    existing_condition="$(az role assignment list --assignee-object-id "$principal_id" --fill-principal-name false --role "$role" --scope "$scope" --query "[0].condition" --output tsv 2>/dev/null || true)"
    if [[ "$existing_condition" == "$condition" ]]; then
      ok "$role already assigned on $(basename "$scope")"
      return
    fi
    az role assignment delete --ids "$existing_id" --output none
    info "Updating the condition of $role"
  fi

  local args=(--assignee-object-id "$principal_id" --assignee-principal-type "$principal_type" --role "$role" --scope "$scope" --output none)
  if [[ -n "$condition" ]]; then
    args+=(--condition "$condition" --condition-version "2.0")
  fi

  if az role assignment create "${args[@]}" 2>/dev/null; then
    ok "$role assigned on $(basename "$scope")"
  else
    warn "Could not assign '$role' (insufficient permissions?)"
    local command="az role assignment create --assignee-object-id $principal_id --assignee-principal-type $principal_type --role \"$role\" --scope $scope"
    [[ -z "$condition" ]] || command+=" --condition-version 2.0 --condition \"$condition\""
    MANUAL_STEPS+=("$command")
  fi
}

# ----------------------------------------------------------------------------- identity

# A user-assigned managed identity is an Azure resource: creating it, its federated credentials
# and its role assignments uses only Azure Resource Manager, never Microsoft Entra permissions.
# It lives in the state resource group, so `terraform destroy` never touches it.
create_github_identity() {
  info "Creating the managed identity used by GitHub Actions"
  local ids
  ids="$(az identity create --resource-group "$STATE_RESOURCE_GROUP" --name "$GITHUB_IDENTITY_NAME" \
    --tags project="$PROJECT_NAME" owner="$TEAM_ID" purpose=github-actions \
    --query "join(' ', [clientId, principalId])" --output tsv)" ||
    die "Could not create managed identity $GITHUB_IDENTITY_NAME in $STATE_RESOURCE_GROUP."
  read -r AZURE_CLIENT_ID SP_OBJECT_ID <<<"$ids"
  ok "Managed identity $GITHUB_IDENTITY_NAME ($AZURE_CLIENT_ID)"
}

# GitHub Actions jobs on the main branch of <repo> may sign in as the managed identity.
# No secret is stored anywhere: Azure trusts the short-lived token GitHub issues.
#
# GitHub issues the token "subject" in one of two formats, depending on the repository:
#   repo:<owner>/<repo>:ref:refs/heads/main                              (classic)
#   repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/main         (with immutable IDs)
# Both are registered so login works either way.
add_federated_credentials() {
  local name="$1" repo="$2"
  local owner_id repo_id
  owner_id="$(gh api "users/$GITHUB_OWNER" --jq .id)"
  repo_id="$(gh api "repos/$GITHUB_OWNER/$repo" --jq .id)"
  add_federated_credential "$name" "repo:$GITHUB_OWNER/$repo:ref:refs/heads/main"
  add_federated_credential "$name-ids" "repo:$GITHUB_OWNER@$owner_id/$repo@$repo_id:ref:refs/heads/main"
}

add_federated_credential() {
  local name="$1" subject="$2"
  local identity=(--resource-group "$STATE_RESOURCE_GROUP" --identity-name "$GITHUB_IDENTITY_NAME")
  local current
  current="$(az identity federated-credential show "${identity[@]}" --name "$name" --query subject --output tsv 2>/dev/null || true)"
  if [[ "$current" == "$subject" ]]; then
    ok "Federated credential $name ($subject) already exists"
    return
  fi

  # create is a PUT: it also updates a credential whose subject changed (e.g. a renamed repository).
  if az identity federated-credential create "${identity[@]}" --name "$name" --issuer "$GITHUB_OIDC_ISSUER" \
    --subject "$subject" --audiences "$OIDC_AUDIENCE" --output none 2>/dev/null; then
    ok "Federated credential $name ($subject)"
  else
    warn "Could not add federated credential $name"
    MANUAL_STEPS+=("az identity federated-credential create --resource-group $STATE_RESOURCE_GROUP --identity-name $GITHUB_IDENTITY_NAME --name $name --issuer $GITHUB_OIDC_ISSUER --subject '$subject' --audiences $OIDC_AUDIENCE")
  fi
}

assign_github_roles() {
  info "Granting Azure roles to the GitHub Actions identity"
  local subscription_scope="/subscriptions/$AZURE_SUBSCRIPTION_ID"

  # Create the application resource group and its resources (Terraform, image deployments).
  assign_role "$SP_OBJECT_ID" ServicePrincipal "Contributor" "$subscription_scope"

  # Contributor cannot create role assignments. Terraform must grant AcrPull to the apps'
  # identity, so the identity may create/delete role assignments, but ONLY for the roles
  # listed in ASSIGNABLE_ROLE_IDS (an ABAC condition on the role assignment).
  local role_ids
  role_ids="$(IFS=,; echo "${ASSIGNABLE_ROLE_IDS[*]}")"
  local condition="((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$role_ids})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$role_ids}))"
  # Many tenants constrain Owner so it cannot delegate role-management roles (Microsoft's
  # recommended "privileged roles" condition). That is a security control, not an error:
  # the Terraform apply that creates role assignments then runs locally under your identity.
  local before=${#MANUAL_STEPS[@]}
  assign_role "$SP_OBJECT_ID" ServicePrincipal "Role Based Access Control Administrator" "$subscription_scope" "$condition"
  if ((${#MANUAL_STEPS[@]} > before)); then
    unset "MANUAL_STEPS[$before]"
    CI_CAN_ASSIGN_ROLES=false
    warn "GitHub Actions cannot create role assignments in this subscription."
    warn "The Terraform apply that creates the apps (AcrPull assignment) must run locally (docs/walkthrough.md, step 6c)."
  else
    CI_CAN_ASSIGN_ROLES=true
  fi

  # Read and write the Terraform state blob with Entra ID (no storage keys).
  assign_role "$SP_OBJECT_ID" ServicePrincipal "Storage Blob Data Contributor" "$STATE_STORAGE_ID"
}

# ----------------------------------------------------------------------------- Terraform

write_terraform_files() {
  info "Writing Terraform configuration files (git-ignored)"
  cat >"$TF_DIR/backend.hcl" <<EOF
# Generated by bootstrap/bootstrap.sh. Used with: terraform init -backend-config=backend.hcl
resource_group_name  = "$STATE_RESOURCE_GROUP"
storage_account_name = "$STATE_STORAGE_ACCOUNT"
EOF
  cat >"$TF_DIR/terraform.tfvars" <<EOF
# Generated by bootstrap/bootstrap.sh. CI uses the same values from GitHub repository variables.
project_name     = "$PROJECT_NAME"
team_id = "$TEAM_ID"
environment      = "dev"
location         = "$AZURE_LOCATION"
subscription_id  = "$AZURE_SUBSCRIPTION_ID"

acr_sku          = "$ACR_SKU"
EOF
  ok "terraform/environments/dev/backend.hcl"
  ok "terraform/environments/dev/terraform.tfvars"
}

terraform_init() {
  info "Initializing Terraform with the remote state backend"
  (cd "$TF_DIR" && retry 20 30 terraform init -input=false -reconfigure -backend-config=backend.hcl >/dev/null) ||
    die "terraform init failed. Re-run this script in a few minutes (RBAC propagation) or see docs/walkthrough.md > Common problems."
  ok "terraform init succeeded (state: $STATE_STORAGE_ACCOUNT/$STATE_CONTAINER/dev.tfstate)"
}

# Resource names come from Terraform itself (locals.tf), so they are defined in one place.
read_resource_names() {
  info "Reading resource names from the Terraform configuration"
  local names
  names="$(cd "$TF_DIR" && echo 'join(" ", [local.resource_group_name, local.acr_name, local.backend_app_name, local.frontend_app_name])' |
    terraform console | tr -d '"')"
  read -r APP_RESOURCE_GROUP ACR_NAME BACKEND_WEBAPP_NAME FRONTEND_WEBAPP_NAME <<<"$names"
  [[ -n "$FRONTEND_WEBAPP_NAME" ]] || die "Could not read resource names from Terraform."
  ok "Resource group $APP_RESOURCE_GROUP, registry $ACR_NAME"
  ok "Apps $BACKEND_WEBAPP_NAME, $FRONTEND_WEBAPP_NAME"
}

# ----------------------------------------------------------------------------- GitHub

# Creates your public Apps repository from the workshop template (and clones it next to this one).
ensure_apps_repo() {
  info "Preparing the Apps repository"
  if gh repo view "$GITHUB_OWNER/$APPS_REPO" >/dev/null 2>&1; then
    ok "$GITHUB_OWNER/$APPS_REPO already exists"
  else
    local parent
    parent="$(dirname "$REPO_ROOT")"
    (cd "$parent" && gh repo create "$GITHUB_OWNER/$APPS_REPO" --public --clone --template "$APPS_TEMPLATE") >/dev/null ||
      die "Could not create $GITHUB_OWNER/$APPS_REPO from $APPS_TEMPLATE."
    ok "Created $GITHUB_OWNER/$APPS_REPO from $APPS_TEMPLATE and cloned it to $parent/$APPS_REPO"
  fi
}

set_github_variable() {
  local repo="$1" name="$2" value="$3"
  gh variable set "$name" --repo "$GITHUB_OWNER/$repo" --body "$value" >/dev/null
}

configure_github_variables() {
  info "Setting GitHub repository variables (non-secret configuration)"
  local repo
  for repo in "$APPS_REPO" "$INFRA_REPO"; do
    set_github_variable "$repo" AZURE_CLIENT_ID "$AZURE_CLIENT_ID"
    set_github_variable "$repo" AZURE_TENANT_ID "$AZURE_TENANT_ID"
    set_github_variable "$repo" AZURE_SUBSCRIPTION_ID "$AZURE_SUBSCRIPTION_ID"
    set_github_variable "$repo" ACR_NAME "$ACR_NAME"
  done

  set_github_variable "$APPS_REPO" RESOURCE_GROUP "$APP_RESOURCE_GROUP"
  set_github_variable "$APPS_REPO" BACKEND_WEBAPP_NAME "$BACKEND_WEBAPP_NAME"
  set_github_variable "$APPS_REPO" FRONTEND_WEBAPP_NAME "$FRONTEND_WEBAPP_NAME"
  ok "$APPS_REPO: AZURE_*, ACR_NAME, RESOURCE_GROUP, BACKEND_WEBAPP_NAME, FRONTEND_WEBAPP_NAME"

  set_github_variable "$INFRA_REPO" PROJECT_NAME "$PROJECT_NAME"
  set_github_variable "$INFRA_REPO" TEAM_ID "$TEAM_ID"
  set_github_variable "$INFRA_REPO" AZURE_LOCATION "$AZURE_LOCATION"
  set_github_variable "$INFRA_REPO" ACR_SKU "$ACR_SKU"
  set_github_variable "$INFRA_REPO" TFSTATE_RESOURCE_GROUP "$STATE_RESOURCE_GROUP"
  set_github_variable "$INFRA_REPO" TFSTATE_STORAGE_ACCOUNT "$STATE_STORAGE_ACCOUNT"
  set_github_variable "$INFRA_REPO" CI_CAN_ASSIGN_ROLES "$CI_CAN_ASSIGN_ROLES"

  # First deployment creates only the registry. Never reset this once the apps exist,
  # otherwise the next Terraform run would delete them.
  if gh variable get CREATE_WEB_APPS --repo "$GITHUB_OWNER/$INFRA_REPO" >/dev/null 2>&1; then
    ok "$INFRA_REPO: CREATE_WEB_APPS already set to '$(gh variable get CREATE_WEB_APPS --repo "$GITHUB_OWNER/$INFRA_REPO")' (unchanged)"
  else
    set_github_variable "$INFRA_REPO" CREATE_WEB_APPS false
    ok "$INFRA_REPO: CREATE_WEB_APPS=false (first stage: registry only)"
  fi
  ok "$INFRA_REPO: AZURE_*, ACR_NAME, PROJECT_NAME, TEAM_ID, AZURE_LOCATION, ACR_SKU, TFSTATE_*, CI_CAN_ASSIGN_ROLES=$CI_CAN_ASSIGN_ROLES"
}

# ----------------------------------------------------------------------------- summary

print_summary() {
  if ((${#MANUAL_STEPS[@]} > 0)); then
    printf '\n\033[1;33mSome steps need someone with more Azure/Entra permissions (e.g. your instructor):\033[0m\n'
    printf '  %s\n' "${MANUAL_STEPS[@]}"
    printf '\nRe-run ./bootstrap/bootstrap.sh after they are done.\n'
    exit 2
  fi

  cat <<EOF

$(printf '[1;32m')Bootstrap complete.$(printf '[0m')

Next: docs/walkthrough.md, Step 6 (deploy). In short:
  1. gh workflow run terraform --repo $GITHUB_OWNER/$INFRA_REPO      (creates resource group + ACR)
  2. gh workflow run backend  --repo $GITHUB_OWNER/$APPS_REPO         (pushes the first images)
     gh workflow run frontend --repo $GITHUB_OWNER/$APPS_REPO
  3. gh variable set CREATE_WEB_APPS --body true --repo $GITHUB_OWNER/$INFRA_REPO
     then run the terraform workflow again                            (creates the Container Apps)$( [[ "$CI_CAN_ASSIGN_ROLES" == "false" ]] && printf '
     (your Owner role is constrained: run terraform apply locally for this step)' )
EOF
}

main() {
  local check_only=false
  case "${1:-}" in
    --check) check_only=true ;;
    "") ;;
    *) die "Unknown option '$1'. Usage: $0 [--check]" ;;
  esac

  check_dependencies
  check_logins
  load_settings
  select_subscription
  collect_inputs
  run_preflight
  if [[ "$check_only" == "true" ]]; then
    print_preflight_summary
    exit $?
  fi
  ((PREFLIGHT_PROBLEMS == 0)) || die "Preflight found $PREFLIGHT_PROBLEMS problem(s); fix them first (run with --check to see only the checks)."
  save_settings

  ensure_apps_repo
  register_resource_providers
  create_state_storage
  create_github_identity
  add_federated_credentials "github-apps-main" "$APPS_REPO"
  add_federated_credentials "github-infra-main" "$INFRA_REPO"
  assign_github_roles
  write_terraform_files
  terraform_init
  read_resource_names
  configure_github_variables
  print_summary
}

main "$@"
