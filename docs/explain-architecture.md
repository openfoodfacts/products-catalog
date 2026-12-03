# Explanation of project architecture

To understand project architecture,
be sure you have read the [project scope](./explain-scope.md)

## Technical architecture

### Rest API server (FastAPI)

The services relies on **FastAPI** in **async mode**.

We try to have a good separation between:
* the HTTP handling logic
* the business logic
* the storage layer

Those layers are themselves split into different logical units.

It's important that the service enables true horizontal scalability.

The rest API server is the gate keeper on data,
and must ensure its consistency (at its level of knowledge).
In particular it handles write concurrency and
revision history consistency.

The core API includes:
* writing a new product revision
* updating an existing product revision
* (bulk) reading a product revision
* (bulk) reading full product history
* iterating products on simple criteria
  (product type, lifecycle state, revision span range)

### Storage layer

Here we don't talk about the initial storage layer (json files),
but the target one (SQL Database).

The storage layer use the same architecture
as [openfoodfacts-query](https://github.com/openfoodfacts/openfoodfacts-query/) project.

The project doesn't use a traditional ORM with mapped Python classes.
The persistence layer uses an async database connection library
and explicit SQL.
The Python models primarily describe and validate API queries and events,
rather than representing database rows.

The schema is defined in modules under `tables` sub-package.
These modules contain SQL for creating tables
and helpers for reading and updating them,
and migrations reuse that table-oriented code.

The database helpers manage a
shared asynchronous PostgreSQL connection pool,
configure JSON encoding and decoding,
and provide transaction contexts.

Database schema upgrades are explicit Python migrations,
recorded in a migration table named `db_migrations`

### PostgreSQL Backend

The [PostgreSQL](https://www.postgresql.org/) backend
is a multi-replicated PostgreSQL instance.

The replication is monitored and setup thanks
to [RepManager](https://docs.signal18.io/) from Signal18.

plus a minimal set of metadata.

JSON is used because of historical reason.
Product Opener encode products as hashmap
that have a somewhat complex hierarchy,
with rapidly moving structure,
and quite sparse data
(because of its crowdsourced aspect).
Product Opener only is in charge of product schema versioning and migrations
(see [scope / Schema migrations](./explain-scope.md#schema-migrations))

This way the Products Catalog is quite agnostic about the data it stores,
concentrating its logic on retrieval, revisions and schema versioning.

Hopefully JSON is very well supported by PostgreSQL,
with very good compression, capacity to be indexed and used in queries.

Read [Explanation of SQL database schema](./explain-sql-schema.md)
for more information.

### Redis stream

The Redis service is provided by https://github.com/openfoodfacts/openfoodfacts-shared-services/

Products catalog use it to emit events when products change (addition / edition / removal)

## Specific features

### Quality of service

see [scope / quality of service](./explain-scope.md#quality-of-service)

Practically handling QoS for read / iterate operations
means being able to query a different PostgreSQL replica,
according to an input parameter,
leading to a higher or lower expected latency.
This can enable faster retrieval for certain applications
(eg: higher QoS for privilege partners, or lower for batch operations, etc.).

### Authentication

At start, only Product Opener
will write to the database.

But we won't use an authentication framework for that.

Initially the service is internal to Open Food Facts infrastructure.
So only a trusted set of apps have access:
Product Opener, Search-a-licious, Robotoff and Open Food Facts Query.

If we feel that we need some protection, even internally,
we might use simple auth,
or secret access token.

This is why authentication is not set as a priority at the start.

## Request flow overview

This is a high level overview of where this service stands and how it is used,
with a simple use case of a user viewing then updating a product on the web.

1. the User 🧑🏽‍💻 goes to the product page with its browser
2. Product Opener 🥫 processes the request
3. Product Opener 🥫 ask the **Product Catalog** 🗃️ for product information
4. the **Product Catalog** 🗃️ retrieves data from **PostgreSQL 🐘**
5. the **Product Catalog** 🗃️ sends back data to Product Opener 🥫
6. Product Opener 🥫 sends back processed product information to the User 🧑🏽‍💻
7. The User 🧑🏽‍💻 edits the product information and sends data to Product Opener 🥫
8. Product Opener 🥫 (after retrieving products data like step 3 to 5 above),
   processes the data, updates the product accordingly
   and sends the data to **Product Catalog** 🗃️ with a new revision version
9. the **Product Catalog** 🗃️ checks the information
   and stores the data in **PostgreSQL 🐘**
10. the **Product Catalog** 🗃️ sends an event to the Redis Stream 🗞️
11. the **Product Catalog** 🗃️ acknowledges the update to Product Opener 🥫
12. Product Opener 🥫 redirects the User 🧑🏽‍💻 to the product page (returning to step 1)
13. Robotoff 🤖 / Open Food Facts Query 🧭 and Search-a-licious 🔍
    receive the event from the Redis Stream 🗞️
14. Robotoff 🤖 / Open Food Facts Query 🧭 and Search-a-licious 🔍
    eventually ask **Product Catalog** 🗃️ for the last version of the Product
    to update their database or run their processing

### Sequence illustration

Steps 1 to 6 are the read path,
steps 7 to 14 are the update path and its asynchronous consequences.
The numbers in the notes refer to the list above.

```mermaid
sequenceDiagram
    actor User as User 🧑🏽‍💻
    participant PO as Product Opener 🥫
    participant PC as Product Catalog 🗃️
    participant DB as PostgreSQL 🐘
    participant Stream as Redis Stream 🗞️
    participant Cons as Robotoff / Query / Search-a-licious

    Note over User,PO: 1-2. the user opens a product page
    User->>PO: request product page

    Note over PO,DB: 3-5. read path
    PO->>PC: fetch product
    PC->>DB: select product JSON (replica according to requested QoS)
    DB-->>PC: product JSON
    PC-->>PO: product data + current revision

    PO-->>User: 6. rendered product page

    Note over User,PO: 7. the user edits the product
    User->>PO: send edited product data

    Note over PO,PC: 8. refetch, then apply business logic and bump the revision
    PO->>PC: fetch product
    PC-->>PO: product data + current revision
    PO->>PC: store product, expected revision

    Note over PC,Stream: 9-11. check, persist, notify
    PC->>PC: check payload and expected revision
    PC->>DB: store new revision
    PC->>Stream: publish product changed event
    PC-->>PO: acknowledge update

    PO-->>User: 12. redirect to the product page

    Note over Stream,Cons: 13-14. asynchronous fan-out
    Stream-->>Cons: product changed event
    Cons->>PC: fetch last revision of the product
    PC->>DB: select product JSON
    DB-->>PC: product JSON
    PC-->>Cons: product data
```

### Event model

The stream carries **notifications, not payloads**:
an event only tells *which* product changed (addition, edition, removal),
and consumers that care about the content come back to the Product Catalog
to read the last revision.

This keeps the event contract small and stable
while the product schema keeps moving,
and it keeps the catalog as the single source of truth:
a consumer that misses an event can still retain stale derived data.
Consumers must replay missed notifications or reconcile their indexes
with the catalog after a gap or restart.

```mermaid
flowchart LR
    PO["Product Opener 🥫"]
    PC["Product Catalog 🗃️"]
    DB[("PostgreSQL 🐘<br/>product revisions")]
    Stream[["Redis Stream 🗞️<br/>product change events"]]
    Consumers["Robotoff 🤖<br/>Search-a-licious 🔍"]
    Own[("consumer index / database")]

    PO -- "read product data" --> PC
    PO -- "store product, expected revision" --> PC
    PC -- "persist new revision" --> DB
    PC -- "acknowledge update" --> PO
    PC -- "publish add / edit / remove event" --> Stream
    Stream -- "fan out event" --> Consumers
    Consumers -- "fetch last revision (authoritative data)" --> PC
    PC -- "read" --> DB
    Consumers -- "update index, reprocess" --> Own
```
