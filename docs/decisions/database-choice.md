# Choice of database for Products Catalog

## Context and Problem Statement

We decided that Products Catalog would be supported by a well established database.
While we could have opted for an object storage or many different database type,
we already settled on a SQL database (not explained here).


Latest version of repman, supports PostgreSQL.
So we can choose PostgreSQL or MariaDB.

## Decision Drivers

- We already want a database that plays well with JSON data,
  as we intend to store mainly JSON payloads
- We want to limit the size of the stack for Open Food Facts essential projects,
  so that contribution to the core can be maintained by a small dedicated team.
- It must of course be a database with proved good performances,
  as one of the goal is to reduce latency
- It must be supported by [RepManager (aka repman) by Signal 18](https://docs.signal18.io/),
  as it is part of the stack, a decision made to participate to HyperOpenX.
  It also brings very useful features to monitor replication,
  which is important for horizontal scaling.


## Considered Options

- [MariaDB](https://mariadb.com/)
- [PostgreSQL](https://www.postgresql.org/)

Both option equally covers the minimum features to support Products Catalog requirements.

## Decision Outcome

**PostgreSQL** for it's excellent handling of JSON data,
the fact that it's already used in different projects at Open Food Facts.


## Pros and Cons of the Options

### MariaDB

- Good: has support for complex replication scenarios (incl. logical replication)
- Good: has native column compression
- Good: hot parameter changes can help do vertical scaling without restart
- Good: is better supported by repmanager (it's the historical target, and the DB signal18 cherish)
- Good: as quite good support for JSON (functions to handle JSON)
<!-- use "neutral" if the given argument weights neither for good nor bad -->
- Neutral: Very good at heavy writes (but we have far more read than write in our project)
- Bad: Less deployed at Open Food Facts (only for matomo as it only supports it)

### PostgreSQL

- Good: has strong support for replication
- Good: has very good performance for heavy read
- Good: is used in a lot of projects at Open Food Facts (openfoodfacts-query, folksonomy engine, crm).
  We have more knowledge about it.
- Good: has very good support for JSON storage (can be easily indexed) and JSONB makes storage efficient.
  This could allow specific features to be handled by Products Catalog.
- Bad: support in Repmanager in very new


## More Information

The limitation of the technical stack is very important,
because time of the core team is limited.
Some important contributors also have a clear preference for PostgreSQL.