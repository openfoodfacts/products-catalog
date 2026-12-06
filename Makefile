include .env
-include .envrc
export

run:
	docker compose up --wait

stop:
	docker compose stop
