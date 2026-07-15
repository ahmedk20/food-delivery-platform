# QuickBite — AWS Architecture

Cloud architecture for the QuickBite food-delivery backend, running on ECS Fargate in `eu-north-1`.
Three microservices (core, order, analytics) run as containers in private subnets behind a single
path-routed Application Load Balancer, backed by managed data stores, connected internally with ECS
Service Connect, and delivered by a GitHub Actions + OIDC CI/CD pipeline.

---

## System architecture

```mermaid
flowchart TB
    client([Client / API consumer]):::ext

    subgraph AWS["AWS, eu-north-1"]
      direction TB

      subgraph VPC["VPC 10.0.0.0/16, 2 Availability Zones"]
        direction TB

        subgraph PUB["Public subnets"]
          direction LR
          alb["Application Load Balancer<br/>internet-facing, path routing"]:::net
          nat["NAT gateway"]:::net
          bastion["Bastion EC2<br/>(seed / admin)"]:::ext
        end

        subgraph PRIV["Private subnets  (no inbound internet)"]
          direction TB

          subgraph SVC["ECS Fargate services"]
            direction LR
            core["core-service<br/>(API)"]:::svc
            corew["core-worker<br/>(outbox/jobs)"]:::svc
            order["order-service<br/>(API + WebSocket)"]:::svc
            orderw["order-worker<br/>(assignment/outbox)"]:::svc
            analytics["analytics-service<br/>(Go, API + consumer)"]:::svc
          end

          subgraph PG["RDS PostgreSQL — regional sharding (×5)"]
            direction LR
            pgcore[("core")]:::db
            pgeg[("order, eg (hot)")]:::db
            pgksa[("order, ksa (hot)")]:::db
            pgaeg[("order, eg (archive)")]:::db
            pgaksa[("order, ksa (archive)")]:::db
          end

          docdb[("DocumentDB<br/>analytics, MongoDB")]:::db
          redis[("ElastiCache<br/>Redis")]:::db
          mq{{"Amazon MQ<br/>RabbitMQ"}}:::db

          vpce["VPC interface endpoints<br/>ECR, Secrets Manager, Logs"]:::net
        end
      end

      ecr[("ECR<br/>image registry")]:::net
      sm["Secrets Manager"]:::net
      cw["CloudWatch Logs"]:::net
    end

    gh["GitHub Actions<br/>OIDC — no stored keys"]:::ext

    %% ingress + routing
    client -->|"HTTP :80"| alb
    alb -->|"/api/v1* (analytics)"| analytics
    alb -->|"/api/orders*, /api/payments*, /ws* …"| order
    alb -->|"default → everything else"| core

    %% internal service-to-service (Service Connect)
    order -.->|"core-service:3000"| core
    analytics -.->|"RBAC lookups"| core

    %% data dependencies
    core --> pgcore & redis & mq
    corew --> pgcore & mq
    order --> pgeg & pgksa & pgaeg & pgaksa & redis & mq
    orderw --> pgeg & pgksa & mq
    analytics --> docdb & mq

    %% platform plumbing (pull image / secrets / logs, privately)
    core -.-> vpce
    order -.-> vpce
    analytics -.-> vpce
    vpce -.-> ecr & sm & cw

    %% delivery
    gh -->|"build → push"| ecr
    gh --> core & order & analytics

    classDef svc fill:#2d6cdf,stroke:#1b3f8b,color:#fff;
    classDef db fill:#1f7a4d,stroke:#0d3d26,color:#fff;
    classDef net fill:#6b4fb0,stroke:#3a2a63,color:#fff;
    classDef ext fill:#555,stroke:#222,color:#fff;
```

---

## Components

| Layer | Component | Role |
|---|---|---|
| Ingress | Application Load Balancer | one internet-facing ALB, path-based routing to per-service target groups |
| Compute | ECS Fargate cluster `quickbite-1` | 3 API services + 2 workers, serverless containers |
| core-service | Node/TS | auth (JWT), RBAC, users, restaurants/branches/products, addresses |
| order-service | Node/TS | order lifecycle, payments (Kashier), delivery assignment, WebSockets |
| analytics-service | Go | consumes order events into day-grained MongoDB aggregates, read APIs |
| Service discovery | ECS Service Connect | internal DNS (`core-service:3000`), no public hop between services |
| Database | RDS PostgreSQL ×5 | per-region sharding: `core`; order hot shards `eg`/`ksa`; archive shards `eg`/`ksa`. SSL-enforced |
| Analytics store | Amazon DocumentDB | MongoDB-compatible, TLS-required (CA bundled in the image) |
| Cache | ElastiCache Redis | single-node, non-TLS (matches the app's client); cache, presence, idempotency |
| Messaging | Amazon MQ (RabbitMQ) | `amqps://…:5671`; transactional outbox + inter-service event consumers |
| Images | ECR | private registries (per service), scan-on-push |
| Config/secrets | Secrets Manager | injected into tasks at launch, never baked into images |
| Private AWS access | VPC interface endpoints | tasks reach ECR / Secrets / Logs privately |
| Egress | NAT gateway (1 AZ) | outbound-only internet for private tasks |
| Observability | CloudWatch Logs | each container's stdout to `/ecs/<service>` |
| CI/CD | GitHub Actions + OIDC | test, build, ECR push, migrate, zero-downtime rolling deploy |

---

## Request routing (ALB, one listener, priority order)

| Path | → Target group |
|---|---|
| `/api/v1*` | `analytics-tg` |
| `/api/orders*`, `/api/customer/orders*`, `/api/agents/*`, `/api/payments/*`, `/ws*`, … | `order-tg` |
| everything else (default) | `core-tg` |

Each target group is `type = IP` on port `3000`, health-checked at the service's health path.

---

## Data & sharding model

The order domain is sharded per country: one independent PostgreSQL cluster per region, with a
separate archive cluster each.

```
order-service  ──shards on region──►  eg  (hot)  +  eg  (archive)
                                      ksa (hot)  +  ksa (archive)
core-service   ────────────────────►  core (single cluster)
```

`order-service` routes every query to the correct shard by `region`, and migrations run per shard.
Partitioned high-volume tables (orders, transactions, deliveries) are managed with `pg_partman`.
Geospatial "nearby branch" search uses PostGIS.

---

## Security model

- Only the ALB (and an ephemeral bastion) sit in public subnets. All services and every data store
  live in private subnets with no inbound internet.
- Each data store admits traffic only from the tasks' security group (`ecs-sg`), not from IP ranges,
  so the databases are unreachable from anywhere else.
- No long-lived cloud keys in CI: GitHub authenticates to AWS via OIDC federation, and the
  `github_deploy` role's trust policy is scoped to the exact repos and issues short-lived tokens.
- Least-privilege IAM, with separate identities for deploy (ship code), task execution (pull secrets
  and write logs), and app runtime.
- Encryption in transit: RDS enforces SSL, DocumentDB requires TLS, MQ uses `amqps`.

---

## CI/CD pipeline (per service)

On every push to `main` (`.github/workflows/deploy.yml`):

1. Test — `npm ci`, build, test; a failure blocks the deploy (`needs: test`)
2. Auth — GitHub OIDC assumes `github_deploy` (no stored AWS keys)
3. Build & push — image to ECR (`:sha` + `:latest`)
4. Migrate — one-off Fargate task applies DB migrations, gated on exit code 0
5. Deploy — `ecs update-service --force-new-deployment`, a zero-downtime rolling update

```
push → [test] → [OIDC auth] → [build+push ECR] → [migrate task] → [rolling ECS deploy]
                    │ fail on any step blocks the rollout — bad schema/tests never reach prod
```

---

## Failure modes hit during bring-up

| Symptom | Root cause | Fix |
|---|---|---|
| `CannotPullSecrets` at task start | interface-endpoint SG doesn't allow tasks | endpoints' SG = `ecs-sg` (443) |
| ALB 504, health stays green | Redis in cluster-mode/TLS, client hangs | non-cluster, non-TLS Redis; primary endpoint |
| Targets unhealthy / ALB 503 | health-check path returns 404 | health path returns 200 per service |
| Task dies `AccessDenied CreateLogGroup` | exec role missing log-group create | inline `logs:CreateLogGroup` on exec role |
| `unexpected ARN format` | secret `valueFrom` missing `:KEY::` | exact `arn:…:secret:NAME-suffix:KEY::` |
