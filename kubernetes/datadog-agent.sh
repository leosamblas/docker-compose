#!/usr/bin/env bash
# =============================================================================
# datadog-agent.sh
# Script único e interativo para instalar, verificar ou remover o Datadog Agent
# no Kubernetes (com Cluster Agent, KSM Core, Orchestrator Explorer, logs e
# processos).
#
# Segurança:
#   - Chaves sensíveis (API Key / APP Key) são lidas em modo oculto apenas em
#     memória e gravadas diretamente em um Secret no cluster Kubernetes.
#   - Nenhuma chave é gravada em disco ou versionada no repositório.
#
# Uso:
#   bash kubernetes/datadog-agent.sh
# =============================================================================

set -euo pipefail

# =============================================================================
# 1. Configurações padrão
# =============================================================================
NAMESPACE="datadog"
HELM_RELEASE="datadog"
SECRET_NAME="datadog-secret"
WAIT_TIMEOUT="300s"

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

confirm_no() {
  local msg="$1"
  local resp
  read -rp "$(echo -e "${BOLD}${msg} (s/N): ${NC}")" resp
  resp="${resp//$'\r'/}"
  [[ "${resp,,}" == "s" ]]
}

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

sanitize_cluster_name() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9.-]/-/g; s/^[^a-z0-9]*//; s/[^a-z0-9]*$//' | cut -c1-80
}

force_delete_namespace() {
  local ns="$1"
  kubectl get namespace "${ns}" &>/dev/null || return 0

  kubectl delete pods,statefulsets,daemonsets --all -n "${ns}" \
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
  kubectl get namespace "${ns}" -o json 2>/dev/null \
    | sed 's/"kubernetes"//g' \
    | kubectl replace --raw "/api/v1/namespaces/${ns}/finalize" -f - &>/dev/null || true

  success "Namespace '${ns}' finalizado."
}

# =============================================================================
# 3. Instalação / Atualização
# =============================================================================
select_datadog_site() {
  echo "" >&2
  echo -e "${BOLD}Selecione o site do Datadog:${NC}" >&2
  echo "  1) datadoghq.com       (US1 — padrão)" >&2
  echo "  2) us3.datadoghq.com   (US3)" >&2
  echo "  3) us5.datadoghq.com   (US5)" >&2
  echo "  4) datadoghq.eu        (EU1)" >&2
  echo "  5) ap1.datadoghq.com   (AP1)" >&2
  echo "  6) ap2.datadoghq.com   (AP2)" >&2

  local site_choice
  read -rp "$(echo -e "${BOLD}Escolha [1-6] (Enter = 1): ${NC}")" site_choice
  site_choice="${site_choice//$'\r'/}"

  case "${site_choice:-1}" in
    1) echo "datadoghq.com" ;;
    2) echo "us3.datadoghq.com" ;;
    3) echo "us5.datadoghq.com" ;;
    4) echo "datadoghq.eu" ;;
    5) echo "ap1.datadoghq.com" ;;
    6) echo "ap2.datadoghq.com" ;;
    *) error "Opção de site inválida." ;;
  esac
}

configure_secret() {
  kubectl get namespace "${NAMESPACE}" &>/dev/null \
    || kubectl create namespace "${NAMESPACE}" >/dev/null

  if kubectl get secret "${SECRET_NAME}" -n "${NAMESPACE}" &>/dev/null; then
    if confirm_yes "Secret '${SECRET_NAME}' já existe em '${NAMESPACE}'. Deseja reutilizá-lo?"; then
      success "Reutilizando Secret '${SECRET_NAME}'."
      return 0
    fi
  fi

  local dd_api_key="" dd_app_key=""
  echo ""
  read -rsp "$(echo -e "${BOLD}Informe a Datadog API Key (entrada oculta): ${NC}")" dd_api_key
  echo ""
  dd_api_key="${dd_api_key//$'\r'/}"
  [[ -n "${dd_api_key}" ]] || error "A Datadog API Key é obrigatória."

  if confirm_no "Informar também a Datadog APP Key (opcional)?"; then
    read -rsp "$(echo -e "${BOLD}Informe a Datadog APP Key (entrada oculta): ${NC}")" dd_app_key
    echo ""
    dd_app_key="${dd_app_key//$'\r'/}"
  fi

  # Aplica o Secret diretamente via stdin (nunca grava em disco nem expõe em argv)
  if [[ -n "${dd_app_key}" ]]; then
    kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${SECRET_NAME}
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  api-key: "${dd_api_key}"
  app-key: "${dd_app_key}"
EOF
  else
    kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${SECRET_NAME}
  namespace: ${NAMESPACE}
type: Opaque
stringData:
  api-key: "${dd_api_key}"
EOF
  fi

  unset dd_api_key dd_app_key
  success "Secret '${SECRET_NAME}' salvo com segurança no cluster (nenhum arquivo criado em disco)."
}

install_datadog() {
  local dd_site
  dd_site=$(select_datadog_site)

  local default_cluster_name cluster_name
  default_cluster_name=$(sanitize_cluster_name "${CLUSTER}")
  read -rp "$(echo -e "${BOLD}Nome do cluster no Datadog (Enter = ${default_cluster_name}): ${NC}")" cluster_name
  cluster_name="${cluster_name//$'\r'/}"
  cluster_name="${cluster_name:-${default_cluster_name}}"
  cluster_name=$(sanitize_cluster_name "${cluster_name}")
  [[ -n "${cluster_name}" ]] || error "Nome do cluster inválido."

  local enable_logs="false" enable_process="false"
  confirm_yes "Habilitar coleta de logs dos containers?" && enable_logs="true"
  confirm_yes "Habilitar monitoramento de processos (Process Agent)?" && enable_process="true"

  configure_secret

  local app_key_line=""
  if kubectl get secret "${SECRET_NAME}" -n "${NAMESPACE}" \
      -o jsonpath='{.data.app-key}' 2>/dev/null | grep -q .; then
    app_key_line="  appKeyExistingSecret: ${SECRET_NAME}"
  fi

  local kubelet_tls_verify="true"
  if is_local_cluster "${CLUSTER}"; then
    kubelet_tls_verify="false"
    info "Cluster local detectado — desabilitando kubelet.tlsVerify para certificado self-signed."
  fi

  info "Configurando repositório Helm 'datadog'..."
  helm repo add datadog https://helm.datadoghq.com --force-update >/dev/null
  helm repo update datadog >/dev/null

  info "Instalando/atualizando Datadog Agent no namespace '${NAMESPACE}'..."
  helm upgrade --install "${HELM_RELEASE}" datadog/datadog \
    --namespace "${NAMESPACE}" \
    --create-namespace \
    --wait \
    --timeout "${WAIT_TIMEOUT}" \
    -f - <<EOF
datadog:
  site: ${dd_site}
  clusterName: ${cluster_name}
  apiKeyExistingSecret: ${SECRET_NAME}
${app_key_line}
  kubelet:
    tlsVerify: ${kubelet_tls_verify}
  kubeStateMetricsCore:
    enabled: true
  orchestratorExplorer:
    enabled: true
  logs:
    enabled: ${enable_logs}
    containerCollectAll: ${enable_logs}
  processAgent:
    enabled: ${enable_process}
    processCollection: ${enable_process}
clusterAgent:
  enabled: true
EOF

  success "Datadog Agent instalado e pronto!"
  echo ""
  kubectl get pods -n "${NAMESPACE}"
  echo ""
  local dd_url="https://${dd_site}/orchestration/overview"
  if [[ "${dd_site}" == "datadoghq.com" || "${dd_site}" == "datadoghq.eu" ]]; then
    dd_url="https://app.${dd_site}/orchestration/overview"
  fi

  echo -e "${BOLD}${GREEN}Monitoramento Datadog ativo!${NC}"
  echo -e "  Cluster:   ${cluster_name}"
  echo -e "  Site:      ${dd_site}"
  echo -e "  Namespace: ${NAMESPACE}"
  echo -e "  Painel:    ${GREEN}${dd_url}${NC}"
  echo ""
}

# =============================================================================
# 4. Verificação de status
# =============================================================================
status_datadog() {
  if ! kubectl get namespace "${NAMESPACE}" &>/dev/null; then
    warn "Datadog Agent não está instalado (namespace '${NAMESPACE}' não encontrado)."
    return 0
  fi

  echo ""
  info "Pods no namespace '${NAMESPACE}':"
  kubectl get pods -n "${NAMESPACE}"
  echo ""

  local agent_pod
  agent_pod=$(kubectl get pods -n "${NAMESPACE}" \
    -l "app.kubernetes.io/component=agent" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

  if [[ -n "${agent_pod}" ]]; then
    info "Resumo do agente (${agent_pod}):"
    kubectl exec -n "${NAMESPACE}" "${agent_pod}" -c agent -- agent status 2>/dev/null \
      | head -n 35 || warn "Não foi possível consultar 'agent status' no pod ${agent_pod}."
  fi
}

# =============================================================================
# 5. Remoção
# =============================================================================
remove_datadog() {
  echo ""
  echo -e "${BOLD}${RED}Serão removidos do cluster '${CLUSTER}':${NC}"
  echo "  • Release Helm '${HELM_RELEASE}' (namespace '${NAMESPACE}')"
  echo "  • Secret '${SECRET_NAME}' (credenciais do Datadog no cluster)"
  echo "  • Webhooks residuais do Datadog Cluster Agent"
  echo "  • Namespace '${NAMESPACE}'"
  echo ""

  confirm_no "Confirma a remoção completa do Datadog Agent?" || { info "Operação cancelada."; exit 0; }

  kubectl delete pods,daemonsets --all -n "${NAMESPACE}" \
    --grace-period=0 --force --ignore-not-found=true &>/dev/null || true

  if helm status "${HELM_RELEASE}" -n "${NAMESPACE}" &>/dev/null; then
    info "Removendo release Helm '${HELM_RELEASE}'..."
    if helm uninstall "${HELM_RELEASE}" -n "${NAMESPACE}" --no-hooks --timeout 60s >/dev/null 2>&1; then
      success "Release '${HELM_RELEASE}' removida."
    else
      warn "Release '${HELM_RELEASE}' já em remoção ou sem registro Helm — seguindo com limpeza."
    fi
  else
    warn "Release '${HELM_RELEASE}' não encontrada — pulando."
  fi

  kubectl delete secret "${SECRET_NAME}" -n "${NAMESPACE}" --ignore-not-found=true >/dev/null 2>&1 || true
  kubectl delete validatingwebhookconfiguration,mutatingwebhookconfiguration \
    -l "app.kubernetes.io/instance=${HELM_RELEASE}" --ignore-not-found=true &>/dev/null || true

  force_delete_namespace "${NAMESPACE}"

  echo ""
  echo -e "${BOLD}${GREEN}Datadog Agent removido com sucesso!${NC}"
}

# =============================================================================
# 6. Menu principal
# =============================================================================
main() {
  check_prereqs

  echo ""
  echo -e "${BOLD}${CYAN}Datadog Agent Manager (${CLUSTER})${NC}"
  echo ""
  echo -e "  ${BOLD}1)${NC} Instalar / atualizar Datadog Agent (monitoramento do cluster)"
  echo -e "  ${BOLD}2)${NC} Verificar status do Datadog Agent"
  echo -e "  ${BOLD}3)${NC} Remover Datadog Agent              (release, Secret e namespace)"
  echo -e "  ${BOLD}4)${NC} Sair"
  echo ""

  local choice
  read -rp "$(echo -e "${BOLD}Escolha [1-4]: ${NC}")" choice
  choice="${choice//$'\r'/}"

  case "${choice}" in
    1) install_datadog ;;
    2) status_datadog ;;
    3) remove_datadog ;;
    4) info "Saindo."; exit 0 ;;
    *) error "Opção inválida." ;;
  esac
}

main
