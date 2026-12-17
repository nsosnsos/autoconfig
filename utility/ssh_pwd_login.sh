#!/usr/bin/env bash


if [[ ${#} -eq 1 && ${1} == on ]]; then
    sudo sed -i "s|no|yes|g" /etc/ssh/sshd_config.d/60-cloudimg-settings.conf
else
    sudo sed -i "s|yes|no|g" /etc/ssh/sshd_config.d/60-cloudimg-settings.conf
fi

sudo systemctl reload ssh.service
cat /etc/ssh/sshd_config.d/60-cloudimg-settings.conf

