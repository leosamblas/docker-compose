# Kubernetes Dashboards (Radar & Headlamp)

Use o script unificado e interativo para escolher entre **Skyhook Radar** (+ Grafana Beyla Live Traffic) e **Headlamp** (Kubernetes Dashboard + Metrics Server), ou remover qualquer um deles (ou ambos) sem precisar passar parâmetros:

```bash
bash kubernetes/k8s-dashboard.sh
```

## Opções do menu interativo

Ao executar o script, ele valida `kubectl`, `helm` e o cluster ativo, exibindo o menu abaixo:

1. **Instalar / acessar Skyhook Radar (+ Beyla Live Traffic)**
   - Instala ou atualiza o [Skyhook Radar](https://github.com/skyhook-io/radar) no namespace `radar`.
   - Pergunta se deseja incluir o [Live Traffic com Grafana Beyla](https://github.com/skyhook-io/radar/blob/main/docs/traffic-beyla.md):
     - Reutiliza um Prometheus Operator existente no cluster ou instala um `kube-prometheus-stack` enxuto (sem Grafana e Alertmanager) no namespace `monitoring`.
     - Instala o `grafana/beyla` no namespace `beyla` com métricas eBPF `application,network`, atributos recomendados (`transport`, `k8s.src.node.name`, `k8s.dst.node.name`), `Service` e `ServiceMonitor`.
   - Pergunta se deseja abrir o `port-forward` direto em `http://localhost:9280`.

2. **Instalar / acessar Headlamp (K8s Dashboard + Metrics Server)**
   - Instala o Metrics Server (aplicando `--kubelet-insecure-tls` automaticamente em clusters locais).
   - Instala ou atualiza o [Headlamp](https://headlamp.dev) no namespace `headlamp`.
   - Cria o `ServiceAccount` `headlamp-admin` com `cluster-admin` e gera um token de acesso (`24h`).
   - Pergunta se deseja abrir o `port-forward` direto em `http://localhost:8080`.

3. **Remover apenas Skyhook Radar (+ Beyla e Prometheus)**
   - Remove as releases e namespaces `radar`, `beyla` e `kube-prometheus-stack` (`monitoring`, somente se gerenciada pelo script).

4. **Remover apenas Headlamp (+ Metrics Server)**
   - Remove a release e namespace `headlamp`, `ServiceAccount`/`ClusterRoleBinding` `headlamp-admin` e o Metrics Server.

5. **Remover TUDO (Radar + Headlamp)**
   - Executa a remoção completa de tudo que foi instalado pelos dois dashboards após confirmação.

6. **Sair**

---

# Envoy Gateway

Use o script unificado e interativo para instalar, atualizar ou remover o **Envoy Gateway** (Ingress Controller via Gateway API) sem precisar passar parâmetros:

```bash
bash kubernetes/envoy-gateway.sh
```

## Opções do menu interativo

1. **Instalar / atualizar Envoy Gateway**
   - Verifica `kubectl`, `helm` e conectividade com o cluster.
   - Instala ou atualiza a release Helm `eg` no namespace `envoy-gateway-system` e aguarda os pods ficarem prontos.
   - Aplica a `GatewayClass` `envoy` e o `Gateway` `main-gateway` (porta `80`).
   - Aguarda o endereço externo do Gateway e exibe um exemplo de `HTTPRoute`.

2. **Remover Envoy Gateway**
   - Solicita confirmação e remove `Gateway` (`main-gateway`), `HTTPRoute`s associados, `BackendTrafficPolicy`s e `GatewayClass` (`envoy`).
   - Desinstala a release Helm `eg`, remove os CRDs (`gateway.envoyproxy.io`) e exclui o namespace `envoy-gateway-system` (com remoção forçada caso fique preso em `Terminating`).

3. **Sair**
