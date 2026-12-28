# Contributing

Thanks for your interest in this module.

## Development

You need Terraform or OpenTofu, Python 3, [TFLint](https://github.com/terraform-linters/tflint), [ShellCheck](https://www.shellcheck.net), and
[Conftest](https://www.conftest.dev) or Docker. No Google Cloud project and no credentials.

```sh
terraform init && terraform test        # inputs and wiring, with a mock provider
python3 tests/cloud/run.py              # the real provider against a small fake of the Compute Engine API
tests/check-gateway/test.sh             # the check script, with fake commands
tests/lint.sh                           # formatting, TFLint, ShellCheck
```

## Pull requests

- Keep the change small, and add or update a test.
- Say in the changelog if a change replaces, stops or restarts existing VMs. A changed line in `templates/startup.sh.tftpl` replaces the VM of every user.
- A new input must have a default that changes nothing for existing gateways. `tests/cloud` checks the plans.

## Reporting issues

Please add the versions of the module, of Terraform or OpenTofu and of the Google provider, a small configuration and the plan. Remove names, addresses
and secrets first. Report security problems as described in [SECURITY.md](SECURITY.md).

## License

By contributing, you agree that your contributions are licensed under the [Apache License 2.0](LICENSE).
