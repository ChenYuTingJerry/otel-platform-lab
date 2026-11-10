# ADR 025: Object storage for Mimir after the MinIO images went away

Status: Accepted
Date: 2026-10-07

## Context

### What broke

On 2026-10-05 the lab was rebuilt from zero (the old cluster no longer existed,
so `make step0` + `make step1` created a new cluster). Every Argo Application
came up except the parts of Mimir that need object storage.

The bundled MinIO pod and the `mimir-make-minio-buckets` Job both sat in
`ImagePullBackOff`:

```
Failed to pull image "quay.io/minio/minio:RELEASE.2024-12-18T13-15-44Z":
... unexpected status from HEAD request ... 401 Unauthorized
```

This was checked from outside the cluster too:

- `quay.io/minio/minio` now answers `401` and the repository API says
  "Requires authentication". The image is no longer public.
- `minio/minio` on Docker Hub returns no tags, and the tag the chart pins
  returns `404`.
- No cached copy existed: not in the new k3d node, not in the host Docker.

MinIO has stopped publishing community Docker images. The pinned tag did not
protect us. Pinning makes sure the image does not *change*. It does not make
sure the image still *exists*.

The old cluster never showed this, because its node still had the image in the
containerd cache. The lab was only reproducible as long as nobody rebuilt it.

### What depends on MinIO

Only Mimir. Loki (ADR 011) and Tempo (ADR 008) use local filesystem storage.

Inside Mimir, object storage holds:

- `blocks_storage`: the TSDB blocks the ingesters flush and the store-gateway
  and compactor read.
- `ruler_storage`: the rule groups `mimirtool` loads (ADR 017).
- `alertmanager_storage`: the Alertmanager config and state (ADR 017).

Today none of these are configured by hand. The chart wires all three to MinIO
because `minio.enabled: true` (see the comment in
`k8s/manifests/mimir/values.yaml`). Removing MinIO means writing that wiring
ourselves.

ADR 013 already says filesystem storage is not an option for
`mimir-distributed`, because the components do not share a disk.

### Constraints

- Runs on k3d on one laptop. Docker Desktop has about 7.75 GiB. On 2026-10-05,
  idle, the cluster used about 3.6 GiB, and memory requests were about 5.2 GiB
  (65%). That leaves about 2.7 GiB that the scheduler can still place.
- arm64 (Apple Silicon).
- Deployed by Argo CD, like everything else (ADR 003).
- The object store is a dependency, not the subject of this lab. The lab's
  pattern is the telemetry pipeline. The bar is "the lab rebuilds from zero
  again, at the lowest cost", not "the most impressive storage system".

## Options

### A. Garage

A small S3-compatible object store written in Rust, built for self-hosted,
geo-distributed clusters with modest hardware.

- Image `dxflrs/garage` on Docker Hub, published for amd64 and arm64.
- Single process, small memory use. Runs with one node and replication
  factor 1.
- The Helm chart lives in the Garage source repo (`script/helm`). It is not
  published to a Helm repository. Argo CD can install a chart straight from a
  Git path, so this works, pinned to a release tag.
- A new Garage cluster has no layout, key, or bucket. The first draft of this
  ADR assumed a bootstrap Job for that. It is not needed: Garage v2 has
  `garage server --single-node`, which sets up a one-node layout, and
  `--default-bucket`, which creates a key and one bucket from environment
  variables. Both are idempotent on restart.
- Key ordering: Mimir needs the key before it starts. Because the key comes from
  environment variables, its ID and secret are known in advance, so the lab can
  check in a lab-only key, like the Grafana admin password.
- S3 gaps (from the Garage compatibility page): no object versioning, no object
  lock, no bucket policies or ACLs, no tagging, lifecycle only partly supported.
  As far as we know Mimir needs none of these. (Checked with Mimir's own
  object client before push, see "Verification before push".)
- Cost to this repo: write `blocks_storage`, `ruler_storage`, and
  `alertmanager_storage` by hand (S3 endpoint, bucket, key, path-style, the
  region name Garage expects), add the Garage Application, and add an addendum
  to ADR 013. ADR 017 needs no change: it never names MinIO.

### B. Apache Ozone

A distributed object store from the Hadoop ecosystem, with an S3 gateway.

- Image `apache/ozone`, amd64 and arm64, about 480 to 870 MB.
- Official chart in `apache/ozone-helm-charts`.
- Every component is a JVM: one SCM (Storage Container Manager), one OM (Ozone
  Manager), at least three datanodes, and one S3 gateway. A published k3d guide
  recommends 8 GB of RAM for Ozone alone.
- That does not fit in the 2.7 GiB left. Docker Desktop would need to go to
  about 14 GiB or more, and every rebuild gets slower.
- Its home ground is data lakes (Trino, Spark, Hive). Storing Mimir blocks is not
  what it is built around.

### C. Ceph through Rook

The common choice for self-hosted object storage at large scale (the RADOS
Gateway gives an S3 API).

- Rook needs unformatted raw devices, partitions, LVs, or block-mode PVs, plus
  the `rbd` kernel module and a running udev on storage nodes.
- k3d nodes are containers inside the Docker Desktop VM. None of those three
  conditions are normal there. Making them work would mean bending Ceph into a
  shape nobody runs.
- Memory: the OSD default `osd_memory_target` is 4 GiB, before mon, mgr, and RGW.
- Not practical on this laptop. Listed so the reason is on record.

### D. Monolithic Mimir with filesystem storage

The fallback ADR 013 already named in its revisit trigger. Run Mimir as one
binary (`-target=all`) on a filesystem. No object store, no Kafka, one pod.

- Removes the dependency instead of replacing it. Lowest memory of all options.
- But it hides the microservice topology and the ingest-storage write path,
  which is the reason ADR 013 chose `mimir-distributed`. Later work leans on
  that topology too: Step 11 sets per-tenant limits on the distributor and
  ingester path.
- Changes ADR 013's decision, not just its storage detail.

### E. Keep MinIO from another source

- A third-party build, for example `cgr.dev/chainguard/minio`. The free tier
  only offers `latest`, so the pin would be a digest, and how long an old digest
  stays available is unknown. These images often ship without a shell, while the
  MinIO chart starts the server through `/bin/sh`, so the command may need
  changing.
- Build MinIO from source (it is still AGPL) and `k3d image import` it, like
  `sample-api`. Reproducible, but adds a build step for a project that has
  stopped shipping images, which is a signal about its future here.

## Decision

Use **Garage** (option A), `dxflrs/garage:v2.4.1`, as one single-node
StatefulSet in `observability`, synced by its own Argo Application at wave 0.
Turn the chart's MinIO off (`minio.enabled: false`).

Write the manifests by hand (`k8s/manifests/garage`) instead of using the Garage
Helm chart. The chart only lives in the Garage source repo, defaults to an
amd64-only image (`dxflrs/amd64_garage`), and hard-codes the server args, so it
cannot pass `--default-bucket`. One single-node StatefulSet is short.

Start Garage with `server --single-node --default-bucket`. It creates the layout,
the lab key, and one bucket, `mimir`, on first start. No bootstrap Job.

Wire Mimir by hand in `structuredConfig`: the connection once under
`common.storage.s3`, and a `storage_prefix` per store (`blocks`, `ruler`,
`alertmanager`) in the one bucket. Mimir allows a shared bucket as long as blocks
do not share a path with the ruler or the Alertmanager, and refuses to start if
they do.

Two settings are easy to get wrong:

- `region: garage`. It must match Garage's `s3_region`. Any other value fails
  every request with a signature scope error.
- `bucket_lookup_type: path`. Garage only serves virtual-hosted style URLs when
  `root_domain` resolves, and inside the cluster it does not.

### Why not the others

- **Ozone** works, but would need Docker Desktop at about 14 GiB and at least
  three JVM datanodes, for a store whose home ground is data lakes.
- **Ceph** cannot run in a normal way inside k3d on this laptop.
- **Monolithic Mimir** removes the dependency but reverses ADR 013, and Step 11
  needs the distributor and ingester path that ADR 013 kept.
- **MinIO from another source** keeps a dependency on a project that has stopped
  shipping images, through a third party or our own build.

## Verification before push

Run in an isolated namespace (`garage-test`), with the same manifests, before any
change reached `main`:

- Garage starts, logs the single-node layout, `Creating default access key`, and
  `Creating default bucket mimir`.
- With `aws-cli`: put, list, get, and delete an object work. A wrong secret gets
  `AccessDenied: Invalid signature`. A missing bucket gets `NoSuchBucket`.
- Deleting the pod: it comes back Ready with zero restarts and does not try to
  create the key or bucket again.
- `mimirtool bucket-validation` (Mimir's own object client, the same code the
  ingester and compactor use): create, overwrite, list, validate, and delete 300
  objects under `blocks/`. Result `testrun_successful=1`. So the S3 features
  Garage lacks (versioning, object lock, policies) are not needed by Mimir's
  client.
- The same tool with `region=us-east-1` fails with `unexpected scope ...
  expected: '.../garage/s3/aws4_request'`. So the test can fail, and the
  `region` setting matters.
- `helm template` of `mimir-distributed` 6.1.0 with the new values renders no
  MinIO objects, and the parsed `mimir.yaml` has the `common.storage.s3` block and
  the three prefixes.

What this does not prove yet: Mimir itself flushing blocks and loading rules on
Garage. That needs the change on `main` and a live Argo sync.

## Consequences

- The lab can be rebuilt from zero again, once the live check passes.
- Mimir's three stores are configured explicitly instead of being wired by the
  chart. More config, but it removes a hidden coupling: ADR 017's ruler and
  Alertmanager no longer depend on a subchart flag.
- Garage's pod takes the place of MinIO's, and the `mimir-make-minio-buckets`
  Job goes away. Garage idles at about 1 MiB of memory.
- Garage uses all free disk as its capacity. Fine for a lab. In production, set
  capacity per node through the layout.
- The lab key and `rpc_secret` are checked in, in plain text, like the other
  lab-only credentials listed in the README.
- No chart means upgrades are ours. Bumping Garage is a hand edit of the image
  tag, and any change to probes, security context or ports in a new release has
  to be read in the release notes and copied over. Fine at one StatefulSet.
- `--default-bucket` has two sharp edges, both read in the Garage source at
  v2.4.1:
  - Changing the secret key in `secret.yaml` without wiping the PVCs stops Garage
    from starting. It finds the same key ID with a different secret and refuses
    (`Access key ... is associated with a secret key different than the one
    given`). A key deleted inside Garage cannot be added back either. To rotate,
    use a new key ID, or delete the PVCs.
  - The default key gets `allow_create_bucket` on top of read, write and owner
    on the bucket. Mimir never creates buckets, so this is more access than it
    needs. Acceptable in the lab. It is the kind of gap Step 11's "safer API
    access" work is about.
- A new check is worth adding to the rebuild routine: pull every pinned image
  from a clean cache. A pin that only lives in a warm cache is not a pin.

## Revisit trigger

- If Garage stops publishing images too, or a Mimir upgrade starts needing an S3
  feature Garage lacks (`mimirtool bucket-validation` is the quick check),
  revisit with option D first. It removes the dependency instead of replacing it
  a second time.
- If the lab ever runs more than one node, Garage's layout stops being
  automatic. `--single-node` refuses to start next to other nodes, so a
  multi-node Garage needs a real layout step.
