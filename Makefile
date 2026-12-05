SHELL := /bin/bash
M ?= portmap
export A_IP B_IP B_USER

PA  := docker compose -f method/portmap/compose.machineA.yml
PB  := docker compose -f method/portmap/compose.machineB.yml
SA  := docker compose -f method/ssh-tunnel/compose.machineA.yml
SB  := docker compose -f method/ssh-tunnel/compose.machineB.yml
MON := docker compose -f monitoring/compose.yml

.PHONY: help setup build test load logs ps \
	portmap-a portmap-b portmap-down-a portmap-down-b \
	swarm-init overlay-up overlay-encrypted overlay-status overlay-down \
	ssh-a ssh-b tunnel-start tunnel-stop ssh-down-a ssh-down-b \
	bench scan capture mon-up mon-b mon-down

help:
	@printf '%s\n' \
	  'Setup:      setup build' \
	  'Port map:   portmap-b portmap-a portmap-down-a portmap-down-b' \
	  'Overlay:    swarm-init overlay-up overlay-encrypted overlay-status overlay-down' \
	  'SSH tunnel: ssh-b ssh-a tunnel-start tunnel-stop ssh-down-a ssh-down-b' \
	  'Checks:     test load logs ps' \
	  'Measure:    bench scan capture   (M=portmap|overlay|ssh-tunnel)' \
	  'Monitoring: mon-up mon-b mon-down'

setup:
	./setup.sh

build:
	docker build -t netlab-app:latest app

portmap-b:
	$(PB) up -d

portmap-a:
	$(PA) up -d --build

portmap-down-a:
	B_IP=$${B_IP:-unused} $(PA) down

portmap-down-b:
	$(PB) down

swarm-init:
	bash method/overlay/swarm.sh init "$(A_IP)"

overlay-up:
	bash method/overlay/swarm.sh deploy

overlay-encrypted:
	@if docker network inspect netlab-overlay >/dev/null 2>&1; then echo "Run 'make overlay-down' first"; exit 1; fi
	docker network create --driver overlay --attachable --opt encrypted netlab-overlay
	bash method/overlay/swarm.sh deploy

overlay-status:
	bash method/overlay/swarm.sh status

overlay-down:
	bash method/overlay/swarm.sh down

ssh-b:
	$(SB) up -d

tunnel-start:
	bash method/ssh-tunnel/tunnel.sh start

tunnel-stop:
	bash method/ssh-tunnel/tunnel.sh stop

ssh-a: tunnel-start
	$(SA) up -d --build

ssh-down-a:
	$(SA) down
	bash method/ssh-tunnel/tunnel.sh stop

ssh-down-b:
	$(SB) down

test:
	@for p in ping counter redis-ping; do curl -sS -m 5 -w '  [%{http_code}]\n' http://127.0.0.1:8000/$$p; done

load:
	@while true; do curl -s -m 3 -o /dev/null -w '%{http_code} %{time_total}s\n' http://127.0.0.1:8000/counter; sleep 0.5; done

logs:
	@if [ "$(M)" = overlay ]; then docker service logs -f --tail 20 netlab_app; else docker logs -f --tail 20 netlab-app; fi

ps:
	docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'

bench:
	bash benchmark/bench.sh $(M)

scan:
	bash security/scan.sh $(M)

capture:
	bash security/capture.sh $(M)

mon-up:
	$(MON) up -d

mon-b:
	GRAFANA_PASSWORD=unused $(MON) up -d --no-deps cadvisor

mon-down:
	GRAFANA_PASSWORD=unused $(MON) down
