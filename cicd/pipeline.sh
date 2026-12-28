#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="${REPO_DIR:-$HOME/piaas}"
BRANCH="${BRANCH:-main}"
NAMESPACE="nerds-app"
APP_NAME="nerds-web"
APP_DIR="web-openshift"
WATCH_PATHS=("web-openshift" "openshift")
FORCE_RUN="${1:-}"
SHORT_SHA=""

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
}

poll_and_fetch() {
  cd "$REPO_DIR"
  git fetch origin "$BRANCH" --quiet

  local local_sha remote_sha
  local_sha=$(git rev-parse HEAD)
  remote_sha=$(git rev-parse "origin/$BRANCH")

  if [[ "$FORCE_RUN" == "--force" ]]; then
    log "Stage 1 [FORCE]: Forced run requested for commit ${local_sha:0:7}."
    SHORT_SHA="${local_sha:0:7}"
    return 0
  fi

  if [[ "$local_sha" == "$remote_sha" ]]; then
    log "Stage 1 [POLL]: No new commits on origin/$BRANCH ($local_sha). Exiting."
    exit 0
  fi

  if ! git diff --name-only "$local_sha" "$remote_sha" -- "${WATCH_PATHS[@]}" | grep -q .; then
    log "Stage 1 [POLL]: New commit $remote_sha does not affect ${WATCH_PATHS[*]}. Fast-forwarding only."
    git pull --ff-only origin "$BRANCH" --quiet
    exit 0
  fi

  log "Stage 1 [FETCH]: Relevant changes detected ($local_sha -> $remote_sha). Pulling..."
  git pull --ff-only origin "$BRANCH" >&2
  SHORT_SHA="${remote_sha:0:7}"
}

build_and_push() {
  local tag="$1"
  local registry image_ref

  registry=$(oc get route default-route -n openshift-image-registry --template='{{ .spec.host }}')
  image_ref="${registry}/${NAMESPACE}/${APP_NAME}:${tag}"

  log "Stage 2 [BUILD]: Logging into $registry and building $image_ref with buildah..."
  buildah login -u kubeadmin -p "$(oc whoami -t)" --tls-verify=false "$registry" >/dev/null
  buildah bud -t "$image_ref" "${REPO_DIR}/${APP_DIR}"
  buildah push --tls-verify=false "$image_ref"
}

deploy_to_openshift() {
  local tag="$1"
  local internal_image="image-registry.openshift-image-registry.svc:5000/${NAMESPACE}/${APP_NAME}:${tag}"

  log "Stage 3 [DEPLOY]: Applying manifests and updating $APP_NAME to $internal_image..."
  oc apply -n "$NAMESPACE" -f "${REPO_DIR}/openshift/"
  oc set image -n "$NAMESPACE" "deployment/${APP_NAME}" "${APP_NAME}=${internal_image}"
  oc rollout status -n "$NAMESPACE" "deployment/${APP_NAME}" --timeout=120s
}

test_deployment() {
  local route_host url http_code body

  route_host=$(oc get route "$APP_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.host}')
  url="http://${route_host}/"

  log "Stage 4 [TEST]: Sending smoke-test request to $url..."
  body=$(curl -sS -w "\n%{http_code}" "$url")
  http_code=$(echo "$body" | tail -n1)

  if [[ "$http_code" -ne 200 ]] || ! echo "$body" | grep -q "Wild Cam Tracker"; then
    log "Stage 4 [FAIL]: Expected HTTP 200 and 'Wild Cam Tracker', got HTTP $http_code."
    exit 1
  fi

  log "Stage 4 [PASS]: Deployment verified (HTTP 200 OK)."
}

main() {
  eval "$(crc oc-env)"
  poll_and_fetch
  build_and_push "$SHORT_SHA"
  deploy_to_openshift "$SHORT_SHA"
  test_deployment
  log "Pipeline completed successfully for commit $SHORT_SHA."
}

main "$@"