#!/bin/bash
set -e

# 1. Create ALL required Munge directories
mkdir -p /var/run/munge /var/log/munge /var/lib/munge

# 2. The Goldilocks Permissions:
# /var/log and /var/lib MUST be 0700 or Munge panics ("insecure")
# /var/run MUST be 0755 or Slurm gets "Permission denied" on the socket
chown -R munge:munge /var/run/munge /var/log/munge /var/lib/munge
chmod 0755 /var/run/munge
chmod 0700 /var/log/munge /var/lib/munge

# 3. Handle Munge key securely
cp /data/munge.key /etc/munge/munge.key
chown munge:munge /etc/munge/munge.key
chmod 0400 /etc/munge/munge.key

# 4. Start munge daemon as the munge user (no --force needed)
runuser -u munge -- /usr/sbin/munged

# 5. Symlink the Slurm config
ln -sf /data/slurm.conf /etc/slurm/slurm.conf

# 6. Cgroup v2 setup for slurmd in containers
if [ "$1" = "slurmd" ]; then
    # Create the cgroup scope that slurmd expects (normally created by systemd)
    mkdir -p /sys/fs/cgroup/system.slice/slurmstepd.scope
    # Enable controllers on the scope
    echo "+cpuset +cpu +io +memory +pids" > /sys/fs/cgroup/system.slice/cgroup.subtree_control 2>/dev/null || true
    echo "+cpuset +cpu +io +memory +pids" > /sys/fs/cgroup/system.slice/slurmstepd.scope/cgroup.subtree_control 2>/dev/null || true
fi

# 7. Cgroup config
cp /data/cgroup.conf /etc/slurm/cgroup.conf

# 8. Execute the command passed from docker-compose
exec "$@"