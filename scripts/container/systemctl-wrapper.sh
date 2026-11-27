#!/bin/bash
export SYSTEMD_IGNORE_CHROOT=1
exec /usr/bin/systemctl.orig "$@"
