FROM rockylinux/rockylinux:9

# 1. Enable EPEL and CRB (CodeReady Builder) repos required for Slurm packages
RUN dnf install -y epel-release && \
    dnf config-manager --set-enabled crb && \
    dnf update -y

# 2. Install Slurm components and Munge
RUN dnf install -y \
    slurm \
    slurm-slurmctld \
    slurm-slurmd \
    munge \
    && dnf clean all

# 3. Create the slurm user and group
# (We explicitly set a UID/GID to ensure they perfectly match across all containers)
RUN groupadd -g 1001 slurm && \
    useradd -u 1001 -g 1001 -m -s /bin/bash slurm

# 4. Create necessary Slurm directories and assign ownership
RUN mkdir -p /var/spool/slurmctld /var/spool/slurmd /var/log/slurm \
    && chown slurm:slurm /var/spool/slurmctld /var/log/slurm \
    && chown root:root /var/spool/slurmd

# 5. Copy the local entrypoint script and make it executable
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]