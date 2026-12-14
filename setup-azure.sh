#!/usr/bin/env bash
set -euo pipefail

# >>> EDIT THIS: your GitHub repo as OWNER/REPO
REPO="OWNER/REPO"

az login

SUB_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)

# Register the Azure services Terraform will use
for NS in Microsoft.Compute Microsoft.Network Microsoft.Storage; do
  az provider register --namespace "$NS"
done

# App registration + service principal (reuses it if it already exists)
APP_ID=$(az ad app list --display-name github-release --query "[0].appId" -o tsv)
if [ -z "$APP_ID" ]; then
  APP_ID=$(az ad app create --display-name github-release --query appId -o tsv)
  az ad sp create --id "$APP_ID" -o none
  sleep 20   # wait for Azure AD to propagate
  az role assignment create --assignee "$APP_ID" --role Contributor \
    --scope "/subscriptions/$SUB_ID" -o none
fi

# Let GitHub log in as that app, one credential per environment
for ENVNAME in production staging; do
  az ad app federated-credential create --id "$APP_ID" --parameters "{
    \"name\": \"github-$ENVNAME\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"repo:$REPO:environment:$ENVNAME\",
    \"audiences\": [\"api://AzureADTokenExchange\"]
  }" -o none || echo "Credential for $ENVNAME may already exist, continuing"
done

# SSH key (private key goes to GitHub, then remove local copies)
if [ ! -f deploy_key ]; then
  ssh-keygen -t ed25519 -N "" -f ./deploy_key -q
fi

# Save everything to GitHub (needs GitHub CLI: gh auth login)
gh secret set AZURE_CLIENT_ID       --repo "$REPO" --body "$APP_ID"
gh secret set AZURE_TENANT_ID       --repo "$REPO" --body "$TENANT_ID"
gh secret set AZURE_SUBSCRIPTION_ID --repo "$REPO" --body "$SUB_ID"
gh secret set SSH_PRIVATE_KEY       --repo "$REPO" < deploy_key

# Create the GitHub environments the pipeline uses
gh api -X PUT "repos/$REPO/environments/production" -o /dev/null
gh api -X PUT "repos/$REPO/environments/staging" -o /dev/null

echo
echo "Done. Client ID: $APP_ID"
echo "Delete deploy_key and deploy_key.pub when finished. NEVER commit them."
echo "Add BACKEND_ENV manually if your backend uses env vars: gh secret set BACKEND_ENV --repo $REPO < backend.env"
