.PHONY: create-clusters create-dev create-pro get-nodes create-namespaces get-namespaces
.PHONY: create-postgres-secrets get-postgres-secrets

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
	kubectl apply --context k3d-pro -f namespaces/pro.yaml

get-namespaces:
	kubectl get namespace dev --context k3d-dev
	kubectl get namespace pro --context k3d-pro

create-postgres-secrets:
	kubectl apply --context k3d-dev -n dev -f secrets/postgres.yaml
	kubectl apply --context k3d-pro -n pro -f secrets/postgres.yaml

get-postgres-secrets:
	kubectl get secret postgres-credentials --context k3d-dev -n dev
	kubectl get secret postgres-credentials --context k3d-pro -n pro
