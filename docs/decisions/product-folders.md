# Products Directory for Local Development

## Context and Problem Statement

Product Opener currently stores product details as JSON documents in a directory structure. The Product Catalog service needs to be able to support this structure and maintain the data for a period of time while services are migrated to use the new database.

However, for local development the products are currently stored in a docker volume that is part of the Product Opener project. This makes the directories difficult to access during local development.

## Decision Drivers

- simple approach that minimises inter-project dependencies
- works for local development outside of docker
- supports cross-platform local development
- easy support for tests

## Considered Options

- keep existing Product Opener volume
- change Product Opener volume to be a bind mount
- move shared file system directories to Shared Services
- move products directory to Product Catalog as a named volume
- move products directory to Product Catalog as local directory

## Decision Outcome

Chosen option: "move products directory to Product Catalog as a local directory", because it encapsulates data ownership with the service and supports the most platforms for local development.

### Consequences

Migration will require merges in a specific order:

1. Product Catalog: Create a basic container with the shared directory as a docker compose bind mount. For staging and production set the path to be the existing directories
2. Product Opener: 
   * Add Product Catalog as dependency
   * [Local development] Migrate data from the old volume to the new directory
   * Change containers to access the new directory
   * For tests create a test container for the Product Catalog with a different products directory from the main instance
3. Product Catalog: Continued development
4. Product Opener: [after a suitable sunset period] Remove local development migration scripts

## Pros and Cons of the Options

### Keep existing Product Opener volume

The Product Catalog service could mount this volume in docker but for local development some kind of container would be needed to expose the volume as a Samba share, for example.

- Good: Least impact on Product Opener
- Bad: Circular dependency between Product Opener and Product Catalog
- Bad: Does not address transfer of ownership of product data
- Bad: Complex setup for local development

### Change Product Opener volume to be a bind mount for local development

Note that a bind mount is already used in staging.

- Good: Easy for local and docker deployments
- Bad: Requires data migration
- Bad: Circular dependency between Product Opener and Product Catalog
- Bad: Does not address transfer of ownership of product data

### Move shared file system directories to Shared Services

- Good: Easy for local and docker deployments
- Bad: Requires data migration
- Bad: Does not encapsulate ownership of product data

### Move products directory to Product Catalog as a Named Volume

This would create a new volume with a syntax like:

```
docker volume create -o type=none -o o=bind -o device="$(PRODUCT_DIR)" products
```

- Good: Easy for local and docker deployments
- Good: Encapsulates ownership of product data
- Bad: Requires data migration
- Bad: Above syntax will not work on Windows

### Move products directory to Product Catalog as a Local Directory

Instead of a named volume the directory would be mounted inside docker compose with a relative path, e.g.:

```
   volumes:
      - ${PRODUCTS_DIR:-./data/products}:/mnt/products
```

- Good: Easy for local and docker deployments
- Good: Encapsulates ownership of product data
- Good: Works for Linux, MaxOS and Windows development
- Bad: Requires data migration



