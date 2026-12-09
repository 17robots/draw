# Golden VM Images

Draw bakes reproducible golden VM images for AWS (`aws_ami`), Google Cloud (`gcp_image`), and local QEMU (`qemu`) using the exact same DCF recipe format and `extend` inheritance as OCI containers.

## Supported VM Targets

| Target | Backend |
| --- | --- |
| `aws_ami` | Pure-Dyn AWS SigV4 EC2 builder (launches builder instance, runs cloud-init provisioners, registers AMI). |
| `gcp_image` | GCP Compute Engine REST builder (provisions builder VM and snapshots golden image). |
| `qemu` | Local `qemu-img` / `qemu-system` qcow2 disk baker. |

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

- `qemu-img` must be on `PATH`, and `base_image` must be an existing, readable, non-empty file. `boot = true` also needs `qemu-system-x86_64` and `genisoimage` or `mkisofs`. Anything missing fails the build up front with a non-zero exit, before anything is written.
- The disk is built at `<output_path>.partial` and moved to `output_path` only after every step (including the boot) succeeds. A failed build — a missing tool or base image, a `qemu-img` or boot failure, or a failure afterwards such as writing `output_dcf` or signing — leaves no file at `output_path` and writes no `output_dcf`.
- The overlay records the base image by its absolute path, so a relative `base_image` (resolved from the working directory) still works wherever the disk is moved.
- `draw build --dry-run` runs none of the qemu tools and never writes the qcow2.

In draw v0.11.2 and earlier, a build without `qemu-img` or the base image wrote a small text manifest to the `.qcow2` path and reported success. draw now removes such a file from the output path when it builds the recipe again.

Cloud targets fail the same way rather than reporting an image that does not exist: an `aws_ami` build fails (and terminates its builder instance) when EC2 returns no instance or image id, and a `gcp_image` build fails when the builder VM cannot be created, instead of publishing a copy of the unprovisioned base image.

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
