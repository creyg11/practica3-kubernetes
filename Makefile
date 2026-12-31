.PHONY: create-clusters create-dev create-pro get-nodes create-namespaces get-namespaces create-postgres-secrets get-postgres-secrets create-minio-secrets get-minio-secrets
.PHONY: build-web-dev deploy-dev get-dev build-web-pro deploy-pro get-pro
.PHONY: setup-monitoring-repo deploy-monitoring-dev deploy-monitoring-pro get-monitoring-dev get-monitoring-pro
.PHONY: dashboard-dev dashboard-pro grafana-dev grafana-pro grafana-password-dev grafana-password-pro prometheus-dev
.PHONY: test-app test-app-dev test-app-pro test-postgres-persistence test-web-availability

#port-forwarding:
#kubectl port-forward TIPO/NOMBRE PUERTO_LOCAL:PUERTO_REMOTO --context CONTEXTO -n NAMESPACE

#cat /etc/hosts

create-clusters: create-dev create-pro

create-dev:
	k3d cluster create dev --servers 1 --agents 2 -p "127.0.0.1:8081:80@loadbalancer"

create-pro:
	k3d cluster create pro --servers 1 --agents 2 -p "127.0.0.1:8082:80@loadbalancer"

get-nodes:
	kubectl get nodes --context k3d-dev
	kubectl get nodes --context k3d-pro

create-namespaces:
	kubectl apply --context k3d-dev -f namespaces/dev.yaml
	kubectl apply --context k3d-dev -f namespaces/monitoring.yaml
	kubectl apply --context k3d-pro -f namespaces/pro.yaml
	kubectl apply --context k3d-pro -f namespaces/monitoring.yaml

get-namespaces:
	kubectl get namespace dev monitoring --context k3d-dev
	kubectl get namespace pro monitoring --context k3d-pro

create-postgres-secrets:
	kubectl apply --context k3d-dev -n dev -f secrets/dev/postgres.yaml
	kubectl apply --context k3d-pro -n pro -f secrets/pro/postgres.yaml

get-postgres-secrets:
	kubectl get secret postgres-credentials --context k3d-dev -n dev
	kubectl get secret postgres-credentials --context k3d-pro -n pro

create-minio-secrets:
	kubectl apply --context k3d-dev -n dev -f secrets/dev/minio.yaml
	kubectl apply --context k3d-pro -n pro -f secrets/pro/minio.yaml

get-minio-secrets:
	kubectl get secret minio-credentials --context k3d-dev -n dev
	kubectl get secret minio-credentials --context k3d-pro -n pro

# Cada etiqueta debe coincidir con la imagen de su values-dev.yaml o values-pro.yaml.
WEB_IMAGE_DEV = seleccion-web:dev-1
WEB_IMAGE_PRO = seleccion-web:pro-1

# Los nodos de k3d necesitan su propia copia de la imagen de Flask.
build-web-dev:
	docker build -t $(WEB_IMAGE_DEV) ./app
	k3d image import $(WEB_IMAGE_DEV) -c dev

# Con -f elegimos el Dockerfile que instala Gunicorn y el cliente de Redis.
build-web-pro:
	docker build -f ./app/Dockerfile.prod -t $(WEB_IMAGE_PRO) ./app
	k3d image import $(WEB_IMAGE_PRO) -c pro

# Instala el chart si todavía no existe o actualiza la instalación de DEV.
# Tras el --wait de Helm, solo se cargan las imágenes si hay cambios o es la primera vez.
deploy-dev: build-web-dev
	helm upgrade --install seleccion ./charts/seleccion --kube-context k3d-dev -n dev -f ./charts/seleccion/values-dev.yaml --wait
	bash minio-seed.sh dev

# Make ejecuta primero build-web-pro para que los nodos tengan la imagen antes de desplegar.
deploy-pro: build-web-pro
	helm upgrade --install seleccion ./charts/seleccion --kube-context k3d-pro -n pro -f ./charts/seleccion/values-pro.yaml --wait
	bash minio-seed.sh pro

get-dev:
	# Flask puede tener las dos réplicas listas aunque un nodo de DEV esté caído.
	kubectl get nodes --context k3d-dev
	kubectl get daemonsets -A --context k3d-dev
	kubectl get all,configmaps,secrets,pvc,ingress --context k3d-dev -n dev

get-pro:
	kubectl get nodes --context k3d-pro
	kubectl get daemonsets -A --context k3d-pro
	kubectl get all,configmaps,secrets,pvc,ingress,pdb --context k3d-pro -n pro

# Fijamos la misma versión del chart de monitorización en ambos clústeres.
MONITORING_CHART = prometheus-community/kube-prometheus-stack
MONITORING_VERSION = 96.14.0

# Helm guarda el repositorio en nuestro equipo. Sirve para DEV y PRO.
# Actualizamos el índice y comprobamos que aparece el chart sin instalarlo.
setup-monitoring-repo:
	helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
	helm repo update prometheus-community
	helm search repo $(MONITORING_CHART)

# La release monitoring se instala y actualiza por separado de seleccion.
deploy-monitoring-dev:
	helm upgrade --install monitoring $(MONITORING_CHART) --version $(MONITORING_VERSION) --kube-context k3d-dev -n monitoring -f ./monitoring/values.yaml --wait
	$(MAKE) dashboard-dev

deploy-monitoring-pro:
	helm upgrade --install monitoring $(MONITORING_CHART) --version $(MONITORING_VERSION) --kube-context k3d-pro -n monitoring -f ./monitoring/values.yaml --wait
	$(MAKE) dashboard-pro

# Helm genera el ConfigMap, el Middleware y el Ingress de Grafana.
# kubectl lee el YAML por la entrada estándar (-f -). No se instala otra release.
dashboard-dev:
	helm template dashboard ./monitoring/dashboard --set entorno=dev -f charts/seleccion/values.yaml -f charts/seleccion/values-dev.yaml | kubectl apply --context k3d-dev -f -

dashboard-pro:
	helm template dashboard ./monitoring/dashboard --set entorno=pro -f charts/seleccion/values.yaml -f charts/seleccion/values-pro.yaml | kubectl apply --context k3d-pro -f -

# Ambos clústeres usan el namespace monitoring. El contexto elige cuál consultar.
get-monitoring-dev:
	kubectl get all,ingress --context k3d-dev -n monitoring

get-monitoring-pro:
	kubectl get all,ingress --context k3d-pro -n monitoring

# Abre http://localhost:9090 en el navegador. Ctrl+C cierra el túnel y Prometheus sigue funcionando.
prometheus-dev:
	kubectl port-forward --context k3d-dev -n monitoring service/monitoring-kube-prometheus-prometheus 9090:9090

# El Ingress permite entrar directamente. Estos comandos solo muestran el enlace.
grafana-dev:
	@echo "http://grafana.dev.localhost:8081/"

grafana-pro:
	@echo "http://grafana.pro.localhost:8082/"

# Muestra la contraseña del administrador solo cuando se solicita.
grafana-password-dev:
	@kubectl --context k3d-dev -n monitoring get secret monitoring-grafana -o go-template='{{index .data "admin-password" | base64decode}}{{"\n"}}'

grafana-password-pro:
	@kubectl --context k3d-pro -n monitoring get secret monitoring-grafana -o go-template='{{index .data "admin-password" | base64decode}}{{"\n"}}'

# Comprueba ambos entornos. Para omitir las pausas, usa make test-app AUTO=1.
test-app: test-app-dev test-app-pro

test-app-dev:
	python3 -u tests/test-app.py dev

test-app-pro:
	python3 -u tests/test-app.py pro

# Avanza con Enter. Para ejecutarla sin pausas: make test-postgres-persistence AUTO=1
# Recrea db-0 e interrumpe brevemente la conexión a PostgreSQL en DEV.
test-postgres-persistence:
	sh tests/test-postgres-persistence.sh

# Elimina un solo pod de Flask en DEV. Avanza con Enter o usa AUTO=1.
test-web-availability:
	python3 -u tests/test-web-availability.py
