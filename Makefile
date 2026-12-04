include .env
-include .envrc
export

run:
	docker compose up --wait
