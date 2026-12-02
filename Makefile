.PHONY: install lint test test-integration up down fmt

install:            ## install app dependencies
	cd app && npm ci

lint:               ## eslint
	cd app && npm run lint

test:               ## unit tests (in-memory repository)
	cd app && npm test

test-integration:   ## unit + integration tests against DynamoDB Local on :8000
	docker run -d --rm --name ddb-test -p 8000:8000 amazon/dynamodb-local:latest
	cd app && DYNAMODB_ENDPOINT=http://localhost:8000 npm test; status=$$?; docker stop ddb-test; exit $$status

up:                 ## run API + DynamoDB Local in Docker
	docker compose up --build

down:
	docker compose down

fmt:                ## terraform fmt
	terraform fmt -recursive infra
