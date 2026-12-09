# Golden VM Images

Draw bakes reproducible golden VM images for AWS (`aws_ami`), Google Cloud (`gcp_image`), DigitalOcean (`do_image`), and local QEMU (`qemu`) using the exact same DCF recipe format and `extend` inheritance as OCI containers.

## Supported VM Targets

| Target | Backend |
| --- | --- |
| `aws_ami` | Pure-Dyn AWS SigV4 EC2 builder (launches builder instance, runs cloud-init provisioners, registers AMI). |
| `gcp_image` | GCP Compute Engine REST builder (provisions builder VM and snapshots golden image). |
| `qemu` | Local `qemu-img` / `qemu-system` qcow2 disk baker. |
| `do_image` | The `qemu` boot, flattened to a standalone qcow2, uploaded to a Spaces bucket and imported as a DigitalOcean custom image. |

## Local QEMU Disks (`target = qemu`)

```dcf
//@schema $draw/recipe
name = local-vm
target = qemu
output_dcf = "./generated/vm.dcf"

vm {
  base_image = "./base-ubuntu.qcow2"     // an existing local qcow2
  output_path = "./images/local-vm.qcow2" // default: .draw/<name>-<recipe hash>.qcow2
  boot = true                             // optional: run the provisioners in a headless QEMU boot
}
```

`draw build` makes a qcow2 overlay backed by `base_image` with `qemu-img create`, writes the NoCloud cloud-init seed (`.draw/<name>-seed/user-data` and `meta-data`, plus `.draw/<name>-seed.iso` when `genisoimage` or `mkisofs` is installed), and with `boot = true` boots the disk headless with `qemu-system-x86_64` so cloud-init bakes the provisioners into it. Without `boot`, the disk is the unprovisioned overlay; boot it with the seed ISO to provision it.

With `boot = true`, cloud-init runs the provisioners through the same wrapper as the cloud builders (below): it prints `draw-provision-result: ok exit=0` or `draw-provision-result: failed exit=N` on the serial console, and the guest powers off either way. The serial console is written to `.draw/<name>-serial.log`. The build succeeds only when that log reports `ok`; a `failed` result, no result at all, a qemu error, or a boot that runs past `vm.wait_secs` (default 1800 seconds) fails the build and leaves no disk.

- `qemu-img` must be on `PATH`, and `base_image` must be an existing, readable, non-empty file. `boot = true` also needs `qemu-system-x86_64` and `genisoimage` or `mkisofs`. Anything missing fails the build up front with a non-zero exit, before anything is written.
- The disk is built at `<output_path>.partial` and moved to `output_path` only after every step (including the boot) succeeds. A failed build — a missing tool or base image, a `qemu-img` or boot failure, or a failure afterwards such as writing `output_dcf` or signing — leaves no file at `output_path` and writes no `output_dcf`.
- The overlay records the base image by its absolute path, so a relative `base_image` (resolved from the working directory) still works wherever the disk is moved.
- `draw build --dry-run` runs none of the qemu tools and writes nothing: no qcow2 and no `output_dcf` (it prints the DCF a build would write).

In draw v0.11.2 and earlier, a build without `qemu-img` or the base image wrote a small text manifest to the `.qcow2` path and reported success. draw now removes such a file from the output path when it builds the recipe again.

Cloud targets fail the same way rather than reporting an image that does not exist: an `aws_ami` build fails (and terminates its builder instance) when EC2 returns no instance or image id, and a `gcp_image` build fails when the builder VM cannot be created, instead of publishing a copy of the unprovisioned base image.

## Cloud Builders (`aws_ami`, `gcp_image`)

draw launches a temporary builder VM from `base_image` and hands it a wrapper script as EC2 user data or as the GCE `startup-script`. The wrapper runs the provisioning script (`draw render` shows it), [generalizes the image](#generalized-images) when it succeeded, prints `draw-provision-result: ok exit=0` or `draw-provision-result: failed exit=N` on the serial console, and powers the VM off **only when provisioning succeeded**. draw then:

1. Waits for the builder to stop itself: EC2 state `stopped` (the instance is launched with `InstanceInitiatedShutdownBehavior=stop`), GCE status `TERMINATED`. A builder that is still running its provisioners is never imaged.
2. Images the stopped builder (`CreateImage`, or a GCE image of the builder's boot disk).
3. Waits for the image to be ready: AMI `imageState` `available`, GCE image `status` `READY`.
4. Deletes the builder (`TerminateInstances`, or deletes the VM and its disk).

The build fails, and writes no `output_dcf`, when:

- the serial console reports `draw-provision-result: failed` (read with `GetConsoleOutput` and the GCE `serialPort` API on every poll), or the builder is terminated or suspended before it finished;
- the AMI enters `failed`, `error`, `invalid`, `deregistered` or `disabled`, or the GCE image enters `FAILED`;
- a wait runs past its deadline. Unset, `vm.wait_secs` gives the builder 1800 seconds to provision and the image 3600 seconds to become available (an AMI of a large volume can take 45 minutes). Set, `vm.wait_secs` applies to each of the two waits.

API errors while polling (HTTP errors, timeouts, an answer without a state) are retried every 2 seconds until the wait's deadline; they never count as success. On any failure draw terminates or deletes the builder. Once an image was requested, draw also deletes it: a failed or abandoned AMI is deregistered and the EBS snapshots in its block device mappings are deleted, and a GCE image is deleted. A cleanup step that fails (for example a snapshot that cannot be deleted) is reported after the build's own error, as `<error>; cleanup failed: <what was left>`, so it can be removed by hand.

## Generalized Images

An image is booted many times, so it must not carry the identity of the machine it was baked on. Once the provisioners succeed, the builder wrapper generalizes the disk before it reports `draw-provision-result: ok` and powers off:

1. `cloud-init clean --logs --seed`, when cloud-init is installed, so cloud-init runs as on a new instance at first boot (user data, SSH keys, hostname, network);
2. removes the SSH host keys (`/etc/ssh/ssh_host_*`), when cloud-init is installed, which generates new ones at first boot. Without cloud-init nothing would regenerate them and sshd would not start, so they are kept;
3. empties `/etc/machine-id` (systemd generates a new id at first boot) and, when `/var/lib/dbus/machine-id` exists, makes it a link to `/etc/machine-id`.

This applies to `aws_ami`, `gcp_image`, `do_image` and `qemu` with `boot = true` (a `qemu` disk draw does not boot keeps the seed for your own first boot and is not generalized). Nothing is generalized when provisioning fails. A generalization step that fails reports `draw-provision-result: failed` and fails the build, so a half-generalized image is never published.

Set `vm.generalize = false` to keep the raw state of the build (for example a disk you will boot once, as is):

```dcf
vm {
  base_image = "./base-ubuntu.qcow2"
  boot = true
  generalize = false
}
```

Leaving `generalize` unset does not change a recipe's hash.

## DigitalOcean Custom Images (`target = do_image`)

DigitalOcean imports custom images only from a URL, so `do_image` reuses the `qemu` recipe shape and does the rest of the hand-off itself:

```dcf
//@schema $draw/recipe
name = cloudlab-golden
target = do_image
tags = ["cloudlab", "golden"]           // image name prefix, and DigitalOcean image tags
output_dcf = "./generated/do_image.dcf"

vm {
  base_image = "./images/noble-server-cloudimg-amd64.img" // a local cloud image with cloud-init
  boot = true                           // required: the provisioners run in a local QEMU boot
  region = nyc3                         // the DigitalOcean region the image is imported into
  spaces_bucket = "cloudlab-images"     // where the disk is uploaded for the import
  // spaces_region = nyc3               // default: region
  // keep_upload = true                 // keep the uploaded qcow2 after a successful import
  distribution = "Ubuntu"
  // output_path = "./images/cloudlab-golden.qcow2"  // default: .draw/<name>-<recipe hash>.qcow2
}

provisioners = [
  { kind = shell, name = harden, inline = ["apt-get -y purge telnet", "systemctl disable --now snapd.socket"] }
]
```

```bash
export DIGITALOCEAN_TOKEN=... SPACES_ACCESS_KEY_ID=... SPACES_SECRET_ACCESS_KEY=...
draw build cloudlab.dcf     # generated/do_image.dcf: ARTIFACT_ID = "<numeric image id>", TARGET = "do_image"
```

`draw build`:

1. Builds and boots the disk exactly like `target = qemu` with `boot = true` (same tools, same [generalization](#generalized-images), same `draw-provision-result` check on the serial console, same `vm.wait_secs`, default 1800 seconds). A failed or unreported provisioning run uploads nothing.
2. Flattens the overlay and its backing image into a standalone, compressed qcow2 with `qemu-img convert -O qcow2 -c`, kept at `output_path` once the build succeeds.
3. Uploads it to `s3://<spaces_bucket>/draw/<image name>.qcow2` with S3 SigV4: one `PUT` up to 64 MiB, a multipart upload above that.
4. Imports it with `POST /v2/images` (`url` = a presigned GET URL, `region`, `distribution`, `tags`, a description with the recipe hash, and `name`). The image name, and so the object key, is unique to the build: `<first tag>-<recipe hash prefix>-<UTC start time>-<8 random hex digits>`, e.g. `cloudlab-4c14775e-20261209t101500z-1a2b3c4d`. Concurrent builds of one recipe never share an object, and each build's cleanup deletes only its own object and its own image id.
5. Waits for the image `status` to be `available`, then deletes the uploaded object unless `keep_upload = true`.

`ARTIFACT_ID` is the numeric image id, ready for dam.

The build fails, and writes no `output_dcf` and no disk at `output_path`, when:

- the image reports an `error_message`, or enters `deleted` or `retired`;
- the upload or the image wait runs past its deadline (unset `vm.wait_secs`: 3600 seconds for each; set, it applies to each). Spaces requests that fail with a network error, 408, 429 or 5xx, a `CompleteMultipartUpload` that answers with an error document, and image polls that fail in any way are retried every 2 seconds until then; they never count as success. Other 4xx answers from Spaces (a wrong key, a missing bucket) fail at once;
- `POST /v2/images` fails or returns no image id. It is never retried, because a lost answer may still have created an image; for a 5xx or a network error, the error names the image to look for.

Cleanup runs on every failure path: a failed multipart upload is aborted, the uploaded object is deleted (also with `keep_upload`), and once the import was requested the image is deleted too. That includes a failure after the import (writing `output_dcf`, signing), which also removes the handoff file it wrote. A cleanup step that fails is reported after the cause, as `<error>; cleanup failed: <what was left>`.

Credentials come from the environment only: `DIGITALOCEAN_TOKEN` (or doctl's `DIGITALOCEAN_ACCESS_TOKEN`), `SPACES_ACCESS_KEY_ID` and `SPACES_SECRET_ACCESS_KEY`. A build without them fails before anything is built. They are never passed to the qemu tools, and every error and warning is scrubbed of them and of the presigned URL. `vm.endpoint` (DigitalOcean API, default `https://api.digitalocean.com`) and `vm.spaces_endpoint` (default `https://<spaces_region>.digitaloceanspaces.com`; objects are addressed path-style) point a build at a mock for testing.

The recipe is checked before the build: `boot = true`, `spaces_bucket`, a DigitalOcean region slug in `region` (the `us-east-1` default is rejected), and tags DigitalOcean accepts (letters, digits, `:`, `-`, `_`). `draw build --dry-run` runs no tool, uploads nothing and writes nothing.

## Base Worker AMI Recipe

Define shared provisioning steps once (`draw/base/worker_ami_base.dcf`):

```dcf
//@schema $draw/recipe
name = pulse-worker-base
target = aws_ami
tags = ["pulse-worker"]

vm {
  base_image = "ami-0c55b159cbfafe1f0"
  region = us-east-1
  instance_type = t3.small
  disk_size = 20GB
}

provisioners = [
  { kind = podman }
  { kind = desk_agent, version = "0.6.0" }
  "sysctl -w net.ipv4.ip_forward=1"
]
```

Then specialize per environment with `extend`:

```dcf
//@schema $draw/recipe
extend "../../base/worker_ami_base.dcf"
name = pulse-worker-prod
tags = ["pulse-worker-prod"]
output_dcf = "../../../generated/prod/worker_ami.dcf"
```

Preview the generated cloud-init / provisioning script at any time with:

```bash
draw render draw/envs/prod/worker_ami.dcf
```

## Wiring Golden Images into Dam

Reference any Draw recipe directly inside a [Dam](https://17robots.github.io/dam/) stack (`dam-provider-draw` and `dam-provider-aws` are auto-discovered on `PATH`):

```dcf
resources {
  worker_ami {
    kind = draw.image
    recipe = "../draw/envs/prod/worker_ami.dcf"
  }
  worker_a {
    kind = aws.ec2_instance
    name = pulse-prod-worker-a
    ami = "${ref.worker_ami.artifact_id}"
    instance_type = t3.medium
  }
}
```

Whenever your worker recipe or hardening scripts change, `dam plan` detects the drift, rebuilds the AMI via Draw, and rolls the EC2 workers automatically.
