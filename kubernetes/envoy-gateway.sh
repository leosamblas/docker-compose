#!/usr/bin/env bash
# =============================================================================
# envoy-gateway.sh
# Script único e interativo para instalar, atualizar ou remover o Envoy Gateway
# (Ingress Controller via Kubernetes Gateway API) sem precisar passar parâmetros.
#
# Uso:
#   bash kubernetes/envoy-gateway.sh
# =============================================================================

set -euo pipefail

# =============================================================================
# 1. Configurações
# =============================================================================
ENVOY_GATEWAY_VERSION="v1.8.1"
NAMESPACE="envoy-gateway-system"
HELM_RELEASE="eg"
GATEWAY_CLASS_NAME="envoy"
GATEWAY_NAME="main-gateway"
GATEWAY_PORT=80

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
  kubectl get namespace "${ns}" -o json 2>/dev/null \
    | sed 's/"kubernetes"//g' \
    | kubectl replace --raw "/api/v1/namespaces/${ns}/finalize" -f - &>/dev/null || true

  success "Namespace '${ns}' finalizado."
}

# =============================================================================
# 3. Instalação / Atualização
# =============================================================================
install_envoy_gateway() {
  info "Instalando/atualizando Envoy Gateway ${ENVOY_GATEWAY_VERSION} em '${NAMESPACE}'..."

  helm upgrade --install "${HELM_RELEASE}" \
    oci://docker.io/envoyproxy/gateway-helm \
    --version "${ENVOY_GATEWAY_VERSION}" \
    --namespace "${NAMESPACE}" \
    --create-namespace \
    --wait \
    --timeout 3m
  success "Release Helm '${HELM_RELEASE}' aplicada."

  info "Aguardando deployment/envoy-gateway ficar pronto..."
  kubectl rollout status deployment/envoy-gateway \
    --namespace "${NAMESPACE}" \
    --timeout=120s
  success "Pods prontos."

  info "Aplicando GatewayClass '${GATEWAY_CLASS_NAME}'..."
  kubectl apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: ${GATEWAY_CLASS_NAME}
  annotations:
    app.kubernetes.io/managed-by: envoy-gateway.sh
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
EOF
  success "GatewayClass '${GATEWAY_CLASS_NAME}' aplicado."

  info "Aplicando Gateway '${GATEWAY_NAME}' em '${NAMESPACE}'..."
  kubectl apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: ${GATEWAY_NAME}
  namespace: ${NAMESPACE}
  annotations:
    app.kubernetes.io/managed-by: envoy-gateway.sh
spec:
  gatewayClassName: ${GATEWAY_CLASS_NAME}
  listeners:
  - name: http
    protocol: HTTP
    port: ${GATEWAY_PORT}
EOF
  success "Gateway '${GATEWAY_NAME}' aplicado."

  info "Aguardando endereço externo do Gateway..."
  local address=""
  local attempt
  for attempt in $(seq 1 30); do
    address=$(kubectl get gateway "${GATEWAY_NAME}" \
      --namespace "${NAMESPACE}" \
      -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)
    if [[ -n "${address}" ]]; then
      success "Gateway disponível em: ${address}:${GATEWAY_PORT}"
      break
    fi
    info "Aguardando... (${attempt}/30)"
    sleep 5
  done

  if [[ -z "${address}" ]]; then
    address="<pendente>"
    warn "Endereço externo ainda não atribuído. Verifique com: kubectl get gateway ${GATEWAY_NAME} -n ${NAMESPACE}"
  fi

  echo ""
  echo -e "${BOLD}${GREEN}Envoy Gateway instalado com sucesso!${NC}"
  echo -e "  Cluster:       ${CLUSTER}"
  echo -e "  Versão:        ${ENVOY_GATEWAY_VERSION}"
  echo -e "  Namespace:     ${NAMESPACE}"
  echo -e "  GatewayClass:  ${GATEWAY_CLASS_NAME}"
  echo -e "  Gateway:       ${GATEWAY_NAME}"
  echo -e "  Endereço:      ${GREEN}${address}:${GATEWAY_PORT}${NC}"
  echo ""
  echo -e "${CYAN}Exemplo de HTTPRoute para expor um serviço:${NC}"
  cat <<EOF
  apiVersion: gateway.networking.k8s.io/v1
  kind: HTTPRoute
  metadata:
    name: minha-rota
    namespace: default
  spec:
    parentRefs:
    - name: ${GATEWAY_NAME}
      namespace: ${NAMESPACE}
    rules:
    - matches:
      - path:
          type: PathPrefix
          value: /minha-app
      filters:
      - type: URLRewrite
        urlRewrite:
          path:
            type: ReplacePrefixMatch
            replacePrefixMatch: /
      backendRefs:
      - name: meu-service
        port: 8080
EOF
  echo ""
}

# =============================================================================
# 4. Remoção
# =============================================================================
remove_envoy_gateway() {
  echo ""
  echo -e "${BOLD}${RED}Serão removidos do cluster '${CLUSTER}':${NC}"
  echo "  • Gateway '${GATEWAY_NAME}' (${NAMESPACE}) e GatewayClass '${GATEWAY_CLASS_NAME}'"
  echo "  • HTTPRoutes associados ao Gateway e BackendTrafficPolicies"
  echo "  • Release Helm '${HELM_RELEASE}' (${NAMESPACE})"
  echo "  • CRDs do Envoy Gateway (gateway.envoyproxy.io)"
  echo "  • Namespace '${NAMESPACE}'"
  echo ""
  warn "Rotas e serviços que dependem do Envoy Gateway irão parar de funcionar."
  echo ""

  confirm_no "Confirma a remoção completa do Envoy Gateway?" || { info "Operação cancelada."; exit 0; }

  # 1. Remove Gateway, HTTPRoutes, BackendTrafficPolicies e GatewayClass antes do Helm
  info "Removendo Gateway, rotas e GatewayClass..."
  kubectl delete gateway "${GATEWAY_NAME}" -n "${NAMESPACE}" --ignore-not-found=true >/dev/null 2>&1 || true

  local httproutes
  httproutes=$(kubectl get httproute -A \
    -o jsonpath='{range .items[?(@.spec.parentRefs[*].name=="'"${GATEWAY_NAME}"'")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' \
    2>/dev/null || true)
  if [[ -n "${httproutes}" ]]; then
    while IFS='/' read -r ns name; do
      [[ -z "${ns}" || -z "${name}" ]] && continue
      kubectl delete httproute "${name}" -n "${ns}" --ignore-not-found=true >/dev/null 2>&1 || true
      info "  HTTPRoute ${ns}/${name} removido."
    done <<< "${httproutes}"
  fi

  local policies
  policies=$(kubectl get backendtrafficpolicies -A \
    -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' \
    2>/dev/null || true)
  if [[ -n "${policies}" ]]; then
    while IFS='/' read -r ns name; do
      [[ -z "${ns}" || -z "${name}" ]] && continue
      kubectl delete backendtrafficpolicy "${name}" -n "${ns}" --ignore-not-found=true >/dev/null 2>&1 || true
      info "  BackendTrafficPolicy ${ns}/${name} removido."
    done <<< "${policies}"
  fi

  kubectl delete gatewayclass "${GATEWAY_CLASS_NAME}" --ignore-not-found=true >/dev/null 2>&1 || true
  success "Recursos de Gateway limpos."

  # 2. Remove release Helm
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

  # 3. Remove CRDs do Envoy Gateway
  local crds
  crds=$(kubectl get crd -o name 2>/dev/null | grep "gateway.envoyproxy.io" || true)
  if [[ -n "${crds}" ]]; then
    info "Removendo CRDs do Envoy Gateway..."
    echo "${crds}" | xargs kubectl delete --ignore-not-found=true >/dev/null 2>&1 || true
    success "CRDs removidos."
  else
    warn "Nenhum CRD do Envoy Gateway encontrado — pulando."
  fi

  # 4. Remove namespace forçadamente se travar
  force_delete_namespace "${NAMESPACE}"

  echo ""
  echo -e "${BOLD}${GREEN}Envoy Gateway removido com sucesso!${NC}"
}

# =============================================================================
# 5. Menu principal
# =============================================================================
main() {
  check_prereqs

  echo ""
  echo -e "${BOLD}${CYAN}Envoy Gateway Manager (${CLUSTER})${NC}"
  echo ""
  echo -e "  ${BOLD}1)${NC} Instalar / atualizar Envoy Gateway (${ENVOY_GATEWAY_VERSION})"
  echo -e "  ${BOLD}2)${NC} Remover Envoy Gateway              (Gateway, rotas, CRDs e namespace)"
  echo -e "  ${BOLD}3)${NC} Sair"
  echo ""

  local choice
  read -rp "$(echo -e "${BOLD}Escolha [1-3]: ${NC}")" choice
  choice="${choice//$'\r'/}"

  case "${choice}" in
    1) install_envoy_gateway ;;
    2) remove_envoy_gateway ;;
    3) info "Saindo."; exit 0 ;;
    *) error "Opção inválida." ;;
  esac
}

main
