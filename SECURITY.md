# Security policy

## Supported versions

Security fixes are made on `main` and released in a new patch version of the latest minor release. Older minor versions do not receive fixes.

## Reporting a vulnerability

Please **do not** open a public issue, pull request or discussion for a security problem.

Report it with GitHub's private vulnerability reporting: open the
[Security tab](https://github.com/infrabay/terraform-google-nat-instance/security) and choose **Report a vulnerability**. Please include the module
version, the impact, and a small configuration or the steps to reproduce it, without secrets.

## Good to know

- The gateway accepts all protocols from VMs with the client tags and from `client_source_ranges`, and from nobody else because of this module. Other
  firewall rules of your network can also apply to it.
- A source range also gives access to other services that listen on the VM, for example SSH.
- The VM has no service account by default. SSH keys in the metadata of the project work on the gateway too.
- `extra_startup_script` runs as root. It is part of the instance metadata, so everybody who can read the VM can read it: do not put secrets into it.
