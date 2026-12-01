#!/bin/sh
# Root-owned boot and provisioning guard. Check the exact mount, mapper,
# underlying device and LUKS UUID, not merely that a directory exists.
set -eu
mount=$1
mapper=$2
device=$3
uuid=$4
mapped=/dev/mapper/$mapper
test -b "$device"
test -b "$mapped"
cryptsetup isLuks --type luks2 "$device"
test "$(cryptsetup luksUUID "$device")" = "$uuid"
status=$(cryptsetup status "$mapper")
test "$(printf '%s\n' "$status" | awk '$1=="type:" {print $2}')" = LUKS2
backing=$(printf '%s\n' "$status" | awk '$1=="device:" {print $2}')
test -n "$backing"
test "$(readlink -f "$backing")" = "$(readlink -f "$device")"
if [ "${5:-}" = --mapping-only ]; then exit 0; fi
test "$(findmnt --mountpoint "$mount" -n -o MAJ:MIN)" = "$(lsblk -dn -o MAJ:MIN "$mapped")"
test "$(findmnt --mountpoint "$mount" -n -o FSTYPE)" = ext4
test "$(findmnt --mountpoint "$mount" -n -o TARGET)" = "$mount"
