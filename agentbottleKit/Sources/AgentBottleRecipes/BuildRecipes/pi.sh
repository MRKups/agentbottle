#!/bin/bash
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gnupg
curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nodejs
rm -rf /var/lib/apt/lists/*
npm install -g --ignore-scripts @earendil-works/pi-coding-agent
