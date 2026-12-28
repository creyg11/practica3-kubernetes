.PHONY: create-clusters create-dev create-pro get-nodes

create-clusters: create-dev create-pro

create-dev:
	k3d cluster create dev --servers 1 --agents 2 -p "127.0.0.1:8081:80@loadbalancer"

create-pro:
	k3d cluster create pro --servers 1 --agents 2 -p "127.0.0.1:8082:80@loadbalancer"

get-nodes:
	kubectl get nodes --context k3d-dev
	kubectl get nodes --context k3d-pro
