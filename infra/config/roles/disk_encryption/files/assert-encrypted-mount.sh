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
actual_uuid=$(cryptsetup luksUUID "$device")
test -n "$actual_uuid"
test "$actual_uuid" = "$uuid"
status=$(cryptsetup status "$mapper")
test "$(printf '%s\n' "$status" | awk '$1=="type:" {print $2}')" = LUKS2
backing=$(printf '%s\n' "$status" | awk '$1=="device:" {print $2}')
test -n "$backing"
real_backing=$(readlink -f "$backing")
real_device=$(readlink -f "$device")
test -n "$real_backing"
test "$real_backing" = "$real_device"
if [ "${5:-}" = --mapping-only ]; then exit 0; fi
mount_device=$(findmnt --mountpoint "$mount" -n -o MAJ:MIN)
mapper_device=$(lsblk -dn -o MAJ:MIN "$mapped")
test -n "$mapper_device"
test "$mount_device" = "$mapper_device"
mount_type=$(findmnt --mountpoint "$mount" -n -o FSTYPE)
mount_target=$(findmnt --mountpoint "$mount" -n -o TARGET)
test "$mount_type" = ext4
test "$mount_target" = "$mount"
