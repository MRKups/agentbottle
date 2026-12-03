#!/bin/bash
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nodejs npm
rm -rf /var/lib/apt/lists/*
npm install -g @google/gemini-cli
