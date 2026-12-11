# VolView manual-test seed

Seeds three Girder collections with real public imaging data through an S3
import:

```text
Trial (MinIO Import)
├── patients/<patient>/<study>/{CT,PET}/
└── ultrasound/clip-{01,02,03}.dcm

Trial (Large Image Filter, MinIO Import)
├── patients/<patient>/<study>/{CT,PET}/
└── ultrasound/clip-{01,02,03}.dcm

Developer (MinIO Import)
├── prostate/{dicom/,5.seg.total-segmentator.nrrd}
├── fetus/{fetus.mha,fetus.seg.nrrd}
├── retinal-oct/{jhu-hc01.nrrd,jhu-hc01.seg.nrrd}
└── ultrasound/clip-{01,02,03}.dcm
```

The collection name carries the ingestion path: every imaging file in these
three arrived through the MinIO/S3 assetstore import, so a file's provenance is
readable from its breadcrumb without an extra folder level. The browser
compatibility harness uploads its fixtures directly instead, into the running
user's own folders — a different place entirely, never these collections. Keep
it that way: one study's slices should never span both paths.

The trial collections mirror one another: three patients, two studies per
patient, and CT plus PET in every study. Every series is the complete source
series from IDC, every instance of it, so each one samples a single regular
volume as published. `fetch` checks each pinned series against its manifest
instance count and its slice spacing. Only the second collection receives
`.large_image_config.yaml`, in both `patients/` and `ultrasound/`. The Trial and
Developer ultrasound folders do not use large-image filtering.

For **Open Checked in VolView**, select `prostate/dicom` with its segmentation,
or select both files in `fetus`. The fetal segmentation is generated test data,
not a clinical annotation.

The retinal OCT folder opens with an Axial view above an En face projection.
Its two NRRDs load together, automatically attaching the eight named tissue
layers from the companion `.seg.nrrd`. Its folder config replaces the default
layouts.

## Run

`script/deploy` starts MinIO with the rest of the stack. To start it on its own
in the existing `dsa-plus` Compose project:

```bash
docker compose -p dsa-plus -f docker-compose.minio.yml up -d
```

The bucket lives in the `dsa-plus_minio-data` Docker volume. The volume belongs
to the Compose project, not to a checkout, so every worktree sees the same
seeded bucket. `docker compose down -v` deletes it; `uv run seed.py stage`
uploads the objects again. It skips a key only when the bucket object already
holds the same bytes, and it removes `trial/` keys the plan no longer names.

Then prepare and seed:

```bash
uv run seed.py fetch
uv run seed.py stage
uv run seed.py seed
uv run seed.py verify
```

To add only the retinal example to an existing stack:

```bash
uv run seed.py seed-retinal
uv run seed.py verify-retinal
```

This downloads the pinned 8.4 MB archive, verifies and extracts the image and
segmentation, stages two MinIO objects, and imports only
`Developer (MinIO Import)/retinal-oct` with its folder config. It preserves the
other collections and the full staging plan. `fetch-retinal` only prepares the
download cache; `--force` on either fetch or seed downloads the archive again.

To clean and recreate all three managed collections while keeping the download
cache and staged MinIO objects:

```bash
uv run seed.py reseed
uv run seed.py verify
```

`reset` deletes the collections. Use `reset --bucket` to also empty MinIO.

Series are never cut down: a volume with slices dropped out of it no longer
samples one regular grid, and VolView warns that it "does not sample one
regular volume". Seeds before this change staged 40 of each series' slices at a
fractional stride. To replace them, run `stage` (it overwrites the changed keys
and removes the extra ones), then `reseed` and `verify`; `verify` fails while a
series folder holds fewer items than the manifest's `instanceCount`. To make
seeding faster, pin smaller real series in `manifest/series.json` rather than
dropping instances.

Upgrading from a seed that used the old unqualified collection names (`Trial`,
`Developer`) leaves those behind: `reset` only deletes the collections this
version names. Delete the old ones by hand, then `seed`.

No imaging data is committed. Downloads live under ignored `data/` storage and
are pinned by SeriesInstanceUID or SHA-512. See
[ATTRIBUTION.md](ATTRIBUTION.md) for sources and terms.
