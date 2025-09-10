# Kubernetes Upgrade Breaking-Change Checker

## This script automates the process by:
* Asking for a target Kubernetes version (e.g., 1.29).
* Detecting the active kubectl context (via kubectx/kubectl config current-context).
* Querying the cluster’s API discovery endpoints for resources marked as deprecated.
* Parsing deprecation warnings (e.g., “will be removed in v1.29”) and comparing against the target version.
* Listing any deprecated/removed APIs actually in use in the current cluster.
* Checking CRDs for deprecated versions.
* Optionally printing static upgrade heads-up notes (e.g., PSP removal in 1.25, feature-gate changes).

## Requirements
* kubectl
* jq
* Access to the target cluster via kubectl (proper RBAC permissions to list resources/CRDs).

