"""Architecture diagrams of the README, one per cloud.

The layout is placed by hand on a fixed grid, so lines never run through text.
Icons come from the `diagrams` package (official AWS, Azure, Google Cloud and
Kubernetes icons); `rsvg-convert` (librsvg) turns the SVG into a PNG.

Render:
    pip install diagrams          # icons only
    brew install librsvg          # or: apt install librsvg2-bin
    cd docs/diagrams && python architecture.py
"""
import base64
import os
import subprocess
import tempfile
from html import escape

import diagrams

ICONS = os.path.join(os.path.dirname(os.path.dirname(diagrams.__file__)), "resources")
FONT = "Helvetica Neue, Helvetica, Arial, sans-serif"
HERE = os.path.dirname(os.path.abspath(__file__))

# Line styles: colour, width, dash.
STYLES = {
    "https": ("#1E7B34", 2.6, None),
    "link": ("#64748B", 1.6, None),
    "ai": ("#D9730D", 2.2, None),
    "deploy": ("#7B3FB5", 1.6, "6 5"),
    "pull": ("#94A3B8", 1.6, "6 5"),
    "data": ("#64748B", 1.6, "2 4"),
}

# Group boxes: fill, border.
BOXES = {
    "cloud": ("#F8FAFC", "#94A3B8"),
    "network": ("#F1F8F2", "#8BBF94"),
    "cluster": ("#F5F2FC", "#A78BDA"),
    "cpu": ("#FFFFFF", "#C4B5FD"),
    "gpu": ("#FFFFFF", "#76B900"),
}

# Grid: rows and the columns shared by all three clouds.
R1, R2, R3 = 285, 425, 635          # main flow, data row, deploy row
W, H = 1545, 760
X_USERS = 85
CPU_X, GPU_X = 790, 1060            # FortiAIGate column, GPU engine column
NAT_X, OUT_X = 1245, 1430           # NAT / outbound column, AI providers column


def icon(path):
    with open(os.path.join(ICONS, path), "rb") as f:
        return "data:image/png;base64," + base64.b64encode(f.read()).decode()


def text_width(s, size):
    return len(s) * size * 0.56


class Canvas:
    def __init__(self, title, subtitle):
        self.back, self.lines, self.front = [], [], []
        self.title, self.subtitle = title, subtitle

    # -- groups ---------------------------------------------------------------
    def box(self, x1, y1, x2, y2, kind, title, ico=None):
        fill, stroke = BOXES[kind]
        dash = ' stroke-dasharray="5 4"' if kind == "cloud" else ""
        self.back.append(
            f'<rect x="{x1}" y="{y1}" width="{x2 - x1}" height="{y2 - y1}" rx="10" '
            f'fill="{fill}" stroke="{stroke}" stroke-width="1.5"{dash}/>')
        tx = x1 + 14
        if ico:
            self.back.append(f'<image href="{icon(ico)}" x="{x1 + 10}" y="{y1 + 7}" width="20" height="20"/>')
            tx = x1 + 36
        self.back.append(
            f'<text x="{tx}" y="{y1 + 22}" font-size="13" font-weight="700" fill="#334155">{escape(title)}</text>')

    # -- nodes ----------------------------------------------------------------
    def node(self, x, y, ico, name, detail="", size=60):
        h = size / 2
        self.front.append(f'<image href="{icon(ico)}" x="{x - h}" y="{y - h}" width="{size}" height="{size}"/>')
        self.front.append(
            f'<text x="{x}" y="{y + h + 17}" text-anchor="middle" font-size="13" font-weight="600" '
            f'fill="#1F2937">{escape(name)}</text>')
        if detail:
            self.front.append(
                f'<text x="{x}" y="{y + h + 33}" text-anchor="middle" font-size="12" '
                f'fill="#64748B">{escape(detail)}</text>')

    # -- lines ----------------------------------------------------------------
    def line(self, points, style="link", label=None, at=None, arrow=True):
        color, width, dash = STYLES[style]
        d = "M" + " L".join(f"{x},{y}" for x, y in points)
        extra = f' stroke-dasharray="{dash}"' if dash else ""
        marker = f' marker-end="url(#arrow-{style})"' if arrow else ""
        self.lines.append(
            f'<path d="{d}" fill="none" stroke="{color}" stroke-width="{width}" '
            f'stroke-linecap="round" stroke-linejoin="round"{extra}{marker}/>')
        if label:
            self.badge(label, at, color)

    def badge(self, label, at, color):
        x, y = at
        w = text_width(label, 11.5) + 14
        self.front.append(
            f'<rect x="{x - w / 2:.1f}" y="{y - 10}" width="{w:.1f}" height="20" rx="10" '
            f'fill="#FFFFFF" stroke="{color}" stroke-opacity="0.45"/>')
        self.front.append(
            f'<text x="{x}" y="{y + 4}" text-anchor="middle" font-size="11.5" font-weight="600" '
            f'fill="{color}">{escape(label)}</text>')

    # -- legend ---------------------------------------------------------------
    def legend(self, x, y):
        items = [("https", "User traffic · HTTPS"), ("link", "In-cluster traffic"),
                 ("ai", "Outbound AI traffic"), ("pull", "Image pull"), ("deploy", "Deploy · OIDC")]
        self.front.append(f'<text x="{x}" y="{y}" font-size="12" font-weight="700" fill="#334155">Legend</text>')
        for i, (style, name) in enumerate(items):
            yy = y + 22 + i * 21
            color, width, dash = STYLES[style]
            extra = f' stroke-dasharray="{dash}"' if dash else ""
            self.front.append(
                f'<path d="M{x},{yy - 4} L{x + 34},{yy - 4}" stroke="{color}" stroke-width="{width}"{extra} '
                f'marker-end="url(#arrow-{style})"/>')
            self.front.append(f'<text x="{x + 46}" y="{yy}" font-size="12" fill="#475569">{name}</text>')

    # -- output ---------------------------------------------------------------
    def svg(self):
        markers = "".join(
            f'<marker id="arrow-{k}" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="9" '
            f'markerHeight="9" markerUnits="userSpaceOnUse" orient="auto">'
            f'<path d="M0,0 L10,5 L0,10 z" fill="{c}"/></marker>'
            for k, (c, _, _) in STYLES.items())
        head = (
            f'<text x="40" y="52" font-size="24" font-weight="700" fill="#0F172A">{escape(self.title)}</text>'
            f'<text x="40" y="76" font-size="14" fill="#64748B">{escape(self.subtitle)}</text>')
        body = "\n".join(self.back + self.lines + self.front)
        return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
                f'font-family="{FONT}"><defs>{markers}</defs>'
                f'<rect width="{W}" height="{H}" fill="#FFFFFF"/>{head}\n{body}</svg>')

    def save(self, name):
        with tempfile.NamedTemporaryFile("w", suffix=".svg", delete=False) as f:
            f.write(self.svg())
        out = os.path.join(HERE, f"{name}.png")
        subprocess.run(["rsvg-convert", "--zoom", "1.5", "-o", out, f.name], check=True)
        os.unlink(f.name)
        print("wrote", out)


def common(c, *, entry_end, cluster_x1, cluster_title, cluster_icon, ingress_x=None):
    """The cluster with FortiAIGate and its pods, the same on every cloud.

    entry_end: x where the last entry node (load balancer) ends.
    ingress_x: column of the HAProxy ingress (Azure, GCP), or None (AWS ALB).
    """
    c.box(cluster_x1, 175, GPU_X + 110, 535, "cluster", cluster_title, cluster_icon)
    c.box(CPU_X - 95, 212, CPU_X + 95, 515, "cpu", "CPU node group · 2 nodes")
    c.box(GPU_X - 95, 352, GPU_X + 95, 515, "gpu", "GPU node group · 1 GPU")

    c.node(CPU_X, R1, "k8s/compute/pod.png", "FortiAIGate", "GUI · API · scanners")
    c.node(CPU_X, R2, "k8s/compute/sts.png", "PostgreSQL · Redis", "StatefulSets")
    c.node(GPU_X, R2, "k8s/compute/pod.png", "Triton · vLLM", "guardrail engines")

    if ingress_x:
        c.node(ingress_x, R1, "onprem/network/haproxy.png", "HAProxy ingress", "HTTPS to FortiAIGate")
        c.line([(entry_end, R1), (ingress_x - 38, R1)])
        c.line([(ingress_x + 38, R1), (CPU_X - 38, R1)])
    else:
        c.line([(entry_end, R1), (CPU_X - 38, R1)])

    # Enters the GPU group through its side, below the group's title.
    start, end = (CPU_X + 36, R1 + 20), (GPU_X - 36, R2 - 10)
    mid_x = (CPU_X + GPU_X) / 2
    mid_y = start[1] + (mid_x - start[0]) / (end[0] - start[0]) * (end[1] - start[1])
    c.line([start, end], label="inference", at=(mid_x, mid_y))
    c.line([(CPU_X, R1 + 70), (CPU_X, R2 - 36)], "data", arrow=False)


def users_and_deploy(c, identity, state, cloud_x1):
    c.node(X_USERS, R1, "onprem/client/users.png", "Users", "AI agents · apps")
    c.node(X_USERS, R3, "onprem/ci/github-actions.png", "GitHub Actions", "Terraform")
    c.node(310, R3, *identity)
    c.node(460, R3, *state)
    c.line([(X_USERS + 36, R3), (310 - 38, R3)], "deploy", label="OIDC", at=(cloud_x1 - 34, R3 - 1))
    c.line([(310 + 38, R3), (460 - 38, R3)], "deploy", label="state", at=(385, R3 - 1))


def storage(c, rwo, rwx, registry, registry_x):
    """Bottom row: the registry and the two volume types, below the cluster."""
    c.node(registry_x, R3, *registry)
    c.line([(registry_x, R3 - 38), (registry_x, 538)], "pull", label="images", at=(registry_x, 566))
    c.node(CPU_X, R3, *rwo)
    c.line([(CPU_X, R2 + 72), (CPU_X, R3 - 38)], label="RWO volumes", at=(CPU_X, 566))
    c.node(GPU_X, R3, *rwx)
    c.line([(GPU_X, 538), (GPU_X, R3 - 38)], label="shared RWX volume", at=(GPU_X, 566))


def aws():
    c = Canvas("FortiAIGate on AWS (EKS)",
               "Amazon EKS · ALB with an ACM certificate · EBS and EFS · NAT for outbound AI traffic")
    c.box(200, 100, 1325, 728, "cloud", "AWS account · region")
    c.box(222, 138, 1305, 552, "network", "VPC · private subnets for the nodes", "aws/network/vpc.png")
    c.node(330, R1, "aws/network/elb-application-load-balancer.png", "Application LB", "ACM cert · HTTPS to pod")
    c.line([(X_USERS + 38, R1), (330 - 38, R1)], "https", label="HTTPS :443", at=(156, R1 - 1))
    common(c, entry_end=330 + 38, cluster_x1=470, cluster_title="Amazon EKS cluster",
           cluster_icon="aws/compute/elastic-kubernetes-service.png")
    storage(c, ("aws/storage/elastic-block-store-ebs.png", "Amazon EBS", "gp3"),
            ("aws/storage/elastic-file-system-efs.png", "Amazon EFS", "access point"),
            ("aws/compute/ec2-container-registry.png", "Amazon ECR", "FortiAIGate images"), 610)
    users_and_deploy(c, ("aws/security/identity-and-access-management-iam-role.png", "IAM role", "OIDC trust"),
                     ("aws/storage/simple-storage-service-s3.png", "Amazon S3", "state · chart"), 200)
    c.node(NAT_X, R1, "aws/network/nat-gateway.png", "NAT gateway")
    c.line([(CPU_X + 38, R1), (NAT_X - 38, R1)], "ai")
    c.node(OUT_X, R1, "onprem/network/internet.png", "OpenAI · Anthropic", "other providers")
    c.node(OUT_X, R2, "aws/ml/bedrock.png", "Amazon Bedrock")
    c.line([(NAT_X + 38, R1), (OUT_X - 40, R1)], "ai", label="AI traffic", at=(1342, R1 - 1))
    c.line([(NAT_X + 30, R1 + 30), (OUT_X - 36, R2 - 26)], "ai")
    c.legend(1352, 590)
    c.save("aws")


def azure():
    c = Canvas("FortiAIGate on Azure (AKS)",
               "Azure Kubernetes Service · HAProxy ingress on a public FQDN · Managed disks and Azure Files")
    c.box(200, 100, 1325, 728, "cloud", "Azure subscription")
    c.box(222, 138, 1305, 552, "network", "Resource group · virtual network", "azure/network/virtual-networks.png")
    c.node(310, R1, "azure/network/public-ip-addresses.png", "Public IP", "*.cloudapp.azure.com")
    c.node(460, R1, "azure/network/load-balancers.png", "Load Balancer", "inbound · outbound")
    c.line([(X_USERS + 38, R1), (310 - 38, R1)], "https", label="HTTPS :443", at=(156, R1 - 1))
    c.line([(310 + 38, R1), (460 - 38, R1)])
    common(c, entry_end=460 + 38, cluster_x1=540, cluster_title="AKS cluster",
           cluster_icon="azure/compute/kubernetes-services.png", ingress_x=620)
    storage(c, ("azure/compute/disks.png", "Managed disks", "Premium SSD"),
            ("azure/storage/azure-fileshares.png", "Azure Files", "SMB share"),
            ("azure/compute/container-registries.png", "Container Registry", "FortiAIGate images"), 620)
    users_and_deploy(c, ("azure/identity/app-registrations.png", "App registration", "federated credential"),
                     ("azure/storage/storage-accounts.png", "Storage account", "state · chart"), 200)
    c.node(OUT_X, R1, "onprem/network/internet.png", "AI providers", "Bedrock · OpenAI · others")
    c.line([(CPU_X + 38, R1), (OUT_X - 40, R1)], "ai", label="AI traffic · outbound via LB", at=(GPU_X, R1 - 1))
    c.legend(1352, 590)
    c.save("azure")


def gcp():
    c = Canvas("FortiAIGate on Google Cloud (GKE)",
               "Google Kubernetes Engine · HAProxy ingress on a reserved IP · Persistent Disk and Filestore")
    c.box(200, 100, 1325, 728, "cloud", "Google Cloud project · region")
    c.box(222, 138, 1305, 552, "network", "VPC · private nodes", "gcp/network/virtual-private-cloud.png")
    c.node(310, R1, "gcp/network/external-ip-addresses.png", "Reserved IP", "https://<ip>/ui")
    c.node(460, R1, "gcp/network/load-balancing.png", "Cloud Load", "Balancing · L4")
    c.line([(X_USERS + 38, R1), (310 - 38, R1)], "https", label="HTTPS :443", at=(156, R1 - 1))
    c.line([(310 + 38, R1), (460 - 38, R1)])
    common(c, entry_end=460 + 38, cluster_x1=540, cluster_title="GKE cluster (zonal)",
           cluster_icon="gcp/compute/kubernetes-engine.png", ingress_x=620)
    storage(c, ("gcp/storage/persistent-disk.png", "Persistent Disk", "balanced"),
            ("gcp/storage/filestore.png", "Filestore", "NFS share"),
            ("gcp/devtools/container-registry.png", "Artifact Registry", "FortiAIGate images"), 620)
    users_and_deploy(c, ("gcp/security/iam.png", "Workload Identity", "Federation"),
                     ("gcp/storage/storage.png", "Cloud Storage", "state · chart"), 200)
    c.node(NAT_X, R1, "gcp/network/nat.png", "Cloud NAT")
    c.line([(CPU_X + 38, R1), (NAT_X - 38, R1)], "ai")
    c.node(OUT_X, R1, "onprem/network/internet.png", "AI providers", "Bedrock · OpenAI · others")
    c.line([(NAT_X + 38, R1), (OUT_X - 40, R1)], "ai", label="AI traffic", at=(1342, R1 - 1))
    c.legend(1352, 590)
    c.save("gcp")


if __name__ == "__main__":
    aws()
    azure()
    gcp()
