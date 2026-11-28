#!/bin/bash
export SYSTEMD_IGNORE_CHROOT=1
exec -a "$0" /usr/bin/systemctl.orig "$@"
