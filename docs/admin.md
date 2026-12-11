# Server administration

## Job processing

[Register Slicer CLI images](./custom-slicer-clis.md#register-the-image-in-dsa)
to add tasks to VolView. See [Job processing design](./job-processing.md) for
execution flow and category scoping in a shared Slicer CLI Web deployment.

## Anonymous access

Disable anonymous access (`core.disable_anonymous_access`) on any server that
holds data not meant for the public. Set it under **Admin console → Server
configuration**, or before startup with Girder's
`GIRDER_SETTING_CORE_DISABLE_ANONYMOUS_ACCESS=true` environment variable. The
environment value is read before the database and is never stored, while a
value saved from the configuration page is stored and wins until the next
restart.

The development stack sets that variable through
`script/hardened.override.yml`. `script/deploy` always layers that file,
immediately before `script/girder-volview.override.yml`, whether or not
`DSA_COMPOSE_FILES` in `.env` lists it. Set `DSA_DISABLE_ANONYMOUS_ACCESS=false`
in `.env` to leave it out. The browser e2e suites refuse to run against a stack
that allows anonymous access, and `e2e/scripts/compat.sh` checks for this before
it deploys.

## Speedup S3 file downloading by disabling proxying

The VolView plugin proxies request to download files from S3 by default.
This avoids a CORS error when loading a file from an S3 bucket asset store without CORS configuration.
To speed up downloading of files from S3, the Girder admin can:

1. [Configure CORS](https://girder.readthedocs.io/en/stable/user-guide.html#s3) in the S3 bucket for the Girder server.
2. Change the global [Girder configuration](https://girder.readthedocs.io/en/stable/configuration.html) to add
   a `[volview]` section with a `proxy_assetstores = False` option. See below:

```
[volview]
# Workaround CORS configuration errors in S3 assetstores.
# If True, the Girder server will proxy file download requests from
# VolView clients to the S3 assetstore. This will use more server bandwidth.
# If False, VolView client requests to download files are redirected to S3.
# Defaults to True.
proxy_assetstores = False
```
