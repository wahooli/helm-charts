#!/bin/sh
set -e

MASTER="${SEAWEEDFS_MASTER:?SEAWEEDFS_MASTER is required}"

# Wait for master to be available
echo "Waiting for SeaweedFS master at $MASTER..."
until echo "cluster.ps" | /usr/bin/weed shell -master="$MASTER" > /dev/null 2>&1; do
  echo "Master not ready, retrying in 5s..."
  sleep 5
done
echo "SeaweedFS master is ready"

# Wait for filer to be available (needed for bucket/collection operations)
echo "Waiting for SeaweedFS filer..."
until echo "fs.ls /" | /usr/bin/weed shell -master="$MASTER" > /dev/null 2>&1; do
  echo "Filer not ready, retrying in 5s..."
  sleep 5
done
echo "SeaweedFS filer is ready"

# Process collections
# COLLECTIONS env var format: name:replication:ttl:volumeGrowthCount per line, all but the name optional
if [ -z "$COLLECTIONS" ]; then
  echo "No collections to create"
  exit 0
fi

# Create buckets one at a time, skipping existing ones
while IFS=: read -r name _; do
  [ -z "$name" ] && continue
  if output=$(echo "s3.bucket.create -name ${name}" | /usr/bin/weed shell -master="$MASTER" 2>&1); then
    status=0
  else
    status=$?
  fi
  case "$output" in
    *"already exists"*)
      echo "Bucket ${name} already exists"
      ;;
    *)
      echo "$output"
      [ "$status" -eq 0 ] || exit "$status"
      ;;
  esac
done <<EOF
$COLLECTIONS
EOF

# Build batched weed shell commands
commands=""
has_replication=false

# Add lock + path rules + replication configuration + unlock as a single locked session
while IFS=: read -r name replication ttl growth; do
  [ -z "$name" ] && continue
  options="${replication:+ -replication=${replication}}${ttl:+ -ttl=${ttl}}${growth:+ -volumeGrowthCount=${growth}}"
  if [ -n "$options" ]; then
    # Writes into the bucket get their replication from the filer's rule for its path. Without one they ask for the
    # default replication, find no writable volume of it and grow new volumes, until no volume slots are left.
    commands="${commands}fs.configure -locationPrefix=/buckets/${name}/${options} -apply
"
  fi
  if [ -n "$replication" ]; then
    has_replication=true
    commands="${commands}volume.configure.replication -collectionPattern ${name} -replication ${replication}
"
  fi
done <<EOF
$COLLECTIONS
EOF

if [ -n "$commands" ]; then
  if [ "$has_replication" = true ]; then
    commands="${commands}volume.fix.replication -force
"
  fi
  commands="lock
${commands}unlock
"
  echo "Running weed shell commands:"
  echo "$commands"
  echo "$commands" | /usr/bin/weed shell -master="$MASTER"
fi

echo "Post-up completed successfully"
