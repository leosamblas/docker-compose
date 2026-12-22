#!/usr/bin/env bash
# =============================================================================
# k8s-dashboard.sh
# Script único e interativo para instalar, acessar ou remover dashboards
# Kubernetes sem precisar passar parâmetros:
#   - Skyhook Radar (+ Grafana Beyla & Prometheus para Live Traffic)
#   - Headlamp (Kubernetes Dashboard + Metrics Server)
#
# Uso:
#   bash kubernetes/k8s-dashboard.sh
#
# Referências:
#   - https://github.com/skyhook-io/radar
#   - https://github.com/skyhook-io/radar/blob/main/docs/traffic-beyla.md
#   - https://headlamp.dev
# =============================================================================

set -euo pipefail

# =============================================================================
# 1. Configurações padrão
# =============================================================================
WAIT_TIMEOUT="300s"

# Radar + Beyla + Prometheus
RADAR_NS="radar"
RADAR_RELEASE="radar"
RADAR_PORT="9280"
BEYLA_NS="beyla"
PROM_NS="monitoring"
PROM_RELEASE="kube-prometheus-stack"

# Headlamp + Metrics Server
HEADLAMP_NS="headlamp"
HEADLAMP_RELEASE="headlamp"
HEADLAMP_SA="headlamp-admin"
HEADLAMP_PORT="8080"
TOKEN_DURATION="24h"
METRICS_MANIFEST="https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml"

CLUSTER=""

# =============================================================================
# 2. Utilitários
# =============================================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERRO]${NC}  $*" >&2; exit 1; }

check_prereqs() {
  command -v kubectl &>/dev/null || error "kubectl não encontrado."
  command -v helm    &>/dev/null || error "helm não encontrado."
  kubectl cluster-info &>/dev/null || error "Não foi possível conectar ao cluster Kubernetes."

  CLUSTER=$(kubectl config current-context)
  success "Cluster conectado: ${CLUSTER}"
}

# Confirmação com padrão NÃO (para ações destrutivas / sensíveis)
confirm_no() {
  local msg="$1"
  local resp
  read -rp "$(echo -e "${BOLD}${msg} (s/N): ${NC}")" resp
  resp="${resp//$'\r'/}"
  [[ "${resp,,}" == "s" ]]
}

# Confirmação com padrão SIM (Enter confirma)
confirm_yes() {
  local msg="$1"
  local resp
  read -rp "$(echo -e "${BOLD}${msg} (S/n): ${NC}")" resp
  resp="${resp//$'\r'/}"
  [[ -z "${resp}" || "${resp,,}" == "s" ]]
}

is_local_cluster() {
  case "$1" in
    docker-desktop|docker-for-desktop|minikube|kind-*|k3d-*|rancher-desktop) return 0 ;;
    *) return 1 ;;
  esac
}

stop_port_forwards() {
  local pattern="$1"
  if command -v pgrep &>/dev/null; then
    local pids
    pids=$(pgrep -f "kubectl port-forward.*${pattern}" || true)
    if [[ -n "${pids}" ]]; then
      warn "Encerrando port-forwards ativos (${pattern})..."
      kill ${pids} 2>/dev/null || true
    fi
  fi
}

strip_finalizers_in_ns() {
  local ns="$1"
  shift
  local kind item
  for kind in "$@"; do
    for item in $(kubectl get "${kind}" -n "${ns}" -o name 2>/dev/null || true); do
      kubectl patch "${item}" -n "${ns}" --type=merge \
        -p '{"metadata":{"finalizers":null}}' &>/dev/null || true
    done
  done
}

force_delete_namespace() {
  local ns="$1"
  kubectl get namespace "${ns}" &>/dev/null || return 0

  kubectl delete pods,statefulsets --all -n "${ns}" \
    --grace-period=0 --force --ignore-not-found=true &>/dev/null || true

  kubectl delete namespace "${ns}" --ignore-not-found=true --wait=false >/dev/null

  local i
  for i in $(seq 1 15); do
    if ! kubectl get namespace "${ns}" &>/dev/null; then
      success "Namespace '${ns}' removido."
      return 0
    fi
    sleep 1
  done

  warn "Namespace '${ns}' preso em Terminating — removendo finalizers..."
  strip_finalizers_in_ns "${ns}" \
    prometheus alertmanager prometheusagent thanosruler \
    servicemonitor podmonitor prometheusrule probe scrapeconfig

  kubectl get namespace "${ns}" -o json 2>/dev/null \
    | sed 's/"kubernetes"//g' \
    | kubectl replace --raw "/api/v1/namespaces/${ns}/finalize" -f - &>/dev/null || true

  success "Namespace '${ns}' finalizado."
}

uninstall_helm_ns() {
  local release="$1"
  local ns="$2"
  local only_if_release="${3:-false}"

  if helm status "${release}" -n "${ns}" &>/dev/null; then
    info "Removendo release '${release}' (${ns})..."

    # Remove finalizers de CRs do Prometheus Operator e pods antes do uninstall
    # para evitar travamentos (ex: status-cleanup e grace period de 600s).
    strip_finalizers_in_ns "${ns}" prometheus alertmanager prometheusagent thanosruler
    kubectl delete prometheus,alertmanager,prometheusagent,thanosruler \
      --all -n "${ns}" --ignore-not-found=true --wait=false &>/dev/null || true
    kubectl delete pods --all -n "${ns}" \
      --grace-period=0 --force --ignore-not-found=true &>/dev/null || true

    if helm uninstall "${release}" -n "${ns}" --no-hooks --timeout 30s >/dev/null 2>&1; then
      success "Release '${release}' removida."
    else
      warn "Release '${release}' já em remoção ou sem registro Helm — forçando limpeza do namespace."
    fi

    force_delete_namespace "${ns}"
  else
    warn "Release '${release}' não encontrada em '${ns}' — pulando."
    if [[ "${only_if_release}" != "true" ]]; then
      force_delete_namespace "${ns}"
    fi
  fi
}

# =============================================================================
# 3. Skyhook Radar (+ Beyla & Prometheus Live Traffic)
# =============================================================================
install_radar() {
  local with_beyla="false"
  if confirm_yes "Incluir Live Traffic com Grafana Beyla + Prometheus?"; then
    with_beyla="true"
  fi

  info "Instalando/atualizando Skyhook Radar no namespace '${RADAR_NS}'..."
  helm repo add skyhook https://skyhook-io.github.io/helm-charts --force-update >/dev/null
  helm repo update skyhook >/dev/null

  helm upgrade --install "${RADAR_RELEASE}" skyhook/radar \
    --namespace "${RADAR_NS}" \
    --create-namespace \
    --wait \
    --timeout "${WAIT_TIMEOUT}"
  success "Radar instalado e pronto."

  if [[ "${with_beyla}" == "true" ]]; then
    local sm_release
    sm_release=$(kubectl get prometheus -A \
      -o jsonpath='{.items[0].spec.serviceMonitorSelector.matchLabels.release}' 2>/dev/null || true)

    if [[ -n "${sm_release}" ]]; then
      success "Prometheus Operator detectado (release=${sm_release})."
    else
      info "Instalando kube-prometheus-stack enxuto em '${PROM_NS}'..."
      helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
      helm repo update prometheus-community >/dev/null

      helm upgrade --install "${PROM_RELEASE}" prometheus-community/kube-prometheus-stack \
        --namespace "${PROM_NS}" \
        --create-namespace \
        --set grafana.enabled=false \
        --set alertmanager.enabled=false \
        --set kubeEtcd.enabled=false \
        --set kubeControllerManager.enabled=false \
        --set kubeScheduler.enabled=false \
        --set kubeProxy.enabled=false \
        --wait \
        --timeout "${WAIT_TIMEOUT}"

      sm_release="${PROM_RELEASE}"
      success "Prometheus instalado e pronto."
    fi

    info "Instalando/atualizando Grafana Beyla em '${BEYLA_NS}'..."
    helm repo add grafana https://grafana.github.io/helm-charts --force-update >/dev/null
    helm repo update grafana >/dev/null

    helm upgrade --install beyla grafana/beyla \
      --namespace "${BEYLA_NS}" \
      --create-namespace \
      --wait \
      --timeout "${WAIT_TIMEOUT}" \
      -f - <<EOF
env:
  OTEL_EBPF_METRICS_FEATURES: application,network
config:
  data:
    network:
      enable: true
    attributes:
      select:
        beyla_network_flow_bytes:
          include:
            - direction
            - k8s.cluster.name
            - k8s.src.namespace
            - k8s.src.owner.name
            - k8s.src.owner.type
            - k8s.dst.namespace
            - k8s.dst.owner.name
            - k8s.dst.owner.type
            - transport
            - k8s.src.node.name
            - k8s.dst.node.name
service:
  enabled: true
serviceMonitor:
  enabled: true
  additionalLabels:
    release: ${sm_release}
EOF
    success "Grafana Beyla instalado e configurado para Live Traffic."
  fi

  local svc_name
  svc_name=$(kubectl get svc -n "${RADAR_NS}" \
    -l "app.kubernetes.io/instance=${RADAR_RELEASE}" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  svc_name="${svc_name:-${RADAR_RELEASE}}"

  echo ""
  echo -e "${BOLD}${GREEN}Skyhook Radar pronto!${NC}"
  echo -e "  Cluster:   ${CLUSTER}"
  echo -e "  URL:       ${GREEN}http://localhost:${RADAR_PORT}${NC}"
  echo ""

  if confirm_yes "Abrir port-forward agora em http://localhost:${RADAR_PORT}?"; then
    info "Port-forward ativo (Ctrl+C para encerrar)..."
    kubectl port-forward -n "${RADAR_NS}" "svc/${svc_name}" "${RADAR_PORT}:9280"
  else
    info "Para acessar depois: kubectl port-forward -n ${RADAR_NS} svc/${svc_name} ${RADAR_PORT}:9280"
  fi
}

remove_radar_resources() {
  stop_port_forwards "radar"
  uninstall_helm_ns "${RADAR_RELEASE}" "${RADAR_NS}" false
  uninstall_helm_ns "beyla" "${BEYLA_NS}" false
  uninstall_helm_ns "${PROM_RELEASE}" "${PROM_NS}" true

  # Limpa webhooks de admissão residuais do kube-prometheus-stack, se houver
  kubectl delete validatingwebhookconfiguration,mutatingwebhookconfiguration \
    -l "app.kubernetes.io/instance=${PROM_RELEASE}" --ignore-not-found=true &>/dev/null || true
}

# =============================================================================
# 4. Headlamp (Kubernetes Dashboard + Metrics Server)
# =============================================================================
patch_metrics_insecure_tls() {
  kubectl patch deployment metrics-server -n kube-system --type='json' \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' \
    &>/dev/null || true
}

install_metrics_server() {
  if kubectl get apiservice v1beta1.metrics.k8s.io &>/dev/null; then
    success "Metrics Server já instalado."
    return 0
  fi

  info "Instalando Metrics Server..."
  kubectl apply -f "${METRICS_MANIFEST}" >/dev/null

  if is_local_cluster "${CLUSTER}"; then
    info "Cluster local detectado — aplicando '--kubelet-insecure-tls'..."
    patch_metrics_insecure_tls
  fi

  if ! kubectl rollout status deployment/metrics-server -n kube-system --timeout="120s"; then
    warn "Rollout inicial falhou — tentando patch '--kubelet-insecure-tls'..."
    patch_metrics_insecure_tls
    kubectl rollout restart deployment/metrics-server -n kube-system &>/dev/null || true
    kubectl rollout status deployment/metrics-server -n kube-system --timeout="120s" \
      || warn "Metrics Server ainda inicializando — verifique com: kubectl get pods -n kube-system"
  fi
  success "Metrics Server pronto."
}

install_headlamp() {
  if ! is_local_cluster "${CLUSTER}"; then
    warn "Cluster '${CLUSTER}' não parece local — o Headlamp receberá um ServiceAccount com cluster-admin."
    confirm_no "Deseja continuar?" || { info "Operação cancelada."; exit 0; }
  fi

  install_metrics_server

  info "Instalando/atualizando Headlamp no namespace '${HEADLAMP_NS}'..."
  helm repo add headlamp https://kubernetes-sigs.github.io/headlamp/ --force-update >/dev/null
  helm repo update headlamp >/dev/null

  helm upgrade --install "${HEADLAMP_RELEASE}" headlamp/headlamp \
    --namespace "${HEADLAMP_NS}" \
    --create-namespace \
    --wait \
    --timeout "${WAIT_TIMEOUT}"
  success "Headlamp instalado e pronto."

  info "Configurando ServiceAccount '${HEADLAMP_SA}' (cluster-admin)..."
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${HEADLAMP_SA}
  namespace: ${HEADLAMP_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${HEADLAMP_SA}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
  - kind: ServiceAccount
    name: ${HEADLAMP_SA}
    namespace: ${HEADLAMP_NS}
EOF

  local token
  token=$(kubectl -n "${HEADLAMP_NS}" create token "${HEADLAMP_SA}" --duration="${TOKEN_DURATION}")

  echo ""
  echo -e "${BOLD}${GREEN}Headlamp (K8s Dashboard) pronto!${NC}"
  echo -e "  Cluster:   ${CLUSTER}"
  echo -e "  URL:       ${GREEN}http://localhost:${HEADLAMP_PORT}${NC}"
  echo -e "  ${YELLOW}Token (${TOKEN_DURATION}):${NC}"
  echo "─────────────────────────────────────────────────────────"
  echo "${token}"
  echo "─────────────────────────────────────────────────────────"
  echo ""

  if confirm_yes "Abrir port-forward agora em http://localhost:${HEADLAMP_PORT}?"; then
    info "Port-forward ativo (Ctrl+C para encerrar)..."
    kubectl port-forward -n "${HEADLAMP_NS}" "svc/${HEADLAMP_RELEASE}" "${HEADLAMP_PORT}:80"
  else
    info "Para acessar depois: kubectl port-forward -n ${HEADLAMP_NS} svc/${HEADLAMP_RELEASE} ${HEADLAMP_PORT}:80"
  fi
}

remove_headlamp_resources() {
  stop_port_forwards "headlamp"
  kubectl delete clusterrolebinding "${HEADLAMP_SA}" --ignore-not-found=true >/dev/null
  kubectl delete serviceaccount "${HEADLAMP_SA}" -n "${HEADLAMP_NS}" --ignore-not-found=true >/dev/null
  uninstall_helm_ns "${HEADLAMP_RELEASE}" "${HEADLAMP_NS}" false

  if kubectl get deployment metrics-server -n kube-system &>/dev/null; then
    info "Removendo Metrics Server..."
    kubectl delete -f "${METRICS_MANIFEST}" --ignore-not-found=true >/dev/null
    success "Metrics Server removido."
  else
    warn "Metrics Server não encontrado — pulando."
  fi
}

# =============================================================================
# 5. Fluxos de remoção interativos
# =============================================================================
prompt_remove_radar() {
  echo ""
  echo -e "${BOLD}${RED}Serão removidos do cluster '${CLUSTER}':${NC}"
  echo "  • Skyhook Radar  (release '${RADAR_RELEASE}', namespace '${RADAR_NS}')"
  echo "  • Grafana Beyla  (release 'beyla', namespace '${BEYLA_NS}')"
  echo "  • Prometheus     (release '${PROM_RELEASE}', namespace '${PROM_NS}' — se existir)"
  echo ""
  confirm_no "Confirma a remoção do Skyhook Radar?" || { info "Operação cancelada."; exit 0; }
  remove_radar_resources
  echo -e "\n${BOLD}${GREEN}Skyhook Radar removido!${NC}"
}

prompt_remove_headlamp() {
  echo ""
  echo -e "${BOLD}${RED}Serão removidos do cluster '${CLUSTER}':${NC}"
  echo "  • Headlamp        (release '${HEADLAMP_RELEASE}', SA/CRB '${HEADLAMP_SA}', namespace '${HEADLAMP_NS}')"
  echo "  • Metrics Server  (namespace 'kube-system')"
  echo ""
  confirm_no "Confirma a remoção do Headlamp?" || { info "Operação cancelada."; exit 0; }
  remove_headlamp_resources
  echo -e "\n${BOLD}${GREEN}Headlamp removido!${NC}"
}

prompt_remove_all() {
  echo ""
  echo -e "${BOLD}${RED}Serão removidos do cluster '${CLUSTER}':${NC}"
  echo "  • Skyhook Radar   (release '${RADAR_RELEASE}', namespace '${RADAR_NS}')"
  echo "  • Grafana Beyla   (release 'beyla', namespace '${BEYLA_NS}')"
  echo "  • Prometheus      (release '${PROM_RELEASE}', namespace '${PROM_NS}' — se existir)"
  echo "  • Headlamp        (release '${HEADLAMP_RELEASE}', SA/CRB '${HEADLAMP_SA}', namespace '${HEADLAMP_NS}')"
  echo "  • Metrics Server  (namespace 'kube-system')"
  echo ""
  confirm_no "Confirma a remoção completa de ambos os dashboards?" || { info "Operação cancelada."; exit 0; }
  remove_radar_resources
  remove_headlamp_resources
  echo -e "\n${BOLD}${GREEN}Remoção completa concluída!${NC}"
}

# =============================================================================
# 6. Menu principal
# =============================================================================
main() {
  check_prereqs

  echo ""
  echo -e "${BOLD}${CYAN}Kubernetes Dashboard Manager (${CLUSTER})${NC}"
  echo ""
  echo -e "  ${BOLD}1)${NC} Instalar / acessar Skyhook Radar (+ Beyla Live Traffic)"
  echo -e "  ${BOLD}2)${NC} Instalar / acessar Headlamp      (K8s Dashboard + Metrics Server)"
  echo -e "  ${BOLD}3)${NC} Remover apenas Skyhook Radar     (+ Beyla e Prometheus)"
  echo -e "  ${BOLD}4)${NC} Remover apenas Headlamp          (+ Metrics Server)"
  echo -e "  ${BOLD}5)${NC} Remover TUDO                     (Radar + Headlamp)"
  echo -e "  ${BOLD}6)${NC} Sair"
  echo ""

  local choice
  read -rp "$(echo -e "${BOLD}Escolha [1-6]: ${NC}")" choice
  choice="${choice//$'\r'/}"

  case "${choice}" in
    1) install_radar ;;
    2) install_headlamp ;;
    3) prompt_remove_radar ;;
    4) prompt_remove_headlamp ;;
    5) prompt_remove_all ;;
    6) info "Saindo."; exit 0 ;;
    *) error "Opção inválida." ;;
  esac
}

main
