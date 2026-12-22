# Kubernetes Scripts (Dashboards, Envoy Gateway & Datadog)

Scripts unificados e interativos (sem necessidade de passar parâmetros) para gerenciar dashboards, ingress controller e observabilidade no Kubernetes.

---

## 🏗️ Scripts Inclusos

| Script | Serviço(s) | Porta(s) | Finalidade |
| :--- | :--- | :--- | :--- |
| [**`k8s-dashboard.sh`**](./k8s-dashboard.sh) | Skyhook Radar (+ Beyla/Prometheus) e Headlamp | `9280`, `8080` | Instalação, acesso via port-forward e remoção de dashboards Kubernetes |
| [**`envoy-gateway.sh`**](./envoy-gateway.sh) | Envoy Gateway (`v1.8.1`) | `80` | Ingress Controller via Kubernetes Gateway API (`GatewayClass` e `Gateway`) |
| [**`datadog-agent.sh`**](./datadog-agent.sh) | Datadog Agent + Cluster Agent | — | Monitoramento do cluster, logs, processos, KSM Core e Orchestrator Explorer |

**Pré-requisitos:** `kubectl`, `helm` e acesso a um cluster Kubernetes ativo no `kubeconfig`.

---

## 🚀 1. Kubernetes Dashboards (`k8s-dashboard.sh`)

Permite escolher entre **Skyhook Radar** (+ Grafana Beyla Live Traffic) e **Headlamp** (Kubernetes Dashboard + Metrics Server), ou remover um deles / ambos:

```bash
bash kubernetes/k8s-dashboard.sh
```

### Opções do menu

1. **Instalar / acessar Skyhook Radar (+ Beyla Live Traffic)**
   - Instala ou atualiza o [Skyhook Radar](https://github.com/skyhook-io/radar) no namespace `radar`.
   - Pergunta se deseja incluir o [Live Traffic com Grafana Beyla](https://github.com/skyhook-io/radar/blob/main/docs/traffic-beyla.md):
     - Reutiliza um Prometheus Operator existente ou instala um `kube-prometheus-stack` enxuto (sem Grafana e Alertmanager) no namespace `monitoring`.
     - Instala o `grafana/beyla` no namespace `beyla` com métricas eBPF `application,network`, atributos recomendados (`transport`, `k8s.src.node.name`, `k8s.dst.node.name`), `Service` e `ServiceMonitor`.
   - Pergunta se deseja abrir o `port-forward` em [http://localhost:9280](http://localhost:9280).
2. **Instalar / acessar Headlamp (K8s Dashboard + Metrics Server)**
   - Instala o Metrics Server (aplicando `--kubelet-insecure-tls` automaticamente em clusters locais).
   - Instala ou atualiza o [Headlamp](https://headlamp.dev) no namespace `headlamp`.
   - Cria o `ServiceAccount` `headlamp-admin` (`cluster-admin`) e gera um token de acesso (`24h`).
   - Pergunta se deseja abrir o `port-forward` em [http://localhost:8080](http://localhost:8080).
3. **Remover apenas Skyhook Radar (+ Beyla e Prometheus)**
   - Remove releases, finalizers presos de CRs do Prometheus Operator, webhooks residuais e namespaces (`radar`, `beyla` e `monitoring` se gerenciado pelo script).
4. **Remover apenas Headlamp (+ Metrics Server)**
   - Remove a release e namespace `headlamp`, `ServiceAccount`/`ClusterRoleBinding` `headlamp-admin` e o Metrics Server.
5. **Remover TUDO (Radar + Headlamp)**
   - Remove completamente todos os recursos instalados pelos dois dashboards após confirmação.
6. **Sair**

---

## 🌐 2. Envoy Gateway (`envoy-gateway.sh`)

Instala, atualiza ou remove o **Envoy Gateway** (Gateway API):

```bash
bash kubernetes/envoy-gateway.sh
```

### Opções do menu

1. **Instalar / atualizar Envoy Gateway**
   - Instala ou atualiza a release Helm `eg` no namespace `envoy-gateway-system` e aguarda os pods ficarem prontos.
   - Aplica a `GatewayClass` `envoy` e o `Gateway` `main-gateway` (porta `80`).
   - Aguarda o endereço externo do Gateway e exibe um exemplo de `HTTPRoute`.
2. **Remover Envoy Gateway**
   - Solicita confirmação e remove `Gateway`, `HTTPRoute`s associados, `BackendTrafficPolicy`s, `GatewayClass`, release Helm `eg`, CRDs (`gateway.envoyproxy.io`) e o namespace `envoy-gateway-system` (com remoção forçada caso fique preso em `Terminating`).
3. **Sair**

---

## 📊 3. Datadog Agent (`datadog-agent.sh`)

Instala, verifica o status ou remove o **Datadog Agent** para monitoramento completo do cluster:

```bash
bash kubernetes/datadog-agent.sh
```

### 🔐 Segurança das chaves

- `DD_API_KEY` (e `DD_APP_KEY` opcional) são solicitadas em **modo oculto (`read -rsp`)** apenas em memória e removidas com `unset` logo após a aplicação.
- As credenciais são aplicadas diretamente em um Kubernetes `Secret` (`datadog-secret`) via `stdin` e referenciadas no Helm por `apiKeyExistingSecret` — **nenhum arquivo sensível é gravado em disco ou versionado no Git**.
- O [`.gitignore`](../.gitignore) na raiz bloqueia arquivos `.env`, `.env.*`, `*secret*.yaml`, `*.secret`, `*.key`, `*.pem` e `datadog-values.local.yaml`.

### Opções do menu

1. **Instalar / atualizar Datadog Agent**
   - Permite escolher o site Datadog (`datadoghq.com`, `us3.datadoghq.com`, `us5.datadoghq.com`, `datadoghq.eu`, `ap1.datadoghq.com`, `ap2.datadoghq.com`), nome do cluster e habilitar coleta de logs e Process Agent.
   - Cria ou reutiliza o `Secret` `datadog-secret` no namespace `datadog`.
   - Instala o chart oficial `datadog/datadog` com **Cluster Agent**, **Kubernetes State Metrics Core** e **Orchestrator Explorer** habilitados (ajustando `kubelet.tlsVerify=false` automaticamente em clusters locais).
2. **Verificar status do Datadog Agent**
   - Lista os pods no namespace `datadog` e exibe um resumo do `agent status`.
3. **Remover Datadog Agent**
   - Solicita confirmação e remove a release Helm `datadog`, o `Secret` `datadog-secret`, webhooks residuais e o namespace `datadog` (com remoção forçada caso fique preso em `Terminating`).
4. **Sair**
