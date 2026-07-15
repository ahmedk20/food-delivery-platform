# QuickBite — Food Delivery Platform

A production-shaped food-delivery backend built as three independent microservices: customer and
restaurant management, ordering and payments, and analytics. Each service owns its data, deploys on
its own pipeline, and talks to the others over HTTP and RabbitMQ. The whole platform runs on AWS ECS
Fargate behind a single load balancer.

This repository is the entry point: it holds the architecture, the local development stack, and links
to the three service repositories.

**→ [ARCHITECTURE.md](./ARCHITECTURE.md) — the AWS deployment architecture, request routing, security
model, and CI/CD pipeline.**

---

## The services

| Service | Repository | Stack | Owns |
|---|---|---|---|
| **core** | [food-delivery-core-service](https://github.com/ahmedk20/food-delivery-core-service) | Node.js, TypeScript, Express 5, PostgreSQL, Redis | Authentication (JWT), RBAC, users, restaurants, branches, products, addresses |
| **order** | [food-delivery-order-service](https://github.com/ahmedk20/food-delivery-order-service) | Node.js, TypeScript, Express 5, PostgreSQL (sharded), Redis, socket.io | Order lifecycle, payments (Kashier), delivery assignment, agent presence and earnings, restaurant balances |
| **analytics** | [food-delivery-analytics-service](https://github.com/ahmedk20/food-delivery-analytics-service) | Go, chi, MongoDB | Day-grained aggregates built from order events; read-only reporting APIs |

Each service is a separate repository with its own tests, migrations, Dockerfile, and GitHub Actions
deploy workflow.

---

## How the services fit together

```mermaid
flowchart LR
    client([Client]):::ext --> alb["Application Load Balancer<br/>path routing"]:::net

    alb --> core["core-service<br/>Node / TS<br/>:3000"]:::svc
    alb --> order["order-service<br/>Node / TS<br/>:3001"]:::svc
    alb --> analytics["analytics-service<br/>Go<br/>:3002"]:::svc

    order -->|"HTTP: price, stock,<br/>address, user lookups"| core
    analytics -->|"HTTP: RBAC permissions"| core

    core -->|"publish"| mq{{"RabbitMQ"}}:::mq
    order -->|"publish"| mq
    mq -->|"rbac.permissions_changed"| order
    mq -->|"order.placed, order.delivered"| analytics

    core --> pgcore[("PostgreSQL<br/>core")]:::db
    order --> pgshards[("PostgreSQL<br/>per-region shards")]:::db
    analytics --> mongo[("MongoDB<br/>aggregates")]:::db

    classDef svc fill:#2d6cdf,stroke:#1b3f8b,color:#fff;
    classDef db fill:#1f7a4d,stroke:#0d3d26,color:#fff;
    classDef mq fill:#b0703a,stroke:#5e3a1c,color:#fff;
    classDef net fill:#6b4fb0,stroke:#3a2a63,color:#fff;
    classDef ext fill:#555,stroke:#222,color:#fff;
```

**Synchronous (HTTP)** is used only where the caller cannot proceed without an answer: `order` asks
`core` to validate product price and stock, resolve a delivery address, and confirm the customer
exists — all at order-placement time. Calls use a 5-second timeout with three retries on network
errors and 5xx only. Read paths never call across services; they read snapshots persisted at write
time.

**Asynchronous (RabbitMQ)** carries everything that can be eventually consistent: order events feed
the analytics aggregates, and RBAC permission changes invalidate the permission cache in the other
services. Every publisher writes to a transactional outbox in the same database transaction as the
state change, so an event can never be published for a transaction that rolled back. Consumers
deduplicate on `eventId`, which makes redelivery safe.

---

## Engineering decisions worth reading

**Per-region sharding.** The order domain is sharded by country: `eg` and `ksa` each get an
independent PostgreSQL cluster, plus a separate archive cluster each. There is no coordinator — the
service resolves a region per request (`X-Region`) and routes every query through `db(region)`.
Migrations run per shard explicitly. The routing key is `region`, not `country_code`, so a country
can later be sub-sharded (`eg-cai`) without a schema change.

**Partitioning at the table level.** `orders`, `transactions`, `deliveries`, and
`payment_webhook_events` are range-partitioned monthly by `pg_partman`. This constrains the schema in
ways that are easy to get wrong: every unique constraint must include the partition key, so
`UNIQUE (public_id)` becomes `UNIQUE (public_id, created_at)`, and foreign keys into partitioned
tables are enforced in the service layer rather than the database.

**Money as integers.** Every monetary value is stored in the smallest currency unit (piastres, halalas)
as an integer. Currency is resolved once at order placement and copied verbatim to every downstream
row — the order owns its currency for life rather than re-deriving it.

**Two-layer idempotency.** Order placement, payment initiation, cancellation, and payouts all accept
an `Idempotency-Key`. Redis is the fast path; an `idempotency_keys` table is the fallback when Redis
is unavailable. Kashier webhook replays are additionally deduplicated by a database unique constraint.

**Real-time without sticky sessions.** `order-service` runs socket.io on the same HTTP server, with
`@socket.io/redis-adapter` fanning events out across instances, so the load balancer needs no session
affinity. Clients are authorized at handshake and receive the channels they may subscribe to.

**Delivery assignment on Redis geo.** Agent presence lives in a Redis sorted set per region.
Assignment searches candidates within a radius, waits for an accept, and falls through to the next
candidate on timeout, then to broadcast after repeated failures.

**No stored cloud credentials.** GitHub Actions authenticates to AWS through OIDC federation; the
deploy role's trust policy is scoped to the exact repositories and issues short-lived tokens.

---

## Running the platform locally

The three services are separate repositories, so clone them into this directory first — the Compose
file builds from `./core-service`, `./order-service`, and `./analytics-service`.

```bash
git clone https://github.com/ahmedk20/food-delivery-platform.git
cd food-delivery-platform

./clone-services.sh          # clones the three service repos side by side

docker compose up --build
```

This brings up PostgreSQL (with PostGIS and `pg_partman` from `docker/postgres`), Redis, RabbitMQ,
MongoDB, and the five application containers.

| Service | URL |
|---|---|
| core | http://localhost:3000 |
| order | http://localhost:3001 |
| analytics | http://localhost:3002 |
| RabbitMQ management | http://localhost:15672 |

Each service repository documents its own environment variables and migration commands.

---

## What's in this repository

```
ARCHITECTURE.md        AWS architecture, routing, security model, CI/CD
docker-compose.yml     Full local stack: 4 data stores + 5 app containers
docker/postgres/       PostgreSQL image with PostGIS + pg_partman
loadtest/              Seed data for load testing
clone-services.sh      Clones the three service repositories
```
