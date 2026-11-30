#!/usr/bin/env bats
#
# Multi-AZ acceptance test: examples/ha-raft.yaml + examples/overlays/multi-az.yaml
# on a kind cluster with three labelled zones (test/kind/multi-az.yaml).
#
#   kind create cluster --name openbao-maz --config test/kind/multi-az.yaml
#   bats test/acceptance/server-ha-raft-multi-az.bats
#
# Checks:
#   1. placement: one voter per zone, one per node;
#   2. loss of the leader's zone (its kind nodes are stopped with docker):
#      the remaining voters keep quorum, elect a new leader, and serve reads
#      and writes;
#   3. the zone comes back: the failed member restarts on its own zonal
#      volume, is unsealed, catches up, and the cluster has 3 healthy voters;
#   4. fewer than 3 eligible zones: the third pod stays Pending instead of
#      being packed into an already used zone.
#
# TLS is disabled so the test does not need cert-manager. Manual Shamir
# unseal (1 key) is used, so step 3 also checks the manual unseal path.
# Requires docker access to the kind node containers (KIND_NODE_RUNTIME,
# default docker; podman also works).

load _helpers

RUNTIME=${KIND_NODE_RUNTIME:-docker}

examples_dir() {
  echo ${BATS_TEST_DIRNAME}/../../examples
}

install_multi_az() {
  helm install "$(name_prefix)" "$(chart_dir)" \
    -f "$(examples_dir)/ha-raft.yaml" \
    -f "$(examples_dir)/overlays/multi-az.yaml" \
    --set global.tlsDisable=true \
    --set server.updateStrategyType=OnDelete "$@"
}

# zone_of_pod <pod>: prints the topology.kubernetes.io/zone of the pod's node.
zone_of_pod() {
  local node=$(kubectl get pod "$1" -o jsonpath='{.spec.nodeName}')
  kubectl get node "$node" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}'
}

nodes_in_zone() {
  kubectl get nodes -l "topology.kubernetes.io/zone=$1" -o jsonpath='{.items[*].metadata.name}'
}

# bao_on <pod> <args...>: runs bao with the root token on a pod.
bao_on() {
  local pod=$1; shift
  kubectl exec "$pod" -- env BAO_TOKEN="${ROOT_TOKEN}" bao "$@"
}

# leader_of <pod>: leader node id as seen by <pod>, empty if none.
leader_of() {
  bao_on "$1" operator raft list-peers -format=json 2>/dev/null |
    jq -r '.data.config.servers[] | select(.leader == true) | .node_id' 2>/dev/null
}

unseal() {
  kubectl exec "$1" -- bao operator unseal "${UNSEAL_KEY}" >/dev/null
}

# server_up_sealed <pod>: true when the pod runs and `bao status` reports
# sealed (exit code 2).
server_up_sealed() {
  local rc=0
  [ "$(kubectl get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Running" ] || return 1
  kubectl exec "$1" -- bao status >/dev/null 2>&1 || rc=$?
  [ "${rc}" -eq 2 ]
}

@test "server/ha-raft-multi-az: one voter per zone, survives loss of the leader zone" {
  [ "$(kubectl get nodes -l topology.kubernetes.io/zone -o name | wc -l)" -ge 3 ]

  install_multi_az
  local pods=($(name_prefix)-0 $(name_prefix)-1 $(name_prefix)-2)
  for p in "${pods[@]}"; do wait_for_running "$p"; done

  # 1. Placement: three different zones, three different nodes.
  local zones=$(for p in "${pods[@]}"; do zone_of_pod "$p"; echo; done | sort -u | grep -c .)
  [ "${zones}" = "3" ]
  local nodes=$(kubectl get pods -l component=server -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | grep -c .)
  [ "${nodes}" = "3" ]

  # Init, unseal, join.
  local init=$(kubectl exec "${pods[0]}" -- bao operator init -format=json -n 1 -t 1)
  UNSEAL_KEY=$(echo "${init}" | jq -r '.unseal_keys_b64[0]')
  ROOT_TOKEN=$(echo "${init}" | jq -r '.root_token')
  unseal "${pods[0]}"
  wait_for_ready "${pods[0]}"
  for p in "${pods[1]}" "${pods[2]}"; do
    kubectl exec "$p" -- bao operator raft join "http://$(name_prefix)-0.$(name_prefix)-internal:8200" || true
    unseal "$p"
    wait_for_ready "$p"
  done
  [ "$(bao_on "${pods[0]}" operator raft list-peers -format=json | jq -r '[.data.config.servers[] | select(.voter)] | length')" = "3" ]

  bao_on "${pods[0]}" secrets enable -path=secret kv-v2
  bao_on "${pods[0]}" kv put secret/az-probe v=1

  # 2. Stop every node of the leader's zone.
  local leader=$(leader_of "${pods[0]}")
  [ -n "${leader}" ]
  LOST_ZONE=$(zone_of_pod "${leader}")
  LOST_NODES=$(nodes_in_zone "${LOST_ZONE}")
  echo "# leader ${leader} in ${LOST_ZONE}; stopping ${LOST_NODES}" >&3
  local t0=$(date +%s)
  ${RUNTIME} stop ${LOST_NODES}

  local survivors=()
  for p in "${pods[@]}"; do [ "$p" = "${leader}" ] || survivors+=("$p"); done

  # A new leader among the survivors (quorum 2 of 3).
  local new_leader=""
  for i in $(seq 60); do
    new_leader=$(leader_of "${survivors[0]}")
    if [ -n "${new_leader}" ] && [ "${new_leader}" != "${leader}" ]; then break; fi
    new_leader=""; sleep 2
  done
  [ -n "${new_leader}" ]

  # Reads and writes through both survivors (a standby forwards to the leader).
  local ok=""
  for i in $(seq 60); do
    if bao_on "${survivors[1]}" kv put secret/az-probe v=2 >/dev/null 2>&1; then ok=1; break; fi
    sleep 2
  done
  [ -n "${ok}" ]
  echo "# writes available again after $(( $(date +%s) - t0 ))s" >&3
  for p in "${survivors[@]}"; do
    [ "$(bao_on "$p" kv get -field=v secret/az-probe)" = "2" ]
  done

  # The client Service converges on the new leader once the lost pod is
  # marked NotReady (node-monitor-grace-period, about 40-50s by default).
  local active=""
  for i in $(seq 60); do
    active=$(kubectl get endpoints "$(name_prefix)-active" \
      -o jsonpath='{.subsets[*].addresses[*].targetRef.name}')
    [ "${active}" = "${new_leader}" ] && break
    sleep 2
  done
  [ "${active}" = "${new_leader}" ]
  echo "# openbao-active points to ${new_leader} after $(( $(date +%s) - t0 ))s" >&3

  # 3. The zone comes back; the old member restarts on its own volume.
  ${RUNTIME} start ${LOST_NODES}
  LOST_NODES=""
  # The pod either restarts on its node or, if it was evicted meanwhile
  # (not-ready toleration, 300s), is recreated by the StatefulSet. Both bind
  # to the same zonal volume, so the pod must come back in the same zone.
  for i in $(seq 150); do
    server_up_sealed "${leader}" && break
    sleep 2
  done
  server_up_sealed "${leader}"
  [ "$(zone_of_pod "${leader}")" = "${LOST_ZONE}" ]
  unseal "${leader}"
  wait_for_ready "${leader}"

  local healthy=""
  for i in $(seq 60); do
    healthy=$(bao_on "${new_leader}" operator raft autopilot state -format=json 2>/dev/null |
      jq -r '[.servers[] | select(.healthy == true and .status != "non-voter")] | length')
    [ "${healthy}" = "3" ] && break
    sleep 2
  done
  [ "${healthy}" = "3" ]
  [ "$(bao_on "${leader}" kv get -field=v secret/az-probe)" = "2" ]
}

@test "server/ha-raft-multi-az: fewer than 3 eligible zones leaves a pod Pending" {
  # Make az-c ineligible: cordon adds the unschedulable taint, and the
  # overlay sets nodeTaintsPolicy: Honor.
  CORDONED=$(nodes_in_zone az-c)
  kubectl cordon ${CORDONED}

  install_multi_az
  local pending=""
  for i in $(seq 60); do
    pending=$(kubectl get pods -l component=server --field-selector=status.phase=Pending -o name | wc -l)
    local running=$(kubectl get pods -l component=server --field-selector=status.phase=Running -o name | wc -l)
    [ "${pending}" -eq 1 ] && [ "${running}" -eq 2 ] && break
    sleep 2
  done
  [ "${pending}" -eq 1 ]

  local pod=$(kubectl get pods -l component=server --field-selector=status.phase=Pending -o jsonpath='{.items[0].metadata.name}')
  kubectl get events --field-selector "involvedObject.name=${pod},reason=FailedScheduling" -o jsonpath='{.items[*].message}' |
    grep -q 'topology spread constraints'

  # The two running pods are in two different zones.
  local zones=$(kubectl get pods -l component=server --field-selector=status.phase=Running -o name |
    while read p; do zone_of_pod "${p#pod/}"; echo; done | sort -u | grep -c .)
  [ "${zones}" = "2" ]
}

setup() {
  kubectl delete namespace acceptance --ignore-not-found=true
  kubectl create namespace acceptance
  kubectl config set-context --current --namespace=acceptance
}

teardown() {
  # Always bring stopped nodes back and uncordon, even with CLEANUP=false.
  [ -n "${LOST_NODES}" ] && ${RUNTIME} start ${LOST_NODES} || true
  [ -n "${CORDONED}" ] && kubectl uncordon ${CORDONED} || true

  if [[ ${CLEANUP:-true} == "true" ]]; then
    if [[ "$BATS_ERROR_STATUS" -ne 0 ]]; then
      kubectl get pods -o wide
      kubectl logs -l app.kubernetes.io/name=openbao --tail=50
    fi
    helm delete "$(name_prefix)" || true
    kubectl delete --all pvc
    kubectl delete namespace acceptance --ignore-not-found=true
  fi
}
