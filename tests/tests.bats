
#!/usr/bin/env bats

setup_file() {
    REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." >/dev/null 2>&1 && pwd)"
    cd "$REPO_ROOT" || return 1

    # Compilar cloud-provider-kind
    make || return 1

    # Crear directorio temporal
    TMP_DIR=$(mktemp -d) || return 1
    export TMP_DIR

    # Detectar sistema operativo
    OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    ARCH=$(uname -m)

    # Normalizar arquitectura
    case "$ARCH" in
        arm64|aarch64)
            ARCH="arm64"
            ;;
        x86_64|amd64)
            ARCH="amd64"
            ;;
        *)
            echo "Arquitectura no compatible: $ARCH" >&2
            return 1
            ;;
    esac

    # Validar sistema operativo
    case "$OS" in
        darwin|linux)
            ;;
        *)
            echo "Sistema operativo no compatible: $OS" >&2
            return 1
            ;;
    esac

    echo "Plataforma detectada: ${OS}/${ARCH}" >&3

    # Descargar kubectl
    KUBECTL_VERSION=$(curl -fsSL https://dl.k8s.io/release/stable.txt) || return 1

    curl -fL --retry 3 \
        -o "${TMP_DIR}/kubectl" \
        "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/${OS}/${ARCH}/kubectl" || return 1

    chmod +x "${TMP_DIR}/kubectl"

    # Descargar KIND
    KIND_VERSION="v0.33.0"

    curl -fL --retry 3 \
        -o "${TMP_DIR}/kind" \
        "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-${OS}-${ARCH}" || return 1

    chmod +x "${TMP_DIR}/kind"

    # Configurar PATH
    PATH="${TMP_DIR}:${PATH}"
    export PATH

    # Verificar herramientas descargadas
    kind version || return 1
    kubectl version --client || return 1

    # Evitar modificar un cluster existente
    if kind get clusters | grep -Fxq "kccm"; then
        echo "ERROR: Ya existe un cluster llamado kccm." >&2
        echo "No se modificara el cluster existente." >&2
        return 1
    fi

    # Crear cluster de pruebas
    KIND_CLUSTER_CREATED=1
    export KIND_CLUSTER_CREATED

    kind create cluster --name kccm --wait 1m || return 1

    # Generar kubeconfig
    kind get kubeconfig --name kccm > "${TMP_DIR}/kubeconfig" || return 1

    # Esperar a que Kubernetes este listo
    kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        wait --for=condition=ready pods \
        --namespace=kube-system \
        -l k8s-app=kube-dns \
        --timeout=3m || return 1

    # Configurar nodo
    kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        label node kccm-control-plane \
        node.kubernetes.io/exclude-from-external-load-balancers- || return 1

    # Iniciar cloud-provider-kind
    nohup bin/cloud-provider-kind \
        > "${TMP_DIR}/kccm-kind.log" 2>&1 &

    CLOUD_PROVIDER_KIND_PID=$!
    export CLOUD_PROVIDER_KIND_PID

    echo "Cloud Provider iniciado: PID ${CLOUD_PROVIDER_KIND_PID}" >&3
}

teardown_file() {
    echo "=== DIAGNOSTICO E2E ===" >&3

    # Mostrar logs del Cloud Provider
    if [[ -n "${TMP_DIR:-}" && -f "${TMP_DIR}/kccm-kind.log" ]]; then
        echo "=== LOG CLOUD PROVIDER ===" >&3
        tail -n 80 "${TMP_DIR}/kccm-kind.log" >&3
    fi

    # Consultar recursos del cluster antes de eliminarlo
    if [[ -n "${TMP_DIR:-}" && -f "${TMP_DIR}/kubeconfig" ]]; then
        echo "=== SERVICIOS LOADBALANCER ===" >&3
        kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
            get svc -A -o wide >&3 || true

        echo "=== PODS ===" >&3
        kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
            get pods -A -o wide >&3 || true

        echo "=== EVENTOS RECIENTES ===" >&3
        kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
            get events -A --sort-by=.lastTimestamp >&3 || true
    fi

    # Verificar estado del proceso
    if [[ -n "${CLOUD_PROVIDER_KIND_PID:-}" ]]; then
        if kill -0 "${CLOUD_PROVIDER_KIND_PID}" 2>/dev/null; then
            echo "Cloud Provider: proceso activo" >&3
        else
            echo "Cloud Provider: proceso finalizado" >&3
        fi
    fi

    # Detener solamente el proceso iniciado por las pruebas
    if [[ -n "${CLOUD_PROVIDER_KIND_PID:-}" ]]; then
        kill "${CLOUD_PROVIDER_KIND_PID}" 2>/dev/null || true
    fi

    # Eliminar solamente el cluster creado por estas pruebas
    if [[ "${KIND_CLUSTER_CREATED:-0}" == "1" ]]; then
        kind delete cluster --name kccm || true
    fi

    # Eliminar archivos temporales
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR}" ]]; then
        rm -rf -- "${TMP_DIR}"
    fi

    echo "=== FIN DEL DIAGNOSTICO E2E ===" >&3
}

@test "ExternalTrafficPolicy: Local" {
    kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        apply -f examples/loadbalancer_etp_local.yaml

    kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        wait --for=condition=ready pods \
        -l app=MyLocalApp --timeout=3m

    for i in {1..5}; do
        IP=$(kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
            get services lb-service-local \
            --output jsonpath='{.status.loadBalancer.ingress[0].ip}')

        [[ -n "$IP" ]] && break || sleep 1
    done

    echo "LoadBalancer IP: ${IP:-SIN ASIGNAR}"

    POD=$(kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        get pod -l app=MyLocalApp \
        -o jsonpath='{.items[0].metadata.name}')

    echo "Pod esperado: $POD"

    HOSTNAME=""

    if [[ -n "$IP" ]]; then
        for i in {1..5}; do
            HOSTNAME=$(curl -fsS --max-time 5 \
                "http://${IP}:80/hostname" || true)

            [[ -n "$HOSTNAME" ]] && break || sleep 1
        done
    fi

    echo "Hostname recibido: ${HOSTNAME:-SIN RESPUESTA}"

    [ "$HOSTNAME" = "$POD" ]
}

@test "ExternalTrafficPolicy: Cluster" {
    kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        apply -f examples/loadbalancer_etp_cluster.yaml

    kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        wait --for=condition=ready pods \
        -l app=MyClusterApp --timeout=3m

    for i in {1..5}; do
        IP=$(kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
            get services lb-service-cluster \
            --output jsonpath='{.status.loadBalancer.ingress[0].ip}')

        [[ -n "$IP" ]] && break || sleep 1
    done

    echo "LoadBalancer IP: ${IP:-SIN ASIGNAR}"

    POD=$(kubectl --kubeconfig "${TMP_DIR}/kubeconfig" \
        get pod -l app=MyClusterApp \
        -o jsonpath='{.items[0].metadata.name}')

    echo "Pod esperado: $POD"

    HOSTNAME=""

    if [[ -n "$IP" ]]; then
        for i in {1..5}; do
            HOSTNAME=$(curl -fsS --max-time 5 \
                "http://${IP}:80/hostname" || true)

            [[ -n "$HOSTNAME" ]] && break || sleep 1
        done
    fi

    echo "Hostname recibido: ${HOSTNAME:-SIN RESPUESTA}"

    [ "$HOSTNAME" = "$POD" ]
}
