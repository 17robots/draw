# Golden VM Images

Draw bakes reproducible golden VM images for AWS (`aws_ami`), Google Cloud (`gcp_image`), and local QEMU (`qemu`) using the exact same DCF recipe format and `extend` inheritance as OCI containers.

## Supported VM Targets

| Target | Backend |
| --- | --- |
| `aws_ami` | Pure-Dyn AWS SigV4 EC2 builder (launches builder instance, runs cloud-init provisioners, registers AMI). |
| `gcp_image` | GCP Compute Engine REST builder (provisions builder VM and snapshots golden image). |
| `qemu` | Local `qemu-img` / `qemu-system` qcow2 disk baker. |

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
  { kind = packages, packages = ["ca-certificates", "curl", "wireguard-tools"] }
  { kind = podman }
  { kind = desk_agent, version = "0.5.0" }
  { kind = shell, name = sysctl, inline = ["sysctl -w net.ipv4.ip_forward=1"] }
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

Reference any Draw recipe directly inside a [Dam](https://17robots.github.io/dam/) stack via `dam-provider-draw`:

```dcf
providers = [
  { kind = plugin, name = draw, binary = "dam-provider-draw" }
  { kind = plugin, name = aws, binary = "dam-provider-aws" }
]

resources {
  worker_ami {
    kind = draw.image
    props { recipe = "../draw/envs/prod/worker_ami.dcf" }
  }
  worker_a {
    kind = aws.ec2_instance
    props {
      name = "pulse-prod-worker-a"
      ami = "${ref.worker_ami.artifact_id}"
      instance_type = "t3.medium"
    }
  }
}
```

Whenever your worker recipe or hardening scripts change, `dam plan` detects the drift, rebuilds the AMI via Draw, and rolls the EC2 workers automatically.
