#!/usr/bin/env bash
# One-time Azure setup for Assignment 2, following the deployment guide, steps 1-7 and 9.
# After this, only the CD pipeline changes anything in Azure.
#
# Run it in Azure Cloud Shell (Bash), which has az, gh and sqlcmd, one section at a time,
# and read each section's output before running the next:
#
#     bash infra/setup.sh 1      # subscription, and the regions you may use
#     bash infra/setup.sh 2      # resource providers and the resource group
#     bash infra/setup.sh 3      # storage account with the static website (the UI)
#     bash infra/setup.sh 4      # SQL server, two serverless databases, one user per database
#     bash infra/setup.sh 5      # Container Apps environment and the two Container Apps
#     bash infra/setup.sh 6      # managed identity for the pipeline, with OIDC federated credentials
#     bash infra/setup.sh 7      # GitHub secrets and variables
#     bash infra/setup.sh 9      # Reader on the resource group for the professors
#
# (Step 8 of the guide is the CD workflow, .github/workflows/cd.yml.)
#
# Every section is safe to run again: it creates what is missing, brings settings back to the
# values below, and ends by printing what it created.
#
# Passwords are typed in, hidden (read -s), and never written to a file or to the shell history.
# To avoid typing the same password in sections 4, 5 and 7, set them once in the Cloud Shell
# session first; the sections then use them without asking:
#     read -rs SQL_ADMIN_PASSWORD; export SQL_ADMIN_PASSWORD
#     read -rs KPI_DB_PASSWORD; export KPI_DB_PASSWORD
#     read -rs ROUTING_DB_PASSWORD; export ROUTING_DB_PASSWORD
#
# Written for Bash. Names are always written as ${NAME}: in zsh, "repo:$GH_REPO:ref:..." loses
# characters, because zsh reads ":r" as a modifier.
set -euo pipefail

# ---------------------------------------------------------------------------------------------
# Settings. LOCATION and SQL_LOCATION come from section 1's list of allowed regions.
# ---------------------------------------------------------------------------------------------
SUBSCRIPTION="291a0bb2-2dcb-4ed6-b997-05dcbd0d2fd3"   # Azure for Students (IE University tenant), by id
LOCATION="switzerlandnorth"   # everything except the SQL server
SQL_LOCATION="denmarkeast"     # switzerlandnorth, italynorth and polandcentral refused new SQL
                               # servers for this subscription, and no allowed region offered the
                               # free database offer, so the SQL server is here, without it

PREFIX="jelaawar-ieu2023"
RG="rg-${PREFIX}"
UI_STORAGE="jelaawarieu2023ui"
ENV_NAME="${PREFIX}-env"
KPI_APP="${PREFIX}-kpi"
ROUTING_APP="${PREFIX}-routing"
SQL_SERVER="${PREFIX}-sqldb"
KPI_DB="${PREFIX}-kpi-db"
ROUTING_DB="${PREFIX}-routing-db"
IDENTITY="${PREFIX}-github"
GH_REPO="Jadelaawar42027/devops-teamManagement"

SQL_ADMIN_USER="jelaawar_sqladmin"
KPI_DB_USER="kpi_svc"
ROUTING_DB_USER="routing_svc"
PLACEHOLDER_IMAGE="mcr.microsoft.com/k8se/quickstart:latest"
PORT="8000"
PEER_TIMEOUT_S="2"
DB_CONNECT_RETRIES="10"
PROFESSORS=("amartini@faculty.ie.edu" "bserra@faculty.ie.edu")
FIREWALL_TEMP_RULE="setup-temp-my-ip"

# ---------------------------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------------------------
say() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

use_subscription() {
  az account set --subscription "${SUBSCRIPTION}"
}

need_location() {
  [ -n "${LOCATION}" ] || fail "LOCATION is empty: set it at the top of infra/setup.sh to a region from section 1."
}

need_sql_location() {
  [ -n "${SQL_LOCATION}" ] || fail "SQL_LOCATION is empty: set it at the top of infra/setup.sh (usually the same as LOCATION)."
}

# read_secret NAME "prompt": uses $NAME if it is already set in the environment, otherwise asks
# twice, hidden, and checks both entries match.
read_secret() {
  local name="$1" prompt="$2" first second
  if [ -n "${!name:-}" ]; then
    return 0
  fi
  read -rsp "${prompt}: " first; echo
  read -rsp "Again, to check: " second; echo
  [ -n "${first}" ] || fail "${name} is empty."
  [ "${first}" = "${second}" ] || fail "the two entries for ${name} differ."
  printf -v "${name}" '%s' "${first}"
}

# Azure SQL rule: at least 8 characters and three of upper case, lower case, digits, symbols.
check_password_strength() {
  local name="$1" value="${!1}" classes=0
  [ "${#value}" -ge 8 ] || fail "${name} must have at least 8 characters."
  [[ "${value}" =~ [A-Z] ]] && classes=$((classes + 1))
  [[ "${value}" =~ [a-z] ]] && classes=$((classes + 1))
  [[ "${value}" =~ [0-9] ]] && classes=$((classes + 1))
  [[ "${value}" =~ [^A-Za-z0-9] ]] && classes=$((classes + 1))
  [ "${classes}" -ge 3 ] || fail "${name} needs three of: upper case, lower case, digits, symbols."
}

# The password goes into DATABASE_URL, so characters such as @ : / must be percent-encoded.
# db.py decodes them again. The value is passed through the environment, not the command line.
urlencode() {
  VALUE="$1" python3 -c 'import os, urllib.parse; print(urllib.parse.quote(os.environ["VALUE"], safe=""))'
}

database_url() {
  local user="$1" password="$2" database="$3"
  printf 'mssql://%s:%s@%s.database.windows.net:1433/%s' "${user}" "$(urlencode "${password}")" "${SQL_SERVER}" "${database}"
}

ui_origin() {
  # the static website endpoint without its trailing slash: exactly what the browser sends as Origin
  local endpoint
  endpoint=$(az storage account show --name "${UI_STORAGE}" --resource-group "${RG}" --query primaryEndpoints.web -o tsv)
  [ -n "${endpoint}" ] || fail "storage account ${UI_STORAGE} has no web endpoint: run section 3 first."
  printf '%s' "${endpoint%/}"
}

# ---------------------------------------------------------------------------------------------
# 1. Subscription and region
# ---------------------------------------------------------------------------------------------
section_1() {
  say "Your subscriptions"
  az account list --query "[].{name:name, id:id, state:state, default:isDefault}" -o table

  say "Selecting '${SUBSCRIPTION}'"
  use_subscription
  az account show --query "{name:name, id:id, tenant:tenantId, user:user.name}" -o table

  say "Regions this subscription allows (policy 'Allowed resource deployment regions')"
  # --disable-scope-strict-match also lists policies assigned above the subscription, which is
  # where Azure for Students puts this one
  local regions
  regions=$(az policy assignment list --disable-scope-strict-match \
    --query "[?displayName=='Allowed resource deployment regions'].parameters.listOfAllowedLocations.value | [0]" \
    -o tsv | tr '\t' '\n')
  if [ -n "${regions}" ]; then
    echo "${regions}"
  else
    echo "  (no assignment with exactly that name; all assignments and their parameters follow)"
    az policy assignment list --disable-scope-strict-match --query "[].{name:displayName, parameters:parameters}" -o json
  fi

  cat <<EOF

Done: subscription '${SUBSCRIPTION}' selected.
Next: pick ONE region from the list above, set LOCATION (and SQL_LOCATION, usually the same)
at the top of infra/setup.sh, then run section 2. Do not use a region that is not on the list.
EOF
}

# ---------------------------------------------------------------------------------------------
# 2. Resource providers and the resource group
# ---------------------------------------------------------------------------------------------
section_2() {
  need_location
  use_subscription
  local providers=(Microsoft.App Microsoft.OperationalInsights Microsoft.Sql Microsoft.Storage Microsoft.ManagedIdentity)

  say "Registering resource providers (takes a few minutes the first time)"
  for ns in "${providers[@]}"; do
    az provider register --namespace "${ns}" --output none
  done

  local deadline=$((SECONDS + 900)) pending
  while :; do
    pending=()
    for ns in "${providers[@]}"; do
      state=$(az provider show --namespace "${ns}" --query registrationState -o tsv)
      [ "${state}" = "Registered" ] || pending+=("${ns}=${state}")
    done
    [ "${#pending[@]}" -eq 0 ] && break
    [ "${SECONDS}" -lt "${deadline}" ] || fail "still not registered after 15 minutes: ${pending[*]}"
    echo "  waiting: ${pending[*]}"
    sleep 15
  done

  say "Resource group ${RG} in ${LOCATION}"
  az group create --name "${RG}" --location "${LOCATION}" --output none

  say "Done: providers registered, resource group ready"
  for ns in "${providers[@]}"; do
    printf '  %-32s %s\n' "${ns}" "$(az provider show --namespace "${ns}" --query registrationState -o tsv)"
  done
  az group show --name "${RG}" --query "{name:name, location:location, state:properties.provisioningState}" -o table
}

# ---------------------------------------------------------------------------------------------
# 3. The UI: a storage account with a static website
# ---------------------------------------------------------------------------------------------
section_3() {
  need_location
  use_subscription

  say "Storage account ${UI_STORAGE} (StorageV2, Standard_LRS)"
  if az storage account show --name "${UI_STORAGE}" --resource-group "${RG}" --output none 2>/dev/null; then
    echo "  already exists"
  else
    available=$(az storage account check-name --name "${UI_STORAGE}" --query nameAvailable -o tsv)
    [ "${available}" = "true" ] || fail "the name ${UI_STORAGE} is taken in Azure: add a digit (e.g. ${UI_STORAGE}1), set UI_STORAGE here and in system.yaml, and run section 3 again."
    az storage account create --name "${UI_STORAGE}" --resource-group "${RG}" --location "${LOCATION}" \
      --kind StorageV2 --sku Standard_LRS --min-tls-version TLS1_2 --output none
  fi

  say "Static website, index document index.html"
  # with the account key, so no extra role assignment is needed for this one call
  key=$(az storage account keys list --account-name "${UI_STORAGE}" --resource-group "${RG}" --query "[0].value" -o tsv)
  az storage blob service-properties update --account-name "${UI_STORAGE}" --account-key "${key}" \
    --static-website --index-document index.html --output none

  say "Done"
  az storage account show --name "${UI_STORAGE}" --resource-group "${RG}" \
    --query "{name:name, kind:kind, sku:sku.name, location:location}" -o table
  echo
  echo "Web endpoint (the system's public URL, and the only origin the services accept):"
  echo "  $(ui_origin)"
  echo "Put it in system.yaml (public_url) and in the README's live URL."
}

# ---------------------------------------------------------------------------------------------
# 4. SQL server, two serverless databases, one contained user per database
# ---------------------------------------------------------------------------------------------
section_4() {
  need_sql_location
  use_subscription
  command -v sqlcmd >/dev/null || fail "sqlcmd not found (Azure Cloud Shell has it)."

  read_secret SQL_ADMIN_PASSWORD "SQL server admin password (${SQL_ADMIN_USER})"
  read_secret KPI_DB_PASSWORD "Password for the kpi database user (${KPI_DB_USER})"
  read_secret ROUTING_DB_PASSWORD "Password for the routing database user (${ROUTING_DB_USER})"
  for name in SQL_ADMIN_PASSWORD KPI_DB_PASSWORD ROUTING_DB_PASSWORD; do
    check_password_strength "${name}"
  done

  say "SQL server ${SQL_SERVER} in ${SQL_LOCATION}"
  if az sql server show --name "${SQL_SERVER}" --resource-group "${RG}" --output none 2>/dev/null; then
    # setting the admin password again keeps a re-run consistent with what was typed above
    az sql server update --name "${SQL_SERVER}" --resource-group "${RG}" \
      --admin-password "${SQL_ADMIN_PASSWORD}" --output none
    echo "  already exists (admin password set to the one typed above)"
  else
    az sql server create --name "${SQL_SERVER}" --resource-group "${RG}" --location "${SQL_LOCATION}" \
      --admin-user "${SQL_ADMIN_USER}" --admin-password "${SQL_ADMIN_PASSWORD}" --output none
  fi

  # General Purpose, serverless, Gen5, 0.5-1 vCore, locally redundant backups, auto-pause and
  # 2 GB, as the brief asks. Not on the free offer: belgiumcentral and denmarkeast, the only
  # allowed regions that accepted a new SQL server, answered "Provisioning of free limit database
  # is not supported", so the databases are paid from the Azure for Students credit. 60 minutes is the shortest auto-pause Azure accepts
  # for GP_S_Gen5_1 here (15, 20, 30 and 45 were refused).
  for db in "${KPI_DB}" "${ROUTING_DB}"; do
    say "Database ${db} (serverless, auto-pause 60 min, 2 GB)"
    if az sql db show --name "${db}" --server "${SQL_SERVER}" --resource-group "${RG}" --output none 2>/dev/null; then
      echo "  already exists"
    else
      az sql db create --name "${db}" --server "${SQL_SERVER}" --resource-group "${RG}" \
        --edition GeneralPurpose --compute-model Serverless --family Gen5 \
        --min-capacity 0.5 --capacity 1 \
        --backup-storage-redundancy Local \
        --auto-pause-delay 60 --max-size 2GB \
        --output none \
        || fail "creating ${db} failed: read the error above. A region that refuses the server or the database needs another SQL_LOCATION from section 1's list."
    fi
  done

  say "Firewall: allow Azure services (the Container Apps)"
  az sql server firewall-rule create --server "${SQL_SERVER}" --resource-group "${RG}" \
    --name AllowAllWindowsAzureIps --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0 --output none

  local my_ip sql_file
  my_ip=$(curl -fsS https://api.ipify.org)
  say "Firewall: temporary rule for this machine (${my_ip}), deleted again at the end"
  sql_file=$(mktemp)
  chmod 600 "${sql_file}"
  # whatever happens below, the temporary rule and the file with the password go away
  trap 'rm -f "${sql_file}"; az sql server firewall-rule delete --server "${SQL_SERVER}" --resource-group "${RG}" --name "${FIREWALL_TEMP_RULE}" --output none 2>/dev/null || true' EXIT
  az sql server firewall-rule create --server "${SQL_SERVER}" --resource-group "${RG}" \
    --name "${FIREWALL_TEMP_RULE}" --start-ip-address "${my_ip}" --end-ip-address "${my_ip}" --output none

  create_db_user "${KPI_DB}" "${KPI_DB_USER}" "${KPI_DB_PASSWORD}" "${sql_file}"
  create_db_user "${ROUTING_DB}" "${ROUTING_DB_USER}" "${ROUTING_DB_PASSWORD}" "${sql_file}"

  say "Firewall: deleting the temporary rule"
  az sql server firewall-rule delete --server "${SQL_SERVER}" --resource-group "${RG}" \
    --name "${FIREWALL_TEMP_RULE}" --output none
  rm -f "${sql_file}"
  trap - EXIT

  say "Done"
  az sql server show --name "${SQL_SERVER}" --resource-group "${RG}" \
    --query "{server:fullyQualifiedDomainName, location:location, admin:administratorLogin}" -o table
  az sql db list --server "${SQL_SERVER}" --resource-group "${RG}" \
    --query "[?name!='master'].{database:name, sku:currentServiceObjectiveName, minVcores:minCapacity, autoPauseMin:autoPauseDelay, maxBytes:to_string(maxSizeBytes), backups:currentBackupStorageRedundancy}" -o table
  az sql server firewall-rule list --server "${SQL_SERVER}" --resource-group "${RG}" \
    --query "[].{rule:name, from:startIpAddress, to:endIpAddress}" -o table
  echo "Users: ${KPI_DB_USER} in ${KPI_DB}, ${ROUTING_DB_USER} in ${ROUTING_DB} (db_ddladmin, db_datareader, db_datawriter)."
  echo "Keep the admin password in your password manager; nothing in the pipeline uses it."
}

# create_db_user DATABASE USER PASSWORD SQL_FILE: a contained user (it exists only inside its
# database, with its own password), which can run migrations and read and write data, nothing else.
create_db_user() {
  local db="$1" user="$2" password="$3" sql_file="$4" quoted attempt
  quoted=${password//\'/\'\'}   # inside a T-SQL string, a quote is written twice
  cat > "${sql_file}" <<SQL
IF USER_ID(N'${user}') IS NULL
    CREATE USER [${user}] WITH PASSWORD = N'${quoted}';
ELSE
    ALTER USER [${user}] WITH PASSWORD = N'${quoted}';
IF IS_ROLEMEMBER(N'db_ddladmin', N'${user}') = 0 ALTER ROLE db_ddladmin ADD MEMBER [${user}];
IF IS_ROLEMEMBER(N'db_datareader', N'${user}') = 0 ALTER ROLE db_datareader ADD MEMBER [${user}];
IF IS_ROLEMEMBER(N'db_datawriter', N'${user}') = 0 ALTER ROLE db_datawriter ADD MEMBER [${user}];
SELECT r.name AS role_of_${user}
FROM sys.database_role_members AS m
JOIN sys.database_principals AS r ON r.principal_id = m.role_principal_id
JOIN sys.database_principals AS u ON u.principal_id = m.member_principal_id
WHERE u.name = N'${user}';
SQL
  say "User ${user} in ${db}"
  # a new firewall rule takes a moment, and a paused database answers 40613 while it resumes
  for attempt in 1 2 3 4 5 6; do
    if SQLCMDPASSWORD="${SQL_ADMIN_PASSWORD}" sqlcmd -S "${SQL_SERVER}.database.windows.net" -d "${db}" \
      -U "${SQL_ADMIN_USER}" -l 60 -b -i "${sql_file}"; then
      return 0
    fi
    echo "  attempt ${attempt} failed (firewall not active yet, or the database is resuming); retrying in 20 s"
    sleep 20
  done
  fail "could not create ${user} in ${db}"
}

# ---------------------------------------------------------------------------------------------
# 5. Container Apps environment and one Container App per service
# ---------------------------------------------------------------------------------------------
section_5() {
  need_location
  use_subscription
  read_secret KPI_DB_PASSWORD "Password of the kpi database user (${KPI_DB_USER}), as in section 4"
  read_secret ROUTING_DB_PASSWORD "Password of the routing database user (${ROUTING_DB_USER}), as in section 4"

  az extension add --name containerapp --upgrade --only-show-errors

  say "Container Apps environment ${ENV_NAME} (Consumption; Azure also creates its Log Analytics workspace)"
  if az containerapp env show --name "${ENV_NAME}" --resource-group "${RG}" --output none 2>/dev/null; then
    echo "  already exists"
  else
    az containerapp env create --name "${ENV_NAME}" --resource-group "${RG}" --location "${LOCATION}" --output none
  fi

  # The FQDN of an app with external ingress is <app>.<environment default domain>, so each app
  # can be given the other's URL before the other exists.
  local domain origin kpi_url routing_url
  domain=$(az containerapp env show --name "${ENV_NAME}" --resource-group "${RG}" --query properties.defaultDomain -o tsv)
  kpi_url="https://${KPI_APP}.${domain}"
  routing_url="https://${ROUTING_APP}.${domain}"
  origin=$(ui_origin)

  create_or_update_app "${KPI_APP}" \
    "$(database_url "${KPI_DB_USER}" "${KPI_DB_PASSWORD}" "${KPI_DB}")" \
    "ROUTING_URL=${routing_url}" "ROUTING_TIMEOUT_S=${PEER_TIMEOUT_S}" "CORS_ORIGINS=${origin}"
  create_or_update_app "${ROUTING_APP}" \
    "$(database_url "${ROUTING_DB_USER}" "${ROUTING_DB_PASSWORD}" "${ROUTING_DB}")" \
    "KPI_URL=${kpi_url}" "KPI_TIMEOUT_S=${PEER_TIMEOUT_S}" "CORS_ORIGINS=${origin}"

  say "Done"
  az containerapp list --resource-group "${RG}" \
    --query "[].{app:name, url:properties.configuration.ingress.fqdn, external:properties.configuration.ingress.external, port:properties.configuration.ingress.targetPort, min:properties.template.scale.minReplicas, max:properties.template.scale.maxReplicas, image:properties.template.containers[0].image}" -o table
  echo "CORS is allowed in the services' code for ${origin} only. Ingress CORS stays off on purpose."
  echo "Both apps run the placeholder image until the first CD run replaces it."
}

# create_or_update_app APP DATABASE_URL KEY=VALUE...: the app with the settings every app shares,
# plus the extra variables given. On a re-run the image is left alone (the pipeline owns it).
create_or_update_app() {
  local app="$1" db_url="$2"
  shift 2
  local env_vars=("PORT=${PORT}" "DATABASE_URL=secretref:database-url" "SEED_DEMO=1" "DB_CONNECT_RETRIES=${DB_CONNECT_RETRIES}" "$@")

  say "Container App ${app}"
  if az containerapp show --name "${app}" --resource-group "${RG}" --output none 2>/dev/null; then
    az containerapp secret set --name "${app}" --resource-group "${RG}" --secrets "database-url=${db_url}" --output none
    az containerapp ingress update --name "${app}" --resource-group "${RG}" --type external --target-port "${PORT}" --output none
    az containerapp update --name "${app}" --resource-group "${RG}" \
      --min-replicas 0 --max-replicas 1 --cpu 0.25 --memory 0.5Gi \
      --set-env-vars "${env_vars[@]}" --output none
    echo "  already existed: secret, ingress, scale and variables set again"
  else
    az containerapp create --name "${app}" --resource-group "${RG}" --environment "${ENV_NAME}" \
      --image "${PLACEHOLDER_IMAGE}" \
      --ingress external --target-port "${PORT}" \
      --min-replicas 0 --max-replicas 1 --cpu 0.25 --memory 0.5Gi \
      --secrets "database-url=${db_url}" \
      --env-vars "${env_vars[@]}" \
      --output none
  fi
}

# ---------------------------------------------------------------------------------------------
# 6. The pipeline's identity: a user-assigned managed identity, signed in through OIDC
# ---------------------------------------------------------------------------------------------
section_6() {
  need_location
  use_subscription
  gh auth status >/dev/null 2>&1 || fail "gh is not signed in: run gh auth login, then this section again."

  say "Managed identity ${IDENTITY}"
  az identity create --name "${IDENTITY}" --resource-group "${RG}" --location "${LOCATION}" --output none
  local client_id principal_id rg_id
  client_id=$(az identity show --name "${IDENTITY}" --resource-group "${RG}" --query clientId -o tsv)
  principal_id=$(az identity show --name "${IDENTITY}" --resource-group "${RG}" --query principalId -o tsv)
  rg_id=$(az group show --name "${RG}" --query id -o tsv)

  say "Contributor on ${RG} only"
  # filtered on the object id in the query: --assignee would look the identity up in Entra ID,
  # which fails for a minute after it is created
  if [ "$(az role assignment list --scope "${rg_id}" --role Contributor --query "length([?principalId=='${principal_id}'])" -o tsv 2>/dev/null || echo 0)" -gt 0 ] 2>/dev/null; then
    echo "  already assigned"
  else
    # a brand-new identity can take a minute to be visible to role assignments
    for attempt in 1 2 3 4 5 6; do
      if az role assignment create --assignee-object-id "${principal_id}" --assignee-principal-type ServicePrincipal \
        --role Contributor --scope "${rg_id}" --output none; then
        break
      fi
      [ "${attempt}" -lt 6 ] || fail "could not assign Contributor to ${IDENTITY}"
      echo "  identity not visible yet; retrying in 20 s"
      sleep 20
    done
  fi

  # GitHub's token names the repository either by name or by numeric ids, depending on the
  # repository's settings. Both subjects are registered, from GitHub's own spelling of the name
  # (the match is exact and case-sensitive).
  local full_name owner repo owner_id repo_id subject_names subject_ids
  full_name=$(gh api "repos/${GH_REPO}" --jq .full_name)
  owner_id=$(gh api "repos/${GH_REPO}" --jq .owner.id)
  repo_id=$(gh api "repos/${GH_REPO}" --jq .id)
  owner=${full_name%%/*}
  repo=${full_name#*/}
  subject_names="repo:${full_name}:ref:refs/heads/main"
  subject_ids="repo:${owner}@${owner_id}/${repo}@${repo_id}:ref:refs/heads/main"

  federated_credential github-main "${subject_names}"
  federated_credential github-main-ids "${subject_ids}"

  say "Done"
  echo "Identity ${IDENTITY}: client id ${client_id}"
  az role assignment list --scope "${rg_id}" --query "[?principalId=='${principal_id}'].{role:roleDefinitionName, scope:scope}" -o table
  az identity federated-credential list --identity-name "${IDENTITY}" --resource-group "${RG}" \
    --query "[].{name:name, subject:subject, issuer:issuer, audience:audiences[0]}" -o table
  echo "If azure/login later says 'No matching federated identity record', its error shows the subject"
  echo "GitHub sent: compare it with the list above."
}

federated_credential() {
  local name="$1" subject="$2" action=create
  if az identity federated-credential show --name "${name}" --identity-name "${IDENTITY}" --resource-group "${RG}" --output none 2>/dev/null; then
    action=update
  fi
  say "Federated credential ${name} (${action}): ${subject}"
  az identity federated-credential "${action}" --name "${name}" --identity-name "${IDENTITY}" --resource-group "${RG}" \
    --issuer "https://token.actions.githubusercontent.com" \
    --subject "${subject}" \
    --audiences "api://AzureADTokenExchange" \
    --output none
}

# ---------------------------------------------------------------------------------------------
# 7. GitHub secrets and variables
# ---------------------------------------------------------------------------------------------
section_7() {
  use_subscription
  gh auth status >/dev/null 2>&1 || fail "gh is not signed in: run gh auth login, then this section again."
  read_secret KPI_DB_PASSWORD "Password of the kpi database user (${KPI_DB_USER}), as in section 4"
  read_secret ROUTING_DB_PASSWORD "Password of the routing database user (${ROUTING_DB_USER}), as in section 4"

  local client_id tenant_id subscription_id
  client_id=$(az identity show --name "${IDENTITY}" --resource-group "${RG}" --query clientId -o tsv)
  tenant_id=$(az account show --query tenantId -o tsv)
  subscription_id=$(az account show --query id -o tsv)

  say "Secrets in ${GH_REPO}"
  # values go in on stdin, so they never appear on a command line
  printf '%s' "${client_id}" | gh secret set AZURE_CLIENT_ID --repo "${GH_REPO}"
  printf '%s' "${tenant_id}" | gh secret set AZURE_TENANT_ID --repo "${GH_REPO}"
  printf '%s' "${subscription_id}" | gh secret set AZURE_SUBSCRIPTION_ID --repo "${GH_REPO}"
  printf '%s' "${KPI_DB_PASSWORD}" | gh secret set KPI_DB_PASSWORD --repo "${GH_REPO}"
  printf '%s' "${ROUTING_DB_PASSWORD}" | gh secret set ROUTING_DB_PASSWORD --repo "${GH_REPO}"

  say "Variables in ${GH_REPO}"
  gh variable set PREFIX --repo "${GH_REPO}" --body "${PREFIX}"
  gh variable set RESOURCE_GROUP --repo "${GH_REPO}" --body "${RG}"
  gh variable set UI_STORAGE --repo "${GH_REPO}" --body "${UI_STORAGE}"

  say "Done"
  gh secret list --repo "${GH_REPO}"
  gh variable list --repo "${GH_REPO}"
}

# ---------------------------------------------------------------------------------------------
# 9. Read access for the professors
# ---------------------------------------------------------------------------------------------
section_9() {
  use_subscription
  local rg_id
  rg_id=$(az group show --name "${RG}" --query id -o tsv)
  for person in "${PROFESSORS[@]}"; do
    say "Reader on ${RG} for ${person}"
    if [ "$(az role assignment list --assignee "${person}" --scope "${rg_id}" --role Reader --query "length(@)" -o tsv 2>/dev/null || echo 0)" != "0" ]; then
      echo "  already assigned"
    else
      az role assignment create --assignee "${person}" --role Reader --scope "${rg_id}" --output none
    fi
  done

  say "Done"
  az role assignment list --scope "${rg_id}" --query "[].{who:principalName, role:roleDefinitionName}" -o table
}

# ---------------------------------------------------------------------------------------------
case "${1:-}" in
  1|2|3|4|5|6|7|9) "section_$1" ;;
  *)
    echo "usage: bash infra/setup.sh <section>   (1, 2, 3, 4, 5, 6, 7 or 9; one at a time, in order)" >&2
    exit 2
    ;;
esac
