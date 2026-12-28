# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Each version says if an upgrade replaces, stops or restarts the VM of a gateway.

## [Unreleased]

### Added

- The first version of the module: one NAT gateway on one VM with static addresses.
- Rules for the plan (`policy/`) and a script that checks a gateway from a client (`scripts/check-gateway.sh`).
